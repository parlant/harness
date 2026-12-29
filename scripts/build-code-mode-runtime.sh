#!/usr/bin/env bash
# Optional runner only; no global installation or core/Hex dependency.
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
: "${CODE_MODE_BUILD_DIR:=$(mktemp -d "${TMPDIR:-/tmp}/hi-code-mode-build.XXXXXX")}"
# Caller should choose a private, agent-owned directory, never a shared cache.
mkdir -p "$CODE_MODE_BUILD_DIR"
BUILD=$(CDPATH= cd -- "$CODE_MODE_BUILD_DIR" && pwd)
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-"$BUILD/target"}
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) SDK=arm64-macos; SDK_SHA=257b6c4cf1fa06006418c59e7c53a5ccf7d7020a8f18698ddef5550c17db3109 ;;
  Darwin-x86_64) SDK=x86_64-macos; SDK_SHA=6499bc021cfe4d9130505ea54e3fa2334c994db8839051fb400eefbbe55f3b52 ;;
  Linux-x86_64) SDK=x86_64-linux; SDK_SHA=92848e3c1e3ba924d88489232ab916af7e7ff143ae9dd5f0e437ee0ba4e88d72 ;;
  Linux-aarch64) SDK=arm64-linux; SDK_SHA=9f80f1cf1a9fcbcd205a9ac1f0a73b3e979b1f21a91838969429a4fd6401c76d ;;
  *) echo "Unsupported build host" >&2; exit 1 ;;
esac
fetch() {
  local url=$1 file=$2 sha=$3 limit=$4
  if [[ ! -f "$file" ]]; then
    curl --fail --location --proto '=https' --proto-redir '=https' \
      --max-time 180 --max-filesize "$limit" "$url" -o "$file.part"
    mv "$file.part" "$file"
  fi
  echo "$sha  $file" | shasum -a 256 -c -
}
fetch "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-35/wasi-sdk-35.0-$SDK.tar.gz" \
  "$BUILD/sdk.tar.gz" "$SDK_SHA" 600000000
fetch "https://bellard.org/quickjs/quickjs-2026-06-04.tar.xz" \
  "$BUILD/quickjs.tar.xz" b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a 4000000
# Re-extract verified sources/toolchain, rather than trusting a mutable prior build.
rm -rf "$BUILD/wasi-sdk-35.0-$SDK" "$BUILD/quickjs-2026-06-04"
tar -xf "$BUILD/sdk.tar.gz" -C "$BUILD"
tar -xf "$BUILD/quickjs.tar.xz" -C "$BUILD"
QJS="$BUILD/quickjs-2026-06-04"
python3 - "$QJS/quickjs.c" "$ROOT/native/code_mode/guest/bootstrap.js" "$BUILD/bootstrap.h" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
old = '#if !defined(__EMSCRIPTEN__)\n#define CONFIG_ATOMICS\n#endif'
assert s.count(old) == 1
p.write_text('#include <malloc.h>\n' + s.replace(old, '/* H: no OS threads or Atomics in this guest. */'))
dtoa = p.with_name('dtoa.c')
s = dtoa.read_text()
assert s.count('#include <setjmp.h>') == 1
assert 'longjmp(' not in s and 'setjmp(' not in s
dtoa.write_text(s.replace('#include <setjmp.h>', '/* H: unused setjmp include removed for WASI. */'))
js = pathlib.Path(sys.argv[2]).read_bytes() + b'\0'
pathlib.Path(sys.argv[3]).write_text('static const unsigned char bootstrap[] = {' + ','.join(map(str, js)) + '};\n')
PY
"$BUILD/wasi-sdk-35.0-$SDK/bin/clang" --target=wasm32-wasip1 -mexec-model=reactor \
  -O2 -fno-strict-aliasing -D_GNU_SOURCE -DCONFIG_VERSION='"2026-06-04"' \
  -I"$QJS" -I"$BUILD" -ffile-prefix-map="$BUILD"=/build \
  "$ROOT/native/code_mode/guest/runner.c" "$QJS/quickjs.c" "$QJS/dtoa.c" \
  "$QJS/libregexp.c" "$QJS/libunicode.c" "$QJS/cutils.c" \
  -Wl,-z,stack-size=1048576 -Wl,--initial-memory=4194304 -Wl,--max-memory=67108864 \
  -Wl,--strip-all -o "$BUILD/quickjs-guest.wasm"
export HI_CODE_MODE_GUEST="$BUILD/quickjs-guest.wasm"
cargo build --locked --release --manifest-path "$ROOT/native/code_mode/Cargo.toml"
shasum -a 256 "$HI_CODE_MODE_GUEST" "$CARGO_TARGET_DIR/release/hi-code-mode"
echo "Built: $CARGO_TARGET_DIR/release/hi-code-mode"
echo "Tests: HI_CODE_MODE_GUEST=$HI_CODE_MODE_GUEST CARGO_TARGET_DIR=$CARGO_TARGET_DIR cargo test --locked --manifest-path $ROOT/native/code_mode/Cargo.toml"
