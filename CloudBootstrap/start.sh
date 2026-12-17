#!/bin/sh
set -e
[ "$CODESPACES" = "true" ] || exit 0
[ -n "$MIATA_WORKER_TOKEN" ] || exit 0
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$HOME/.miata-cloud"
chmod 700 "$HOME/.miata-cloud"
nohup python3 "$root/.miata/worker.py" "$root" </dev/null >"$HOME/.miata-cloud/bootstrap.log" 2>&1 &
