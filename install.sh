#!/usr/bin/env bash
# install.sh - entry point for Linux, macOS and Git Bash.
#
# Windows users: run install.cmd instead. It relaxes the execution policy for that
# one call and clears the "downloaded from the internet" mark, neither of which is
# a thing on POSIX.
#
#   ./install.sh install  --home <dir>
#   ./install.sh update   --home <dir>
#   ./install.sh status   --home <dir>
#   ./install.sh rollback --home <dir> [--release <id>]
#   ./install.sh configure --home <dir> --brief <file>
set -u
here="$(cd "$(dirname "$0")" && pwd)"
impl="$here/tools/install.sh"
[ -f "$impl" ] || { echo "[install.sh] missing $impl" >&2; exit 3; }
exec bash "$impl" "$@"
