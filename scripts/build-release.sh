#!/bin/sh
# Builds release/tv-ambilight-linux-x86_64.tar.gz in Docker (Debian 11), so that the
# program runs on any x86_64 Linux with glibc 2.31 or newer and libgmp. Two
# volumes keep later builds incremental.
set -eu
cd "$(dirname "$0")/.."
mkdir -p release
docker run --rm \
  -v "$PWD:/src:ro" -v "$PWD/release:/out" \
  -v tv-ambilight-release-cabal:/cabal -v tv-ambilight-release-build:/build \
  -e CABAL_DIR=/cabal -e OWNER="$(stat -c %u:%g .)" -w /src \
  haskell:9.6.6-slim-bullseye sh -euc '
    [ -d /cabal/packages/hackage.haskell.org ] || (cd / && cabal update)
    options="--builddir=/build -j${JOBS:-3}"
    cabal build exe:tv-ambilight $options
    cp "$(cabal list-bin exe:tv-ambilight $options)" /build/tv-ambilight
    strip /build/tv-ambilight
    /build/tv-ambilight --help > /dev/null
    archive=tv-ambilight-linux-x86_64.tar.gz
    tar -C /build --owner=0 --group=0 -czf "/out/$archive" tv-ambilight
    cd /out && sha256sum "$archive" > "$archive.sha256" && chown "$OWNER" "$archive" "$archive.sha256"'
ls -l release
