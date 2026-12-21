// SPDX-License-Identifier: MIT
//! Crash-durable, multi-bucket S3-compatible HTTP object store backed by a local filesystem
//! directory, with deterministic spec-valid cloud S3 fault injection.
//!
//! Supported S3 surface:
//!   - Buckets: `PUT /<bucket>`, `HEAD /<bucket>`, `GET /` (`ListBuckets`), implicit bucket creation
//!   - Objects: `GET` (full + `Range` `206`/`416`), `HEAD`, `PUT` (`If-None-Match: *`, `If-Match`,
//!     `x-amz-copy-source` CopyObject), durable `x-amz-meta-*` sidecars, `DELETE`
//!   - Listing & batch: `GET /<bucket>?list-type=2` (`prefix`, `delimiter`, `start-after`,
//!     `continuation-token`, `max-keys`, `CommonPrefixes`), `POST /<bucket>?delete`
//!   - Multipart uploads: `POST ?uploads`, `PUT ?uploadId=&partNumber=`, `POST ?uploadId=`,
//!     `DELETE ?uploadId=`
//!
//! Control plane (never faulted):
//!   - `GET /health`
//!   - `GET /_faults`, `POST /_faults`
//!   - `GET /_kv/<key>`, `PUT /_kv/<key>`, `DELETE /_kv/<key>`

use bytes::Bytes;
use chrono::{DateTime, Utc};
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{HeaderMap, Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use md5::{Digest, Md5};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::net::TcpListener;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct FaultConfig {
    pub enabled: bool,
    #[serde(default = "default_transient_pct")]
    pub transient_pct: u32,
    #[serde(default = "default_post_commit_503_pct")]
    pub post_commit_503_pct: u32,
    #[serde(default = "default_truncated_range_pct")]
    pub truncated_range_pct: u32,
    #[serde(default = "default_latency_spike_pct")]
    pub latency_spike_pct: u32,
    /// When > 0 and faults are enabled, caps ListObjectsV2 page size to 2..=list_page_cap
    /// (100% RFC-valid S3 behavior) to force multi-page continuation-token pagination loops.
    #[serde(default = "default_list_page_cap")]
    pub list_page_cap: u32,
}

fn default_transient_pct() -> u32 {
    3
}
fn default_post_commit_503_pct() -> u32 {
    4
}
fn default_truncated_range_pct() -> u32 {
    2
}
fn default_latency_spike_pct() -> u32 {
    3
}
fn default_list_page_cap() -> u32 {
    6
}

impl Default for FaultConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            transient_pct: default_transient_pct(),
            post_commit_503_pct: default_post_commit_503_pct(),
            truncated_range_pct: default_truncated_range_pct(),
            latency_spike_pct: default_latency_spike_pct(),
            list_page_cap: default_list_page_cap(),
        }
    }
}

#[derive(Default)]
struct FaultStats {
    transient_injected: AtomicU64,
    post_commit_503_injected: AtomicU64,
    truncated_range_injected: AtomicU64,
    latency_spikes_injected: AtomicU64,
    paginated_lists_injected: AtomicU64,
}

#[derive(Clone)]
struct ObjMeta {
    etag: String,
    size: u64,
    mtime: DateTime<Utc>,
    user_meta: BTreeMap<String, String>, // lowercase x-amz-meta-* -> value
}

struct MultipartState {
    full_key: String,
    user_meta: BTreeMap<String, String>,
    parts: BTreeMap<u32, Bytes>,
}

pub struct StoreState {
    data_dir: PathBuf,
    root: PathBuf,
    kv_dir: PathBuf,
    kv_cache: HashMap<String, Vec<u8>>,
    buckets: BTreeSet<String>,
    objects: BTreeMap<String, ObjMeta>, // keyed by "<bucket>/<key>"
    uploads: HashMap<String, MultipartState>,
    next_upload: u64,
    seq: u64,
    faults: FaultConfig,
    stats: Arc<FaultStats>,
}

impl StoreState {
    pub fn open(
        data_dir: PathBuf,
        faults_on_start: bool,
        initial_buckets: &[String],
    ) -> std::io::Result<Self> {
        let obj_dir = data_dir.join("objects");
        let kv_dir = data_dir.join("kv");
        create_dir_all_durable(&data_dir, &obj_dir)?;
        create_dir_all_durable(&data_dir, &kv_dir)?;

        let mut buckets = BTreeSet::new();
        for b in initial_buckets {
            if is_valid_segment(b) {
                create_dir_all_durable(&obj_dir, &obj_dir.join(b))?;
                buckets.insert(b.clone());
            }
        }
        sync_dir(&data_dir)?;
        sync_dir(&obj_dir)?;
        sync_dir(&kv_dir)?;
        for entry in fs::read_dir(&obj_dir)? {
            let entry = entry?;
            if entry.file_type()?.is_dir() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if !name.starts_with('.') {
                    buckets.insert(name);
                }
            }
        }

        let mut objects = BTreeMap::new();
        scan_dir(&obj_dir, &obj_dir, &mut objects)?;
        for fk in objects.keys() {
            if let Some((b, _)) = fk.split_once('/') {
                buckets.insert(b.to_string());
            }
        }

