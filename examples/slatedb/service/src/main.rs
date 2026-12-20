// SPDX-License-Identifier: MIT
//! SlateDB node binary for determinismo: runs as `s3`, `writer`, or `reader`.
//!
//!   slatedb-node s3     --listen 0.0.0.0:9000 --data /data
//!   slatedb-node writer --listen 0.0.0.0:8080 --s3 http://s3:9000 --cache /data/cache
//!   slatedb-node reader --listen 0.0.0.0:8080 --s3 http://s3:9000

mod s3;

use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use object_store::aws::{AmazonS3Builder, S3ConditionalPut};
use object_store::ClientOptions;
use object_store::ObjectStore;
use serde::{Deserialize, Serialize};
use slatedb::config::{
    CompactorOptions, CompressionCodec, DbReaderOptions, DurabilityLevel,
    GarbageCollectorDirectoryOptions, GarbageCollectorOptions, ReadOptions, Settings,
};
use slatedb::{CloseReason, Db, DbReader, DbReaderMode, ErrorKind, IsolationLevel};
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::TcpListener;
use tokio::sync::RwLock;

// Pull in determinismo's Rust coverage callbacks when compiled with `-C passes=sancov-module`.
#[allow(unused_imports)]
use determinismo as _;

fn build_s3_store(endpoint: &str) -> Arc<dyn ObjectStore> {
    let client_opts = ClientOptions::new()
        .with_allow_http(true)
        .with_allow_invalid_certificates(true)
        .with_timeout(Duration::from_secs(5))
        .with_connect_timeout(Duration::from_secs(2));
    let store = AmazonS3Builder::new()
        .with_endpoint(endpoint)
        .with_bucket_name("slate")
        .with_region("us-east-1")
        .with_access_key_id("test")
        .with_secret_access_key("test")
        .with_allow_http(true)
        .with_virtual_hosted_style_request(false)
        .with_conditional_put(S3ConditionalPut::ETagMatch)
        .with_client_options(client_opts)
        .build()
        .expect("failed to construct AmazonS3 object store");
    Arc::new(store)
}

fn writer_settings(_cache_dir: Option<PathBuf>) -> Settings {
    let mut s = Settings::default();
    s.flush_interval = Some(Duration::from_millis(50));
    s.manifest_poll_interval = Duration::from_millis(100);
    s.manifest_update_timeout = Duration::from_secs(5);
    s.l0_sst_size_bytes = 4096;
    s.l0_max_ssts = 8;
    s.compression_codec = Some(CompressionCodec::Snappy);
    s.object_store_max_retries = Some(3);
    s.compactor_options = Some(CompactorOptions {
        poll_interval: Duration::from_millis(100),
        manifest_update_timeout: Duration::from_secs(5),
        max_concurrent_compactions: 2,
        ..CompactorOptions::default()
    });
    s.garbage_collector_options = Some(GarbageCollectorOptions {
        manifest_options: Some(GarbageCollectorDirectoryOptions {
            interval: Some(Duration::from_millis(250)),
            min_age: Duration::from_secs(2),
            dry_run: false,
        }),
        wal_options: Some(GarbageCollectorDirectoryOptions {
            interval: Some(Duration::from_millis(250)),
            min_age: Duration::from_secs(2),
            dry_run: false,
        }),
        compacted_options: Some(GarbageCollectorDirectoryOptions {
            interval: Some(Duration::from_millis(250)),
            min_age: Duration::from_secs(2),
            dry_run: false,
        }),
        compactions_options: Some(GarbageCollectorDirectoryOptions {
            interval: Some(Duration::from_millis(250)),
            min_age: Duration::from_secs(2),
            dry_run: false,
        }),
        object_store_max_retries: Some(2),
        ..GarbageCollectorOptions::default()
    });
    s
}

struct WriterState {
    endpoint: String,
    cache_dir: Option<PathBuf>,
    open_lock: tokio::sync::Mutex<()>,
    db: RwLock<Option<Arc<Db>>>,
    fenced: AtomicBool,
    opens: AtomicU64,
}

impl WriterState {
    async fn open_db(&self) -> Result<u64, String> {
        let _open_guard = self.open_lock.lock().await;
        let store = build_s3_store(&self.endpoint);
        let settings = writer_settings(self.cache_dir.clone());
        let db = Db::builder("db", store)
            .with_settings(settings)
            .build()
            .await
            .map_err(|e| format!("{:?}: {}", e.kind(), e))?;
        let mut guard = self.db.write().await;
        if let Some(old) = guard.take() {
            let _ = old.close().await;
        }
        *guard = Some(Arc::new(db));
        self.fenced.store(false, Ordering::SeqCst);
        let n = self.opens.fetch_add(1, Ordering::SeqCst) + 1;
        Ok(n)
    }

