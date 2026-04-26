/*--------------------------------------------------------------------------
 *
 * test_like_bmh.c
 *		Micro-benchmark for LIKE Boyer-Moore-Horspool threshold tuning.
 *
 * Copyright (c) 2026, PostgreSQL Global Development Group
 *
 * IDENTIFICATION
 *		src/test/modules/test_like_bmh/test_like_bmh.c
 *
 * -------------------------------------------------------------------------
 */
#include "postgres.h"

#include "common/pg_prng.h"
#include "fmgr.h"
#include "portability/instr_time.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/varlena.h"

PG_MODULE_MAGIC;

PG_FUNCTION_INFO_V1(test_like_bmh_bench);

typedef enum
{
	LIKE_BMH_POS_MID,
	LIKE_BMH_POS_RANDOM,
	LIKE_BMH_POS_TAIL,
} like_bmh_position;

static char *
make_repeated_string(char ch, int len)
{
	char *buf = palloc(len + 1);
	memset(buf, ch, len);
	buf[len] = '\0';
	return buf;
}

static char *
make_haystack(int text_len, int pattern_len, like_bmh_position pos, uint64 seed)
{
	char   *text = make_repeated_string('x', text_len);
	int     prefix_len;
	int     slot;
	char   *haystack;
	pg_prng_state prng;

	pg_prng_seed(&prng, seed);
	prefix_len = Max(0, text_len - pattern_len - 2);
	if (pos == LIKE_BMH_POS_TAIL)
		slot = prefix_len;
	else if (pos == LIKE_BMH_POS_RANDOM)
		slot = (int) (pg_prng_uint32(&prng) % (prefix_len + 1));
	else
		slot = prefix_len / 2;

	memcpy(text + slot, "ab", 2);
	memset(text + slot + 2, 'c', pattern_len);
	memset(text + slot + 2 + pattern_len, 'y', text_len - slot - 2 - pattern_len);
	haystack = text;
	return haystack;
}

static char *
make_pattern(int pattern_len, bool escape_case)
{
	char *literal = make_repeated_string('c', pattern_len);
	char *pattern;

	if (escape_case)
		pattern = psprintf("%%ab\\%%cd%%");
	else
		pattern = psprintf("%%ab%s%%", literal);

	pfree(literal);
	return pattern;
}

static bytea *
make_bytea_from_cstring(const char *input)
{
	Size len = strlen(input);
	char *hex = palloc(len * 2 + 3);
	bytea *result;

	hex[0] = '\\';
	hex[1] = 'x';
	hex_encode(input, len, hex + 2);
	hex[len * 2 + 2] = '\0';
	result = DatumGetByteaPP(DirectFunctionCall1(byteain, CStringGetDatum(hex)));
	pfree(hex);
	return result;
}

static void
run_case(int text_len, int pattern_len, const char *posname,
         int threshold, int force_mode, int loops, int round_no)
{
	MemoryContext old = CurrentMemoryContext;
	MemoryContext benchctx = AllocSetContextCreate(old, "like_bmh bench", ALLOCSET_DEFAULT_SIZES);
	bytea *haystack;
	bytea *pattern;
	instr_time start, end, elapsed;
	int64 matches = 0;
	uint64 seed = UINT64CONST(0x9e3779b97f4a7c15) + (uint64) text_len * 31U + (uint64) pattern_len * 131U + (uint64) (force_mode > 0 ? 1U : 0U);
	like_bmh_position pos = strcmp(posname, "tail") == 0 ? LIKE_BMH_POS_TAIL :
		(strcmp(posname, "random") == 0 ? LIKE_BMH_POS_RANDOM : LIKE_BMH_POS_MID);
	char *haystack_str;
	char *pattern_str;

	if (text_len < pattern_len + 2)
		return;

	MemoryContextSwitchTo(benchctx);
	haystack_str = make_haystack(text_len, pattern_len, pos, seed);
	pattern_str = make_pattern(pattern_len, false);
	haystack = make_bytea_from_cstring(haystack_str);
	pattern = make_bytea_from_cstring(pattern_str);
	MemoryContextSwitchTo(old);

	INSTR_TIME_SET_CURRENT(start);
	for (int i = 0; i < loops; i++)
	{
		Datum result = DirectFunctionCall2(bytealike,
									   PointerGetDatum(haystack),
									   PointerGetDatum(pattern));
		matches += DatumGetBool(result) ? 1 : 0;
	}
	INSTR_TIME_SET_CURRENT(end);
	elapsed = end;
	INSTR_TIME_SUBTRACT(elapsed, start);

	elog(NOTICE,
		 "bmh_bench|round=%d|threshold=%d|force_mode=%d|bmh=%s|pos=%s|text_len=%d|pattern_len=%d|loops=%d|matched=%ld|elapsed_ns=%.0f|ns_per_call=%.2f",
		 round_no,
		 threshold,
		 force_mode,
		 force_mode > 0 ? "on" : (force_mode == 0 ? "off" : "engineer"),
		 posname,
		 text_len,
		 pattern_len,
		 loops,
		 (long) matches,
		 INSTR_TIME_GET_DOUBLE(elapsed) * 1000000000.0,
		 INSTR_TIME_GET_DOUBLE(elapsed) * 1000000000.0 / loops);

	pfree(haystack);
	pfree(pattern);
	MemoryContextDelete(benchctx);
}

Datum
test_like_bmh_bench(PG_FUNCTION_ARGS)
{
	int loops = PG_GETARG_INT32(0);
	const int text_lens[] = {1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384};
	const int pattern_lens[] = {1, 2, 4, 8, 16, 32, 64, 512, 1024, 2048, 4096, 8192, 16384};
	const char *positions[] = {"mid", "random", "tail"};
	int threshold = like_bmh_min_pattern_len;
	int force_mode = like_bmh_force_mode;
	int bench_position = like_bmh_bench_position;
	const int rounds = 10;

	if (loops <= 0)
		loops = 5000;

	for (int i = 0; i < lengthof(text_lens); i++)
	{
		for (int j = 0; j < lengthof(pattern_lens); j++)
		{
			if (text_lens[i] < pattern_lens[j] + 2)
				continue;
			for (int k = 0; k < lengthof(positions); k++)
			{
				if (bench_position >= 0 && bench_position != k)
					continue;
				for (int r = 0; r < rounds; r++)
					run_case(text_lens[i], pattern_lens[j], positions[k], threshold, force_mode, loops, r + 1);
			}
		}
	}

	PG_RETURN_VOID();
}