        let mut kv_cache = HashMap::new();
        for entry in fs::read_dir(&kv_dir)? {
            let entry = entry?;
            if entry.file_type()?.is_file() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if is_valid_segment(&name) {
                    kv_cache.insert(name, fs::read(entry.path())?);
                }
            }
        }

        let faults_path = data_dir.join("faults.json");
        let faults = if let Ok(bytes) = fs::read(&faults_path) {
            serde_json::from_slice::<FaultConfig>(&bytes).unwrap_or_default()
        } else {
            FaultConfig {
                enabled: faults_on_start,
                ..FaultConfig::default()
            }
        };

        Ok(Self {
            data_dir,
            root: obj_dir,
            kv_dir,
            kv_cache,
            buckets,
            objects,
            uploads: HashMap::new(),
            next_upload: 1,
            seq: 1,
            faults,
            stats: Arc::new(FaultStats::default()),
        })
    }

    fn set_faults(&mut self, cfg: FaultConfig) {
        self.faults = cfg.clone();
        if let Ok(bytes) = serde_json::to_vec(&cfg) {
            let _ = write_file_atomic(&self.data_dir, "faults.json", &bytes, &mut self.seq);
        }
    }

    fn create_bucket(&mut self, bucket: &str) -> std::io::Result<()> {
        if !is_valid_segment(bucket) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid bucket name",
            ));
        }
        let dir = self.root.join(bucket);
        create_dir_all_durable(&self.root, &dir)?;
        sync_dir(&self.root)?;
        self.buckets.insert(bucket.to_string());
        Ok(())
    }

    fn full_key(bucket: &str, key: &str) -> String {
        if bucket.is_empty() {
            format!("default/{}", key)
        } else {
            format!("{}/{}", bucket, key)
        }
    }

    fn key_path(&self, full_key: &str) -> Option<PathBuf> {
        let mut p = self.root.clone();
        for comp in full_key.split('/') {
            if comp.is_empty() || comp == "." || comp == ".." {
                return None;
            }
            p.push(comp);
        }
        Some(p)
    }

    fn meta_sidecar_path(obj_path: &Path) -> PathBuf {
        let mut s = obj_path.as_os_str().to_os_string();
        s.push(".xmeta");
        PathBuf::from(s)
    }

    fn write_durable(
        &mut self,
        full_key: &str,
        data: &[u8],
        user_meta: BTreeMap<String, String>,
    ) -> std::io::Result<ObjMeta> {
        let path = self
            .key_path(full_key)
            .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "bad key"))?;
        let parent = path
            .parent()
            .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "no parent"))?;
        create_dir_all_durable(&self.root, parent)?;
        if let Some((b, _)) = full_key.split_once('/') {
            self.buckets.insert(b.to_string());
        }

        // Persist x-amz-meta-* sidecar durably BEFORE publishing the object so any HEAD after
        // a crash or 503-after-commit always sees the exact metadata written with the object.
        let meta_path = Self::meta_sidecar_path(&path);
        if !user_meta.is_empty() {
            self.seq += 1;
            let mtmp = parent.join(format!(".tmp-meta-{}-{}", std::process::id(), self.seq));
            let mbytes = serde_json::to_vec(&user_meta).unwrap_or_default();
            {
                let mut f = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&mtmp)?;
                f.write_all(&mbytes)?;
                f.sync_all()?;
            }
            fs::rename(&mtmp, &meta_path)?;
        } else {
            let _ = fs::remove_file(&meta_path);
        }

        self.seq += 1;
        let tmp = parent.join(format!(".tmp-{}-{}", std::process::id(), self.seq));
        {
            let mut f = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&tmp)?;
            f.write_all(data)?;
            f.sync_all()?;
        }
        fs::rename(&tmp, &path)?;
        // Never swallow directory fsync errors: if file_errors fails fsync(parent),
        // we MUST fail the PUT (500) rather than returning 200 OK for an unsynced rename
        // that a subsequent power loss would drop.
        sync_dir(parent)?;
        let etag = md5_hex(data);
        let mtime = Utc::now();
        let meta = ObjMeta {
            etag,
            size: data.len() as u64,
            mtime,
            user_meta,
        };
        self.objects.insert(full_key.to_string(), meta.clone());
        Ok(meta)
    }

    fn delete_durable(&mut self, full_key: &str) {
        self.objects.remove(full_key);
        if let Some(path) = self.key_path(full_key) {
            let _ = fs::remove_file(&path);
            let _ = fs::remove_file(Self::meta_sidecar_path(&path));
            if let Some(parent) = path.parent() {
                if let Ok(dir) = File::open(parent) {
                    let _ = dir.sync_all();
                }
            }
        }
    }

    fn kv_get(&self, name: &str) -> std::io::Result<Option<Vec<u8>>> {
        if !is_valid_segment(name) {
            return Ok(None);
        }
        if let Some(cached) = self.kv_cache.get(name) {
            return Ok(Some(cached.clone()));
        }
        match fs::read(self.kv_dir.join(name)) {
            Ok(bytes) => Ok(Some(bytes)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e),
        }
    }

    fn kv_put_if_absent(&mut self, name: &str, data: &[u8]) -> std::io::Result<Result<(), Vec<u8>>> {
        if !is_valid_segment(name) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid kv key",
            ));
        }
        if let Some(existing) = self.kv_cache.get(name) {
            return Ok(Err(existing.clone()));
        }
        let dst = self.kv_dir.join(name);
        match fs::read(&dst) {
            Ok(existing) => {
                self.kv_cache.insert(name.to_string(), existing.clone());
                return Ok(Err(existing));
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        write_file_atomic(&self.kv_dir, name, data, &mut self.seq)?;
        self.kv_cache.insert(name.to_string(), data.to_vec());
        Ok(Ok(()))
    }

    fn kv_put(&mut self, name: &str, data: &[u8]) -> std::io::Result<()> {
        if !is_valid_segment(name) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid kv key",
            ));
        }
        write_file_atomic(&self.kv_dir, name, data, &mut self.seq)?;
        self.kv_cache.insert(name.to_string(), data.to_vec());
        Ok(())
    }

    fn kv_delete(&mut self, name: &str) -> bool {
        if !is_valid_segment(name) {
            return false;
        }
        let existed_mem = self.kv_cache.remove(name).is_some();
        let existed_disk = fs::remove_file(self.kv_dir.join(name)).is_ok();
        let _ = sync_dir(&self.kv_dir);
        existed_mem || existed_disk
    }
}

fn is_valid_segment(s: &str) -> bool {
    !s.is_empty()
        && s != "."
        && s != ".."
        && !s.contains('/')
        && !s.contains('\\')
        && !s.starts_with('.')
}

fn sync_dir(dir: &Path) -> std::io::Result<()> {
    let d = File::open(dir)?;
    d.sync_all()
}

/// Create `dir` (under `anchor`) and fsync every newly created directory and its parent
/// so strict power-loss disks never drop newly created nested key prefixes.
fn create_dir_all_durable(anchor: &Path, dir: &Path) -> std::io::Result<()> {
    if dir.exists() {
        return Ok(());
    }
    let mut missing = Vec::new();
    let mut cur = dir.to_path_buf();
    while !cur.exists() {
        missing.push(cur.clone());
        if cur == anchor {
            break;
        }
        match cur.parent() {
            Some(p) => cur = p.to_path_buf(),
            None => break,
        }
    }
    missing.reverse();
    for d in &missing {
        match fs::create_dir(d) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
        if let Some(parent) = d.parent() {
            if parent.exists() {
                sync_dir(parent)?;
            }
        }
        sync_dir(d)?;
    }
    Ok(())
}

fn write_file_atomic(dir: &Path, name: &str, data: &[u8], seq: &mut u64) -> std::io::Result<()> {
    *seq += 1;
    let tmp = dir.join(format!(".tmp-{}-{}", std::process::id(), *seq));
    let dst = dir.join(name);
    {
        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        f.write_all(data)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, &dst)?;
    sync_dir(dir)?;
    Ok(())
}

fn extract_user_meta(headers: &HeaderMap) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (k, v) in headers.iter() {
        let name = k.as_str().to_ascii_lowercase();
        if name.starts_with("x-amz-meta-") {
            if let Ok(val) = v.to_str() {
                out.insert(name, val.to_string());
            }
        }
    }
    out
}

fn attach_user_meta(
    mut builder: hyper::http::response::Builder,
    meta: &BTreeMap<String, String>,
) -> hyper::http::response::Builder {
    for (k, v) in meta {
        builder = builder.header(k.as_str(), v.as_str());
    }
    builder
}

