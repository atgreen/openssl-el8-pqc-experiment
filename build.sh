#!/bin/bash
# Build the PQC openssl SRPM and RPMs from the CentOS Stream 8 sources.
#
#   ./build.sh               SRPM and binary RPMs (runs the full test suite)
#   ./build.sh --srpm-only   SRPM only
#   ./build.sh --nocheck     skip the test suite (%check)
#
# Results go to out/. Needs git, curl, sha256sum/sha512sum and podman or
# docker; rpmbuild runs inside an Enterprise Linux 8 container (container/Containerfile).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=upstream.env
. "$ROOT/upstream.env"

SRPM_ONLY=0
RPMBUILD_OPTS=()
for arg in "$@"; do
    case "$arg" in
        --srpm-only) SRPM_ONLY=1 ;;
        --nocheck) RPMBUILD_OPTS+=(--nocheck) ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

ENGINE=${CONTAINER_ENGINE:-$(command -v podman || command -v docker || true)}
[ -n "$ENGINE" ] || { echo "need podman or docker" >&2; exit 1; }
IMAGE=${BUILDROOT_IMAGE:-openssl-pqc-el8-buildroot}

BUILD=$ROOT/build
SOURCES=$BUILD/SOURCES
OUT=$ROOT/out
rm -rf "$BUILD"
mkdir -p "$BUILD" "$OUT"

echo "==> CentOS Stream dist-git $CENTOS_BRANCH @ $CENTOS_COMMIT"
git clone -q --branch "$CENTOS_BRANCH" "$CENTOS_GIT" "$SOURCES"
git -C "$SOURCES" -c advice.detachedHead=false checkout -q "$CENTOS_COMMIT"

echo "==> lookaside sources"
# Lines look like: SHA512 (openssl-1.1.1k-hobbled.tar.xz) = <hash>
while read -r algo file _ hash; do
    file=${file#(}; file=${file%)}
    algo=$(tr 'A-Z' 'a-z' <<<"$algo")
    curl -fsSL -o "$SOURCES/$file" "$CENTOS_LOOKASIDE/$file/$algo/$hash/$file"
    echo "$hash  $SOURCES/$file" | "${algo}sum" -c --quiet
done < "$SOURCES/sources"

echo "==> mlkem-native $MLKEM_VERSION"
curl -fsSL -o "$SOURCES/mlkem-native-$MLKEM_VERSION.tar.gz" "$MLKEM_URL"
echo "$MLKEM_SHA256  $SOURCES/mlkem-native-$MLKEM_VERSION.tar.gz" | sha256sum -c --quiet

echo "==> applying PQC patches"
patch -s -d "$SOURCES" -p1 < "$ROOT/patches/openssl.spec.patch"
cp "$ROOT/patches/openssl-1.1.1-pqc-hybrid-mlkem.patch" "$SOURCES/"

if ! "$ENGINE" image exists "$IMAGE" 2>/dev/null \
        && ! "$ENGINE" image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "==> building buildroot image $IMAGE"
    "$ENGINE" build -t "$IMAGE" "$ROOT/container"
fi

in_buildroot() {
    "$ENGINE" run --rm -v "$BUILD":/build:Z -v "$OUT":/out:Z "$IMAGE" bash -euc "$1"
}

DEFINES="--define '_topdir /build' --define '_sourcedir /build/SOURCES' --define 'dist $DIST'"

echo "==> rpmbuild -bs"
in_buildroot "rpmbuild -bs $DEFINES /build/SOURCES/openssl.spec >/dev/null \
              && cp /build/SRPMS/*.src.rpm /out/"
SRPM=$(basename "$(ls "$BUILD"/SRPMS/*.src.rpm)")
echo "    out/$SRPM"
[ "$SRPM_ONLY" = 1 ] && exit 0

echo "==> rpmbuild --rebuild (log: out/rpmbuild.log)"
in_buildroot "rpmbuild --rebuild $DEFINES ${RPMBUILD_OPTS[*]:-} /out/$SRPM \
              > /out/rpmbuild.log 2>&1 \
              || { tail -50 /out/rpmbuild.log; exit 1; }
              cp /build/RPMS/*/*.rpm /out/"
ls "$OUT"/*.rpm
