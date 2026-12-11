# Build with the linux/amd64 worker image built from the same Ryker checkout as the controller.
FROM coop-image AS worker
FROM docker:29.10.1-dind-alpine3.25@sha256:56daaece57c7b7d7ba7b6c1f945e0179eaaaa803b45b5691a4a1f988d48263ee AS daemon
FROM debian:bookworm-20261123-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl genisoimage netcat-openbsd python3 qemu-system-x86 qemu-utils seabios \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /opt/worker
RUN curl --fail --location --retry 3 --output debian.qcow2 \
    https://cloud.debian.org/images/cloud/bookworm/20261209-2687/debian-12-generic-amd64-20261209-2687.qcow2 \
    && echo '8798aa4d5fcda63ffe818fd6bc3b8ee5d8837fe2a7346bebc3bf21fc7ee3935094417e649bb08a5678fb9303b30b2bf18d147da56c2447563f2a21471c5a6adf  debian.qcow2' | sha512sum -c -
COPY --from=worker /usr/local/bin/coop payload/coop
COPY --from=worker /usr/local/bin/docker payload/docker
COPY --from=worker /usr/libexec/docker/cli-plugins/docker-buildx payload/docker-buildx
COPY --from=worker /usr/libexec/docker/cli-plugins/docker-compose payload/docker-compose
COPY --from=worker /usr/local/share/ryker/Box.Dockerfile payload/Box.Dockerfile
COPY --from=daemon /usr/local/bin/dockerd /usr/local/bin/containerd-shim-runc-v2 /usr/local/bin/runc /usr/local/bin/docker-init /usr/local/bin/docker-proxy payload/engine/
COPY deploy/worker-vm/guest/ payload/
RUN genisoimage -quiet -J -r -V COOPTOOLS -o tools.iso payload && rm -rf payload
COPY deploy/worker-vm/launch.py deploy/worker-vm/user-data ./
USER 1000:993
ENTRYPOINT ["python3", "/opt/worker/launch.py"]