fn md5_hex(data: &[u8]) -> String {
    let digest = Md5::digest(data);
    let mut s = String::with_capacity(32);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut s, "{:02x}", b);
    }
    s
}

fn scan_dir(
    base: &Path,
    dir: &Path,
    out: &mut BTreeMap<String, ObjMeta>,
) -> std::io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let name = entry.file_name();
        let name_s = name.to_string_lossy();
        if name_s.starts_with(".tmp-") {
            let _ = fs::remove_file(&path);
            continue;
        }
        if name_s.ends_with(".xmeta") {
            continue;
        }
        let ft = entry.file_type()?;
        if ft.is_dir() {
            scan_dir(base, &path, out)?;
        } else if ft.is_file() {
            if let Ok(rel) = path.strip_prefix(base) {
                let full_key = rel.to_string_lossy().replace('\\', "/");
                let data = fs::read(&path)?;
                let mtime: DateTime<Utc> = entry
                    .metadata()
                    .and_then(|m| m.modified())
                    .map(DateTime::<Utc>::from)
                    .unwrap_or_else(|_| Utc::now());
                let user_meta = fs::read(StoreState::meta_sidecar_path(&path))
                    .ok()
                    .and_then(|b| serde_json::from_slice::<BTreeMap<String, String>>(&b).ok())
                    .unwrap_or_default();
                out.insert(
                    full_key,
                    ObjMeta {
                        etag: md5_hex(&data),
                        size: data.len() as u64,
                        mtime,
                        user_meta,
                    },
                );
            }
        }
    }
    Ok(())
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}

fn resp(status: StatusCode, body: impl Into<Bytes>) -> Response<Full<Bytes>> {
    Response::builder()
        .status(status)
        .body(Full::new(body.into()))
        .unwrap()
}

fn json_resp(status: StatusCode, val: &impl Serialize) -> Response<Full<Bytes>> {
    let body = serde_json::to_vec(val).unwrap_or_default();
    Response::builder()
        .status(status)
        .header("Content-Type", "application/json")
        .body(Full::new(Bytes::from(body)))
        .unwrap()
}

fn s3_error(status: StatusCode, code: &str, msg: &str) -> Response<Full<Bytes>> {
    let xml = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?><Error><Code>{}</Code><Message>{}</Message></Error>"#,
        xml_escape(code),
        xml_escape(msg)
    );
    Response::builder()
        .status(status)
        .header("Content-Type", "application/xml")
        .body(Full::new(Bytes::from(xml)))
        .unwrap()
}

fn parse_query(q: Option<&str>) -> HashMap<String, String> {
    let mut m = HashMap::new();
    if let Some(qs) = q {
        for (k, v) in url::form_urlencoded::parse(qs.as_bytes()) {
            m.insert(k.into_owned(), v.into_owned());
        }
    }
    m
}

fn split_bucket_key(path: &str) -> (&str, &str) {
    let trimmed = path.trim_start_matches('/');
    match trimmed.find('/') {
        Some(idx) => (&trimmed[..idx], &trimmed[idx + 1..]),
        None => (trimmed, ""),
    }
}

fn percent_decode(s: &str) -> String {
    let mut out = Vec::with_capacity(s.len());
    let bytes = s.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[derive(Deserialize)]
struct FaultsPatchReq {
    enabled: bool,
    transient_pct: Option<u32>,
    post_commit_503_pct: Option<u32>,
    truncated_range_pct: Option<u32>,
    latency_spike_pct: Option<u32>,
    list_page_cap: Option<u32>,
}

async fn maybe_inject_pre_fault(
    cfg: &FaultConfig,
    stats: &FaultStats,
    is_write_or_list: bool,
) -> Option<Response<Full<Bytes>>> {
    if !cfg.enabled {
        return None;
    }
    let roll = determinismo::random_below(100) as u32;
    if cfg.transient_pct > 0 && roll < cfg.transient_pct {
        let kind = determinismo::decide(
            "s3.pre_fault",
            &["503_slowdown", "500_internal", "429_throttle"],
        );
        stats.transient_injected.fetch_add(1, Ordering::Relaxed);
        determinismo::sometimes!(
            true,
            "s3: injected transient HTTP 503/500/429 error",
            &determinismo::json!({ "kind": kind })
        );
        return Some(match kind {
            0 => s3_error(
                StatusCode::SERVICE_UNAVAILABLE,
                "SlowDown",
                "Please reduce your request rate.",
            ),
            1 => s3_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "InternalError",
                "Transient internal error.",
            ),
            _ => s3_error(
                StatusCode::TOO_MANY_REQUESTS,
                "SlowDown",
                "Too many requests.",
            ),
        });
    }
    if is_write_or_list
        && cfg.latency_spike_pct > 0
        && roll < cfg.transient_pct.saturating_add(cfg.latency_spike_pct)
    {
        let delay_ms = 30 + (determinismo::random_below(130) as u64);
        stats.latency_spikes_injected.fetch_add(1, Ordering::Relaxed);
        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
    }
    None
}

