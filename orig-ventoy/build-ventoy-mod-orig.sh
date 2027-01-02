#!/usr/bin/env bash
# Rebuild ventoy.mod from src/*.c (original line) for all platforms
# shipped by ../build.sh, without a full GRUB bootstrap.
#
# Why: grubfm patches (ventoy_unix.c vlnk hint, ventoy_boot.c Legacy
# BIOS ipxe.krn chain, ...) are not in any stock ventoy.mod. The
# prebuilt copies in mods/<platform>/ and ../grub/<platform>/ are what
# build.sh/CI ship; rerun this script after touching src/ and commit
# the refreshed .mod files (build.sh hard-gates on the Legacy string).
#
# Needs GRUB headers: set GRUB_SRC to a GRUB 2.11-ish source tree
# (only include/ + grub-core/map/include are used), or place one at
# ../grub-src or ../../../grub-src (grub2-batocera workspace layout).
# Compilers: gcc -m32 (or clang shim, see plus CI), gcc -m64,
# aarch64-linux-gnu-gcc for arm64-efi.
#
# Usage: ./build-ventoy-mod-orig.sh [platform ...]
#   platforms: i386-pc i386-multiboot i386-efi x86_64-efi arm64-efi
# Output: mods/<platform>/ventoy.mod (copy to ../grub/<platform>/ too)
set -euo pipefail
cd "$(dirname "$0")"
SRC=${GRUB_SRC:-}
if [ -z "$SRC" ]; then
  for cand in ../grub-src ../../../grub-src; do
    if [ -d "$cand/include/grub" ]; then SRC=$cand; break; fi
  done
fi
if [ -z "$SRC" ] || [ ! -d "$SRC/include/grub" ]; then
  echo "GRUB headers not found: set GRUB_SRC=/path/to/grub-src" >&2
  exit 1
fi
echo "GRUB headers: $SRC"
OUT=mods
WORK=build
mkdir -p "$OUT"

# module sources, same list as grub-core/Makefile.core.def (ventoy)
SRCS="ventoy ventoy_boot ventoy_cmd ventoy_compat ventoy_json ventoy_plugin
ventoy_browser ventoy_vhd ventoy_miniz ventoy_linux ventoy_linux_opts
ventoy_unix ventoy_windows ventoy_wimpatch ventoy_huffman ventoy_lzx
ventoy_xpress ventoy_wim ventoy_wimtools ventoy_orig_shim"

