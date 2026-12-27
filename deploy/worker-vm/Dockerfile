# Build with the linux/amd64 worker image built from the same Ryker checkout as the controller.
FROM coop-image AS worker
FROM docker:29.10.2-dind-alpine3.25@sha256:ff6bd2b68a433ad63bb88db1db2087d0e6d1a5a913b3ca42dfe3cb3bd6475881 AS daemon
FROM debian:bookworm-20261123-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e AS base

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl genisoimage netcat-openbsd python3 qemu-system-x86 qemu-utils seabios \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/worker

# Build the ISO separately so each executable ships once.
FROM base AS tools
COPY --from=worker /usr/local/bin/coop payload/coop
COPY --from=worker /usr/local/bin/docker payload/docker
COPY --from=worker /usr/libexec/docker/cli-plugins/docker-buildx payload/docker-buildx
COPY --from=worker /usr/libexec/docker/cli-plugins/docker-compose payload/docker-compose
COPY --from=worker /usr/local/share/ryker/Box.Dockerfile payload/Box.Dockerfile
COPY --from=daemon /usr/local/bin/dockerd /usr/local/bin/containerd-shim-runc-v2 /usr/local/bin/runc /usr/local/bin/docker-init /usr/local/bin/docker-proxy payload/engine/
COPY deploy/worker-vm/guest/ payload/
RUN genisoimage -quiet -J -r -V COOPTOOLS -o tools.iso payload

FROM base AS runtime
RUN curl --fail --location --retry 3 --output debian.qcow2 \
    https://cloud.debian.org/images/cloud/bookworm/20261209-2687/debian-12-generic-amd64-20261209-2687.qcow2 \
    && echo '8798aa4d5fcda63ffe818fd6bc3b8ee5d8837fe2a7346bebc3bf21fc7ee3935094417e649bb08a5678fb9303b30b2bf18d147da56c2447563f2a21471c5a6adf  debian.qcow2' | sha512sum -c -
COPY --from=tools /opt/worker/tools.iso ./
COPY deploy/worker-vm/launch.py deploy/worker-vm/user-data ./
USER 1000:993
ENTRYPOINT ["python3", "/opt/worker/launch.py"]