async fn handle(
    req: Request<Incoming>,
    state: Arc<Mutex<StoreState>>,
) -> Result<Response<Full<Bytes>>, hyper::Error> {
    let method = req.method().clone();
    let uri = req.uri().clone();
    let headers = req.headers().clone();
    let path = uri.path().to_string();
    let query = parse_query(uri.query());

    // Control-plane endpoints (never faulted)
    if method == Method::GET && (path == "/health" || path == "/_health") {
        let (enabled, objects, buckets) = {
            let st = state.lock().unwrap();
            (st.faults.enabled, st.objects.len(), st.buckets.len())
        };
        return Ok(json_resp(
            StatusCode::OK,
            &serde_json::json!({
                "ok": true,
                "faults_enabled": enabled,
                "buckets": buckets,
                "objects": objects,
            }),
        ));
    }

    if path == "/_faults" {
        if method == Method::GET {
            let (cfg, stats) = {
                let st = state.lock().unwrap();
                (st.faults.clone(), st.stats.clone())
            };
            return Ok(json_resp(
                StatusCode::OK,
                &serde_json::json!({
                    "config": cfg,
                    "stats": {
                        "transient_injected": stats.transient_injected.load(Ordering::Relaxed),
                        "post_commit_503_injected": stats.post_commit_503_injected.load(Ordering::Relaxed),
                        "truncated_range_injected": stats.truncated_range_injected.load(Ordering::Relaxed),
                        "latency_spikes_injected": stats.latency_spikes_injected.load(Ordering::Relaxed),
                        "paginated_lists_injected": stats.paginated_lists_injected.load(Ordering::Relaxed),
                    }
                }),
            ));
        }
        if method == Method::POST {
            let body = req.into_body().collect().await?.to_bytes();
            let patch: FaultsPatchReq = match serde_json::from_slice(&body) {
                Ok(v) => v,
                Err(e) => return Ok(resp(StatusCode::BAD_REQUEST, format!("{}", e))),
            };
            let updated = {
                let mut st = state.lock().unwrap();
                let mut cfg = st.faults.clone();
                cfg.enabled = patch.enabled;
                if let Some(v) = patch.transient_pct {
                    cfg.transient_pct = v.min(100);
                }
                if let Some(v) = patch.post_commit_503_pct {
                    cfg.post_commit_503_pct = v.min(100);
                }
                if let Some(v) = patch.truncated_range_pct {
                    cfg.truncated_range_pct = v.min(100);
                }
                if let Some(v) = patch.latency_spike_pct {
                    cfg.latency_spike_pct = v.min(100);
                }
                if let Some(v) = patch.list_page_cap {
                    cfg.list_page_cap = v;
                }
                st.set_faults(cfg.clone());
                cfg
            };
            return Ok(json_resp(
                StatusCode::OK,
                &serde_json::json!({ "ok": true, "config": updated }),
            ));
        }
        return Ok(resp(StatusCode::METHOD_NOT_ALLOWED, ""));
    }

    if let Some(kv_name) = path.strip_prefix("/_kv/") {
        let kv_name = percent_decode(kv_name);
        match method {
            Method::GET => {
                let val = state.lock().unwrap().kv_get(&kv_name);
                return match val {
                    Ok(Some(bytes)) => Ok(Response::builder()
                        .status(StatusCode::OK)
                        .header("Content-Type", "application/octet-stream")
                        .body(Full::new(Bytes::from(bytes)))
                        .unwrap()),
                    Ok(None) => Ok(resp(StatusCode::NOT_FOUND, "not found")),
                    Err(e) => Ok(resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("kv read error: {}", e),
                    )),
                };
            }
            Method::PUT => {
                let body = req.into_body().collect().await?.to_bytes();
                let if_absent = query.contains_key("if_absent")
                    || headers
                        .get("if-none-match")
                        .and_then(|v| v.to_str().ok())
                        .map(|s| s.trim() == "*")
                        .unwrap_or(false);
                if if_absent {
                    let res = state.lock().unwrap().kv_put_if_absent(&kv_name, &body);
                    return match res {
                        Ok(Ok(())) => Ok(json_resp(
                            StatusCode::OK,
                            &serde_json::json!({ "ok": true, "key": kv_name, "bytes": body.len() }),
                        )),
                        Ok(Err(existing)) => Ok(Response::builder()
                            .status(StatusCode::CONFLICT)
                            .header("Content-Type", "application/octet-stream")
                            .body(Full::new(Bytes::from(existing)))
                            .unwrap()),
                        Err(e) if e.kind() == std::io::ErrorKind::InvalidInput => {
                            Ok(resp(StatusCode::BAD_REQUEST, format!("{}", e)))
                        }
                        Err(e) => Ok(resp(
                            StatusCode::INTERNAL_SERVER_ERROR,
                            format!("kv write error: {}", e),
                        )),
                    };
                }
                let res = state.lock().unwrap().kv_put(&kv_name, &body);
                return match res {
                    Ok(()) => Ok(json_resp(
                        StatusCode::OK,
                        &serde_json::json!({ "ok": true, "key": kv_name, "bytes": body.len() }),
                    )),
                    Err(e) if e.kind() == std::io::ErrorKind::InvalidInput => {
                        Ok(resp(StatusCode::BAD_REQUEST, format!("{}", e)))
                    }
                    Err(e) => Ok(resp(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        format!("kv write error: {}", e),
                    )),
                };
            }
            Method::DELETE => {
                let existed = state.lock().unwrap().kv_delete(&kv_name);
                return Ok(json_resp(
                    StatusCode::OK,
                    &serde_json::json!({ "ok": true, "deleted": existed }),
                ));
            }
            _ => return Ok(resp(StatusCode::METHOD_NOT_ALLOWED, "")),
        }
    }

    // ListBuckets: GET /
    if method == Method::GET && path == "/" {
        let buckets: Vec<String> = state.lock().unwrap().buckets.iter().cloned().collect();
        let mut xml = String::from(
            r#"<?xml version="1.0" encoding="UTF-8"?><ListAllMyBucketsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Buckets>"#,
        );
        for b in buckets {
            xml.push_str(&format!(
                "<Bucket><Name>{}</Name><CreationDate>2026-01-01T00:00:00.000Z</CreationDate></Bucket>",
                xml_escape(&b)
            ));
        }
        xml.push_str("</Buckets></ListAllMyBucketsResult>");
        return Ok(Response::builder()
            .status(StatusCode::OK)
            .header("Content-Type", "application/xml")
            .body(Full::new(Bytes::from(xml)))
            .unwrap());
    }

    let (bucket, raw_key) = split_bucket_key(&path);
    let key = percent_decode(raw_key);

    // Snapshot fault config before running request
    let (fault_cfg, fault_stats) = {
        let st = state.lock().unwrap();
        (st.faults.clone(), st.stats.clone())
    };
    let is_write_or_list = matches!(method, Method::PUT | Method::POST | Method::DELETE)
        || (method == Method::GET && key.is_empty());
    if let Some(err_resp) = maybe_inject_pre_fault(&fault_cfg, &fault_stats, is_write_or_list).await
    {
        return Ok(err_resp);
    }

    // Bucket-level operations (key is empty)
    if key.is_empty() && !bucket.is_empty() {
        // CreateBucket: PUT /<bucket>
        if method == Method::PUT && query.is_empty() {
            return match state.lock().unwrap().create_bucket(bucket) {
                Ok(()) => Ok(resp(StatusCode::OK, "")),
                Err(e) => Ok(s3_error(
                    StatusCode::BAD_REQUEST,
                    "InvalidBucketName",
                    &format!("{}", e),
                )),
            };
        }
        // HeadBucket: HEAD /<bucket>
        if method == Method::HEAD {
            let exists = state.lock().unwrap().buckets.contains(bucket);
            return if exists {
                Ok(resp(StatusCode::OK, ""))
            } else {
                Ok(resp(StatusCode::NOT_FOUND, ""))
            };
        }
        // Batch Delete: POST /<bucket>?delete
        if method == Method::POST && query.contains_key("delete") {
            let body = req.into_body().collect().await?.to_bytes();
            let text = String::from_utf8_lossy(&body);
            let mut deleted = Vec::new();
            let mut rest = text.as_ref();
            while let Some(s) = rest.find("<Key>") {
                let after = &rest[s + 5..];
                if let Some(e) = after.find("</Key>") {
                    let k = after[..e]
                        .replace("&amp;", "&")
                        .replace("&lt;", "<")
                        .replace("&gt;", ">");
                    deleted.push(k);
                    rest = &after[e + 6..];
                } else {
                    break;
                }
            }
            let mut xml = String::from(
                r#"<?xml version="1.0" encoding="UTF-8"?><DeleteResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">"#,
            );
            {
                let mut st = state.lock().unwrap();
                for k in &deleted {
                    let fk = StoreState::full_key(bucket, k);
                    st.delete_durable(&fk);
                    xml.push_str(&format!("<Deleted><Key>{}</Key></Deleted>", xml_escape(k)));
                }
            }
            xml.push_str("</DeleteResult>");
            return Ok(Response::builder()
                .status(StatusCode::OK)
                .header("Content-Type", "application/xml")
                .body(Full::new(Bytes::from(xml)))
                .unwrap());
        }
        // ListObjects / ListObjectsV2: GET /<bucket>
        if method == Method::GET {
            let prefix = query.get("prefix").map(|s| s.as_str()).unwrap_or("");
            let delimiter = query.get("delimiter").map(|s| s.as_str()).unwrap_or("");
            let start_after = query
                .get("continuation-token")
                .or_else(|| query.get("start-after"))
                .or_else(|| query.get("marker"))
                .map(|s| s.as_str())
                .unwrap_or("");
            let max_keys: usize = query
                .get("max-keys")
                .and_then(|s| s.parse().ok())
                .unwrap_or(1000);
            // Valid S3 behavior: ListObjectsV2 may return fewer keys than max-keys with
            // IsTruncated=true and NextContinuationToken. Under fault mode, cap pages to
            // 2..=list_page_cap (when no delimiter) to exercise multi-page continuation loops.
            let eff_max_keys = if fault_cfg.enabled
                && fault_cfg.list_page_cap >= 2
                && delimiter.is_empty()
                && determinismo::random_below(100) < 35
            {
                let span = (fault_cfg.list_page_cap - 1) as u64;
                let cap = 2 + (determinismo::random_below(span) as usize);
                max_keys.min(cap)
            } else {
                max_keys
            };

            let bucket_prefix = format!("{}/", bucket);
            let full_prefix = format!("{}{}", bucket_prefix, prefix);
            let st = state.lock().unwrap();
            let mut contents = Vec::new();
            let mut prefixes = BTreeSet::new();
            let mut truncated = false;
            let mut next_token: Option<String> = None;

            for (fk, meta) in st.objects.range(full_prefix.clone()..) {
                if !fk.starts_with(&full_prefix) {
                    break;
                }
                let k = &fk[bucket_prefix.len()..];
                if !start_after.is_empty() && k <= start_after {
                    continue;
                }
                if !delimiter.is_empty() {
                    let rem = &k[prefix.len()..];
                    if let Some(pos) = rem.find(delimiter) {
                        prefixes.insert(format!("{}{}", prefix, &rem[..pos + delimiter.len()]));
                        continue;
                    }
                }
                if contents.len() >= eff_max_keys {
                    truncated = true;
                    next_token = contents.last().map(|(lk, _): &(String, ObjMeta)| lk.clone());
                    break;
                }
                contents.push((k.to_string(), meta.clone()));
            }
            if truncated && eff_max_keys < max_keys {
                fault_stats
                    .paginated_lists_injected
                    .fetch_add(1, Ordering::Relaxed);
                determinismo::sometimes!(
                    true,
                    "s3: returned paginated ListObjectsV2 page",
                    &determinismo::json!({ "bucket": bucket, "page_size": contents.len() })
                );
            }

            let mut xml = format!(
                r#"<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>{}</Name><Prefix>{}</Prefix><KeyCount>{}</KeyCount><MaxKeys>{}</MaxKeys><IsTruncated>{}</IsTruncated>"#,
                xml_escape(bucket),
                xml_escape(prefix),
                contents.len() + prefixes.len(),
                max_keys,
                truncated
            );
            if let Some(tok) = next_token {
                xml.push_str(&format!(
                    "<NextContinuationToken>{}</NextContinuationToken>",
                    xml_escape(&tok)
                ));
            }
            for (k, meta) in contents {
                xml.push_str(&format!(
                    "<Contents><Key>{}</Key><LastModified>{}</LastModified><ETag>\"{}\"</ETag><Size>{}</Size></Contents>",
                    xml_escape(&k),
                    meta.mtime.format("%Y-%m-%dT%H:%M:%S%.3fZ"),
                    meta.etag,
                    meta.size
                ));
            }
            for p in prefixes {
                xml.push_str(&format!(
                    "<CommonPrefixes><Prefix>{}</Prefix></CommonPrefixes>",
                    xml_escape(&p)
                ));
            }
            xml.push_str("</ListBucketResult>");
            return Ok(Response::builder()
                .status(StatusCode::OK)
                .header("Content-Type", "application/xml")
                .body(Full::new(Bytes::from(xml)))
                .unwrap());
        }
    }

    let full_key = StoreState::full_key(bucket, &key);

    // Multipart upload initiate: POST /<bucket>/<key>?uploads
    if method == Method::POST && query.contains_key("uploads") {
        let user_meta = extract_user_meta(&headers);
        let upload_id = {
            let mut st = state.lock().unwrap();
            let id = format!("u{}", st.next_upload);
            st.next_upload += 1;
            st.uploads.insert(
                id.clone(),
                MultipartState {
                    full_key: full_key.clone(),
                    user_meta,
                    parts: BTreeMap::new(),
                },
            );
            id
        };
        let xml = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?><InitiateMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Bucket>{}</Bucket><Key>{}</Key><UploadId>{}</UploadId></InitiateMultipartUploadResult>"#,
            xml_escape(bucket),
            xml_escape(&key),
            upload_id
        );
        return Ok(Response::builder()
            .status(StatusCode::OK)
            .header("Content-Type", "application/xml")
            .body(Full::new(Bytes::from(xml)))
            .unwrap());
    }

    // Multipart upload part: PUT /<bucket>/<key>?partNumber=N&uploadId=ID
    if method == Method::PUT && query.contains_key("uploadId") && query.contains_key("partNumber") {
        let upload_id = query.get("uploadId").unwrap().clone();
        let part_num: u32 = query
            .get("partNumber")
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        let body = req.into_body().collect().await?.to_bytes();
        let etag = md5_hex(&body);
        let mut st = state.lock().unwrap();
        if let Some(mp) = st.uploads.get_mut(&upload_id) {
            mp.parts.insert(part_num, body);
            return Ok(Response::builder()
                .status(StatusCode::OK)
                .header("ETag", format!("\"{}\"", etag))
                .body(Full::new(Bytes::new()))
                .unwrap());
        }
        return Ok(s3_error(
            StatusCode::NOT_FOUND,
            "NoSuchUpload",
            "upload not found",
        ));
    }

    // Multipart upload complete: POST /<bucket>/<key>?uploadId=ID
    if method == Method::POST && query.contains_key("uploadId") {
        let upload_id = query.get("uploadId").unwrap().clone();
        let _ = req.into_body().collect().await?;
        let mut st = state.lock().unwrap();
        let Some(mp) = st.uploads.remove(&upload_id) else {
            return Ok(s3_error(
                StatusCode::NOT_FOUND,
                "NoSuchUpload",
                "upload not found",
            ));
        };
        let mut combined = Vec::new();
        for (_, p) in mp.parts {
            combined.extend_from_slice(&p);
        }
        return match st.write_durable(&mp.full_key, &combined, mp.user_meta) {
            Ok(meta) => {
                let xml = format!(
                    r#"<?xml version="1.0" encoding="UTF-8"?><CompleteMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Bucket>{}</Bucket><Key>{}</Key><ETag>"{}"</ETag></CompleteMultipartUploadResult>"#,
                    xml_escape(bucket),
                    xml_escape(&key),
                    meta.etag
                );
                Ok(Response::builder()
                    .status(StatusCode::OK)
                    .header("Content-Type", "application/xml")
                    .header("ETag", format!("\"{}\"", meta.etag))
                    .body(Full::new(Bytes::from(xml)))
                    .unwrap())
            }
            Err(e) => Ok(s3_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "InternalError",
                &format!("{}", e),
            )),
        };
    }

    // Multipart upload abort: DELETE /<bucket>/<key>?uploadId=ID
    if method == Method::DELETE && query.contains_key("uploadId") {
        let upload_id = query.get("uploadId").unwrap().clone();
        state.lock().unwrap().uploads.remove(&upload_id);
        return Ok(resp(StatusCode::NO_CONTENT, ""));
    }

    match method {
        Method::PUT => {
            let copy_source = headers
                .get("x-amz-copy-source")
                .and_then(|v| v.to_str().ok())
                .map(|s| s.trim().to_string());
            let mut user_meta = extract_user_meta(&headers);
            let body = if let Some(ref src_hdr) = copy_source {
                let decoded = percent_decode(src_hdr);
                let (src_bucket, src_key) = split_bucket_key(&decoded);
                let src_fk = StoreState::full_key(src_bucket, src_key);
                let (src_path, src_meta) = {
                    let st = state.lock().unwrap();
                    let Some(m) = st.objects.get(&src_fk) else {
                        return Ok(s3_error(
                            StatusCode::NOT_FOUND,
                            "NoSuchKey",
                            "copy source missing",
                        ));
                    };
                    (st.key_path(&src_fk), m.user_meta.clone())
                };
                if user_meta.is_empty() {
                    user_meta = src_meta;
                }
                match src_path.and_then(|p| fs::read(p).ok()) {
                    Some(data) => Bytes::from(data),
                    None => {
                        return Ok(s3_error(
                            StatusCode::NOT_FOUND,
                            "NoSuchKey",
                            "copy source unreadable",
                        ));
                    }
                }
            } else {
                req.into_body().collect().await?.to_bytes()
            };

            let if_none_match = headers
                .get("if-none-match")
                .and_then(|v| v.to_str().ok())
                .map(|s| s.trim().to_string());
            let if_match = headers
                .get("if-match")
                .and_then(|v| v.to_str().ok())
                .map(|s| s.trim().trim_matches('"').to_string());
            let is_conditional = if_none_match.is_some() || if_match.is_some();

            let mut st = state.lock().unwrap();
            if let Some(ref inm) = if_none_match {
                if inm == "*" && st.objects.contains_key(&full_key) {
                    return Ok(s3_error(
                        StatusCode::PRECONDITION_FAILED,
                        "PreconditionFailed",
                        "exists",
                    ));
                }
            }
            if let Some(ref im) = if_match {
                match st.objects.get(&full_key) {
                    Some(existing) if existing.etag == *im => {}
                    _ => {
                        return Ok(s3_error(
                            StatusCode::PRECONDITION_FAILED,
                            "PreconditionFailed",
                            "etag mismatch",
                        ));
                    }
                }
            }
            match st.write_durable(&full_key, &body, user_meta) {
                Ok(meta) => {
                    // Valid cloud S3 fault: conditional PUT committed durably, then response lost/503.
                    if is_conditional
                        && fault_cfg.enabled
                        && fault_cfg.post_commit_503_pct > 0
                        && (determinismo::random_below(100) as u32) < fault_cfg.post_commit_503_pct
                    {
                        fault_stats
                            .post_commit_503_injected
                            .fetch_add(1, Ordering::Relaxed);
                        determinismo::sometimes!(
                            true,
                            "s3: returned 503 after durable conditional PUT commit",
                            &determinismo::json!({ "key": full_key })
                        );
                        return Ok(s3_error(
                            StatusCode::SERVICE_UNAVAILABLE,
                            "SlowDown",
                            "Committed but response failed",
                        ));
                    }
                    if copy_source.is_some() {
                        let xml = format!(
                            r#"<?xml version="1.0" encoding="UTF-8"?><CopyObjectResult><ETag>"{}"</ETag><LastModified>{}</LastModified></CopyObjectResult>"#,
                            meta.etag,
                            meta.mtime.format("%Y-%m-%dT%H:%M:%S%.3fZ")
                        );
                        Ok(Response::builder()
                            .status(StatusCode::OK)
                            .header("Content-Type", "application/xml")
                            .header("ETag", format!("\"{}\"", meta.etag))
                            .body(Full::new(Bytes::from(xml)))
                            .unwrap())
                    } else {
                        Ok(Response::builder()
                            .status(StatusCode::OK)
                            .header("ETag", format!("\"{}\"", meta.etag))
                            .body(Full::new(Bytes::new()))
                            .unwrap())
                    }
                }
                Err(e) => Ok(s3_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "InternalError",
                    &format!("{}", e),
                )),
            }
        }
        Method::HEAD => {
            let st = state.lock().unwrap();
            match st.objects.get(&full_key) {
                Some(meta) => {
                    let b = Response::builder()
                        .status(StatusCode::OK)
                        .header("ETag", format!("\"{}\"", meta.etag))
                        .header("Content-Length", meta.size.to_string())
                        .header(
                            "Last-Modified",
                            meta.mtime.format("%a, %d %b %Y %H:%M:%S GMT").to_string(),
                        );
                    Ok(attach_user_meta(b, &meta.user_meta)
                        .body(Full::new(Bytes::new()))
                        .unwrap())
                }
                None => Ok(resp(StatusCode::NOT_FOUND, "")),
            }
        }
        Method::GET => {
            let (meta, path) = {
                let st = state.lock().unwrap();
                match (st.objects.get(&full_key).cloned(), st.key_path(&full_key)) {
                    (Some(m), Some(p)) => (m, p),
                    _ => {
                        return Ok(s3_error(StatusCode::NOT_FOUND, "NoSuchKey", "not found"));
                    }
                }
            };
            let data = match fs::read(&path) {
                Ok(d) => d,
                Err(_) => {
                    return Ok(s3_error(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "InternalError",
                        "read failed",
                    ));
                }
            };
            let total = data.len();
            if let Some(range_hdr) = headers.get("range").and_then(|v| v.to_str().ok()) {
                if let Some(spec) = range_hdr.strip_prefix("bytes=") {
                    let parts: Vec<&str> = spec.split('-').collect();
                    if parts.len() == 2 {
                        let (start, end) = if parts[0].is_empty() {
                            let suffix: usize = parts[1].parse().unwrap_or(0);
                            (total.saturating_sub(suffix), total.saturating_sub(1))
                        } else {
                            let s: usize = parts[0].parse().unwrap_or(0);
                            let e: usize = if parts[1].is_empty() {
                                total.saturating_sub(1)
                            } else {
                                parts[1].parse().unwrap_or(total.saturating_sub(1))
                            };
                            (s, e.min(total.saturating_sub(1)))
                        };
                        if total == 0 || start > end || start >= total {
                            return Ok(s3_error(
                                StatusCode::RANGE_NOT_SATISFIABLE,
                                "InvalidRange",
                                "Requested range not satisfiable",
                            ));
                        }
                        let mut slice = data[start..=end].to_vec();
                        // Valid cloud fault: truncated range body (exposes short-read handling bugs).
                        if slice.len() > 8
                            && fault_cfg.enabled
                            && fault_cfg.truncated_range_pct > 0
                            && (determinismo::random_below(100) as u32)
                                < fault_cfg.truncated_range_pct
                        {
                            let cut = slice.len() / 2;
                            slice.truncate(cut);
                            fault_stats
                                .truncated_range_injected
                                .fetch_add(1, Ordering::Relaxed);
                            determinismo::sometimes!(
                                true,
                                "s3: returned truncated range GET response",
                                &determinismo::json!({ "key": full_key, "truncated_to": cut })
                            );
                        }
                        let b = Response::builder()
                            .status(StatusCode::PARTIAL_CONTENT)
                            .header("ETag", format!("\"{}\"", meta.etag))
                            .header("Content-Length", slice.len().to_string())
                            .header(
                                "Content-Range",
                                format!("bytes {}-{}/{}", start, end, total),
                            )
                            .header(
                                "Last-Modified",
                                meta.mtime.format("%a, %d %b %Y %H:%M:%S GMT").to_string(),
                            );
                        return Ok(attach_user_meta(b, &meta.user_meta)
                            .body(Full::new(Bytes::from(slice)))
                            .unwrap());
                    }
                }
            }
            let b = Response::builder()
                .status(StatusCode::OK)
                .header("ETag", format!("\"{}\"", meta.etag))
                .header("Content-Length", total.to_string())
                .header(
                    "Last-Modified",
                    meta.mtime.format("%a, %d %b %Y %H:%M:%S GMT").to_string(),
                );
            Ok(attach_user_meta(b, &meta.user_meta)
                .body(Full::new(Bytes::from(data)))
                .unwrap())
        }
        Method::DELETE => {
            state.lock().unwrap().delete_durable(&full_key);
            Ok(resp(StatusCode::NO_CONTENT, ""))
        }
        _ => Ok(resp(StatusCode::METHOD_NOT_ALLOWED, "")),
    }
}

