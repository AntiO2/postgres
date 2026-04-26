#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "usage: $0 CONNINFO OUTPUT_DIR [loops]" >&2
  exit 1
fi

CONNINFO=$1
OUTDIR=$2
LOOPS=${3:-1000}

mkdir -p "$OUTDIR"

psql "$CONNINFO" -X -v ON_ERROR_STOP=1 -qAt 2>&1 <<'SQL'
CREATE EXTENSION IF NOT EXISTS test_like_bmh;
SQL

{
  for bench_position in 0 1 2; do
    case "$bench_position" in
      0) POSITION_LOOPS=1000 ;;
      1) POSITION_LOOPS=100000 ;;
      2) POSITION_LOOPS=1000 ;;
    esac
    for force_mode in 1 0 -1; do
      psql "$CONNINFO" -X -v ON_ERROR_STOP=1 -qAt 2>&1 <<SQL
SET client_min_messages = notice;
SET like_bmh_bench_position = ${bench_position};
SET like_bmh_force_mode = ${force_mode};
SET like_bmh_max_pattern_len = 512;
SELECT test_like_bmh_bench(${POSITION_LOOPS});
RESET like_bmh_bench_position;
RESET like_bmh_force_mode;
RESET like_bmh_max_pattern_len;
SQL
    done
  done
} | tee "$OUTDIR/raw.log" >/dev/null
