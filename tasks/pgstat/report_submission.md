# pgstat 专用测试套件设计与实现

## 1. 设计目标

PostgreSQL 的 `pgstat` 子系统承担了大量统计信息的收集与对外呈现工作，例如关系级计数、函数级计数、数据库级计数以及 SLRU 统计等。这类统计项与普通 SQL 功能不同，其正确性往往依赖于异步 flush、事务提交时机、对象生命周期以及并发会话之间的交互。因此，统计系统的测试不能简单视为“执行一条 SQL 再比较一个结果”，而需要更强的同步、轮询和隔离能力。

当前仓库中与 cumulative stats 直接相关的主要测试集中在 `src/test/isolation/specs/stats.spec`。该文件覆盖面较广，但随着场景数量增长，其问题也逐渐显现：一是断言来源不总是足够单一，二是多个场景共享状态后调试成本较高，三是部分 case 对 flush 时机和副作用顺序较为敏感。邮件讨论 <https://www.postgresql.org/message-id/20141216142937.GX1768@alvh.no-ip.org> 的核心观点也正是如此，即 `pg_regress` 或零散 SQL 断言并不适合严谨地验证统计计数器，应当为 `pgstat` 建立更专门的测试套件。

基于这一背景，本文的设计目标有三点：

1. 在 `src/test/modules/` 下引入一个专门面向 `pgstat` 的 TAP 测试入口；
2. 将最容易受到 flush、事务边界和对象生命周期影响的 cumulative stats 场景迁入新入口；
3. 先从 `TRUNCATE`、function stats 以及 SLRU notify 这三类代表性场景切入，形成可扩展的第一版框架。

## 2. 原理分析

### 2.1 为什么需要专用测试套件

统计测试与一般功能测试的最大差异，在于观测值并不一定在语句结束后立即可见。以 cumulative stats 为例，后端往往会先在本地积累 pending stats，再在显式 flush、事务结束或空闲时统一写入共享统计结构。因此，若测试只依赖“执行语句后立刻 `SELECT pg_stat_*`”，就很容易引入偶然性。

更复杂的情况出现在 `TRUNCATE`、`DROP` 和 `2PC` 上。`TRUNCATE` 会改变关系的统计语义边界，`DROP` 关系到旧统计项的清理，`PREPARE TRANSACTION` 则会把“语句已经执行”与“统计是否应当生效”分离开来。在这些场景中，如果测试缺少显式 flush、轮询等待和多连接控制，就很难保证观察到的是目标行为，而不是某个旁路副作用。

因此，专用测试套件至少需要具备以下能力：

1. 显式触发 `pg_stat_force_next_flush()`；
2. 轮询等待目标统计值达到预期，而不是依赖固定 `pg_sleep()`；
3. 将每个 case 建立在独立基线上，避免场景间相互污染；
4. 在需要时通过 prepared transaction 或多连接复现对象生命周期边界。

### 2.2 第一阶段为何聚焦 cumulative stats

`pgstat` 的覆盖范围很大，包括 `pg_stat_activity`、`pg_stat_io`、replication、subscription 等多个子系统。如果在第一阶段就试图统一全部 `pg_stat_*` 家族，任务会迅速扩散，既不利于形成稳定的最小实现，也不利于控制验证复杂度。

因此，本文将第一阶段限定在 cumulative stats 上，优先覆盖以下三类：

1. relation stats：验证 `TRUNCATE` 与 2PC 的组合行为；
2. function stats：验证调用次数、耗时、reset 与 drop 清理；
3. SLRU stats：验证 `notify` 触发的统计增量。

这三类场景能够较好地覆盖“事务边界”“对象生命周期”和“固定数量统计项”三种不同形态，也能够直接体现专用 harness 相比大一统 `stats.spec` 的优势。

## 3. 实现

### 3.1 新测试入口接入

新的测试入口命名为 `test_pgstat`，并被接入 `src/test/modules` 的构建列表中。该模块不包含新的生产代码，也不依赖额外扩展函数，而是作为一个纯 TAP 测试目录存在。

