#!/usr/bin/env bash
set -Eeuo pipefail
DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if [[ $# -ge 1 ]]; then export FILEBENCH_RUNTIME_SEC="$1"; fi
exec "$DIR/trim_exp.sh" online_discard full

