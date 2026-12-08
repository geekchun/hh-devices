#!/bin/bash
# ============================================================================
# scripts/build/kernel.sh —— 交叉编译 kernel
#
# 两个阶段:
#   1) 编译:  产生 zImage / dtbs / modules 到 out/<device>/kernel
#   2) 安装:  加 --install-only 时只把 modules/headers 装进已建好的 rootfs
#             （供 build.sh 在 rootfs 构建完成后调用）
# ============================================================================

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/common.sh
. "$_LIB_DIR/common.sh"
# shellcheck source=../lib/versions.sh
. "$_LIB_DIR/versions.sh"

DEVICE=""
VERSION=""
REPO="$KERNEL_REPO"
DEFCONFIG=""
SRC_OPT=""
OUT_OPT=""
OBJ_OPT=""
DTB_OPT=""
ROOTFS=""
INSTALL_MODULES=1
INSTALL_ONLY=0
CLEAN=0

usage() {
    cat <<'EOF'
Usage: kernel.sh --device NAME --version VERSION [options]

  --device NAME      board name (a directory under devices/)
  --version V        kernel version as in the branch name, e.g. v6.0
  --repo URL         kernel git repository (default: KERNEL_REPO from config)
  --defconfig NAME   override the defconfig name (default: <device>_defconfig)
  --src DIR          source tree location (default: src/kernel-<device>-<version>)
  --out DIR          output directory (default: out/<device>/kernel)
  --obj DIR          out-of-tree build dir (default: out/<device>/obj/kernel)
  --dtb NAME         override the device tree (default: auto-detect by the device
                     name in arch/arm/boot/dts, else the only dtb built)
  --rootfs DIR       install modules and kernel headers into this rootfs
  --install-only     skip build, only install modules/headers into --rootfs
  --jobs N           parallel build jobs
  --no-modules       do not install modules into --rootfs
  --clean            remove the existing source tree first
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --device)       DEVICE="${2:?}"; shift 2 ;;
        --version)      VERSION="${2:?}"; shift 2 ;;
        --repo)         REPO="${2:?}"; shift 2 ;;
        --defconfig)    DEFCONFIG="${2:?}"; shift 2 ;;
        --src)          SRC_OPT="${2:?}"; shift 2 ;;
        --out)          OUT_OPT="${2:?}"; shift 2 ;;
        --obj)          OBJ_OPT="${2:?}"; shift 2 ;;
        --dtb)          DTB_OPT="${2:?}"; shift 2 ;;
        --rootfs)       ROOTFS="${2:?}"; shift 2 ;;
        --install-only) INSTALL_ONLY=1; shift ;;
        --jobs)         JOBS="${2:?}"; shift 2 ;;
        --no-modules)   INSTALL_MODULES=0; shift ;;
        --clean)        CLEAN=1; shift ;;
        -h|--help)      usage ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

[ -n "$DEVICE" ]  || die "missing --device"
[ -n "$VERSION" ] || die "missing --version"
device_exists "$DEVICE" || die "board not found: $DEVICES_DIR/$DEVICE"
load_board_conf "$DEVICE"

BRANCH="${DEVICE}-${VERSION}"
SRC="${SRC_OPT:-$SRC_DIR/kernel-${DEVICE}-${VERSION}}"
OUT="${OUT_OPT:-$(kernel_out_dir "$DEVICE")}"
OBJ="${OBJ_OPT:-$(kernel_obj_dir "$DEVICE")}"
DEFCONFIG="${DEFCONFIG:-${KERNEL_DEFCONFIG:-$(defconfig_name "$DEVICE")}}"

# 内核镜像名随架构变化：arm32 用 zImage，arm64 等用 Image
case "$ARCH" in
    arm) KERNEL_IMAGE="zImage" ;;
    *)   KERNEL_IMAGE="Image"  ;;
esac

# ----------------------------------------------------------------- 安装模块/头文件
install_modules_headers() {
    [ "$INSTALL_MODULES" = 1 ] || { log_info "module installation skipped (--no-modules)"; return 0; }
    [ -n "$ROOTFS" ] || return 0
    [ -d "$ROOTFS" ] || die "rootfs directory not found: $ROOTFS"

    log_info "installing kernel modules into $ROOTFS/lib/modules"
    run_root make -C "$SRC" O="$OBJ" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" \
        INSTALL_MOD_PATH="$ROOTFS" modules_install

    log_info "installing kernel headers into $ROOTFS/usr/include"
    run_root make -C "$SRC" O="$OBJ" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" \
        INSTALL_HDR_PATH="$ROOTFS/usr" headers_install
}

