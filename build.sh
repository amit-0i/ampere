#!/usr/bin/env bash
#
# Kernel build script for OnePlus Nord CE3 5G (ziti)
# Thanks to @StratoNeutro and @NoCache-69 for the base script

set -euo pipefail

# -----------------
# CONFIGURATION
# -----------------
readonly KERNEL_SRC="${PWD}"
readonly BUILD_DIR="$(realpath "${KERNEL_SRC}/../build")"
readonly OUTPUT_DIR="${BUILD_DIR}/out"
readonly LOG_DIR="${BUILD_DIR}/logs"
readonly ANYKERNEL_DIR="${BUILD_DIR}/AnyKernel3"

readonly KERNEL_NAME="AmpereKernel"
readonly DEVICE_CODENAME="ziti"
readonly DEFCONFIG="ampere_defconfig"

export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-okkotsu}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-${HOSTNAME}}"
export ARCH="arm64"
export SUBARCH="arm64"
export CLANG_TRIPLE="aarch64-linux-gnu-"
export CROSS_COMPILE="aarch64-linux-gnu-"
export CROSS_COMPILE_ARM32="arm-linux-gnueabi-"
export LLVM=1
export LLVM_IAS=1

START_TIME=$SECONDS
CLEAN_BUILD=false
USE_CCACHE=true
CLEAR_CCACHE=false
TOOLCHAIN_DIR="${TOOLCHAIN_DIR:-}"
CC_BIN="clang"
ZIP_PATH=""

# -----------------
# ARGUMENT PARSING
# -----------------
usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Options:
  --clean                  Perform a clean build (mrproper)
  --toolchain <dir>        Use a prebuilt Clang toolchain directory (must contain bin/clang)
  --no-ccache              Build without ccache
  --clear-ccache           Wipe the ccache cache before building
  -h, --help               Show this help message

Environment:
  TOOLCHAIN_DIR            Prebuilt Clang directory (same as --toolchain)
  CCACHE_DIR               Cache location (default: <build dir>/ccache)
  CCACHE_MAXSIZE           Max cache size (default: 20G)
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --clean)
                CLEAN_BUILD=true
                shift
                ;;
            --toolchain)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "Error: --toolchain requires a directory path" >&2
                    exit 1
                fi
                TOOLCHAIN_DIR="$2"
                shift 2
                ;;
            --toolchain=*)
                TOOLCHAIN_DIR="${1#*=}"
                shift
                ;;
            --no-ccache)
                USE_CCACHE=false
                shift
                ;;
            --clear-ccache)
                CLEAR_CCACHE=true
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                echo "Use --help for usage information" >&2
                exit 1
                ;;
        esac
    done
}

# -----------------
# SETUP HELPERS
# -----------------
setup_logging() {
    mkdir -p "$LOG_DIR"
    local log_file="${LOG_DIR}/build-$(date +%Y%m%d-%H%M%S).log"
    exec > >(tee -a "$log_file") 2>&1
    echo "==> Build log: $log_file"
}

