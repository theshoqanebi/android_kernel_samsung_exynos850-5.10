#!/usr/bin/env bash
# Galaxy M12 (SM-M127F, Exynos 850) 5.10 kernel build script
# Usage: ./build.sh [--clean] [--no-zip] [--config-only] [--aosp]
#
# Builds Image, the s5e3830 base DTB and the M12 dtbo.img with clang (LLVM=1,
# LLD and the integrated assembler are required by this tree), then packages
# them with AnyKernel3. The M12 bootloader only boots header v2 boot images
# and the base DTB lives inside boot.img, so the zip carries:
#   Image     kernel
#   dtb       1-entry dtbo-table container holding s5e3830.dtb (stock layout)
#   dtbo.img  M12 board overlays (flashed to the dtbo partition)
# A repacked boot image needs an unlocked bootloader and a disabled vbmeta.
#
# Every setting below can be overridden from the environment.

set -euo pipefail

# ----------------------------- Settings ----------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="${PROJECT_DIR:-$HOME/kernel_project}"
KERNEL_DIR="${KERNEL_DIR:-$SCRIPT_DIR}"
CLANG_DIR="${CLANG_DIR:-$PROJECT_DIR/tools/clang-r547379}"
ANYKERNEL_DIR="${ANYKERNEL_DIR:-$PROJECT_DIR/AnyKernel3}"
DEFCONFIG="${DEFCONFIG:-exynos850-m12nsxx_defconfig}"
OUT_DIR="${OUT_DIR:-out}"
ZIP_DIR="${ZIP_DIR:-$PROJECT_DIR/kernel_outputs}"
JOBS="${JOBS:-$(nproc)}"
# -------------------------------------------------------------------------

CLEAN=0; MAKE_ZIP=1; CONFIG_ONLY=0; AOSP=0
for arg in "$@"; do
    case "$arg" in
        --clean)       CLEAN=1 ;;
        --no-zip)      MAKE_ZIP=0 ;;
        --config-only) CONFIG_ONLY=1 ;;
        --aosp)        AOSP=1 ;;
        -h|--help)
            echo "Usage: $0 [--clean] [--no-zip] [--config-only] [--aosp]"
            echo "  --clean        delete $OUT_DIR/ and do a full rebuild"
            echo "  --no-zip       build only, skip AnyKernel3 packaging"
            echo "  --config-only  only generate .config, then stop"
            echo "  --aosp         package the AOSP/TWRP dtbo (touch works after screen off/on"
            echo "                 without Samsung's sysinput service); default is the stock dtbo"
            exit 0 ;;
        *) echo "Unknown option: $arg"; exit 1 ;;
    esac
done

die() { echo -e "\n[ERROR] $*" >&2; exit 1; }
info() { echo -e "\n==> $*"; }

VARIANT=stock; [ "$AOSP" -eq 1 ] && VARIANT=aosp

# ----------------------------- Checks ------------------------------------
[ -d "$KERNEL_DIR" ]                    || die "Kernel dir not found: $KERNEL_DIR"
[ -f "$KERNEL_DIR/arch/arm64/configs/$DEFCONFIG" ] \
                                        || die "Defconfig not found: $DEFCONFIG"
for t in clang ld.lld llvm-ar; do
    [ -x "$CLANG_DIR/bin/$t" ]          || die "$t not found in $CLANG_DIR/bin"
done
command -v python3 >/dev/null           || die "python3 is required (mkdtboimg.py)"
if [ "$MAKE_ZIP" -eq 1 ] && [ "$CONFIG_ONLY" -eq 0 ]; then
    command -v zip >/dev/null           || die "zip is not installed (sudo apt install zip), or use --no-zip"
    [ -f "$ANYKERNEL_DIR/anykernel.sh" ] || die "anykernel.sh missing in $ANYKERNEL_DIR"
    # The upstream AnyKernel3 example targets another phone; refuse to package
    # with it, a wrong script would patch or flash the wrong partitions.
    grep -Eq '^device\.name[0-9]+=(m12|m12nsxx)$' "$ANYKERNEL_DIR/anykernel.sh" \
        || die "$ANYKERNEL_DIR/anykernel.sh is not set up for the M12 (device.nameN=m12 missing)"
fi

cd "$KERNEL_DIR"

