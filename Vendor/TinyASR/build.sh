#!/bin/zsh
# Rebuilds CTinyASR.xcframework and the model files from the pinned tinyasr commit. Needs Rust.
# Apple Silicon only, like whisp's releases.
set -euo pipefail
COMMIT=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
HERE=${0:A:h}; MODELS=${HERE:h:h}/Sources/WhispASR/Resources/tinyasr
WORK=$(mktemp -d); trap 'rm -rf "${WORK:?}"' EXIT
export MACOSX_DEPLOYMENT_TARGET=26.0

git init -q $WORK/src
cd $WORK/src
git remote add origin https://github.com/dkaraush/tinyasr.git
git sparse-checkout set --no-cone /src/ /include/ /Cargo.toml /LICENSE /models/en-ru-uk.tzf.gz /models/silero_vad.onnx.gz /models/tinylid.bin.gz
git fetch -q --depth 1 --filter=blob:none origin $COMMIT
git checkout -q FETCH_HEAD
shasum -a 256 -c <<'SUMS'
5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53  models/en-ru-uk.tzf.gz
4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13  models/silero_vad.onnx.gz
3c5a84e8ef21c8245f07a9fe1f3ea2c0bf1366b2a2db7ecc26668d491ecf8e79  models/tinylid.bin.gz
SUMS

# no paths of the machine it was built on
export RUSTFLAGS="--remap-path-prefix=$PWD=tinyasr --remap-path-prefix=$HOME=~"
cargo build --release --features c-api --target aarch64-apple-darwin
strip -S -x -o $WORK/libtinyasr.a target/aarch64-apple-darwin/release/libtinyasr.a
mkdir -p $WORK/headers/CTinyASR $MODELS
cp include/tinyasr.h include/tinylid.h $WORK/headers/CTinyASR
print 'module CTinyASR {\n    header "tinyasr.h"\n    header "tinylid.h"\n    export *\n}' > $WORK/headers/CTinyASR/module.modulemap
rm -rf "${HERE:?}/CTinyASR.xcframework"
xcodebuild -create-xcframework -library $WORK/libtinyasr.a -headers $WORK/headers -output $HERE/CTinyASR.xcframework
cp LICENSE $MODELS/LICENSE   # Apache 2.0 asks to pass it on with the models
for f in en-ru-uk.tzf silero_vad.onnx tinylid.bin; do gunzip -c models/$f.gz > $MODELS/$f; done
