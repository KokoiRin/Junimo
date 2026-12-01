#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

if [[ "$#" -gt 1 || ( "$#" -eq 1 && "$1" != --perf && "$1" != --perf-baseline ) ]]; then
  echo "Usage: scripts/verify_ci.sh [--perf | --perf-baseline]" >&2
  exit 2
fi
"$ROOT_DIR/scripts/test.sh"
"$ROOT_DIR/scripts/build_app.sh" >/dev/null
git diff --check

if [[ "${1:-}" == --perf-baseline ]]; then
  "${CODEX_PYTHON:-python3}" "$ROOT_DIR/scripts/check_performance.py" --baseline
elif [[ "${1:-}" == --perf || -f "$ROOT_DIR/.build/perf/baseline.json" ]]; then
  "${CODEX_PYTHON:-python3}" "$ROOT_DIR/scripts/check_performance.py"
fi

echo "Junimo CI verification passed"