get_kernel_version() {
    local defconfig_path="${KERNEL_SRC}/arch/arm64/configs/${DEFCONFIG}"
    local parsed=""
    if [[ -f "$defconfig_path" ]]; then
        parsed="$(sed -n 's/^CONFIG_LOCALVERSION=".*-\([^-"]*\)"/\1/p' "$defconfig_path" | head -n1)"
    fi
    echo "${KERNEL_VERSION:-${parsed:-dev}}"
}

setup_toolchain() {
    if [[ -n "$TOOLCHAIN_DIR" ]]; then
        TOOLCHAIN_DIR="$(realpath "$TOOLCHAIN_DIR")"
        local tc_bin="${TOOLCHAIN_DIR}/bin"

        if [[ ! -x "${tc_bin}/clang" ]]; then
            echo "✗ Invalid toolchain directory: ${tc_bin}/clang not found or not executable" >&2
            exit 1
        fi

        export PATH="${tc_bin}:${PATH}"
        echo "==> Using prebuilt toolchain: ${TOOLCHAIN_DIR}"
    else
        if ! command -v clang >/dev/null 2>&1; then
            echo "✗ System clang not found in PATH" >&2
            exit 1
        fi
        echo "==> Using system toolchain"
    fi

    echo "    $(clang --version | head -n1)"
}

setup_ccache() {
    if [[ "$USE_CCACHE" != true ]]; then
        echo "==> ccache disabled"
        return
    fi

    if ! command -v ccache >/dev/null 2>&1; then
        echo "==> ccache not found, building without it (install with: sudo pacman -S ccache)"
        USE_CCACHE=false
        return
    fi

    export CCACHE_DIR="${CCACHE_DIR:-${BUILD_DIR}/ccache}"
    export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-20G}"
    export CCACHE_BASEDIR="${KERNEL_SRC}"
    export CCACHE_NOHASHDIR=true
    export CCACHE_COMPILERCHECK=content
    export CCACHE_SLOPPINESS="time_macros,include_file_mtime,include_file_ctime,file_macro,locale"
    mkdir -p "$CCACHE_DIR"

    if [[ "$CLEAR_CCACHE" == true ]]; then
        echo "==> Clearing ccache..."
        ccache --clear
    fi

    ccache --zero-stats >/dev/null
    CC_BIN="ccache clang"
    echo "==> ccache enabled (dir: $CCACHE_DIR, size: $CCACHE_MAXSIZE)"
}

# -----------------
# BUILD & PACKAGE
# -----------------
build_kernel() {
    local make_args=(
        "O=${OUTPUT_DIR}"
        "ARCH=${ARCH}"
        "-j$(nproc --all)"
        "CC=${CC_BIN}"
        "LLVM=1"
        "LLVM_IAS=1"
        "CROSS_COMPILE=${CROSS_COMPILE}"
        "CROSS_COMPILE_ARM32=${CROSS_COMPILE_ARM32}"
        "KCFLAGS=-mtune=cortex-a78"
        "HOSTCFLAGS=-I/usr/include/openssl-1.1"
        "HOSTLDFLAGS=-L/usr/lib/openssl-1.1 -Wl,-rpath,/usr/lib/openssl-1.1"
    )

    if [[ "$CLEAN_BUILD" == true ]]; then
        echo "==> Cleaning build output (mrproper)..."
        make "O=${OUTPUT_DIR}" mrproper
    else
        echo "==> Skipping clean (incremental build)"
    fi

    echo "==> Configuring kernel: $DEFCONFIG"
    make "O=${OUTPUT_DIR}" "ARCH=${ARCH}" "$DEFCONFIG"
    make "O=${OUTPUT_DIR}" "ARCH=${ARCH}" olddefconfig

    echo "==> Starting kernel compilation..."
    make "${make_args[@]}"

    local kernel_img="${OUTPUT_DIR}/arch/arm64/boot/Image"
    if [[ ! -f "$kernel_img" ]]; then
        echo "✗ Kernel Image not found at $kernel_img" >&2
        exit 1
    fi

    local kernel_size_mb
    kernel_size_mb="$(awk -v s="$(stat -c%s "$kernel_img")" 'BEGIN { printf "%.2f", s / 1048576 }')"
    echo "✓ Kernel Image built: ${kernel_size_mb} MB"
}

setup_anykernel() {
    echo "==> Setting up AnyKernel3..."
    if [[ ! -d "$ANYKERNEL_DIR" ]]; then
        git clone --depth 1 https://github.com/ziti-resources/AnyKernel3.git "$ANYKERNEL_DIR"
    fi

    cat > "${ANYKERNEL_DIR}/anykernel.sh" << 'EOF'
# AnyKernel3 Ramdisk Mod Script
# osm0sis @ xda-developers

## AnyKernel setup
properties() { '
kernel.string=AmpereKernel for OnePlus Nord CE3 5G
do.devicecheck=1
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=OP5953L1
device.name2=CPH2569
device.name3=ziti
device.name4=OnePlus Nord CE3 5G
device.name5=
supported.versions=16-17
supported.patchlevels=
'; }

BLOCK=/dev/block/bootdevice/by-name/boot;
IS_SLOT_DEVICE=1;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

. tools/ak3-core.sh;

dump_boot;
write_boot;
EOF
}

package_kernel() {
    local version="$1"
    local kernel_img="${OUTPUT_DIR}/arch/arm64/boot/Image"
    local zip_name="${KERNEL_NAME}-${version}-${DEVICE_CODENAME}-$(date +%Y%m%d-%H%M).zip"

    echo "==> Packaging kernel with AnyKernel3..."
    rm -rf "${ANYKERNEL_DIR}"/*.zip "${ANYKERNEL_DIR}"/Image* "${ANYKERNEL_DIR}"/modules
    cp "$kernel_img" "${ANYKERNEL_DIR}/"

    (
        cd "$ANYKERNEL_DIR"
        zip -r9 "$zip_name" . -x ".git/*" "README.md" "*placeholder"
        mv "$zip_name" "${BUILD_DIR}/"
    )

    ZIP_PATH="${BUILD_DIR}/${zip_name}"
    echo "✓ Flashable zip created: $ZIP_PATH"
}

# -----------------
# MAIN
# -----------------
main() {
    parse_args "$@"
    setup_logging

    local version
    version="$(get_kernel_version)"

    echo "==============================================="
    echo "  ${KERNEL_NAME} (${version}) - OnePlus Nord CE3 5G (${DEVICE_CODENAME})"
    echo "  Defconfig:   ${DEFCONFIG}"
    echo "  Clean Build: ${CLEAN_BUILD}"
    echo "  Toolchain:   ${TOOLCHAIN_DIR:-system}"
    echo "  ccache:      ${USE_CCACHE}"
    echo "==============================================="

    setup_toolchain
    setup_ccache
    build_kernel
    setup_anykernel
    package_kernel "$version"

    if [[ "$USE_CCACHE" == true ]]; then
        echo ""
        echo "============> ccache statistics <=============="
        ccache --show-stats
        echo "==============================================="
    fi

    local elapsed=$((SECONDS - START_TIME))
    echo ""
    echo "==============================================="
    echo "  Build finished successfully!"
    echo "  Kernel Image:  ${OUTPUT_DIR}/arch/arm64/boot/Image"
    echo "  Flashable ZIP: ${ZIP_PATH}"
    echo "  Time taken:    $((elapsed / 60))m $((elapsed % 60))s"
    echo "==============================================="
}

main "$@"
