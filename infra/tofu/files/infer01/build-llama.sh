#!/bin/bash
# build-llama.sh COMMIT WORKDIR [PATCH...]: compile llama.cpp at a full commit SHA for the lab's
# cards, into WORKDIR/src/build/bin. Run by setup.sh as an unprivileged user.
set -euo pipefail
# The web UI upstream built from the same commit (its b<number> tag). A new commit needs the new pair:
# https://huggingface.co/buckets/ggml-org/llama-ui/resolve/<tag>/dist.tar.gz.sha256
ui_tag=b13865
ui_sha256=4d41d2244ac345352df6955e9b9c03d6b53b1f55609b4cd65c4a48aa634e25fc
commit=$1 work=$2; shift 2
git init -q "$work/src"
cd "$work/src"
git fetch -q --depth 1 https://github.com/ggml-org/llama.cpp.git "$commit"
git checkout -q FETCH_HEAD
[ "$(git rev-parse HEAD)" = "$commit" ]
for p in "$@"; do git apply --verbose "$p"; done
# Unpacked where the build looks first. Left to itself it downloads one unpinned, or runs npm.
curl -fsSL --retry 5 -o ../ui.tar.gz "https://huggingface.co/buckets/ggml-org/llama-ui/resolve/$ui_tag/dist.tar.gz"
echo "$ui_sha256  ../ui.tar.gz" | sha256sum -c --quiet -
mkdir -p ui/apps/chat/dist
tar -xzf ../ui.tar.gz --no-same-owner -C ui/apps/chat/dist
# CUDA 12.4 (Debian's) and sm_70 only: CUDA 13 dropped these cards. No NCCL: Debian has none.
# Static, so an install is just the programs.
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
  -DGGML_NATIVE=ON -DGGML_CUDA=ON -DGGML_CUDA_NCCL=OFF -DCMAKE_CUDA_ARCHITECTURES=70 \
  -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF
cmake --build build -j "${JOBS:-$(nproc)}" --target llama-server llama-bench llama-cli
