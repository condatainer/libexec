# Shared helpers. Sourced by the other scripts.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
. "$ROOT/versions.env"
WORK=${WORK:-$ROOT/work}
DL=$WORK/dl SRC=$WORK/src OUT=$WORK/out
JOBS=${JOBS:-$(nproc)}

# ARCH names the archive (x86_64, aarch64). GOARCH names the Go download (amd64, arm64).
ARCH=$(uname -m)
case "$ARCH" in
  x86_64)  GOARCH=amd64 ;;
  aarch64) GOARCH=arm64 ;;
  *) echo "unsupported architecture: $ARCH" >&2; exit 1 ;;
esac
mkdir -p "$DL" "$SRC" "$OUT"

fetch() {   # fetch <file> <url> <sha256>
  local file=$1 url=$2 want=$3
  [ -f "$DL/$file" ] || curl -fsSL -o "$DL/$file" "$url"
  local got; got=$(sha256sum "$DL/$file" | cut -d' ' -f1)
  [ "$got" = "$want" ] || { echo "sha256 mismatch for $file: $got" >&2; exit 1; }
}

# spec_version <name>: the version Apptainer's spec pins for a helper (squashfuse, e2fsprogs, ...).
spec_version() {
  sed -n "s/^%global ${1}_version //p" "$SRC/apptainer-$APPTAINER_VERSION/dist/rpm/apptainer.spec.in" | head -1
}

# The libraries the tools link, and coreutils for stdbuf. Each has <NAME>_VERSION and <NAME>_SHA256 in versions.env.
LIBS="zlib xz lz4 zstd lzo libseccomp coreutils"
lib_version() { local v=${1^^}_VERSION; echo "${!v}"; }
lib_sha256()  { local v=${1^^}_SHA256;  echo "${!v}"; }
lib_url() {   # lib_url <name> <version>
  case $1 in
    zlib)       echo "https://github.com/madler/zlib/releases/download/v$2/zlib-$2.tar.gz" ;;
    xz)         echo "https://github.com/tukaani-project/xz/releases/download/v$2/xz-$2.tar.gz" ;;
    lz4)        echo "https://github.com/lz4/lz4/releases/download/v$2/lz4-$2.tar.gz" ;;
    zstd)       echo "https://github.com/facebook/zstd/releases/download/v$2/zstd-$2.tar.gz" ;;
    lzo)        echo "https://www.oberhumer.com/opensource/lzo/download/lzo-$2.tar.gz" ;;
    libseccomp) echo "https://github.com/seccomp/libseccomp/releases/download/v$2/libseccomp-$2.tar.gz" ;;
    coreutils)  echo "https://ftp.gnu.org/gnu/coreutils/coreutils-$2.tar.xz" ;;
    *) echo "unknown library $1" >&2; return 1 ;;
  esac
}
