// SPDX-License-Identifier: MIT
//! Standalone `determinismo-s3` binary.
//!
//! Usage:
//!   determinismo-s3 [--listen 0.0.0.0:9000] [--data /data] [--faults-on-start] [--bucket NAME]...

mod s3;

use std::net::SocketAddr;
use std::path::PathBuf;

fn print_usage() {
    eprintln!(
        "Usage: determinismo-s3 [--listen ADDR] [--data DIR] [--faults-on-start] [--bucket NAME]..."
    );
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mut listen: SocketAddr = "0.0.0.0:9000".parse().unwrap();
    let mut data_dir = PathBuf::from("/data");
    let mut faults_on_start = false;
    let mut buckets: Vec<String> = Vec::new();

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--listen" => {
                i += 1;
                let val = args.get(i).unwrap_or_else(|| {
                    print_usage();
                    std::process::exit(2);
                });
                listen = val.parse().expect("invalid --listen address");
                i += 1;
            }
            "--data" => {
                i += 1;
                let val = args.get(i).unwrap_or_else(|| {
                    print_usage();
                    std::process::exit(2);
                });
                data_dir = PathBuf::from(val);
                i += 1;
            }
            "--faults-on-start" => {
                faults_on_start = true;
                i += 1;
            }
            "--bucket" => {
                i += 1;
                let val = args.get(i).unwrap_or_else(|| {
                    print_usage();
                    std::process::exit(2);
                });
                buckets.push(val.clone());
                i += 1;
            }
            "-h" | "--help" => {
                print_usage();
                std::process::exit(0);
            }
            other => {
                eprintln!("[determinismo-s3] unknown argument: {}", other);
                print_usage();
                std::process::exit(2);
            }
        }
    }

    s3::serve(listen, data_dir, faults_on_start, &buckets).await;
}