    async fn get_db(&self) -> Option<Arc<Db>> {
        self.db.read().await.clone()
    }
}

#[derive(Deserialize)]
struct TxnReq {
    ops: Vec<MicroOp>,
}

#[derive(Deserialize, Serialize, Clone)]
struct MicroOp {
    op: String,
    key: u64,
    #[serde(default)]
    val: Option<u64>,
    #[serde(default)]
    values: Option<Vec<u64>>,
}

#[derive(Serialize)]
struct TxnResp {
    status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    ops: Option<Vec<MicroOp>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

fn parse_list(bytes: Option<Bytes>) -> Result<Vec<u64>, String> {
    let Some(b) = bytes else {
        return Ok(Vec::new());
    };
    if b.is_empty() {
        return Ok(Vec::new());
    }
    let s = std::str::from_utf8(&b).map_err(|e| format!("corrupt utf8: {}", e))?;
    let mut out = Vec::new();
    for part in s.split(',') {
        if part.is_empty() {
            continue;
        }
        let v: u64 = part
            .parse()
            .map_err(|e| format!("corrupt list element {:?}: {}", part, e))?;
        out.push(v);
    }
    Ok(out)
}

fn format_list(vals: &[u64]) -> Vec<u8> {
    let mut s = String::new();
    for (i, v) in vals.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        use std::fmt::Write as _;
        let _ = write!(&mut s, "{}", v);
    }
    s.into_bytes()
}

fn json_resp<T: Serialize>(status: StatusCode, body: &T) -> Response<Full<Bytes>> {
    let bytes = serde_json::to_vec(body).unwrap_or_else(|_| b"{}".to_vec());
    Response::builder()
        .status(status)
        .header("Content-Type", "application/json")
        .body(Full::new(Bytes::from(bytes)))
        .unwrap()
}