# ----------------------------------------------------------------- 安装模式
if [ "$INSTALL_ONLY" = 1 ]; then
    log_info "kernel mode     : install-only"
    log_info "source tree     : $SRC"
    log_info "modules install : $ROOTFS"

    if [ "$DRY_RUN" = 1 ]; then
        log_info "[dry-run] make INSTALL_MOD_PATH=$ROOTFS modules_install headers_install"
        exit 0
    fi

    [ -n "$ROOTFS" ] || die "--install-only requires --rootfs"
    [ -d "$SRC" ]    || die "source tree not found: $SRC (build the kernel first)"
    [ -d "$OBJ" ]    || die "build tree not found: $OBJ (build the kernel first)"
    require_cmds make "${CROSS_COMPILE}gcc"
    install_modules_headers
    log_success "kernel modules/headers installed into $ROOTFS"
    exit 0
fi

# ----------------------------------------------------------------- 编译模式
log_info "kernel device   : $DEVICE"
log_info "kernel version  : $VERSION   (branch $BRANCH)"
log_info "source tree     : $SRC"
log_info "build tree      : $OBJ"
log_info "output          : $OUT"
log_info "defconfig       : $DEFCONFIG"

if [ "$DRY_RUN" = 1 ]; then
    log_info "[dry-run] clone/fetch $BRANCH, make ARCH=$ARCH $DEFCONFIG, make -j$JOBS $KERNEL_IMAGE modules dtbs"
    log_info "[dry-run] copy $KERNEL_IMAGE and the matching dtb into $OUT"
    exit 0
fi

require_cmds git make "${CROSS_COMPILE}gcc"

if [ "$CLEAN" = 1 ]; then
    if [ -d "$SRC" ]; then safe_rmrf "$SRC"; fi
    if [ -d "$OBJ" ]; then safe_rmrf "$OBJ"; fi
fi

git_ensure_src "$REPO" "$SRC" "$BRANCH"

