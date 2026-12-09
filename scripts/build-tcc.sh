#!/usr/bin/env bash
# Build libtcc (TinyCC, a pinned commit of its `mob` branch) into <dest>/tcc/:
# the C compiler behind `nimteractive` blocks and the built-in config builder
# (src/wkbnimc.nim looks for <editor dir>/tcc/libtcc.{so,dylib,dll}).
#
#   scripts/build-tcc.sh [dest]        # default: the repo root -> ./tcc/
#
# Layout (relocatable: wkbnimc gives tcc its own folder at runtime):
#   Linux / macOS:  tcc/libtcc.so|.dylib  tcc/libtcc1.a  tcc/include/
#   Windows:        tcc/libtcc.dll  tcc/lib/libtcc1.a  tcc/include/ (+ winapi)
#
# TinyCC is LGPL: it ships as its own library beside the editor, never
# linked into it. Needs git, a C compiler and make (MSYS2's gcc on Windows).
set -euo pipefail

TCC_REPO=https://github.com/TinyCC/tinycc.git
TCC_COMMIT=79ba990875c3c316f8cd06672896063e38f40887   # mob, 2026-11-27

here="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "${1:-$here}"
dest="$(cd "${1:-$here}" && pwd)/tcc"
work="$(mktemp -d "${TMPDIR:-/tmp}/wkb-tcc.XXXXXX")"
trap 'rm -rf "$work"' EXIT

echo "TinyCC ${TCC_COMMIT:0:7} -> $dest"
git -C "$work" init -q
git -C "$work" fetch -q --depth 1 "$TCC_REPO" "$TCC_COMMIT"
git -C "$work" checkout -q FETCH_HEAD
rm -rf "$dest"

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    # TinyCC's own Windows build: tcc.exe, libtcc.dll, include/ (C runtime +
    # winapi headers), lib/ (libtcc1.a, import .defs) into the install dir.
    (cd "$work/win32" && cmd.exe //c "build-tcc.bat -c gcc -t x86_64 -i $(cygpath -w "$dest")")
    rm -f "$dest/tcc.exe" "$dest"/*.exe 2>/dev/null || true
    rm -rf "$dest/doc" "$dest/examples" "$dest/libtcc" 2>/dev/null || true
    ;;
  *)
    if [ "$(uname -s)" = Darwin ]; then
      # TinyCC links libtcc.dylib -flat_namespace: inside another program its
      # own globals (`file`, `tok` ...) then bind to same-named symbols of
      # other images, and the first write crashes (SIGBUS in preprocess_start).
      # The default two-level namespace keeps them its own.
      sed -i.orig 's/LDFLAGS += -flat_namespace//' "$work/Makefile"
    fi
    (cd "$work" &&
     ./configure --prefix="$dest" --libdir="$dest" --tccdir="$dest" --disable-static >/dev/null &&
     make -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)" >/dev/null &&
     make install >/dev/null)
    # WKB_TCC_KEEP_BIN=1: keep the tcc executable too (diagnosing tcc itself)
    if [ -z "${WKB_TCC_KEEP_BIN:-}" ]; then rm -rf "$dest/bin"; fi
    rm -rf "$dest/share" "$dest"/*.o
    ;;
esac

cp "$work/COPYING" "$dest/COPYING.tinycc" 2>/dev/null || true
echo "built:"; ls "$dest"
