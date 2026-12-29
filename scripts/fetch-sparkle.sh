#!/bin/sh
# Fetch the checksum-pinned Sparkle archive; never reuse an extracted cache.
# Usage: scripts/fetch-sparkle.sh [output-dir]
# Without output-dir, prints a fresh private Sparkle.framework path. The caller
# owns its parent temporary directory and must remove it when finished.
# H_SPARKLE_CACHE_DIR caches only the archive (default: temporary system cache).
# H_SPARKLE_FRAMEWORK is a development-only override, forbidden in production
# (H_REQUIRE_PRODUCTION=1 or a non-ad-hoc APPLE_CODESIGN_IDENTITY).
set -eu

SPARKLE_VERSION="2.10.1"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"

work=
cache_tmp=
keep_work=0
cleanup() {
  [ -z "$cache_tmp" ] || rm -f -- "$cache_tmp"
  if [ "$keep_work" != 1 ] && [ -n "$work" ]; then
    rm -rf -- "$work"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -n "${H_SPARKLE_FRAMEWORK:-}" ]; then
  if [ "${H_REQUIRE_PRODUCTION:-0}" = 1 ] ||
     { [ -n "${APPLE_CODESIGN_IDENTITY:-}" ] && [ "$APPLE_CODESIGN_IDENTITY" != - ]; }; then
    echo 'H_SPARKLE_FRAMEWORK is forbidden for production packaging; use the pinned archive.' >&2
    exit 1
  fi
  if [ ! -d "$H_SPARKLE_FRAMEWORK" ]; then
    echo "H_SPARKLE_FRAMEWORK does not exist: $H_SPARKLE_FRAMEWORK" >&2
    exit 1
  fi
  src_fw=$(CDPATH= cd -- "$H_SPARKLE_FRAMEWORK" && pwd -P)
else
  case "$(uname -s)" in
    Darwin) default_cache="/private/tmp/h-sparkle-cache" ;;
    *) default_cache="${TMPDIR:-/tmp}/h-sparkle-cache" ;;
  esac
  cache_dir="${H_SPARKLE_CACHE_DIR:-$default_cache}"
  mkdir -p "$cache_dir"
  tarball="$cache_dir/Sparkle-${SPARKLE_VERSION}.tar.xz"
  work=$(mktemp -d "${TMPDIR:-/tmp}/h-sparkle.XXXXXX")
  private_tar="$work/archive.tar.xz"

  verify_sha256() {
    actual=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1")
    [ "$actual" = "$SPARKLE_SHA256" ]
  }

  # Verify the private snapshot that will actually be extracted, not a mutable
  # shared cache pathname. A poisoned/stale extracted cache is never consulted.
  if [ -f "$tarball" ]; then
    cp "$tarball" "$private_tar"
  fi
  if [ ! -f "$private_tar" ] || ! verify_sha256 "$private_tar"; then
    echo "Downloading Sparkle ${SPARKLE_VERSION}..." >&2
    curl --fail --silent --show-error --location --retry 3 --output "$private_tar" "$SPARKLE_URL"
    if ! verify_sha256 "$private_tar"; then
      echo "SHA-256 mismatch for Sparkle-${SPARKLE_VERSION}.tar.xz" >&2
      exit 1
    fi
    cache_tmp=$(mktemp "$cache_dir/.Sparkle-archive.XXXXXX")
    cp "$private_tar" "$cache_tmp"
    mv -f "$cache_tmp" "$tarball"
    cache_tmp=
  fi
  tar -xf "$private_tar" -C "$work" Sparkle.framework
  rm -f "$private_tar"
  src_fw="$work/Sparkle.framework"
  if [ ! -d "$src_fw" ]; then
    echo 'Pinned Sparkle archive is missing Sparkle.framework' >&2
    exit 1
  fi
fi

if [ "$#" -ge 1 ]; then
  dest_dir="$1"
  mkdir -p "$dest_dir"
  rm -rf "$dest_dir/Sparkle.framework"
  # Preserve framework symlinks intact.
  if [ -x /usr/bin/ditto ]; then
    /usr/bin/ditto "$src_fw" "$dest_dir/Sparkle.framework"
  else
    cp -a "$src_fw" "$dest_dir/Sparkle.framework"
  fi
  echo "$(CDPATH= cd -- "$dest_dir" && pwd -P)/Sparkle.framework"
else
  echo "$src_fw"
  # Do not delete the path just returned to the caller.
  keep_work=1
fi