# ----------------------------- Environment -------------------------------
export PATH="$CLANG_DIR/bin:$PATH"
export ARCH=arm64
export SUBARCH=arm64
# Shown in /proc/version on the phone; keep personal details out by default
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-builder}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-localhost}"
MAKE_ARGS=(O="$OUT_DIR" ARCH=arm64 LLVM=1 LLVM_IAS=1)

# ----------------------------- Build -------------------------------------
if [ "$CLEAN" -eq 1 ]; then
    info "Cleaning $OUT_DIR/"
    rm -rf "$OUT_DIR"
fi

START=$(date +%s)

info "Generating config: $DEFCONFIG"
make "${MAKE_ARGS[@]}" "$DEFCONFIG" || die "defconfig failed"

if [ "$CONFIG_ONLY" -eq 1 ]; then
    info "Config written to $OUT_DIR/.config. Stopping (--config-only)."
    exit 0
fi

info "Building Image, dtbs and dtbo.img with $JOBS jobs (log: $OUT_DIR/build.log)"
set +e
make "${MAKE_ARGS[@]}" -j"$JOBS" Image dtbs dtbo.img 2>&1 | tee "$OUT_DIR/build.log"
rc=${PIPESTATUS[0]}
set -e
[ "$rc" -eq 0 ] || die "Build failed. Check: tail -n 30 $OUT_DIR/build.log"

BOOT="$OUT_DIR/arch/arm64/boot"
IMAGE="$BOOT/Image"
BASE_DTB="$BOOT/dts/exynos/s5e3830.dtb"
for f in "$IMAGE" "$BASE_DTB" "$BOOT/dtbo.img"; do
    [ -f "$f" ] || die "Build finished but $f is missing"
done

# Base DTB in the stock boot.img layout: dtbo-table container, page 2048
python3 scripts/mkdtboimg.py create "$BOOT/dtb_container.img" --page_size=2048 "$BASE_DTB" \
    || die "mkdtboimg (dtb container) failed"

# make dtbo.img uses CONFIG_BUILD_ARM64_DTBO_CFG (m12.cfg, stock overlays)
DTBO="$BOOT/dtbo.img"
if [ "$AOSP" -eq 1 ]; then
    python3 scripts/mkdtboimg.py cfg_create "$BOOT/dtbo_aosp.img" \
        arch/arm64/configs/dtbo/m12_aosp.cfg --dtb-dir "$BOOT/dts" \
        || die "mkdtboimg (AOSP dtbo) failed"
    DTBO="$BOOT/dtbo_aosp.img"
fi

END=$(date +%s)
info "Build OK in $((END - START))s"
ls -lh "$IMAGE" "$BOOT/dtb_container.img" "$DTBO"
echo
echo "Kernel version string:"
strings "$IMAGE" | grep -m1 "Linux version" || true

# ----------------------------- Package -----------------------------------
if [ "$MAKE_ZIP" -eq 1 ]; then
    info "Packaging with AnyKernel3 ($VARIANT dtbo)"
    mkdir -p "$ZIP_DIR"
    ZIP_OUT="$ZIP_DIR/m12-5.10-$VARIANT-$(date +%Y%m%d-%H%M).zip"

    # Stage a copy so the AnyKernel3 checkout stays clean and no file left
    # over from an earlier build can end up in the zip
    STAGE="$(mktemp -d "$OUT_DIR/ak3.XXXX")"
    trap 'rm -rf "$STAGE"' EXIT
    cp -r "$ANYKERNEL_DIR/." "$STAGE/"
    rm -rf "$STAGE/.git" "$STAGE/.github"
    cp "$IMAGE" "$STAGE/Image"
    cp "$BOOT/dtb_container.img" "$STAGE/dtb"
    cp "$DTBO" "$STAGE/dtbo.img"

    rm -f "$ZIP_OUT"
    (cd "$STAGE" && zip -r9 "$ZIP_OUT" . -x "README.md" "*placeholder" >/dev/null) \
        || die "zip failed"

    info "Zip created: $ZIP_OUT"
    ls -lh "$ZIP_OUT"
    unzip -l "$ZIP_OUT" | grep -E " (Image|dtb|dtbo\.img|anykernel\.sh)$" || true
    echo
    (cd "$STAGE" && sha256sum Image dtb dtbo.img)
    echo
    echo "NOT boot-tested. Needs an unlocked bootloader and a disabled vbmeta."
    echo "Flash from TWRP (Install zip, or adb sideload in TWRP's sideload mode)."
    echo "Restore: super_power/stock_restore/AP_stock_restore.tar.md5 with Odin."
fi
