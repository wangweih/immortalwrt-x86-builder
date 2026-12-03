#!/usr/bin/env bash
set -euo pipefail
project="$(cd -- "$(dirname -- "$0")/.." && pwd -P)"
exec python3 -B "$project/tests/vm/vm.py" "$@"
