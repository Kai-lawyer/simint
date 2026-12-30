#!/bin/bash
# Cheap pre-commit check: no obvious API keys or absolute personal paths.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
FAIL=0
if grep -RInIE 'sk-[A-Za-z0-9_-]{20,}' \
  --exclude-dir=.git --exclude-dir=vendor --exclude-dir=build --exclude-dir=dist --exclude-dir=logs --exclude=check_no_secrets.sh .; then
  echo "FAIL: potential API key pattern found in project files" >&2
  FAIL=1
fi
if grep -RInIE '/Users/[A-Za-z0-9._-]+|/home/[A-Za-z0-9._-]+|com\.kaizhu\.simint' \
  --exclude-dir=.git --exclude-dir=vendor --exclude-dir=build --exclude-dir=dist --exclude-dir=logs --exclude=check_no_secrets.sh .; then
  echo "FAIL: absolute personal path or internal bundle id found in project files" >&2
  FAIL=1
fi
# The vendored CPython/NumPy tree is upstream code. We only check that our
# personal build prefix was not left behind; upstream examples such as
# /home/guido are expected and not a leak.
if grep -RInIE '/Users/kaizhu|com\.kaizhu\.simint' vendor; then
  echo "FAIL: personal path or internal bundle id found in vendor runtime" >&2
  FAIL=1
fi
if [ "$FAIL" -ne 0 ]; then exit 1; fi
echo "secret/path scan OK"
