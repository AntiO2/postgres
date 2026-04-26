# PostgreSQL Local Dev Setup

This directory contains the local development bootstrap script for this source tree:

- `dev-install.sh`: configure, build, install, initialize, and manage a local PostgreSQL instance

The script is designed to be portable across Linux and macOS by keeping all generated files inside the repository:

- build tree: `.build/debug`
- install tree: `.local/pgsql`
- data directory: `.local/pgsql/data`
- log file: `.local/log/postgres.log`
- Unix socket directory: `.local/run`
- exported compilation database: `compile_commands.json`

## Environment Requirements

Minimum tools required for the default development workflow:

- `bash`
- `python3`
- `cc` or `clang`
- `meson`
- `ninja`
- `perl`
- `flex`
- `bison`

Recommended debugger and editor integration:

- `gdb` on Linux
- `lldb` on macOS
- VS Code with `ms-vscode.cpptools` or `llvm-vs-code-extensions.vscode-clangd`

Notes about optional PostgreSQL dependencies:

- The current script uses Meson defaults plus `-Dcassert=true` and `-Dllvm=disabled`.
- PostgreSQL will still build if optional libraries such as `readline`, `icu`, `libxml2`, `libxslt`, `ldap`, `pam`, `python` headers, `pkg-config`, or TAP test Perl modules are missing.
- Missing optional libraries will disable related features rather than blocking the build.
- TAP tests need additional Perl modules such as `IPC::Run`.

If you are rebuilding this tree with the traditional `configure`/`make`
workflow instead of the Meson bootstrap script, the last known working
configure command on this machine was:

```bash
CC=gcc ./configure --without-icu --without-readline
```

That combination avoided the missing conda-provided compiler wrapper and
skipped optional libraries that were not present in the local environment.

## Install Dependencies

### Ubuntu / Debian

Install the minimum validated toolchain:

```bash
sudo apt-get update
sudo apt-get install -y \
  build-essential \
  bash \
  python3 \
  perl \
  meson \
  ninja-build \
  flex \
  bison \
  gdb
```

Recommended optional packages for a fuller PostgreSQL developer environment:

```bash
sudo apt-get install -y \
  pkg-config \
  libreadline-dev \
  zlib1g-dev \
  libssl-dev \
  libxml2-dev \
  libxslt1-dev \
  libicu-dev
```

Optional TAP test dependency:

```bash
sudo apt-get install -y cpanminus
cpanm IPC::Run
```

### macOS

Install dependencies with Homebrew:

```bash
brew install \
  bash \
  python \
  perl \
  meson \
  ninja \
  flex \
  bison \
  llvm
```

Recommended optional libraries:

```bash
brew install \
  pkg-config \
  readline \
  openssl \
  libxml2 \
  libxslt \
  icu4c
```

On macOS, Homebrew may install some tools as keg-only packages. If `meson setup` cannot find `flex`, `bison`, `openssl`, or `pkg-config`, add their `bin` directories to `PATH` before running the script.

Example:

```bash
export PATH="$(brew --prefix bison)/bin:$(brew --prefix flex)/bin:$(brew --prefix llvm)/bin:$PATH"
```

For VS Code attach or launch debugging on macOS, prefer `lldb` through the C/C++ extension.

## Usage

From the repository root:

```bash
./scripts/dev-install.sh setup
```

This performs:

1. `meson setup` or `meson setup --reconfigure`
2. `meson compile`
3. `meson install`
4. `initdb`
5. export `.build/debug/compile_commands.json` to `./compile_commands.json`

Common commands:

```bash
./scripts/dev-install.sh build
./scripts/dev-install.sh install
./scripts/dev-install.sh initdb
./scripts/dev-install.sh start
./scripts/dev-install.sh stop
./scripts/dev-install.sh restart
./scripts/dev-install.sh status
./scripts/dev-install.sh paths
```

## Runtime Behavior

The local server starts with:

- data directory: `.local/pgsql/data`
- port: `55432` by default
- Unix socket directory: `.local/run`
- TCP listening disabled by default via `listen_addresses=`

Disabling TCP by default makes the workflow more portable and avoids failures in restricted environments. Local tools can still connect through the Unix socket directory.

Example:

```bash
./.local/pgsql/bin/psql -h ./.local/run -p 55432 postgres
```

## Environment Overrides

You can customize the generated paths without editing the script:

```bash
PG_BUILD_DIR=/tmp/pg-build \
PG_INSTALL_DIR=/tmp/pg-install \
PG_DATA_DIR=/tmp/pg-data \
PG_DEV_SOCKET_DIR=/tmp/pg-sock \
PG_DEV_PORT=55440 \
./scripts/dev-install.sh setup
```

Supported variables:

- `PG_BUILD_DIR`
- `PG_INSTALL_DIR`
- `PG_DATA_DIR`
- `PG_LOG_DIR`
- `PG_LOG_FILE`
- `PG_DEV_SOCKET_DIR`
- `PG_DEV_PORT`
- `PG_BUILD_TYPE`
- `PG_CASSERT`
- `PG_LLVM`
- `MESON`

## VS Code

The repository root contains `.vscode` configuration that works with this script:

- `Launch postgres`: builds if needed and starts `postgres` under the debugger
- `Attach to postgres process`: attaches to an already-running backend or postmaster

The launch configuration uses `${workspaceFolder}` paths only, so it can be moved between machines without editing absolute paths.

Debugger backend selection is platform-aware:

- Linux: `gdb`
- macOS: `lldb`

## Verified On This Machine

The following workflow completed successfully in this repository:

```bash
./scripts/dev-install.sh setup
```

Verified outcomes:

- build completed with Meson + Ninja
- binaries installed to `.local/pgsql`
- `initdb` completed successfully
- `compile_commands.json` exported to the repository root

One limitation of the current Codex sandbox is that it blocks PostgreSQL from creating TCP or Unix sockets, so `dev-install.sh start` could not be fully validated inside this session. On a normal local machine, the script is expected to start PostgreSQL using the repository-local Unix socket directory `.local/run`.
