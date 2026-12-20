// SPDX-License-Identifier: MIT
//! Minimal durable S3-compatible HTTP object store backed by a local filesystem directory.
//! Implements the exact S3 operations used by SlateDB + object_store::aws::AmazonS3:
//!   - GET (full + HTTP Range requests), HEAD, PUT (with If-None-Match: * and If-Match: <etag>),
//!     DELETE, POST ?delete (batch delete), GET ?list-type=2 (ListObjectsV2), and Multipart Upload.
//! Every write uses write-temp -> fsync -> atomic rename -> parent dir fsync so crash/power-loss
//! fault injection tests real object-store durability and conditional-PUT fencing.

use bytes::Bytes;
use chrono::{DateTime, Utc};
use http_body_util::{BodyExt, Full};
use hyper::body::Incoming;
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::TokioIo;
use md5::{Digest, Md5};
use std::collections::{BTreeMap, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tokio::net::TcpListener;

#[derive(Clone)]
struct ObjMeta {
    etag: String,
    size: u64,
    mtime: DateTime<Utc>,
}

struct StoreState {
    root: PathBuf,
    objects: BTreeMap<String, ObjMeta>,
    uploads: HashMap<String, (String, BTreeMap<u32, Bytes>)>,
    next_upload: u64,
    seq: u64,
}

impl StoreState {
    fn open(root: PathBuf) -> std::io::Result<Self> {
        let obj_dir = root.join("objects");
        fs::create_dir_all(&obj_dir)?;
        let mut objects = BTreeMap::new();
        scan_dir(&obj_dir, &obj_dir, &mut objects)?;
        Ok(Self {
            root: obj_dir,
            objects,
            uploads: HashMap::new(),
            next_upload: 1,
            seq: 1,
        })
    }

    fn key_path(&self, key: &str) -> Option<PathBuf> {
        let mut p = self.root.clone();
        for comp in key.split('/') {
            if comp.is_empty() || comp == "." || comp == ".." {
                return None;
            }
            p.push(comp);
        }
        Some(p)
    }

    fn write_durable(&mut self, key: &str, data: &[u8]) -> std::io::Result<ObjMeta> {
        let path = self
            .key_path(key)
            .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "bad key"))?;
        let parent = path
            .parent()
            .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "no parent"))?;
        fs::create_dir_all(parent)?;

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
        if let Ok(dir) = File::open(parent) {
            let _ = dir.sync_all();
        }
        let etag = md5_hex(data);
        let mtime = Utc::now();
        let meta = ObjMeta {
            etag,
            size: data.len() as u64,
            mtime,
        };
        self.objects.insert(key.to_string(), meta.clone());
        Ok(meta)
    }

    fn delete_durable(&mut self, key: &str) {
        self.objects.remove(key);
        if let Some(path) = self.key_path(key) {
            let _ = fs::remove_file(&path);
            if let Some(parent) = path.parent() {
                if let Ok(dir) = File::open(parent) {
                    let _ = dir.sync_all();
                }
            }
        }
    }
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
        if name.to_string_lossy().starts_with(".tmp-") {
            let _ = fs::remove_file(&path);
            continue;
        }
        let ft = entry.file_type()?;
        if ft.is_dir() {
            scan_dir(base, &path, out)?;
        } else if ft.is_file() {
            if let Ok(rel) = path.strip_prefix(base) {
                let key = rel.to_string_lossy().replace('\\', "/");
                let data = fs::read(&path)?;
                let mtime: DateTime<Utc> = entry
                    .metadata()
                    .and_then(|m| m.modified())
                    .map(DateTime::<Utc>::from)
                    .unwrap_or_else(|_| Utc::now());
                out.insert(
                    key,
                    ObjMeta {
                        etag: md5_hex(&data),
                        size: data.len() as u64,
                        mtime,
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

async fn handle(
    req: Request<Incoming>,
    state: Arc<Mutex<StoreState>>,
) -> Result<Response<Full<Bytes>>, hyper::Error> {
    let method = req.method().clone();
    let uri = req.uri().clone();
    let headers = req.headers().clone();
    let query = parse_query(uri.query());
    let (bucket, raw_key) = split_bucket_key(uri.path());
    let key = percent_decode(raw_key);

    // Health check
    if method == Method::GET && uri.path() == "/health" {
        return Ok(resp(StatusCode::OK, "ok\n"));
    }

    // Batch Delete: POST /<bucket>?delete
    if method == Method::POST && key.is_empty() && query.contains_key("delete") {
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
                st.delete_durable(k);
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
    if method == Method::GET && key.is_empty() {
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

        let st = state.lock().unwrap();
        let mut contents = Vec::new();
        let mut prefixes = std::collections::BTreeSet::new();
        let mut truncated = false;
        let mut next_token: Option<String> = None;

        for (k, meta) in &st.objects {
            if !k.starts_with(prefix) {
                continue;
            }
            if !start_after.is_empty() && k.as_str() <= start_after {
                continue;
            }
            if !delimiter.is_empty() {
                let rem = &k[prefix.len()..];
                if let Some(pos) = rem.find(delimiter) {
                    prefixes.insert(format!("{}{}", prefix, &rem[..pos + delimiter.len()]));
                    continue;
                }
            }
            if contents.len() >= max_keys {
                truncated = true;
                next_token = contents.last().map(|(lk, _): &(String, ObjMeta)| lk.clone());
                break;
            }
            contents.push((k.clone(), meta.clone()));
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

    // Multipart upload initiate: POST /<bucket>/<key>?uploads
    if method == Method::POST && query.contains_key("uploads") {
        let upload_id = {
            let mut st = state.lock().unwrap();
            let id = format!("u{}", st.next_upload);
            st.next_upload += 1;
            st.uploads.insert(id.clone(), (key.clone(), BTreeMap::new()));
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
        if let Some((_, parts)) = st.uploads.get_mut(&upload_id) {
            parts.insert(part_num, body);
            return Ok(Response::builder()
                .status(StatusCode::OK)
                .header("ETag", format!("\"{}\"", etag))
                .body(Full::new(Bytes::new()))
                .unwrap());
        }
        return Ok(resp(StatusCode::NOT_FOUND, "NoSuchUpload"));
    }

    // Multipart upload complete: POST /<bucket>/<key>?uploadId=ID
    if method == Method::POST && query.contains_key("uploadId") {
        let upload_id = query.get("uploadId").unwrap().clone();
        let _ = req.into_body().collect().await?;
        let mut st = state.lock().unwrap();
        let Some((ukey, parts)) = st.uploads.remove(&upload_id) else {
            return Ok(resp(StatusCode::NOT_FOUND, "NoSuchUpload"));
        };
        let mut combined = Vec::new();
        for (_, p) in parts {
            combined.extend_from_slice(&p);
        }
        match st.write_durable(&ukey, &combined) {
            Ok(meta) => {
                let xml = format!(
                    r#"<?xml version="1.0" encoding="UTF-8"?><CompleteMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Bucket>{}</Bucket><Key>{}</Key><ETag>"{}"</ETag></CompleteMultipartUploadResult>"#,
                    xml_escape(bucket),
                    xml_escape(&ukey),
                    meta.etag
                );
                return Ok(Response::builder()
                    .status(StatusCode::OK)
                    .header("Content-Type", "application/xml")
                    .header("ETag", format!("\"{}\"", meta.etag))
                    .body(Full::new(Bytes::from(xml)))
                    .unwrap());
            }
            Err(e) => return Ok(resp(StatusCode::INTERNAL_SERVER_ERROR, format!("{}", e))),
        }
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
            let body = if let Some(ref src_hdr) = copy_source {
                let decoded = percent_decode(src_hdr);
                let (_src_bucket, src_key) = split_bucket_key(&decoded);
                let src_path = {
                    let st = state.lock().unwrap();
                    if !st.objects.contains_key(src_key) {
                        return Ok(Response::builder()
                            .status(StatusCode::NOT_FOUND)
                            .header("Content-Type", "application/xml")
                            .body(Full::new(Bytes::from(
                                r#"<Error><Code>NoSuchKey</Code></Error>"#,
                            )))
                            .unwrap());
                    }
                    st.key_path(src_key)
                };
                match src_path.and_then(|p| fs::read(p).ok()) {
                    Some(data) => Bytes::from(data),
                    None => {
                        return Ok(Response::builder()
                            .status(StatusCode::NOT_FOUND)
                            .header("Content-Type", "application/xml")
                            .body(Full::new(Bytes::from(
                                r#"<Error><Code>NoSuchKey</Code></Error>"#,
                            )))
                            .unwrap());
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

            let mut st = state.lock().unwrap();
            if if_none_match.as_deref() == Some("*") && st.objects.contains_key(&key) {
                return Ok(Response::builder()
                    .status(StatusCode::PRECONDITION_FAILED)
                    .header("Content-Type", "application/xml")
                    .body(Full::new(Bytes::from(
                        r#"<Error><Code>PreconditionFailed</Code><Message>Object already exists</Message></Error>"#,
                    )))
                    .unwrap());
            }
            if let Some(expected) = if_match {
                match st.objects.get(&key) {
                    Some(m) if m.etag == expected => {}
                    _ => {
                        return Ok(Response::builder()
                            .status(StatusCode::PRECONDITION_FAILED)
                            .header("Content-Type", "application/xml")
                            .body(Full::new(Bytes::from(
                                r#"<Error><Code>PreconditionFailed</Code><Message>ETag mismatch</Message></Error>"#,
                            )))
                            .unwrap());
                    }
                }
            }
            match st.write_durable(&key, &body) {
                Ok(meta) if copy_source.is_some() => {
                    let xml = format!(
                        r#"<?xml version="1.0" encoding="UTF-8"?><CopyObjectResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><ETag>"{}"</ETag><LastModified>{}</LastModified></CopyObjectResult>"#,
                        meta.etag,
                        meta.mtime.format("%Y-%m-%dT%H:%M:%S%.3fZ"),
                    );
                    Ok(Response::builder()
                        .status(StatusCode::OK)
                        .header("Content-Type", "application/xml")
                        .header("ETag", format!("\"{}\"", meta.etag))
                        .body(Full::new(Bytes::from(xml)))
                        .unwrap())
                }
                Ok(meta) => Ok(Response::builder()
                    .status(StatusCode::OK)
                    .header("ETag", format!("\"{}\"", meta.etag))
                    .body(Full::new(Bytes::new()))
                    .unwrap()),
                Err(e) => Ok(resp(StatusCode::INTERNAL_SERVER_ERROR, format!("{}", e))),
            }
        }
        Method::HEAD => {
            let st = state.lock().unwrap();
            match st.objects.get(&key) {
                Some(meta) => Ok(Response::builder()
                    .status(StatusCode::OK)
                    .header("ETag", format!("\"{}\"", meta.etag))
                    .header("Content-Length", meta.size.to_string())
                    .header(
                        "Last-Modified",
                        meta.mtime.format("%a, %d %b %Y %H:%M:%S GMT").to_string(),
                    )
                    .body(Full::new(Bytes::new()))
                    .unwrap()),
                None => Ok(resp(StatusCode::NOT_FOUND, "")),
            }
        }
        Method::GET => {
            let (meta, path) = {
                let st = state.lock().unwrap();
                match (st.objects.get(&key).cloned(), st.key_path(&key)) {
                    (Some(m), Some(p)) => (m, p),
                    _ => {
                        return Ok(Response::builder()
                            .status(StatusCode::NOT_FOUND)
                            .header("Content-Type", "application/xml")
                            .body(Full::new(Bytes::from(
                                r#"<Error><Code>NoSuchKey</Code></Error>"#,
                            )))
                            .unwrap());
                    }
                }
            };
            let data = match fs::read(&path) {
                Ok(d) => d,
                Err(_) => return Ok(resp(StatusCode::NOT_FOUND, "")),
            };
            let total = data.len();
            if let Some(range_hdr) = headers.get("range").and_then(|v| v.to_str().ok()) {
                if let Some(spec) = range_hdr.strip_prefix("bytes=") {
                    let parts: Vec<&str> = spec.split('-').collect();
                    if parts.len() == 2 {
                        let (start, end) = if parts[0].is_empty() {
                            // suffix range bytes=-N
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
                        if total > 0 && start <= end && start < total {
                            let slice = data[start..=end].to_vec();
                            return Ok(Response::builder()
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
                                )
                                .body(Full::new(Bytes::from(slice)))
                                .unwrap());
                        }
                    }
                }
            }
            Ok(Response::builder()
                .status(StatusCode::OK)
                .header("ETag", format!("\"{}\"", meta.etag))
                .header("Content-Length", total.to_string())
                .header(
                    "Last-Modified",
                    meta.mtime.format("%a, %d %b %Y %H:%M:%S GMT").to_string(),
                )
                .body(Full::new(Bytes::from(data)))
                .unwrap())
        }
        Method::DELETE => {
            state.lock().unwrap().delete_durable(&key);
            Ok(resp(StatusCode::NO_CONTENT, ""))
        }
        _ => Ok(resp(StatusCode::METHOD_NOT_ALLOWED, "")),
    }
}

pub async fn serve(listen: SocketAddr, data_dir: PathBuf) {
    let state = Arc::new(Mutex::new(
        StoreState::open(data_dir).expect("failed to open S3 data directory"),
    ));
    let listener = TcpListener::bind(listen)
        .await
        .expect("failed to bind S3 listener");
    eprintln!("[slatedb-s3] listening on {}", listen);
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