pub async fn serve_listener(
    listener: TcpListener,
    data_dir: PathBuf,
    faults_on_start: bool,
    initial_buckets: &[String],
) {
    // Retry opening/scanning data_dir on transient I/O errors (e.g., Determinismo `file_errors`
    // fault injection right after node restart).
    let store = loop {
        match StoreState::open(data_dir.clone(), faults_on_start, initial_buckets) {
            Ok(s) => break s,
            Err(e) => {
                eprintln!("[determinismo-s3] transient error opening data_dir (retrying): {}", e);
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        }
    };
    let state = Arc::new(Mutex::new(store));
    loop {
        let (stream, _) = match listener.accept().await {
            Ok(v) => v,
            Err(_) => continue,
        };
        let io = TokioIo::new(stream);
        let st = state.clone();
        tokio::spawn(async move {
            let _ = http1::Builder::new()
                .keep_alive(true)
                .serve_connection(io, service_fn(move |req| handle(req, st.clone())))
                .await;
        });
    }
}

pub async fn serve(
    listen: SocketAddr,
    data_dir: PathBuf,
    faults_on_start: bool,
    initial_buckets: &[String],
) {
    let listener = TcpListener::bind(listen)
        .await
        .expect("failed to bind S3 listener");
    eprintln!("[determinismo-s3] listening on {}", listen);
    serve_listener(listener, data_dir, faults_on_start, initial_buckets).await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use hyper::client::conn::http1 as client_http1;
    use tokio::net::TcpStream;

    async fn start_server(
        dir: PathBuf,
        faults_on_start: bool,
        buckets: Vec<String>,
    ) -> (SocketAddr, tokio::task::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let task = tokio::spawn(async move {
            serve_listener(listener, dir, faults_on_start, &buckets).await;
        });
        (addr, task)
    }

    async fn http_req(
        addr: SocketAddr,
        method: Method,
        uri: &str,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> (StatusCode, HeaderMap, Bytes) {
        let stream = TcpStream::connect(addr).await.unwrap();
        let io = TokioIo::new(stream);
        let (mut sender, conn) = client_http1::handshake(io).await.unwrap();
        tokio::spawn(async move {
            let _ = conn.await;
        });
        let mut b = Request::builder().method(method).uri(uri);
        for (k, v) in headers {
            b = b.header(*k, *v);
        }
        let req = b.body(Full::new(Bytes::copy_from_slice(body))).unwrap();
        let resp = sender.send_request(req).await.unwrap();
        let status = resp.status();
        let hdrs = resp.headers().clone();
        let bytes = resp.into_body().collect().await.unwrap().to_bytes();
        (status, hdrs, bytes)
    }

    #[tokio::test]
    async fn test_crud_conditional_metadata_and_crash_restart() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().to_path_buf();
        let (addr, handle) = start_server(dir.clone(), false, vec!["mybucket".into()]).await;

        // Health + ListBuckets + HeadBucket
        let (st, _, _) = http_req(addr, Method::GET, "/health", &[], &[]).await;
        assert_eq!(st, StatusCode::OK);
        let (st, _, body) = http_req(addr, Method::GET, "/", &[], &[]).await;
        assert_eq!(st, StatusCode::OK);
        assert!(String::from_utf8_lossy(&body).contains("<Name>mybucket</Name>"));
        let (st, _, _) = http_req(addr, Method::HEAD, "/mybucket", &[], &[]).await;
        assert_eq!(st, StatusCode::OK);

        // CreateBucket + PUT with If-None-Match: * + x-amz-meta-*
        let (st, _, _) = http_req(addr, Method::PUT, "/wal", &[], &[]).await;
        assert_eq!(st, StatusCode::OK);
        let (st, hdrs, _) = http_req(
            addr,
            Method::PUT,
            "/mybucket/manifest/0001.manifest",
            &[
                ("If-None-Match", "*"),
                ("x-amz-meta-putid", "01JABC123"),
            ],
            b"hello-slatedb-world",
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        let etag = hdrs.get("etag").unwrap().to_str().unwrap().to_string();

        // Duplicate If-None-Match: * fails with 412
        let (st, _, _) = http_req(
            addr,
            Method::PUT,
            "/mybucket/manifest/0001.manifest",
            &[("If-None-Match", "*")],
            b"overwrite",
        )
        .await;
        assert_eq!(st, StatusCode::PRECONDITION_FAILED);

        // If-Match wrong ETag -> 412, right ETag -> 200
        let (st, _, _) = http_req(
            addr,
            Method::PUT,
            "/mybucket/manifest/0001.manifest",
            &[("If-Match", "\"deadbeef\"")],
            b"nope",
        )
        .await;
        assert_eq!(st, StatusCode::PRECONDITION_FAILED);
        let (st, _, _) = http_req(
            addr,
            Method::PUT,
            "/mybucket/manifest/0001.manifest",
            &[("If-Match", &etag), ("x-amz-meta-putid", "01JDEF456")],
            b"0123456789abcdefghij",
        )
        .await;
        assert_eq!(st, StatusCode::OK);

        // Persist /_kv (including atomic if_absent=1) and /_faults before simulated crash
        let (st, _, _) = http_req(
            addr,
            Method::PUT,
            "/_kv/cluster_cfg?if_absent=1",
            &[],
            br#"{"mode":"hardcore"}"#,
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        let (st, _, existing) = http_req(
            addr,
            Method::PUT,
            "/_kv/cluster_cfg?if_absent=1",
            &[],
            br#"{"mode":"loser"}"#,
        )
        .await;
        assert_eq!(st, StatusCode::CONFLICT);
        assert_eq!(existing.as_ref(), br#"{"mode":"hardcore"}"#);
        let (st, _, _) = http_req(
            addr,
            Method::POST,
            "/_faults",
            &[],
            br#"{"enabled":false,"post_commit_503_pct":100}"#,
        )
        .await;
        assert_eq!(st, StatusCode::OK);

        // Crash & restart on same data_dir!
        handle.abort();
        let (addr2, handle2) = start_server(dir.clone(), false, vec![]).await;

        // Verify object, x-amz-meta-*, Range GET, /_kv, and /_faults all survived!
        let (st, hdrs, _) = http_req(
            addr2,
            Method::HEAD,
            "/mybucket/manifest/0001.manifest",
            &[],
            &[],
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(
            hdrs.get("x-amz-meta-putid").unwrap().to_str().unwrap(),
            "01JDEF456"
        );

        let (st, _, slice) = http_req(
            addr2,
            Method::GET,
            "/mybucket/manifest/0001.manifest",
            &[("Range", "bytes=4-9")],
            &[],
        )
        .await;
        assert_eq!(st, StatusCode::PARTIAL_CONTENT);
        assert_eq!(slice.as_ref(), b"456789");

        let (st, _, kv) = http_req(addr2, Method::GET, "/_kv/cluster_cfg", &[], &[]).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(kv.as_ref(), br#"{"mode":"hardcore"}"#);

        // CopyObject + ListObjectsV2 + Multipart + Batch Delete
        let (st, _, _) = http_req(
            addr2,
            Method::PUT,
            "/mybucket/copy/item.bin",
            &[("x-amz-copy-source", "/mybucket/manifest/0001.manifest")],
            &[],
        )
        .await;
        assert_eq!(st, StatusCode::OK);

        let (st, _, list_xml) = http_req(
            addr2,
            Method::GET,
            "/mybucket?list-type=2&delimiter=/",
            &[],
            &[],
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        let s = String::from_utf8_lossy(&list_xml);
        assert!(s.contains("<Prefix>manifest/</Prefix>"));
        assert!(s.contains("<Prefix>copy/</Prefix>"));

        // Enable 100% post_commit_503_pct and verify conditional PUT commits durably AND returns 503!
        let (st, _, _) = http_req(
            addr2,
            Method::POST,
            "/_faults",
            &[],
            br#"{"enabled":true,"transient_pct":0,"post_commit_503_pct":100,"truncated_range_pct":0,"latency_spike_pct":0}"#,
        )
        .await;
        assert_eq!(st, StatusCode::OK);
        let (st, _, _) = http_req(
            addr2,
            Method::PUT,
            "/mybucket/ambiguous.sst",
            &[("If-None-Match", "*"), ("x-amz-meta-putid", "ULID999")],
            b"durable-payload",
        )
        .await;
        assert_eq!(st, StatusCode::SERVICE_UNAVAILABLE);
        let (st, hdrs, _) =
            http_req(addr2, Method::HEAD, "/mybucket/ambiguous.sst", &[], &[]).await;
        assert_eq!(st, StatusCode::OK);
        assert_eq!(
            hdrs.get("x-amz-meta-putid").unwrap().to_str().unwrap(),
            "ULID999"
        );

        // Verify multi-page ListObjectsV2 continuation-token pagination returns all keys cleanly
        for idx in 0..7u32 {
            let uri = format!("/mybucket/page/k{:02}", idx);
            let (st, _, _) = http_req(addr2, Method::PUT, &uri, &[], b"v").await;
            assert_eq!(st, StatusCode::OK);
        }
        let mut seen_keys = Vec::new();
        let mut token: Option<String> = None;
        loop {
            let uri = match &token {
                Some(t) => format!(
                    "/mybucket?list-type=2&prefix=page/&max-keys=2&continuation-token={}",
                    t
                ),
                None => "/mybucket?list-type=2&prefix=page/&max-keys=2".to_string(),
            };
            let (st, _, body) = http_req(addr2, Method::GET, &uri, &[], &[]).await;
            assert_eq!(st, StatusCode::OK);
            let s = String::from_utf8_lossy(&body);
            let mut rest = s.as_ref();
            while let Some(pos) = rest.find("<Key>") {
                let after = &rest[pos + 5..];
                let end = after.find("</Key>").unwrap();
                seen_keys.push(after[..end].to_string());
                rest = &after[end + 6..];
            }
            if let Some(pos) = s.find("<NextContinuationToken>") {
                let after = &s[pos + 23..];
                let end = after.find("</NextContinuationToken>").unwrap();
                token = Some(after[..end].to_string());
            } else {
                break;
            }
        }
        assert_eq!(seen_keys.len(), 7);
        assert_eq!(seen_keys[0], "page/k00");
        assert_eq!(seen_keys[6], "page/k06");

        handle2.abort();
    }
}
