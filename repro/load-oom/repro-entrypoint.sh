#!/bin/bash
#
# Runs inside the runner container. For each commit under test:
#   1. builds the plugin jar and publishes it to a throwaway Maven repository,
#   2. runs a tiny Gradle project that uses that plugin as its remote build cache,
#      backed by the local GCS emulator (floci-gcp) with fake credentials,
#   3. prints a verdict per phase.
#
# Phases per commit (each in a fresh project directory, so the local cache is
# always empty and only the remote cache can serve entries):
#   store-large   generate a LARGE_MB MiB output and store it   (daemon at STORE_HEAP)
#   store-medium  generate a MEDIUM_MB MiB output and store it  (daemon at STORE_HEAP)
#   prime         plain `gradlew help`                          (daemon at LOAD_HEAP,
#                 proves Gradle itself runs at the load-phase heap)
#   load-medium   same inputs as store-medium, must come FROM-CACHE (daemon at LOAD_HEAP)
#   load-large    same inputs as store-large,  must come FROM-CACHE (daemon at LOAD_HEAP)
#
# MEDIUM_MB stays below the plugin's BLOB_SIZE_THRESHOLD (50 MiB): before the load
# fix, such entries were read whole into the daemon heap (plus a 32 MiB buffer per
# stream). LARGE_MB stays above it: before the store fix, such entries were
# buffered whole (twice) on store.
#
# FILL_MB (default 0) is held live in the heap during the store phases only: it
# models the working set of a real build, so a store can be measured against a
# nearly-full daemon, the shape production OOMs happen in.
set -euo pipefail

STORE_HEAP="${STORE_HEAP:-512m}"
LOAD_HEAP="${LOAD_HEAP:-128m}"
LARGE_MB="${LARGE_MB:-512}"
MEDIUM_MB="${MEDIUM_MB:-48}"
FILL_MB="${FILL_MB:-0}"
RESULTS=/work/results
mkdir -p "$RESULTS"

echo "config: STORE_HEAP=$STORE_HEAP LOAD_HEAP=$LOAD_HEAP LARGE_MB=${LARGE_MB}MiB MEDIUM_MB=${MEDIUM_MB}MiB FILL_MB=${FILL_MB}MiB"
echo

# ---------------------------------------------------------------------------
# Wiring: fake credentials, TLS interception, truststore
# ---------------------------------------------------------------------------

# The mounted git directory belongs to another user (the host user).
git config --global --add safe.directory /repo-git

mkdir -p /work/certs
openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
  -keyout /work/certs/server-key.pem -out /work/certs/server.pem \
  -subj "/CN=storage.googleapis.com" \
  -addext "subjectAltName=DNS:storage.googleapis.com,DNS:www.googleapis.com" 2>/dev/null

# The Gradle daemon must trust the interception certificate, and still trust the
# public CAs it needs for everything else (Maven Central, the Gradle distribution).
cp "$JAVA_HOME/lib/security/cacerts" /work/truststore.p12
keytool -importcert -noprompt -alias repro-mock -file /work/certs/server.pem \
  -keystore /work/truststore.p12 -storepass changeit -storetype PKCS12 >/dev/null

nginx -c /etc/nginx/nginx-repro.conf

# A throwaway service account. Its token_uri points at the emulator, which
# implements the OAuth JWT bearer exchange and returns a fake Bearer token.
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out /work/sa-key.pem 2>/dev/null
ESCAPED_KEY=$(awk '{printf "%s\\n", $0}' /work/sa-key.pem)
cat > /work/fake-service-account.json <<EOF
{
  "type": "service_account",
  "project_id": "repro-project",
  "private_key_id": "repro-key-1",
  "private_key": "$ESCAPED_KEY",
  "client_email": "repro@repro-project.iam.gserviceaccount.com",
  "client_id": "000000000000000000",
  "token_uri": "http://floci-gcp:4588/token"
}
EOF

# Wait for the emulator, then prove the whole wiring the plugin depends on.
for _ in $(seq 1 60); do
  curl -sf -o /dev/null "http://floci-gcp:4588/storage/v1/b?project=repro-project" && break
  sleep 1
