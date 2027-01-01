#!/usr/bin/env bash
# Build wimlib from its release source for the oldest macOS that the app supports.
# Homebrew builds wimlib for the macOS version of the build Mac, so its binary can fail on an
# older Mac. This uses the same options as Homebrew and needs no other library.
set -euo pipefail
PREFIX="${1:?usage: build-wimlib.sh <install prefix>}"
VERSION="1.14.5"
SHA256="84221a3abd5b91228f15f8e6065c335a336237b5738197b75bf419eea561a194"
export MACOSX_DEPLOYMENT_TARGET="13.0"   # Keep equal to deploymentTarget in project.yml.

mkdir -p "$PREFIX"
PREFIX="$(cd "$PREFIX" && pwd -P)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/wimlib.tar.gz" "https://wimlib.net/downloads/wimlib-$VERSION.tar.gz"
echo "$SHA256  $WORK/wimlib.tar.gz" | shasum -a 256 -c -
tar -xzf "$WORK/wimlib.tar.gz" -C "$WORK"
cd "$WORK/wimlib-$VERSION"
# The last flag stops the build if the code uses a function that the oldest macOS does not have.
./configure --prefix="$PREFIX" --disable-static --without-fuse --without-ntfs-3g \
    CC="clang -arch arm64" CFLAGS="-O2 -Werror=unguarded-availability-new"
make -j"$(sysctl -n hw.ncpu)"
make install
cp COPYING COPYING.GPLv3 COPYING.LGPL "$PREFIX/"
echo "built wimlib $VERSION in $PREFIX"