接入方式如下：

```makefile
# src/test/modules/test_pgstat/Makefile

TAP_TESTS = 1

ifdef USE_PGXS
PG_CONFIG = pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
else
subdir = src/test/modules/test_pgstat
top_builddir = ../../../..
include $(top_builddir)/src/Makefile.global
include $(top_srcdir)/contrib/contrib-global.mk
endif
```

对应的 Meson 配置如下：

```meson
tests += {
  'name': 'test_pgstat',
  'sd': meson.current_source_dir(),
  'bd': meson.current_build_dir(),
  'tap': {
    'tests': [
      't/001_cumulative.pl',
    ],
  },
}
```

这种组织方式与 `src/test/modules/test_misc/` 类似，强调“测试入口本身”而非“必须提供扩展模块”。其优点在于，第一阶段可以把精力集中在测试逻辑与断言设计上，而不是额外发明一套测试专用 SQL 接口。

### 3.2 TAP harness 的辅助能力

`t/001_cumulative.pl` 中首先封装了两个最基本的辅助函数：显式 flush 与轮询等待。前者将 pending stats 刷入共享结构，后者则避免使用固定休眠时间等待统计值生效。

```perl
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
```

此外，为了让 relation stats 的断言足够简洁，脚本还定义了一个统一的读取函数，用于从 `pg_stat_user_tables` 中提取关键计数器。

```perl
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
```

从设计上看，这些辅助函数体现了两个原则。其一，测试不再假设“语句完成即统计可见”，而是统一经过 flush 与 poll。其二，测试读数尽量集中到单一辅助函数中，避免每个 case 都手写一遍查询逻辑，降低后续扩展成本。

### 3.3 `TRUNCATE` 与 2PC 场景

第一条 relation stats 测试复用了现有 `stats.spec` 中最有代表性的一个场景：在 prepared transaction 中先更新，再 `TRUNCATE`，随后重新插入和更新。该场景的语义要点在于：`TRUNCATE` 之后的统计应以新的关系状态为准，`TRUNCATE` 之前的更新不应继续污染后续统计计数。

实现如下：

```perl
$node->safe_psql(
	'postgres', <<"SQL");
DROP TABLE IF EXISTS $relname;
CREATE TABLE $relname(key text PRIMARY KEY, value integer);
INSERT INTO $relname(key, value) VALUES ('k1', 1), ('k2', 1), ('k3', 1);
SELECT pg_stat_reset_single_table_counters('$relname'::regclass);
SQL

flush_stats($node);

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
```

对应断言为：

```perl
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
```

这一设计与原有 `stats.spec` 的主要区别在于：新测试显式为该表建立独立基线，并且只断言与该场景直接相关的统计项，从而避免其他历史计数对预期值的干扰。

### 3.4 function stats 的 reset 与 drop 场景

第二组测试覆盖函数级统计。脚本先创建一个简单的 `plpgsql` 函数，通过 `pg_sleep(0.001)` 保证 `total_time` 与 `self_time` 可以稳定大于零，然后依次验证调用计数、reset，以及 drop 后统计项的清理。

核心逻辑如下：

```perl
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

$node->safe_psql('postgres', <<"SQL");
SELECT $funcname();
SELECT $funcname();
SQL

flush_stats($node);
```

对应的统计断言为：

```perl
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
```

随后通过 `pg_stat_reset_single_function_counters()` 验证单函数 reset：

```perl
$node->safe_psql('postgres',
	"SELECT pg_stat_reset_single_function_counters('$funcname()'::regprocedure)");
flush_stats($node);
```

最后保存 OID，执行一次调用并删除该函数，再断言 `pg_stat_user_functions` 中不再残留对应项：

```perl
my $oid = $node->safe_psql('postgres',
	"SELECT '$funcname()'::regprocedure::oid");

$node->safe_psql('postgres', "SELECT $funcname()");
flush_stats($node);
$node->safe_psql('postgres', "DROP FUNCTION $funcname()");
flush_stats($node);
```

