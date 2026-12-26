#!/usr/bin/env bash
# Builds the FilzaApplySandboxExt dylib (arm64) on Linux with clang + ld64.lld.
# No Xcode, no Theos: only an iOS SDK for the headers.
#
#   SDK=/path/to/iPhoneOS16.5.sdk ./linux-build.sh
#
# Output: build/FilzaApplySandboxExt.dylib
set -euo pipefail

SDK=${SDK:?set SDK to an iPhoneOS SDK}
OUT=${OUT:-build}
OBJ="$OUT/obj"
TRIPLE=${TRIPLE:-arm64-apple-ios15.0}
CC=${CC:-clang}
MIN_OS=15.0

rm -rf "$OUT"
mkdir -p "$OBJ"

INCLUDES=(
  -Ishim -I. -IXPF/src -IXPF/external/ChOma/include
  -Iterminus/krw -Iterminus/kaslr -Iterminus/kpf
  -Iterminus/third_party/libgrabkernel2/include
  -Iterminus/third_party/partial/include
  -Dgrab_kernelcache=terminus_grab_kernelcache
)

BASE_FLAGS=(
  -target "$TRIPLE" -isysroot "$SDK" -O2
  -fblocks -fmodules -fno-strict-aliasing
  -Wno-everything
  "${INCLUDES[@]}"
)

ARC_FILES=(
  terminus_bridge.m
  bundleid.m
  terminus/krw/krw.m
  terminus/krw/krw_api.m
  terminus/krw/transport.m
  terminus/krw/hwx_layout.m
  terminus/krw/target_profile.m
  terminus/krw/libkrw_conformance.m
  terminus/krw/sandbox_token.m
  terminus/third_party/libgrabkernel2/src/appledb.m
  terminus/third_party/libgrabkernel2/src/grabkernel.m
  terminus/third_party/libgrabkernel2/src/utils.m
  terminus/third_party/partial/src/partial.m
)

SOURCES=(
  Tweak.m sandbox_escape.m apfs_own.m bundleid.m
  kexploit/kexploit_opa334.m kexploit/krw.m kexploit/kutils.m kexploit/offsets.m kexploit/vnode.m
  utils/file.c utils/hexdump.c
  kpf/patchfinder.m
  XPF/src/xpf.c XPF/src/common.c XPF/src/decompress.c XPF/src/bad_recovery.c
  XPF/src/non_ppl.c XPF/src/ppl.c
  XPF/external/ChOma/src/arm64.c XPF/external/ChOma/src/Base64.c
  XPF/external/ChOma/src/BufferedStream.c XPF/external/ChOma/src/CodeDirectory.c
  XPF/external/ChOma/src/CSBlob.c XPF/external/ChOma/src/DER.c
  XPF/external/ChOma/src/DyldSharedCache.c XPF/external/ChOma/src/Entitlements.c
  XPF/external/ChOma/src/Fat.c XPF/external/ChOma/src/FileStream.c
  XPF/external/ChOma/src/Host.c XPF/external/ChOma/src/MachO.c
  XPF/external/ChOma/src/MachOLoadCommand.c XPF/external/ChOma/src/MemoryStream.c
  XPF/external/ChOma/src/PatchFinder.c XPF/external/ChOma/src/PatchFinder_arm64.c
  XPF/external/ChOma/src/Util.c
  terminus_bridge.m
  terminus/krw/krw.m terminus/krw/krw_api.m terminus/krw/transport.m
  terminus/krw/hwx_layout.m terminus/krw/target_profile.m
  terminus/krw/libkrw_conformance.m terminus/krw/sandbox_token.m
  terminus/third_party/libgrabkernel2/src/appledb.m
  terminus/third_party/libgrabkernel2/src/grabkernel.m
  terminus/third_party/libgrabkernel2/src/utils.m
  terminus/third_party/partial/src/partial.m
  terminus/kaslr/kaslr_slide.c terminus/kaslr/leak.c
  terminus/kpf/kpf.c
)

is_arc() {
  local f
  for f in "${ARC_FILES[@]}"; do [[ "$1" == "$f" ]] && return 0; done
  return 1
}

objects=()
failed=()
for src in "${SOURCES[@]}"; do
  if [[ ! -f "$src" ]]; then echo "missing source: $src" >&2; failed+=("$src"); continue; fi
  obj="$OBJ/$(echo "$src" | tr '/.' '__').o"
  flags=("${BASE_FLAGS[@]}")
  is_arc "$src" && flags+=(-fobjc-arc)
  echo "CC $src"
  if "$CC" "${flags[@]}" -c "$src" -o "$obj"; then
    objects+=("$obj")
  else
    failed+=("$src")
  fi
done

if (( ${#failed[@]} )); then
  echo "=== COMPILE FAILURES: ${#failed[@]} ==="
  printf 'FAILED %s\n' "${failed[@]}"
  exit 1
fi

HWX=(read read_h12 write_max write_exact6 zero zero_h12 zero_h18)
SECTIONS=()
for t in "${HWX[@]}"; do
  SECTIONS+=("-Wl,-sectcreate,__HWX,__$t,$(pwd)/terminus/resources/${t}_template.hwx")
done

echo "LINK"
"$CC" -target "$TRIPLE" -isysroot "$SDK" -dynamiclib -fuse-ld=lld \
  -Wl,-undefined,dynamic_lookup \
  -Wl,-install_name,@executable_path/Frameworks/FilzaApplySandboxExt.dylib \
  -Wl,-adhoc_codesign \
  -lSystem -lobjc \
  "${SECTIONS[@]}" \
  "${objects[@]}" \
  -o "$OUT/FilzaApplySandboxExt.dylib"

file "$OUT/FilzaApplySandboxExt.dylib"
echo "OK $OUT/FilzaApplySandboxExt.dylib"