# ----------------------------------------------------------------- defconfig 校验
if [ ! -f "$SRC/arch/$ARCH/configs/$DEFCONFIG" ]; then
    CANDIDATES="$(ls "$SRC/arch/$ARCH/configs" 2>/dev/null \
        | grep -iE "${DEVICE//-/_}|${DEVICE}" | paste -sd' ' -)"
    die "defconfig not found: arch/$ARCH/configs/$DEFCONFIG
candidates: ${CANDIDATES:-none}"
fi

mkdir -p "$OUT" "$OBJ"

# O= 构建要求源码树干净：清掉以前 in-tree 编译留下的东西
if [ -e "$SRC/.config" ] || [ -d "$SRC/include/config" ] || [ -e "$SRC/arch/$ARCH/boot/$KERNEL_IMAGE" ]; then
    log_warn "in-tree build output found in $SRC, cleaning it (out-of-tree build needs a clean tree)"
    run git -C "$SRC" clean -xdffq
fi

# ----------------------------------------------------------------- 交叉编译器 FPU
# 老内核（5.15 及更早）的 arch/arm/Makefile 用 cc-option 探测 -march=armv7-a，
# 探测命令只带 KBUILD_CPPFLAGS + -Werror，没有 -mfpu。而 hard-float 工具链
# （arm-linux-gnueabihf-gcc）默认 arch 是 armv7-a+fp，裸 -march=armv7-a 会把
# FPU 摘掉，与 -mfloat-abi=hard 冲突（cc1: selected architecture lacks an FPU），
# 探测失败后内核退回 "-march=armv5t -Wa,-march=armv7-a"：汇编基线降为 v5，
# 但 __LINUX_ARM_ARCH__=7 仍让头文件展开 ARMv7 内联汇编（dmb ish / ldrex /
# pldw + .arch_extension mp），于是报 "selected processor does not support ..."。
# 给 CC 补 -mfpu=vfp 让探测通过；软浮点工具链探测本来就过，保持原样。
KERNEL_CC="${CC:-}"
detect_kernel_cc() {
    local cc="${CROSS_COMPILE}gcc"
    [ "$ARCH" = arm ] || return 0
    [ -z "$KERNEL_CC" ] || return 0          # 调用方显式给了 CC，不干预
    if "$cc" -Werror -march=armv7-a -c -x c /dev/null -o /dev/null 2>/dev/null; then
        return 0
    fi
    if "$cc" -mfpu=vfp -Werror -march=armv7-a -c -x c /dev/null -o /dev/null 2>/dev/null; then
        KERNEL_CC="$cc -mfpu=vfp"
        log_warn "kernel cc: '$cc -march=armv7-a' probe failed (hard-float toolchain), using '$KERNEL_CC'"
        return 0
    fi
    log_warn "kernel cc: neither plain nor '-mfpu=vfp' probe passes; -march may fall back to armv5t"
}

kernel_make() {
    if [ -n "$KERNEL_CC" ]; then
        run make -C "$SRC" O="$OBJ" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" CC="$KERNEL_CC" "$@"
    else
        run make -C "$SRC" O="$OBJ" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" "$@"
    fi
}

detect_kernel_cc

log_info "applying defconfig"
kernel_make "$DEFCONFIG"

log_info "building kernel with $JOBS jobs"
kernel_make -j"$JOBS" "$KERNEL_IMAGE" modules dtbs

# ----------------------------------------------------------------- 选择设备树
# 优先级：--dtb > 文件名含设备名 > 唯一 dtb
pick_dtb() {
    local want="" d
    local matched=()
    PICKED_DTB=""

    if [ -n "$DTB_OPT" ]; then
        want="$(basename "$DTB_OPT")"
    fi

    if [ -n "$want" ]; then
        for d in "${DTBS[@]}"; do
            if [ "$(basename "$d")" = "$want" ]; then PICKED_DTB="$d"; break; fi
        done
        [ -n "$PICKED_DTB" ] \
            || die "dtb '$want' was not built; candidates: $(printf '%s ' "${DTBS[@]##*/}" | cut -c1-400)"
        return 0
    fi

    for d in "${DTBS[@]}"; do
        case "$(basename "$d")" in
            *"${DEVICE}"*|*"${DEVICE//-/_}"*) matched+=("$d") ;;
        esac
    done

    if [ "${#matched[@]}" -eq 1 ]; then
        PICKED_DTB="${matched[0]}"
        return 0
    fi
    if [ "${#matched[@]}" -gt 1 ]; then
        die "several dtbs match '$DEVICE': $(printf '%s ' "${matched[@]##*/}")- pick one with --dtb"
    fi
    if [ "${#DTBS[@]}" -eq 1 ]; then
        PICKED_DTB="${DTBS[0]}"
        log_warn "no dtb name matches '$DEVICE', using the only one that was built"
        return 0
    fi

    die "cannot tell which dtb belongs to '$DEVICE' (${#DTBS[@]} dtbs built); rename the device dir or pass --dtb"
}

# ----------------------------------------------------------------- 收集产物
KERNEL_RELEASE="$(make -s -C "$SRC" O="$OBJ" kernelrelease ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" 2>/dev/null || true)"

log_info "collecting artifacts"
run cp -f "$OBJ/arch/$ARCH/boot/$KERNEL_IMAGE" "$OUT/$KERNEL_IMAGE"
if [ -n "$KERNEL_RELEASE" ]; then
    run cp -f "$OBJ/.config" "$OUT/config-$KERNEL_RELEASE"
fi

mkdir -p "$OUT/dtbs"
# 新版内核把 dts 按厂商分子目录存放，层级不固定，必须递归找
mapfile -t DTBS < <(find "$OBJ/arch/$ARCH/boot/dts" -type f -name '*.dtb' 2>/dev/null | sort)
if [ "${#DTBS[@]}" -eq 0 ]; then
    log_warn "no dtb was built (this defconfig may not build device trees)"
else
    pick_dtb
    log_info "device dtb: $(basename "$PICKED_DTB")"
    run cp -f "$PICKED_DTB" "$OUT/dtbs/"
    printf '%s\n' "$(basename "$PICKED_DTB")" >"$OUT/dtb.name"
fi

# rootfs 已存在时可直接安装（通常由 --install-only 阶段完成）
install_modules_headers

# 版本戳：只由真正执行该阶段的构建写入，供汇总/配置回填使用
printf '%s\n' "$VERSION" >"$OUT/.version"

log_success "kernel build finished: $OUT"
if [ -n "$KERNEL_RELEASE" ]; then
    log_info "kernel release: $KERNEL_RELEASE"
fi
