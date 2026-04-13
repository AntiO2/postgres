#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${PG_BUILD_DIR:-$ROOT_DIR/.build/debug}"
INSTALL_DIR="${PG_INSTALL_DIR:-$ROOT_DIR/.local/pgsql}"
DATA_DIR="${PG_DATA_DIR:-$INSTALL_DIR/data}"
LOG_DIR="${PG_LOG_DIR:-$ROOT_DIR/.local/log}"
LOG_FILE="${PG_LOG_FILE:-$LOG_DIR/postgres.log}"
SOCKET_DIR="${PG_DEV_SOCKET_DIR:-$ROOT_DIR/.local/run}"
PORT="${PG_DEV_PORT:-55432}"
BUILD_TYPE="${PG_BUILD_TYPE:-debug}"
CASSERT="${PG_CASSERT:-true}"
LLVM="${PG_LLVM:-disabled}"
MESON="${MESON:-meson}"

usage() {
  cat <<'EOF'
Usage: scripts/dev-install.sh [command]

Commands:
  setup    Configure, build, install, and export compile_commands.json
  build    Build the current Meson tree and refresh compile_commands.json
  install  Install the current Meson tree
  initdb   Initialize a local development cluster if missing
  start    Start the local cluster with pg_ctl
  stop     Stop the local cluster with pg_ctl
  restart  Restart the local cluster with pg_ctl
  status   Show cluster status
  paths    Print the resolved build/install/data paths

Environment overrides:
  PG_BUILD_DIR, PG_INSTALL_DIR, PG_DATA_DIR, PG_LOG_DIR, PG_LOG_FILE
  PG_DEV_SOCKET_DIR, PG_DEV_PORT, PG_BUILD_TYPE, PG_CASSERT, PG_LLVM, MESON
EOF
}

require_command() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    exit 1
  fi
}

ensure_dirs() {
  mkdir -p "$BUILD_DIR" "$INSTALL_DIR" "$LOG_DIR" "$SOCKET_DIR"
}

export_compile_commands() {
  local src="$BUILD_DIR/compile_commands.json"
  local dst="$ROOT_DIR/compile_commands.json"

  if [[ -f "$src" ]]; then
    cp "$src" "$dst"
    echo "Exported $dst"
  fi
}

meson_setup() {
  require_command "$MESON"
  require_command python3
  ensure_dirs

  if [[ -f "$BUILD_DIR/build.ninja" ]]; then
    "$MESON" setup --reconfigure "$BUILD_DIR" "$ROOT_DIR" \
      --prefix "$INSTALL_DIR" \
      --buildtype "$BUILD_TYPE" \
      -Dcassert="$CASSERT" \
      -Dllvm="$LLVM"
  else
    "$MESON" setup "$BUILD_DIR" "$ROOT_DIR" \
      --prefix "$INSTALL_DIR" \
      --buildtype "$BUILD_TYPE" \
      -Dcassert="$CASSERT" \
      -Dllvm="$LLVM"
  fi
}

meson_build() {
  require_command "$MESON"
  "$MESON" compile -C "$BUILD_DIR"
  export_compile_commands
}

meson_install() {
  require_command "$MESON"
  "$MESON" install -C "$BUILD_DIR"
}

pg_bin() {
  local bin_name="$1"
  local bin_path="$INSTALL_DIR/bin/$bin_name"

  if [[ ! -x "$bin_path" ]]; then
    echo "Missing executable: $bin_path" >&2
    echo "Run: scripts/dev-install.sh setup" >&2
    exit 1
  fi

  printf '%s\n' "$bin_path"
}

initdb_cluster() {
  local initdb_bin
  initdb_bin="$(pg_bin initdb)"

  if [[ -f "$DATA_DIR/PG_VERSION" ]]; then
    echo "Cluster already initialized at $DATA_DIR"
    return
  fi

  mkdir -p "$DATA_DIR"
  "$initdb_bin" \
    -D "$DATA_DIR" \
    --auth-local=trust \
    --auth-host=trust \
    --username=postgres
}

pg_ctl_cmd() {
  local action="$1"
  local pg_ctl_bin
  pg_ctl_bin="$(pg_bin pg_ctl)"

  mkdir -p "$LOG_DIR"
  mkdir -p "$SOCKET_DIR"

  case "$action" in
    start)
      "$pg_ctl_bin" -D "$DATA_DIR" -l "$LOG_FILE" -w start \
        -o "-p $PORT -k $SOCKET_DIR -c listen_addresses="
      ;;
    stop)
      "$pg_ctl_bin" -D "$DATA_DIR" -w stop
      ;;
    restart)
      "$pg_ctl_bin" -D "$DATA_DIR" -l "$LOG_FILE" -w restart \
        -o "-p $PORT -k $SOCKET_DIR -c listen_addresses="
      ;;
    status)
      "$pg_ctl_bin" -D "$DATA_DIR" status
      ;;
    *)
      echo "Unsupported pg_ctl action: $action" >&2
      exit 1
      ;;
  esac
}

cmd="${1:-setup}"

case "$cmd" in
  setup)
    meson_setup
    meson_build
    meson_install
    initdb_cluster
    ;;
  build)
    meson_build
    ;;
  install)
    meson_install
    ;;
  initdb)
    initdb_cluster
    ;;
  start)
    pg_ctl_cmd start
    ;;
  stop)
    pg_ctl_cmd stop
    ;;
  restart)
    pg_ctl_cmd restart
    ;;
  status)
    pg_ctl_cmd status
    ;;
  paths)
    cat <<EOF
ROOT_DIR=$ROOT_DIR
BUILD_DIR=$BUILD_DIR
INSTALL_DIR=$INSTALL_DIR
DATA_DIR=$DATA_DIR
LOG_FILE=$LOG_FILE
SOCKET_DIR=$SOCKET_DIR
PORT=$PORT
EOF
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    echo "Unknown command: $cmd" >&2
    usage >&2
    exit 1
    ;;
esac