done
curl -sf -o /dev/null "http://floci-gcp:4588/storage/v1/b?project=repro-project"

echo "wiring check: storage API through the interception proxy"
curl -sf --cacert /work/certs/server.pem \
  "https://storage.googleapis.com/storage/v1/b?project=repro-project" >/dev/null \
  && echo "  https://storage.googleapis.com -> emulator: OK"
curl -sf --cacert /work/certs/server.pem \
  "https://www.googleapis.com/oauth2/v1/tokeninfo?access_token=x" >/dev/null \
  && echo "  https://www.googleapis.com/oauth2/v1/tokeninfo -> mock: OK"
curl -sf -X POST "http://floci-gcp:4588/token" \
  -d "grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&assertion=wiring-check" \
  | grep -q '"access_token"' && echo "  OAuth token exchange on the emulator: OK"
echo

export GRADLE_USER_HOME=/work/gradle-home

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

object_sizes() {
  curl -s "http://floci-gcp:4588/storage/v1/b/$1/o" \
    | grep -o '"size": *"[0-9]*"' | grep -o '[0-9]*'
}

# True when the bucket holds an object of about the expected entry size (the
# packed entry is the tar.gz of the output, so within ~10-20% of it).
has_object_near() {
  local bucket=$1 target=$2 s
  local lo=$((target * 9 / 10)) hi=$((target * 12 / 10))
  for s in $(object_sizes "$bucket"); do
    if [ "$s" -ge "$lo" ] && [ "$s" -le "$hi" ]; then return 0; fi
  done
  return 1
}

declare -a TABLE

record() {
  local tag=$1 phase=$2 heap=$3 verdict=$4
  TABLE+=("$(printf '%-10s %-14s %-8s %s' "$tag" "$phase" "$heap" "$verdict")")
  printf '%-10s %-14s %-8s %s\n' "$tag" "$phase" "$heap" "$verdict"
}

