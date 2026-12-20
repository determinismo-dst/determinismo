# `determinismo-s3` (`services/s3`)

Standalone, crash-durable, multi-bucket S3-compatible HTTP object store with deterministic cloud
fault injection for Determinismo workloads (SlateDB, Apache Iceberg, DuckDB, ClickHouse, Litestream,
WarpStream, Tempo/Loki, or any object-store-backed system).

## Supported S3 Operations

- **Buckets**: `PUT /<bucket>` (create), `HEAD /<bucket>`, `GET /` (`ListBuckets`), implicit bucket
  creation on first write.
- **Objects**: `PUT /<bucket>/<key>`, `GET /<bucket>/<key>` (full + `Range: bytes=...` with `206
  Partial Content` / `416 Range Not Satisfiable`), `HEAD /<bucket>/<key>`, `DELETE /<bucket>/<key>`.
- **Conditional writes & metadata**: `If-None-Match: *`, `If-Match: <etag>`, `x-amz-copy-source`
  (`CopyObject` with conditional headers), durable `x-amz-meta-*` sidecar persistence across
  crashes/restarts.
- **Listing & batch ops**: `GET /<bucket>?list-type=2` (`prefix`, `delimiter`, `start-after`,
  `continuation-token`, `max-keys`, `CommonPrefixes`), `POST /<bucket>?delete` (`DeleteObjects`).
- **Multipart upload**: `POST ?uploads`, `PUT ?uploadId=&partNumber=`, `POST ?uploadId=`,
  `DELETE ?uploadId=`.

## Valid Cloud Fault Injection

Controlled via `POST /_faults` (persisted on `/data/faults.json` across restarts) or `--faults-on-start`:

```json
{
  "enabled": true,
  "transient_pct": 3,
  "post_commit_503_pct": 4,
  "truncated_range_pct": 2,
  "latency_spike_pct": 3,
  "list_page_cap": 6
}
```

| Fault | Behavior | What it tests |
|---|---|---|
| `transient_pct` | Returns `503 SlowDown`, `500 InternalError`, or `429 TooManyRequests` before execution | Retry/backoff policies, idempotency, error handling |
| `post_commit_503_pct` | Persists conditional PUT durably to disk, then returns `503 SlowDown` | Ambiguous-commit recovery (`412` → `HEAD` / metadata verification) |
| `truncated_range_pct` | Truncates `206 Partial Content` `Range` GET bodies | Short-read detection & retry (catches unhandled short-read panics) |
| `latency_spike_pct` | Adds 30–160 ms deterministic delay on writes & listings | CAS / fencing / leader-election race windows |
| `list_page_cap` | Caps `ListObjectsV2` page sizes to `2..=cap` with `IsTruncated=true` + `NextContinuationToken` | Multi-page continuation-token listing loops across WAL/manifest/GC |

## Control Endpoints (Never Faulted)

- `GET /health` → `200 OK` (`{"ok":true,"faults_enabled":...,"objects":...}`)
- `GET /_faults` → current fault configuration and injected counters
- `POST /_faults` → update fault configuration (atomically persisted on `/data`)
- `GET /_kv/<name>`, `PUT /_kv/<name>`, `DELETE /_kv/<name>` → crash-durable atomic KV for
  per-timeline workload configuration shared across stateless compute nodes

## Building

### Local host tests

```sh
cd services/s3
cargo test
```

### Static ARM64 Linux binary (macOS Apple Silicon HVF)

```sh
services/s3/build-arm64.sh
# Outputs: services/s3/target/aarch64-unknown-linux-musl/release/determinismo-s3
```

Pass `COVERAGE=1` to include Rust SanCov trace-pc-guard instrumentation + DWARF 5 symbols.

### Docker image (Linux KVM)

```sh
docker build -f services/s3/Dockerfile -t determinismo-s3 .
```

## Using in a Determinismo Workload

```zig
const s3_faults: sdk.schema.Faults = .{
    .crash = true,
    .restart = true,
    .signals = true,
    .file_errors = true,
    .names_follow_liveness = true,
    // Do NOT set wipe or disk_lost_writes on S3: acknowledged S3 writes are durable.
};

profile.node(.s3, .{
    .binary = "services/s3/target/aarch64-unknown-linux-musl/release/determinismo-s3",
    .command = &.{ "--listen", "0.0.0.0:9000", "--data", "/data", "--bucket", "data" },
    .ready = .{ .tcp = 9000 },
    .faults = s3_faults,
});
```