async fn handle_writer(
    req: Request<Incoming>,
    st: Arc<WriterState>,
) -> Result<Response<Full<Bytes>>, hyper::Error> {
    let method = req.method().clone();
    let path = req.uri().path().to_string();

    if method == Method::GET && path == "/health" {
        let open = st.get_db().await.is_some();
        let fenced = st.fenced.load(Ordering::SeqCst);
        let opens = st.opens.load(Ordering::SeqCst);
        return Ok(json_resp(
            StatusCode::OK,
            &serde_json::json!({ "ok": true, "open": open, "fenced": fenced, "opens": opens }),
        ));
    }

    if method == Method::POST && path == "/reopen" {
        return match st.open_db().await {
            Ok(opens) => Ok(json_resp(
                StatusCode::OK,
                &serde_json::json!({ "ok": true, "opens": opens }),
            )),
            Err(e) => Ok(json_resp(
                StatusCode::SERVICE_UNAVAILABLE,
                &serde_json::json!({ "ok": false, "error": e }),
            )),
        };
    }

    if method == Method::POST && path == "/flush" {
        let Some(db) = st.get_db().await else {
            return Ok(json_resp(
                StatusCode::SERVICE_UNAVAILABLE,
                &serde_json::json!({ "ok": false, "error": "not open" }),
            ));
        };
        return match db.flush().await {
            Ok(()) => Ok(json_resp(StatusCode::OK, &serde_json::json!({ "ok": true }))),
            Err(e) => {
                if matches!(e.kind(), ErrorKind::Closed(CloseReason::Fenced)) {
                    st.fenced.store(true, Ordering::SeqCst);
                } else if matches!(e.kind(), ErrorKind::Closed(CloseReason::Panic)) {
                    panic!("SlateDB background panic during flush: {}", e);
                }
                Ok(json_resp(
                    StatusCode::SERVICE_UNAVAILABLE,
                    &serde_json::json!({ "ok": false, "error": format!("{}", e) }),
                ))
            }
        };
    }

    if method == Method::POST && path == "/txn" {
        let body = req.into_body().collect().await?.to_bytes();
        let parsed: TxnReq = match serde_json::from_slice(&body) {
            Ok(v) => v,
            Err(e) => {
                return Ok(json_resp(
                    StatusCode::BAD_REQUEST,
                    &TxnResp {
                        status: "bad_request".into(),
                        ops: None,
                        error: Some(format!("{}", e)),
                    },
                ));
            }
        };
        let Some(db) = st.get_db().await else {
            return Ok(json_resp(
                StatusCode::OK,
                &TxnResp {
                    status: "unavailable".into(),
                    ops: None,
                    error: Some("db not open".into()),
                },
            ));
        };

        let txn = match db.begin(IsolationLevel::SerializableSnapshot) {
            Ok(t) => t,
            Err(e) => {
                let status = match e.kind() {
                    ErrorKind::Closed(CloseReason::Fenced) => {
                        st.fenced.store(true, Ordering::SeqCst);
                        "fenced"
                    }
                    ErrorKind::Closed(CloseReason::Panic) => {
                        panic!("SlateDB background panic on begin: {}", e);
                    }
                    ErrorKind::Transaction => "conflict",
                    _ => "unavailable",
                };
                return Ok(json_resp(
                    StatusCode::OK,
                    &TxnResp {
                        status: status.into(),
                        ops: None,
                        error: Some(format!("{}", e)),
                    },
                ));
            }
        };

        let has_write = parsed.ops.iter().any(|m| m.op == "append");
        // Write (and read-write) transactions read at Memory durability so SSI conflict
        // detection matches `started_seq`, then wait for `handle.await_durable()` before
        // returning ok (guaranteeing both this txn and every prior txn it read are durable in S3).
        // Read-only transactions read at Remote durability so they never expose unflushed writes
        // that could later be discarded if this writer is fenced.
        let read_opts = ReadOptions {
            durability_filter: if has_write {
                DurabilityLevel::Memory
            } else {
                DurabilityLevel::Remote
            },
            ..ReadOptions::default()
        };
        let mut results = Vec::with_capacity(parsed.ops.len());
        for mop in parsed.ops {
            let key_bytes = format!("k{}", mop.key).into_bytes();
            match mop.op.as_str() {
                "r" => match txn.get_with_options(&key_bytes, &read_opts).await {
                    Ok(val) => match parse_list(val) {
                        Ok(list) => results.push(MicroOp {
                            op: "r".into(),
                            key: mop.key,
                            val: None,
                            values: Some(list),
                        }),
                        Err(e) => panic!("SlateDB data corruption on key k{}: {}", mop.key, e),
                    },
                    Err(e) => {
                        let status = classify_err(&st, &e, "txn.get");
                        return Ok(json_resp(
                            StatusCode::OK,
                            &TxnResp {
                                status: status.into(),
                                ops: None,
                                error: Some(format!("{}", e)),
                            },
                        ));
                    }
                },
                "append" => {
                    let v = mop.val.unwrap_or(0);
                    let mut list = match txn.get_with_options(&key_bytes, &read_opts).await {
                        Ok(val) => match parse_list(val) {
                            Ok(l) => l,
                            Err(e) => {
                                panic!("SlateDB data corruption on key k{}: {}", mop.key, e)
                            }
                        },
                        Err(e) => {
                            let status = classify_err(&st, &e, "txn.get(append)");
                            return Ok(json_resp(
                                StatusCode::OK,
                                &TxnResp {
                                    status: status.into(),
                                    ops: None,
                                    error: Some(format!("{}", e)),
                                },
                            ));
                        }
                    };
                    list.push(v);
                    if let Err(e) = txn.put(&key_bytes, format_list(&list)) {
                        let status = classify_err(&st, &e, "txn.put");
                        return Ok(json_resp(
                            StatusCode::OK,
                            &TxnResp {
                                status: status.into(),
                                ops: None,
                                error: Some(format!("{}", e)),
                            },
                        ));
                    }
                    results.push(MicroOp {
                        op: "append".into(),
                        key: mop.key,
                        val: Some(v),
                        values: None,
                    });
                }
                other => {
                    return Ok(json_resp(
                        StatusCode::BAD_REQUEST,
                        &TxnResp {
                            status: "bad_request".into(),
                            ops: None,
                            error: Some(format!("unknown op {}", other)),
                        },
                    ));
                }
            }
        }

        return match txn.commit().await {
            Ok(Some(handle)) => match handle.await_durable().await {
                Ok(_) => Ok(json_resp(
                    StatusCode::OK,
                    &TxnResp {
                        status: "ok".into(),
                        ops: Some(results),
                        error: None,
                    },
                )),
                Err(e) => {
                    let status = match e.kind() {
                        ErrorKind::Closed(CloseReason::Fenced) => {
                            if !st.fenced.swap(true, Ordering::SeqCst) {
                                eprintln!("[slatedb-writer] fenced during await_durable: {}", e);
                            }
                            "fenced_unknown"
                        }
                        ErrorKind::Closed(CloseReason::Panic) => {
                            panic!("SlateDB background panic on await_durable: {}", e);
                        }
                        _ => "unknown",
                    };
                    Ok(json_resp(
                        StatusCode::OK,
                        &TxnResp {
                            status: status.into(),
                            ops: None,
                            error: Some(format!("{}", e)),
                        },
                    ))
                }
            },
            Ok(None) => Ok(json_resp(
                StatusCode::OK,
                &TxnResp {
                    status: "ok".into(),
                    ops: Some(results),
                    error: None,
                },
            )),
            Err(e) => {
                let status = match e.kind() {
                    ErrorKind::Transaction => "conflict",
                    ErrorKind::Closed(CloseReason::Fenced) => {
                        if !st.fenced.swap(true, Ordering::SeqCst) {
                            eprintln!("[slatedb-writer] fenced on commit: {}", e);
                        }
                        if has_write { "fenced_unknown" } else { "fenced" }
                    }
                    ErrorKind::Closed(CloseReason::Panic) => {
                        panic!("SlateDB background panic on commit: {}", e);
                    }
                    _ => {
                        if has_write {
                            "unknown"
                        } else {
                            "unavailable"
                        }
                    }
                };
                Ok(json_resp(
                    StatusCode::OK,
                    &TxnResp {
                        status: status.into(),
                        ops: None,
                        error: Some(format!("{}", e)),
                    },
                ))
            }
        }
    }

    Ok(json_resp(
        StatusCode::NOT_FOUND,
        &serde_json::json!({ "error": "not found" }),
    ))
}

