#!/usr/bin/env bash
# Build the odi-gpon-cwmp linux/arm64 container image and export a RouterOS-importable
# Docker-archive tarball under ./dist/.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$REPO_DIR"

TAG="v1"
IMAGE_REPO="odi-gpon-cwmp"
OUT_DIR="$REPO_DIR/dist"
RUNTIME="${CONTAINER_RUNTIME:-}"
GPON_TELEMETRY_DIR=""
GPON_TELEMETRY_REPO="https://github.com/marfillaster/gpon-telemetry.git"
GPON_TELEMETRY_REF="main"
UPLOAD_DEST=""

# Pinned OpenWrt 25.12.6 armsr-armv8 rootfs layer
OPENWRT_LAYER="sha256:62acdff424db886448b48b68e40b7f68cc21e816a736049bfcc67aa27b607a7a"

usage() {
  cat <<'EOF'
Usage: ./build.sh [options]

Options:
  --tag <tag>                 Image tag (default: v1)
  --out-dir <dir>             Output directory for the RouterOS .tar (default: ./dist)
  --gpon-telemetry <dir>      Use a local gpon-telemetry checkout instead of cloning from GitHub
  --gpon-telemetry-ref <ref>  Git ref to clone from gpon-telemetry (default: main)
  --upload <host:path>        Optional scp destination after build (e.g. rb5009:usb1-part2/odi-gpon-cwmp-v1.tar)
  --runtime <name>            Container runtime: docker, podman, or container (auto-detected)
  -h, --help                  Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --tag)                TAG="$2"; shift 2 ;;
    --out-dir)            OUT_DIR="$2"; shift 2 ;;
    --gpon-telemetry)     GPON_TELEMETRY_DIR="$2"; shift 2 ;;
    --gpon-telemetry-ref) GPON_TELEMETRY_REF="$2"; shift 2 ;;
    --upload)             UPLOAD_DEST="$2"; shift 2 ;;
    --runtime)            RUNTIME="$2"; shift 2 ;;
    -h|--help)            usage; exit 0 ;;
    *)                    echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

# Auto-detect container runtime
if [ -z "$RUNTIME" ]; then
  for rt in docker podman container; do
    if command -v "$rt" >/dev/null 2>&1; then
      RUNTIME="$rt"
      break
    fi
  done
fi
[ -n "$RUNTIME" ] || { echo "ERROR: no container runtime found (install docker, podman, or Apple container)" >&2; exit 1; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# 1. Fetch and verify the pinned OpenWrt arm64 rootfs layer
mkdir -p base
EXPECTED_HEX="${OPENWRT_LAYER#sha256:}"
if [ ! -f base/rootfs.tar.gz ] || [ "$(sha256_file base/rootfs.tar.gz)" != "$EXPECTED_HEX" ]; then
  echo "==> Fetching OpenWrt armsr-armv8-v25.12.6 rootfs layer"
  TOKEN=$(curl -sf "https://auth.docker.io/token?service=registry.docker.io&scope=repository:openwrt/rootfs:pull" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
  curl -sfL -H "Authorization: Bearer $TOKEN" \
    -o base/rootfs.tar.gz.tmp \
    "https://registry-1.docker.io/v2/openwrt/rootfs/blobs/$OPENWRT_LAYER"
  [ "$(sha256_file base/rootfs.tar.gz.tmp)" = "$EXPECTED_HEX" ] || {
    rm -f base/rootfs.tar.gz.tmp
    echo "ERROR: OpenWrt rootfs layer sha256 mismatch" >&2
    exit 1
  }
  mv base/rootfs.tar.gz.tmp base/rootfs.tar.gz
fi

if [ "$RUNTIME" = "container" ]; then
  container builder status >/dev/null 2>&1 || container builder start
fi

# 2. Cross-build gpontelemetry (linux/arm64) from gpon-telemetry
mkdir -p bin
echo "==> Building gpontelemetry (linux/arm64)"
if [ -n "$GPON_TELEMETRY_DIR" ]; then
  [ -d "$GPON_TELEMETRY_DIR" ] || { echo "ERROR: directory not found: $GPON_TELEMETRY_DIR" >&2; exit 1; }
  GT_ABS="$(cd "$GPON_TELEMETRY_DIR" && pwd)"
  "$RUNTIME" run --rm \
    -v "$GT_ABS:/src" \
    -v "$REPO_DIR/bin:/out" \
    -w /src \
    docker.io/library/golang:1.26-alpine \
    sh -c 'go test ./... && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o /out/gpontelemetry ./cmd/gpontelemetry'
else
  "$RUNTIME" run --rm \
    -v "$REPO_DIR/bin:/out" \
    -e "GT_REPO=$GPON_TELEMETRY_REPO" \
    -e "GT_REF=$GPON_TELEMETRY_REF" \
    docker.io/library/golang:1.26-alpine \
    sh -c 'apk add --no-cache -q git && git clone --depth 1 --branch "$GT_REF" "$GT_REPO" /src && cd /src && go test ./... && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o /out/gpontelemetry ./cmd/gpontelemetry'
fi

# 3. Build linux/arm64 container image and export RouterOS-compatible Docker archive tar
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
OUT_TAR="$OUT_DIR/${IMAGE_REPO}-${TAG}.tar"
IMAGE_REF="${IMAGE_REPO}:${TAG}"

# Provenance for the image labels
REVISION="$(git -C "$REPO_DIR" describe --always --dirty 2>/dev/null || echo unknown)"
if [ -n "$GPON_TELEMETRY_DIR" ]; then
  GT_REVISION="$(git -C "$GPON_TELEMETRY_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
else
  GT_REVISION="$(git ls-remote "$GPON_TELEMETRY_REPO" "refs/heads/$GPON_TELEMETRY_REF" "refs/tags/$GPON_TELEMETRY_REF" 2>/dev/null | head -n 1 | cut -f1)"
  GT_REVISION="${GT_REVISION:-unknown}"
fi

echo "==> Building container image $IMAGE_REF ($RUNTIME; $REVISION, gpon-telemetry ${GT_REVISION:0:12})"
"$RUNTIME" build --platform linux/arm64 -f Containerfile -t "$IMAGE_REF" \
  --build-arg "VERSION=$TAG" --build-arg "REVISION=$REVISION" \
  --build-arg "GPON_TELEMETRY_REVISION=$GT_REVISION" .

echo "==> Exporting RouterOS tar: $OUT_TAR"
case "$RUNTIME" in
  container)
    TMP_OCI="$(mktemp "${TMPDIR:-/tmp}/${IMAGE_REPO}-${TAG}.oci.XXXXXX.tar")"
    trap 'rm -f "$TMP_OCI"' EXIT
    container image save --platform linux/arm64 -o "$TMP_OCI" "$IMAGE_REF"
    python3 scripts/oci-to-docker-archive.py "$TMP_OCI" "$OUT_TAR" "$IMAGE_REF"
    ;;
  docker)
    docker save -o "$OUT_TAR" "$IMAGE_REF"
    ;;
  podman)
    podman save --format docker-archive -o "$OUT_TAR" "$IMAGE_REF"
    ;;
  *)
    echo "ERROR: unsupported runtime: $RUNTIME" >&2
    exit 1
    ;;
esac

ls -lh "$OUT_TAR"
sha256_file "$OUT_TAR" | awk -v f="$(basename "$OUT_TAR")" '{print "sha256: " $1 "  " f}'

if [ -n "$UPLOAD_DEST" ]; then
  echo "==> Uploading to $UPLOAD_DEST"
  scp "$OUT_TAR" "$UPLOAD_DEST"
fi
