# Copyright (c) 2026, PostgreSQL Global Development Group

use strict;
use warnings FATAL => 'all';

use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('pgstat');
$node->init;
$node->append_conf(
	'postgresql.conf', qq(
track_functions = 'all'
max_prepared_transactions = 10
));
$node->start;

test_relation_truncate_2pc($node);
test_function_stats($node);
test_slru_notify($node);

$node->stop;

done_testing();

sub flush_stats
{
	my ($node, $db) = @_;
	$db //= 'postgres';

	$node->safe_psql($db, 'SELECT pg_stat_force_next_flush()');
}

sub poll_until
{
	my ($node, $db, $sql, $name) = @_;
	$db //= 'postgres';

	$node->poll_query_until($db, $sql)
	  or die "timed out while waiting for: $name";
}

sub assert_relation_stats
{
	my ($node, $relname, $expected, $name) = @_;

	my $sql = <<"SQL";
SELECT seq_scan,
	   seq_tup_read,
	   n_tup_ins,
	   n_tup_upd,
	   n_tup_del,
	   n_live_tup,
	   n_dead_tup
FROM pg_stat_user_tables
WHERE relname = '$relname'
SQL

	is($node->safe_psql('postgres', $sql), $expected, $name);
}

sub test_relation_truncate_2pc
{
	my ($node) = @_;
	my $relname = 'pgstat_truncate_case';

	$node->safe_psql(
		'postgres', <<"SQL");
DROP TABLE IF EXISTS $relname;
CREATE TABLE $relname(key text PRIMARY KEY, value integer);
INSERT INTO $relname(key, value) VALUES ('k1', 1), ('k2', 1), ('k3', 1);
SELECT pg_stat_reset_single_table_counters('$relname'::regclass);
SQL

	flush_stats($node);
	poll_until(
		$node,
		'postgres',
		"SELECT COALESCE(n_tup_ins, 0) = 0 FROM pg_stat_user_tables WHERE relname = '$relname'",
		"relation stats reset for $relname");

	$node->safe_psql(
		'postgres', <<"SQL");
BEGIN;
UPDATE $relname SET value = value + 1 WHERE key = 'k1';
UPDATE $relname SET value = value + 1 WHERE key = 'k1';
TRUNCATE $relname;
INSERT INTO $relname(key, value) VALUES ('k1', 1);
UPDATE $relname SET value = value + 1 WHERE key = 'k1';
PREPARE TRANSACTION 'pgstat_truncate_case_xid';
COMMIT PREPARED 'pgstat_truncate_case_xid';
SQL

	flush_stats($node);
	poll_until(
		$node,
		'postgres',
		<<"SQL",
SELECT n_tup_ins = 1
   AND n_tup_upd = 1
   AND n_tup_del = 0
   AND n_live_tup = 1
   AND n_dead_tup = 1
FROM pg_stat_user_tables
WHERE relname = '$relname'
SQL
		"truncate 2pc stats visible for $relname");

	assert_relation_stats(
		$node,
		$relname,
		'0|0|1|1|0|1|1',
		'2PC truncate preserves only post-truncate relation counters');
}

sub test_function_stats
{
	my ($node) = @_;
	my $funcname = 'pgstat_test_func';

	$node->safe_psql(
		'postgres', <<"SQL");
DROP FUNCTION IF EXISTS $funcname();
CREATE FUNCTION $funcname() RETURNS void
LANGUAGE plpgsql
AS \$\$
BEGIN
	PERFORM pg_sleep(0.001);
END;
\$\$;
SELECT pg_stat_reset_single_function_counters('$funcname()'::regprocedure);
SQL

	flush_stats($node);
	poll_until(
		$node,
		'postgres',
		"SELECT COALESCE((SELECT calls FROM pg_stat_user_functions WHERE funcname = '$funcname'), 0) = 0",
		"function stats reset for $funcname");

	$node->safe_psql('postgres', <<"SQL");
SELECT $funcname();
SELECT $funcname();
SQL

	flush_stats($node);
	poll_until(
		$node,
		'postgres',
		"SELECT calls = 2 FROM pg_stat_user_functions WHERE funcname = '$funcname'",
		"function calls counted for $funcname");

	is(
		$node->safe_psql(
			'postgres', <<"SQL"),
SELECT calls,
	   (total_time > 0)::int,
	   (self_time > 0)::int
FROM pg_stat_user_functions
WHERE funcname = '$funcname'
SQL
		'2|1|1',
		'function stats capture calls and timings');

	$node->safe_psql('postgres',
		"SELECT pg_stat_reset_single_function_counters('$funcname()'::regprocedure)");
	flush_stats($node);
	poll_until(
		$node,
		'postgres',
		"SELECT COALESCE((SELECT calls FROM pg_stat_user_functions WHERE funcname = '$funcname'), 0) = 0",
		"function stats cleared for $funcname");

	is(
		$node->safe_psql(
			'postgres', <<"SQL"),
SELECT calls,
	   (total_time = 0)::int,
	   (self_time = 0)::int
FROM pg_stat_user_functions
WHERE funcname = '$funcname'
SQL
		'0|1|1',
		'function reset clears cumulative counters');

	my $oid = $node->safe_psql('postgres',
		"SELECT '$funcname()'::regprocedure::oid");

	$node->safe_psql('postgres', "SELECT $funcname()");
	flush_stats($node);
	$node->safe_psql('postgres', "DROP FUNCTION $funcname()");
	flush_stats($node);
	poll_until(
		$node,
		'postgres',
		"SELECT COUNT(*) = 0 FROM pg_stat_user_functions WHERE funcid = $oid",
		"function stats dropped for $funcname");

	is(
		$node->safe_psql('postgres',
			"SELECT COUNT(*) FROM pg_stat_user_functions WHERE funcid = $oid"),
		'0',
		'dropped function leaves no cumulative stats entry');
}

sub test_slru_notify
{
	my ($node) = @_;

	$node->safe_psql('postgres', q(SELECT pg_stat_reset_slru('notify')));
	flush_stats($node);

	my $before = $node->safe_psql(
		'postgres',
		q(SELECT blks_zeroed FROM pg_stat_slru WHERE name = 'notify'));

	$node->safe_psql(
		'postgres', <<"SQL");
LISTEN stats_test_nothing;
SELECT pg_notify(
		   'stats_test_use',
		   repeat(i::text, current_setting('block_size')::int / 2))
FROM generate_series(1, 3) AS g(i);
SQL

	flush_stats($node);
	poll_until(
		$node,
		'postgres',
		"SELECT blks_zeroed > $before FROM pg_stat_slru WHERE name = 'notify'",
		"notify SLRU counters advanced");

	ok(
		$node->safe_psql(
			'postgres',
			q(SELECT blks_zeroed > 0 AND stats_reset IS NOT NULL
			  FROM pg_stat_slru
			  WHERE name = 'notify')) eq 't',
		'notify SLRU stats are updated and carry reset timestamp');
}
