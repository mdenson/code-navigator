#!/usr/bin/env bash
# Build indices iff missing or stale. Cheap to call before any query.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"

if "$DIR/index-fresh.sh" 2>/dev/null; then
  exit 0
fi
exec "$DIR/index-build.sh"
