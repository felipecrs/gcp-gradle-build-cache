# Load/store OOM repro

Reproduces the two out-of-memory failures in the GCS Gradle build cache plugin,
across three commits, with no real GCP account:

| Commit | Store (large entry) | Load (medium entry) |
|---|---|---|
| `main` (upstream) | OOM | OOM |
| store fix (`1a5656c`) | OK | OOM |
| load fix (`407e1c2`) | OK | OK (FROM-CACHE) |

## Why two entry sizes

The plugin switches behavior at `StorageService.BLOB_SIZE_THRESHOLD` (50 MiB):

- **Store path**: every entry, any size, was buffered in heap
  (`ByteArrayOutputStream` + `toByteArray`), so a large entry OOMs the daemon.
  Fixed by `1a5656c` (store via a temporary file).
- **Load path**: entries **above** the threshold already streamed through a
  temp file, but entries **at or below** it were read whole into heap
  (`blob.getContent()`), so a medium entry OOMs the daemon on load.
  Fixed by `407e1c2` (stream via `blob.reader()`).

So the repro stores one large entry (512 MiB, demonstrates the store OOM) and
one medium entry (48 MiB, demonstrates the load OOM), then loads each on a
clean project with a small daemon heap.

## How it works

```
./run.sh
```

`run.sh` resolves the three commits from the local git repository and starts
Docker Compose:

- `floci-gcp`: the GCP emulator (floci), serving GCS JSON API and OAuth on
  port 4588. No credentials, no real GCP.
- `runner`: builds the plugin from each commit (`git archive` +
  `publishToMavenLocal`), then runs a tiny Gradle project against it as a
  remote build cache.

The google-cloud-storage Java client ignores `STORAGE_EMULATOR_HOST` and
hardcodes `https://storage.googleapis.com` (and the token-info check at
`https://www.googleapis.com/oauth2/v1/tokeninfo`), so the runner container
pins both hostnames to 127.0.0.1 via `extra_hosts` and a local nginx serves
TLS for them, proxying storage to the emulator and answering the token-info
check itself. The Gradle daemon trusts the self-signed cert through a
truststore passed in `org.gradle.jvmargs`.

Two emulator quirks the wiring works around: the resumable upload URLs the
emulator generates carry its own listen port (4588) even with
`FLOCI_GCP_BASE_URL` set, so nginx listens on 443 and 4588; and its default
request body limit (512 MB) is smaller than the large test entry, so
`FLOCI_GCP_MAX_REQUEST_SIZE` is raised to 1024.

Per commit and phase, the runner classifies the outcome:

- **store**: build passed and an object of the expected size landed in the
  bucket, or the build died with an OOM whose stack points at the store path.
- **load**: build printed `FROM-CACHE` for the task, or the build died with
  an OOM whose stack points at the load path.

Logs land in `results/` (gitignored).

## Knobs

Environment variables on `docker compose` (defaults in `docker-compose.yml`):

| Variable | Default | Meaning |
|---|---|---|
| `STORE_HEAP` | `512m` | Daemon heap for store phases |
| `LOAD_HEAP` | `128m` | Daemon heap for load phases |
| `LARGE_MB` | `512` | Large entry size (store OOM demo) |
| `MEDIUM_MB` | `48` | Medium entry size (load OOM demo, must stay under the 50 MiB threshold) |
| `FILL_MB` | `0` | MiB held live in the daemon heap during the store phases only, so a store runs against a nearly-full daemon like a real build's working set |

## Requirements

- Docker with Compose.
- The git repository this directory lives in (the runner reads commits from
  it read-only via `GIT_DIR`); `run.sh` finds it from this script's location.