build_one() { # $1 platform, $2 cpu, $3 machine-dir, $4 cc, $5 extra cflags, $6 sizeof ptr/long
  local plat=$1 cpu=$2 mach=$3 cc=$4 extra=$5 sz=$6
  echo "== ventoy.mod $plat (cc=$cc)"
  local w=$WORK/$plat
  rm -rf "$w"; mkdir -p "$w/include/grub" "$OUT/$plat"
  ln -sfn "$(cd "$SRC/include/grub/$cpu" && pwd)" "$w/include/grub/cpu"
  ln -sfn "$(cd "$SRC/include/grub/$mach" && pwd)" "$w/include/grub/machine"
  # minimal config.h: only what target headers consult
  cat > "$w/config.h" <<EOF
#define PACKAGE "grub"
#define VERSION "2.11"
#define PACKAGE_STRING "GRUB 2.11"
#define PACKAGE_VERSION "2.11"
#define PACKAGE_NAME "GRUB"
#define GRUB_TARGET_CPU "$cpu"
#define GRUB_PLATFORM "${plat##*-}"
#define GRUB_TARGET_SIZEOF_VOID_P $sz
#define GRUB_TARGET_SIZEOF_LONG $sz
#define HAVE_ASM_USCORE 0
#define GCRYPT_NO_DEPRECATED 1
#define DISK_CACHE_STATS 0
#define BOOT_TIME_STATS 0
#define QUIET_BOOT 1
#define RE_ENABLE_I18N 1
#define _GNU_SOURCE 1
#define GRUB_STACK_PROTECTOR_INIT
#define grub_guid_t grub_efi_guid_t
EOF
  case "$cpu" in
    x86_64) echo '#define __grub_efi_api __attribute__((ms_abi))' >> "$w/config.h" ;;
    i386)   echo '#define __grub_efi_api __attribute__((regparm(0)))' >> "$w/config.h" ;;
    *)      echo '#define __grub_efi_api' >> "$w/config.h" ;;
  esac
  local machine_macro
  case "$plat" in
    i386-pc)        machine_macro="-DGRUB_MACHINE_PCBIOS=1 -DGRUB_MACHINE=I386_PC" ;;
    i386-multiboot) machine_macro="-DGRUB_MACHINE_MULTIBOOT=1 -DGRUB_MACHINE=I386_MULTIBOOT" ;;
    *-efi)          machine_macro="-DGRUB_MACHINE_EFI=1 -DGRUB_MACHINE=$(echo "$plat" | tr 'a-z-' 'A-Z_')" ;;
  esac
  # compiler builtin headers (stddef/stdbool); relocated cross-gcc
  # (dpkg-deb -x) reports the system path, fall back to searching near cc
  local cc_inc
  cc_inc=$($cc -print-file-name=include)
  if [ ! -f "$cc_inc/stdbool.h" ]; then
    local cc_bin; cc_bin=$(command -v ${cc%% *} || echo ${cc%% *})
    cc_inc=$(dirname "$(find "$(dirname "$cc_bin")/.." -name stdbool.h -path '*include*' 2>/dev/null | head -1)")
    # last resort: host gcc builtin headers (stddef/stdbool/stdarg are
    # driven by target predefined macros, arch-independent enough here)
    [ -f "$cc_inc/stdbool.h" ] || cc_inc=$(gcc -print-file-name=include)
  fi
  local objs=""
  for s in $SRCS; do
    $cc -c -Os -ffreestanding -fno-stack-protector -fno-builtin \
      -fno-asynchronous-unwind-tables -fno-unwind-tables \
      -nostdinc -isystem "$cc_inc" \
      -Wall -Wno-unused-parameter -Wno-sign-compare \
      -Wno-strict-aliasing -fshort-wchar \
      $extra $machine_macro -DGRUB_FILE="\"ventoy/$s.c\"" \
      -I"$w" -I"$w/include" -I"include" -I"$SRC/include" \
      -I"$SRC/grub-core/map/include" -I"src" \
      "src/$s.c" -o "$w/$s.o"
    objs="$objs $w/$s.o"
  done
  # link relocatable, then stamp .modname/.moddeps like genmoddep would.
  # moddeps copied verbatim from the stock Aromatic module of this platform.
  local stock="${VENTOY_STOCK_DIR:-../grub}/$plat/ventoy.mod"
  local ld_emul objcopy_bin ld_bin=ld
  case "$plat" in
    i386-*)   ld_emul=elf_i386;    objcopy_bin=objcopy ;;
    x86_64-*) ld_emul=elf_x86_64;  objcopy_bin=objcopy ;;
    arm64-*)  ld_emul=aarch64elf;  objcopy_bin=${AARCH64_OBJCOPY:-aarch64-linux-gnu-objcopy}; ld_bin=${AARCH64_LD:-aarch64-linux-gnu-ld} ;;
  esac
  "$ld_bin" -m "$ld_emul" -r $objs -o "$w/ventoy.mod"
  printf 'ventoy\0' > "$w/modname"
  # extract .moddeps section bytes from stock module
  objcopy --dump-section .moddeps="$w/moddeps" "$stock" 2>/dev/null || \
    $objcopy_bin --dump-section .moddeps="$w/moddeps" "$stock"
  if [ "$plat" = "i386-multiboot" ]; then
    tr '\0' '\n' < "$w/moddeps" | grep -vx -e font -e video | tr '\n' '\0' > "$w/moddeps.tmp" && mv "$w/moddeps.tmp" "$w/moddeps"
  fi
  $objcopy_bin --add-section .modname="$w/modname" \
               --add-section .moddeps="$w/moddeps" \
               "$w/ventoy.mod" "$OUT/$plat/ventoy.mod"
  echo "   -> $OUT/$plat/ventoy.mod ($(stat -c%s "$OUT/$plat/ventoy.mod") bytes, stock $(stat -c%s "$stock"))"
}

plats=${*:-"i386-pc i386-multiboot i386-efi x86_64-efi arm64-efi"}
for p in $plats; do
  case "$p" in
    i386-pc)        build_one i386-pc        i386   i386/pc        "gcc -m32" "-m32 -march=i386 -fno-pic -fno-pie -mrtd -mregparm=3" 4 ;;
    i386-multiboot) build_one i386-multiboot i386   i386/multiboot "gcc -m32" "-m32 -march=i386 -fno-pic -fno-pie -mrtd -mregparm=3 -DVENTOY_ORIG_STUB_VIDEO" 4 ;;
    i386-efi)       build_one i386-efi       i386   i386/efi       "gcc -m32" "-m32 -march=i386 -fno-pic -fno-pie" 4 ;;
    x86_64-efi)     build_one x86_64-efi     x86_64 x86_64/efi     "gcc -m64" "-m64 -mno-red-zone -mcmodel=large -fno-pic -fno-pie" 8 ;;
    arm64-efi)      build_one arm64-efi      arm64  arm64/efi      "${AARCH64_CC:-aarch64-linux-gnu-gcc}" "-mgeneral-regs-only -fno-pic -fno-pie -mcmodel=large" 8 ;;
    *) echo "unknown platform $p" >&2; exit 1 ;;
  esac
done
echo "done: $OUT"