fn classify_err(st: &WriterState, e: &slatedb::Error, ctx: &str) -> &'static str {
    match e.kind() {
        ErrorKind::Transaction => "conflict",
        ErrorKind::Closed(CloseReason::Fenced) => {
            st.fenced.store(true, Ordering::SeqCst);
            "fenced"
        }
        ErrorKind::Closed(CloseReason::Panic) => {
            panic!("SlateDB background panic during {}: {}", ctx, e);
        }
        _ => "unavailable",
    }
}

struct ReaderState {
    endpoint: String,
    reader: RwLock<Option<Arc<DbReader>>>,
}

impl ReaderState {
    async fn ensure_reader(&self) -> Result<Arc<DbReader>, String> {
        if let Some(r) = self.reader.read().await.clone() {
            return Ok(r);
        }
        let store = build_s3_store(&self.endpoint);
        let opts = DbReaderOptions {
            manifest_poll_interval: Duration::from_millis(100),
            checkpoint_lifetime: Duration::from_secs(5),
            ..DbReaderOptions::default()
        };
        let r = DbReader::open("db", store, DbReaderMode::ManagedCheckpoint, opts)
            .await
            .map_err(|e| format!("{}", e))?;
        let arc = Arc::new(r);
        *self.reader.write().await = Some(arc.clone());
        Ok(arc)
    }
}

#[derive(Deserialize)]
struct ReadReq {
    keys: Vec<u64>,
}

