#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if pkg-config --exists sqlite3; then
  exec swift test "$@"
fi
base="${HOME}/.local/share/miata-sqlite-dev"
if [[ ! -f "$base/root/usr/include/sqlite3.h" || ! -e "$base/link/libsqlite3.so" ]]; then
  echo "Install libsqlite3-dev, or provide extracted development headers and linker path." >&2
  exit 1
fi
exec swift test -Xcc "-I$base/root/usr/include" -Xlinker "-L$base/link" "$@"
