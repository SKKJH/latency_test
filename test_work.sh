#!/usr/bin/env bash
set -Eeuo pipefail
MODE=${1:?usage: test_work.sh <nodiscard|online_discard|fstrim> [runtime_sec]}
DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if [[ $# -ge 2 ]]; then export FILEBENCH_RUNTIME_SEC="$2"; fi
exec "$DIR/trim_exp.sh" "$MODE" work_only