render_project() {
  local dir=$1 heap=$2 bucket=$3 m2=$4 src=$5
  rm -rf "$dir"
  mkdir -p "$dir/gradle/wrapper"
  cp /opt/project-template/build.gradle.kts "$dir/"
  sed -e "s|__PLUGIN_REPO__|$m2|" -e "s|__BUCKET__|$bucket|" \
    /opt/project-template/settings.gradle.kts > "$dir/settings.gradle.kts"
  sed -e "s|__HEAP__|$heap|" /opt/project-template/gradle.properties > "$dir/gradle.properties"
  cp "$src"/gradle/wrapper/* "$dir/gradle/wrapper/"
  cp "$src/gradlew" "$dir/gradlew"
  chmod +x "$dir/gradlew"
}

run_phase() {
  local tag=$1 src=$2 bucket=$3 m2=$4 name=$5 size=$6 heap=$7 kind=$8
  local log="$RESULTS/$tag-$name.log"
  local dir="/work/projects/$tag-$name"

  if [ "$name" = "load-large" ]; then
    if ! has_object_near "$bucket" $((LARGE_MB * 1024 * 1024)); then
      record "$tag" "$name" "$heap" "skipped (no large entry was stored)"
      return
    fi
  fi

  render_project "$dir" "$heap" "$bucket" "$m2" "$src"

  echo "------------------------------------------------------------------------"
  echo "running: $tag $name (entry ${size}MiB, daemon heap $heap)"

  set +e
  if [ "$kind" = prime ]; then
    timeout 600 "$dir/gradlew" help --stacktrace --console=plain --project-dir "$dir" >"$log" 2>&1
  else
    local fill_prop=""
    [ "$kind" = store ] && fill_prop="-PfillMb=$FILL_MB"
    timeout 900 "$dir/gradlew" generate -PsizeMb="$size" $fill_prop --stacktrace --console=plain --project-dir "$dir" >"$log" 2>&1
  fi
  local rc=$?
  set -e

  # Evidence that the daemon really ran with the requested heap.
  grep -m1 "To honour the JVM settings" "$log" || true

  local verdict
  if [ $rc -eq 0 ]; then
    if grep -q "FROM-CACHE" "$log"; then
      verdict="FROM-CACHE (loaded from the remote cache)"
    elif [ "$kind" = store ]; then
      if has_object_near "$bucket" $((size * 1024 * 1024)); then
        verdict="stored (entry landed in the bucket)"
      else
        verdict="UNEXPECTED: build passed but no entry landed in the bucket"
      fi
    elif [ "$kind" = prime ]; then
      verdict="ok (Gradle itself runs at this heap)"
    else
      verdict="UNEXPECTED: cache miss instead of FROM-CACHE"
    fi
  elif grep -qE "OutOfMemoryError|Java heap space|GC overhead limit exceeded" "$log"; then
    if grep -qE "GcpBuildCacheService\.load|LoadTarget\.readFrom|StorageImpl\.readAllBytes|HttpStorageRpc\.load|BlobReadChannel|BufferedInputStream" "$log"; then
      verdict="OOM in the load path"
    elif grep -qE "GcpBuildCacheService\.store|StorageImpl\.uploadHelper|StorageImpl\.createFrom|StoreTarget|HttpStorageRpc" "$log"; then
      verdict="OOM in the store path"
    else
      verdict="OOM (could not attribute; see log)"
    fi
    echo "  OutOfMemoryError stack (from $RESULTS/$tag-$name.log):"
    grep -B 2 -A 8 -m1 -E "OutOfMemoryError|Java heap space" "$log" | sed 's/^/    /'
  elif [ $rc -eq 124 ]; then
    verdict="TIMEOUT (see log)"
  else
    verdict="FAILED, but not with an OutOfMemoryError (see log)"
    tail -n 15 "$log" | sed 's/^/    /'
  fi

  record "$tag" "$name" "$heap" "$verdict"
  rm -rf "$dir"
}

# ---------------------------------------------------------------------------
# The matrix
# ---------------------------------------------------------------------------

for pair in $COMMITS; do
  tag="${pair%%=*}"
  sha="${pair#*=}"
  src="/work/src/$tag"
  m2="/work/m2/$tag"
  bucket="gradle-cache-$tag"

  echo "========================================================================"
  echo "commit $tag = $sha"
  echo "========================================================================"

  rm -rf "$src" "$m2"
  mkdir -p "$src"
  git --git-dir=/repo-git archive "$sha" | tar -x -C "$src"

  echo "building and publishing the plugin jar..."
  (cd "$src" && ./gradlew :gcpbuildcache:publishToMavenLocal \
      -Dmaven.repo.local="$m2" --console=plain) >"$RESULTS/$tag-publish.log" 2>&1
  test -s "$m2/androidx/build/gradle/gcpbuildcache/gcpbuildcache/1.0.2/gcpbuildcache-1.0.2.jar"

  curl -sf -X POST "http://floci-gcp:4588/storage/v1/b?project=repro-project" \
    -H 'Content-Type: application/json' -d "{\"name\":\"$bucket\"}" >/dev/null

  run_phase "$tag" "$src" "$bucket" "$m2" store-large  "$LARGE_MB"  "$STORE_HEAP" store
  run_phase "$tag" "$src" "$bucket" "$m2" store-medium "$MEDIUM_MB" "$STORE_HEAP" store
  run_phase "$tag" "$src" "$bucket" "$m2" prime        0            "$LOAD_HEAP"  prime
  run_phase "$tag" "$src" "$bucket" "$m2" load-medium  "$MEDIUM_MB" "$LOAD_HEAP"  load
  run_phase "$tag" "$src" "$bucket" "$m2" load-large   "$LARGE_MB"  "$LOAD_HEAP"  load
  echo
done

echo "========================================================================"
echo "SUMMARY"
echo "========================================================================"
printf '%-10s %-14s %-8s %s\n' "commit" "phase" "heap" "verdict"
for row in "${TABLE[@]}"; do echo "$row"; done
echo
echo "full logs: repro/load-oom/results/"