async fn handle_reader(
    req: Request<Incoming>,
    st: Arc<ReaderState>,
) -> Result<Response<Full<Bytes>>, hyper::Error> {
    let method = req.method().clone();
    let path = req.uri().path().to_string();

    if method == Method::GET && path == "/health" {
        let ready = st.reader.read().await.is_some();
        return Ok(json_resp(
            StatusCode::OK,
            &serde_json::json!({ "ok": true, "ready": ready }),
        ));
    }

    if method == Method::POST && path == "/read" {
        let body = req.into_body().collect().await?.to_bytes();
        let parsed: ReadReq = match serde_json::from_slice(&body) {
            Ok(v) => v,
            Err(e) => {
                return Ok(json_resp(
                    StatusCode::BAD_REQUEST,
                    &serde_json::json!({ "error": format!("{}", e) }),
                ));
            }
        };
        let reader = match st.ensure_reader().await {
            Ok(r) => r,
            Err(e) => {
                return Ok(json_resp(
                    StatusCode::SERVICE_UNAVAILABLE,
                    &serde_json::json!({ "error": e }),
                ));
            }
        };
        let mut values: BTreeMap<String, Vec<u64>> = BTreeMap::new();
        for k in parsed.keys {
            let kb = format!("k{}", k).into_bytes();
            match reader.get(&kb).await {
                Ok(v) => match parse_list(v) {
                    Ok(list) => {
                        values.insert(k.to_string(), list);
                    }
                    Err(e) => panic!("SlateDB reader data corruption on key k{}: {}", k, e),
                },
                Err(e) => {
                    if matches!(e.kind(), ErrorKind::Closed(CloseReason::Panic)) {
                        panic!("SlateDB reader background panic: {}", e);
                    }
                    // Reset reader handle on closed/error so next poll reopens cleanly.
                    *st.reader.write().await = None;
                    return Ok(json_resp(
                        StatusCode::SERVICE_UNAVAILABLE,
                        &serde_json::json!({ "error": format!("{}", e) }),
                    ));
                }
            }
        }
        return Ok(json_resp(
            StatusCode::OK,
            &serde_json::json!({ "ok": true, "values": values }),
        ));
    }

    Ok(json_resp(
        StatusCode::NOT_FOUND,
        &serde_json::json!({ "error": "not found" }),
    ))
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 2 {
        eprintln!("usage: slatedb-node <s3|writer|reader> [flags]");
        std::process::exit(2);
    }
    let mode = args[1].as_str();
    let mut listen: SocketAddr = "0.0.0.0:8080".parse().unwrap();
    let mut data_dir = PathBuf::from("/data");
    let mut s3_endpoint = String::from("http://s3:9000");
    let mut cache_dir: Option<PathBuf> = None;
    let mut open_on_start = false;

    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--listen" if i + 1 < args.len() => {
                listen = args[i + 1].parse().expect("invalid --listen");
                i += 2;
            }
            "--data" if i + 1 < args.len() => {
                data_dir = PathBuf::from(&args[i + 1]);
                i += 2;
            }
            "--s3" if i + 1 < args.len() => {
                s3_endpoint = args[i + 1].clone();
                i += 2;
            }
            "--cache" if i + 1 < args.len() => {
                cache_dir = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--open" => {
                open_on_start = true;
                i += 1;
            }
            other => {
                eprintln!("unknown argument: {}", other);
                std::process::exit(2);
            }
        }
    }

    match mode {
        "s3" => s3::serve(listen, data_dir).await,
        "writer" => {
            let st = Arc::new(WriterState {
                endpoint: s3_endpoint,
                cache_dir,
                open_lock: tokio::sync::Mutex::new(()),
                db: RwLock::new(None),
                fenced: AtomicBool::new(false),
                opens: AtomicU64::new(0),
            });
            if open_on_start {
                for _ in 0..30 {
                    match st.open_db().await {
                        Ok(n) => {
                            eprintln!("[slatedb-writer] opened db (epoch {})", n);
                            break;
                        }
                        Err(e) => {
                            eprintln!("[slatedb-writer] open_db failed: {}", e);
                            tokio::time::sleep(Duration::from_millis(100)).await;
                        }
                    }
                }
            }
            let listener = TcpListener::bind(listen)
                .await
                .expect("failed to bind writer listener");
            eprintln!("[slatedb-writer] listening on {}", listen);
            loop {
                let (stream, _) = match listener.accept().await {
                    Ok(v) => v,
                    Err(_) => continue,
                };
                let io = TokioIo::new(stream);
                let st2 = st.clone();
                tokio::spawn(async move {
                    let _ = http1::Builder::new()
                        .keep_alive(true)
                        .serve_connection(
                            io,
                            service_fn(move |req| handle_writer(req, st2.clone())),
                        )
                        .await;
                });
            }
        }
        "reader" => {
            let st = Arc::new(ReaderState {
                endpoint: s3_endpoint,
                reader: RwLock::new(None),
            });
            let listener = TcpListener::bind(listen)
                .await
                .expect("failed to bind reader listener");
            eprintln!("[slatedb-reader] listening on {}", listen);
            loop {
                let (stream, _) = match listener.accept().await {
                    Ok(v) => v,
                    Err(_) => continue,
                };
                let io = TokioIo::new(stream);
                let st2 = st.clone();
                tokio::spawn(async move {
                    let _ = http1::Builder::new()
                        .keep_alive(true)
                        .serve_connection(
                            io,
                            service_fn(move |req| handle_reader(req, st2.clone())),
                        )
                        .await;
                });
            }
        }
        other => {
            eprintln!("unknown mode: {}", other);
            std::process::exit(2);
        }
    }
}
