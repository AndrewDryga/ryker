# llama.cpp serves BGE-M3 embeddings for semantic search. Its image is pinned by digest.
FROM ghcr.io/ggml-org/llama.cpp:server@sha256:d7bc6cb6d0c55b20fa7e61fc2dc1398190b89e8911b9cac146fe2aee7a9efcbe

# The model is pinned by revision and digest: a moved branch or a replaced file fails the build.
# The server does not run as root, and a downloaded file is only its owner's to read unless the
# mode says otherwise; a directory ADD makes takes the file's mode, which cannot be entered.
ARG MODEL_URL
ARG MODEL_SHA256
ARG MODEL_FILE
RUN mkdir -m 0755 /models
ADD --chmod=0644 --checksum=sha256:${MODEL_SHA256} ${MODEL_URL} /models/${MODEL_FILE}