这部分实现的重点在于，reset 与 drop 都在专用 harness 中以“单对象基线 + 显式 flush + 轮询等待”的方式表达，不再需要借助一长串共享 permutation 才能推导出目标行为。

### 3.5 `pg_stat_slru` 的 `notify` 场景

第三组测试覆盖固定数量统计项中的一个代表场景，即 `LISTEN/NOTIFY` 触发 `notify` SLRU 统计增长。该测试先调用 `pg_stat_reset_slru('notify')` 清理基线，再通过大 payload 的 `pg_notify()` 触发 SLRU 活动，最后轮询 `blks_zeroed` 的增长。

实现如下：

```perl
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
```

对应断言为：

```perl
poll_until(
	$node,
	'postgres',
	"SELECT blks_zeroed > $before FROM pg_stat_slru WHERE name = 'notify'",
	"notify SLRU counters advanced");
```

与 `stats.spec` 中同类场景相比，新测试将“保存基线”“触发增量”“等待结果可见”拆成了明确的三个步骤，使 case 的意图更加直接。

## 4. 验证与分析

### 4.1 当前验证结果

本次实现已经完成以下代码层工作：

1. 新增 `src/test/modules/test_pgstat/` 作为专用测试入口；
2. 将 `test_pgstat` 接入 `src/test/modules/Makefile` 与 `src/test/modules/meson.build`；
3. 在 `t/001_cumulative.pl` 中完成 relation/function/SLRU 三类代表性场景的第一版实现。

从静态结构上看，这一实现已经满足“建立专用测试入口并迁入首批脆弱场景”的目标。

### 4.2 当前环境中的验证阻塞

当前环境下，完整执行 TAP 测试仍存在三个阻塞：

1. 该构建树未启用 `--enable-tap-tests`，因此 `make check` 不会实际运行 TAP；
2. 本机缺少 Perl 模块 `IPC::Run`，导致 `PostgreSQL::Test::Cluster` 无法直接解释执行；
3. 本地 `.local/pgsql` 运行时环境不完整，无法稳定拉起临时实例进行独立手工验证。

因此，现阶段能够确认的是测试套件的代码结构与断言设计已经完成，但仍需要一个具备完整 TAP 运行条件的 PostgreSQL 测试环境，才能进一步完成实跑验证。

### 4.3 对现有 `stats.spec` 的意义

即使在尚未完成完整实跑之前，这一实现也已经体现出专用套件相对于大型 isolation spec 的优势：

1. 每个 case 都建立在独立基线之上，避免统计值在多个 permutation 之间相互污染；
2. flush、轮询和断言被封装成通用辅助逻辑，后续迁移新的 cumulative stats 场景成本较低；
3. `TRUNCATE`、function reset/drop 与 SLRU 增量场景已经证明该框架能够表达不同形态的统计问题，而不仅仅适用于单一计数器。

## 5. 结论

本文围绕 `pgstat` 构建了一套专用的 cumulative stats 测试入口，并以 `TRUNCATE + 2PC`、function stats reset/drop 以及 `notify` SLRU 统计为切入点，完成了第一版 TAP harness 的落地。与现有的大型 `stats.spec` 相比，这种专用测试方式更强调独立基线、显式 flush 与轮询等待，因此更适合验证统计计数器这类受异步更新与对象生命周期影响较大的行为。

从工程角度看，这一实现并未试图一次性替代所有现有 `pgstat` 测试，而是先抽取最容易脆弱化、最需要独立控制的 cumulative stats 场景，建立一条可以逐步扩展的迁移路径。后续若在具备完整 TAP 运行条件的环境中继续推进，可以将 `track_counts`、drop 后 pending stats 不复活、database stats 以及更多 2PC 场景逐步迁入该专用套件中，从而逐步减轻 `stats.spec` 的复杂度与维护压力。
