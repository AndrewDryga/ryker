#!/bin/sh
# Shared by the portable CLI and CPU-optimized server builds.
set -eu
tag=v1.9.5
commit=d1be6fde11ac6e0407606b4e42fe72d34add8037
git clone --depth 1 --branch "$tag" https://github.com/ggml-org/whisper.cpp /src
test "$(git -C /src rev-parse HEAD)" = "$commit"
