#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$ROOT/scripts"
source "$ROOT/scripts/common.sh"
with_worktree_lock "$@"
python3 "$ROOT/scripts/feishu-runtime.py" build
