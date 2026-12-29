#!/usr/bin/env bash
#
# Reproduces, with this plugin only, the two Gradle daemon OOMs fixed by this branch:
#
#   1. store: entries bigger than BLOB_SIZE_THRESHOLD (50 MiB) used to be buffered
#      whole (twice) in the daemon heap before upload.
#   2. load: entries of up to BLOB_SIZE_THRESHOLD used to be read whole into the
#      daemon heap (plus a 32 MiB buffer per stream).
#
# It builds the plugin jar from three commits and runs a tiny Gradle project that
# uses the built plugin as its remote build cache, backed by a local GCS emulator
# (floci-gcp) with fake credentials. No real GCP project, bucket or credentials are
# involved, and nothing leaves the machine.
#
# Usage:
#   repro/load-oom/run.sh [upstream-main-sha] [store-fix-sha] [load-fix-sha]
#
# The defaults are the commits this repro was written for. All knobs (heap sizes,
# entry sizes) are environment variables, see repro-entrypoint.sh.
set -euo pipefail
cd "$(dirname "$0")"

REPO_ROOT="$(cd ../.. && pwd)"
GIT_DIR="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir)"

UPSTREAM_MAIN="$(git -C "$REPO_ROOT" rev-parse "${1:-a95807acd658e3eac64d8d239ddceaed4e067cc3}")"
STORE_FIX="$(git -C "$REPO_ROOT" rev-parse "${2:-1a5656caf819034b8a8344d8a2aab91b413f7831}")"
LOAD_FIX="$(git -C "$REPO_ROOT" rev-parse "${3:-HEAD}")"

export GIT_DIR
export COMMITS="main=$UPSTREAM_MAIN store-fix=$STORE_FIX load-fix=$LOAD_FIX"

echo "Reproducing the build cache OOMs with:"
echo "  main      = $UPSTREAM_MAIN (no fixes)"
echo "  store-fix = $STORE_FIX (store fixed, load not)"
echo "  load-fix  = $LOAD_FIX (store and load fixed)"
echo

docker compose up --build --exit-code-from runner