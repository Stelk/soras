#!/bin/zsh
# Gets the moonlight-ios source that the iPhone app is built from and applies Soras's changes to it.
#   ./setup.sh [folder]     default: moonlight-ios beside this repository's other sources (ignored by git)
set -e
COMMIT=002c6a0dae293f61edc671cbdb79075ed853cb10
HERE=${0:A:h}; DIR=${1:-$HERE/../../moonlight-ios}
[ -e "$DIR" ] && { echo "$DIR already exists"; exit 1; }
git clone --quiet https://github.com/moonlight-stream/moonlight-ios.git "$DIR"
cd "$DIR"
git -c advice.detachedHead=false checkout --quiet $COMMIT
git submodule update --init --recursive --quiet
git apply "$HERE/moonlight-ios.patch"
[ -n "$SKIP_LIBS" ] || python3 setup-deps.py
echo "ready: $DIR"
