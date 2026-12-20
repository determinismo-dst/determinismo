# SPDX-License-Identifier: MIT
# Standalone crash-durable, fault-injecting S3 service (`determinismo-s3`).
# Build from the repository root:
#   docker build -f services/s3/Dockerfile -t determinismo-s3 .
FROM docker.io/library/rust:1.88-slim-bookworm AS build
COPY sdk/rust /src/sdk/rust
COPY services/s3 /src/services/s3
WORKDIR /src/services/s3
RUN cargo build --release \
 && cp target/release/determinismo-s3 /usr/local/bin/determinismo-s3

FROM docker.io/library/debian:bookworm-slim
RUN apt-get update -q \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY --from=build /usr/local/bin/determinismo-s3 /usr/local/bin/determinismo-s3
EXPOSE 9000
ENTRYPOINT ["/usr/local/bin/determinismo-s3"]
CMD ["--listen", "0.0.0.0:9000", "--data", "/data"]
