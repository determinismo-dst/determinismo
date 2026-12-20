# Determinismo Services (`services/`)

Reusable, deterministic, crash-durable infrastructure emulators designed to run as nodes inside
Determinismo workloads (both Linux KVM container profiles and macOS Apple Silicon HVF `binary`
profiles).

Unlike generic in-memory emulators that wipe state on process crash or skip `fsync`, every service
in `services/` follows a uniform contract for deterministic simulation testing:

1. **Real crash durability on guest disk (`/data`)**: writes go through write-temp → `fsync` →
   atomic `rename` → parent-dir `fsync` so node `crash`/`restart`/power-loss faults preserve
   acknowledged writes while dropping un-fsynced temp files.
2. **Deterministic, spec-valid fault injection**: service-level faults are driven by
   `determinismo::decide()` / `determinismo::random_below()` and record `determinismo::sometimes!`
   events so the explorer can steer toward and verify recovery paths.
3. **Standard control plane** (never faulted):
   - `GET /health` — liveness & JSON status.
   - `POST /_faults` / `GET /_faults` — enable/disable and tune service fault rates (persisted on
     disk across restarts; disable during quiesce/convergence checks).
   - `GET|PUT|DELETE /_kv/<key>` — optional crash-durable atomic KV store for per-timeline cluster
     configuration shared across stateless compute nodes.
4. **Dual delivery**: every service ships with both a `Dockerfile` (Linux KVM `default` profile)
   and a `build-arm64.sh` script producing a static `aarch64-unknown-linux-musl` binary (macOS
   Apple Silicon HVF `binary` profile, zero Docker required).

## Available Services

| Service | Directory | Description |
|---|---|---|
| `determinismo-s3` | [s3/](s3/) | Multi-bucket crash-durable S3-compatible object store with conditional PUT (`If-None-Match`, `If-Match`), durable `x-amz-meta-*` sidecars, `Range` GET, `ListObjectsV2`, `CopyObject`, multipart upload, batch delete, and valid cloud S3 fault injection. |
