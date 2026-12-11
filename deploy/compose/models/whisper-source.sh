#!/bin/sh
# Shared by the portable CLI and CPU-optimized server builds.
set -eu
tag=v1.9.6
commit=96ec4d9823e9d0211944172da35f9f29134af990
git clone --depth 1 --branch "$tag" https://github.com/ggml-org/whisper.cpp /src
test "$(git -C /src rev-parse HEAD)" = "$commit"
