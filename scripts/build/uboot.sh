#!/bin/bash
# ============================================================================
# scripts/build/uboot.sh —— 交叉编译 u-boot
#
# 产物: out/<device>/uboot/{u-boot-sunxi-with-spl.bin,u-boot.bin,spl/,script.bin}
# ============================================================================

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/common.sh
. "$_LIB_DIR/common.sh"
# shellcheck source=../lib/versions.sh
. "$_LIB_DIR/versions.sh"

DEVICE=""
VERSION=""
REPO="$UBOOT_REPO"
DEFCONFIG=""
SRC_OPT=""
OUT_OPT=""
OBJ_OPT=""
CLEAN=0

usage() {
    cat <<'EOF'
Usage: uboot.sh --device NAME --version VERSION [options]

  --device NAME      board name (a directory under devices/)
  --version V        u-boot version as in the branch name, e.g. v2020.10
  --repo URL         u-boot git repository (default: UBOOT_REPO from config)
  --defconfig NAME   override the defconfig name (default: <device>_defconfig)
  --src DIR          source tree location (default: src/uboot-<device>-<version>)
  --out DIR          output directory (default: out/<device>/uboot)
  --obj DIR          out-of-tree build dir (default: out/<device>/obj/uboot)
  --jobs N           parallel build jobs
  --clean            remove the existing source tree first
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --device)    DEVICE="${2:?}"; shift 2 ;;
        --version)   VERSION="${2:?}"; shift 2 ;;
        --repo)      REPO="${2:?}"; shift 2 ;;
        --defconfig) DEFCONFIG="${2:?}"; shift 2 ;;
        --src)       SRC_OPT="${2:?}"; shift 2 ;;
        --out)       OUT_OPT="${2:?}"; shift 2 ;;
        --obj)       OBJ_OPT="${2:?}"; shift 2 ;;
        --jobs)      JOBS="${2:?}"; shift 2 ;;
        --clean)     CLEAN=1; shift ;;
        -h|--help)   usage ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

[ -n "$DEVICE" ]  || die "missing --device"
[ -n "$VERSION" ] || die "missing --version"
device_exists "$DEVICE" || die "board not found: $DEVICES_DIR/$DEVICE"
load_board_conf "$DEVICE"

BRANCH="${DEVICE}-${VERSION}"
SRC="${SRC_OPT:-$SRC_DIR/uboot-${DEVICE}-${VERSION}}"
OUT="${OUT_OPT:-$(uboot_out_dir "$DEVICE")}"
OBJ="${OBJ_OPT:-$(uboot_obj_dir "$DEVICE")}"
DEFCONFIG="${DEFCONFIG:-${UBOOT_DEFCONFIG:-$(defconfig_name "$DEVICE")}}"

log_info "u-boot device  : $DEVICE"
log_info "u-boot version : $VERSION   (branch $BRANCH)"
log_info "source tree    : $SRC"
log_info "build tree     : $OBJ"
log_info "output         : $OUT"
log_info "defconfig      : $DEFCONFIG"

if [ "$DRY_RUN" = 1 ]; then
    log_info "[dry-run] clone/fetch $BRANCH, make ARCH=$ARCH $DEFCONFIG, make -j$JOBS"
    log_info "[dry-run] copy the u-boot binaries (*with-spl*.bin and friends) into $OUT"
    exit 0
fi

require_cmds git make "${CROSS_COMPILE}gcc"
# swig 只在编译 u-boot 的 python 绑定（pylibfdt）时需要，缺了也能出固件
command -v swig >/dev/null 2>&1 \
    || log_warn "swig not found: u-boot python bindings (pylibfdt) may fail to build"

if [ "$CLEAN" = 1 ]; then
    if [ -d "$SRC" ]; then safe_rmrf "$SRC"; fi
    if [ -d "$OBJ" ]; then safe_rmrf "$OBJ"; fi
fi

git_ensure_src "$REPO" "$SRC" "$BRANCH"

if [ ! -f "$SRC/configs/$DEFCONFIG" ]; then
    CANDIDATES="$(ls "$SRC/configs" 2>/dev/null \
        | grep -iE "${DEVICE//-/_}|${DEVICE}" | paste -sd' ' -)"
    die "defconfig not found: configs/$DEFCONFIG
candidates: ${CANDIDATES:-none}"
fi

# pylibfdt 的 setup.py 把 VERSION="u-boot-$(UBOOTVERSION)" 直接当 PEP 440 版本号，
# 新版 setuptools 会拒绝（InvalidVersion: 'u-boot-2020.10'）。它只是 host 侧 Python
# 绑定，u-boot 本体不用，去掉前缀让它继续编。
# 源码树每次构建都被 git checkout -f 还原，所以补丁放在这里而不是直接改源码。
PYLIBFDT_MK="$SRC/scripts/dtc/pylibfdt/Makefile"
if [ -f "$PYLIBFDT_MK" ]; then
    if grep -q 'VERSION="u-boot-$(UBOOTVERSION)"' "$PYLIBFDT_MK"; then
        log_info "patching pylibfdt version string for modern setuptools"
        run sed -i 's|VERSION="u-boot-$(UBOOTVERSION)"|VERSION="$(UBOOTVERSION)"|' "$PYLIBFDT_MK"
    fi
fi

mkdir -p "$OUT" "$OBJ"

# O= 构建要求源码树干净：清掉以前 in-tree 编译留下的东西
if [ -e "$SRC/.config" ] || [ -d "$SRC/include/generated" ] || [ -e "$SRC/u-boot.bin" ]; then
    log_warn "in-tree build output found in $SRC, cleaning it (out-of-tree build needs a clean tree)"
    run git -C "$SRC" clean -xdffq
fi

log_info "applying defconfig"
run make -C "$SRC" O="$OBJ" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" "$DEFCONFIG"

log_info "building u-boot with $JOBS jobs"
run make -C "$SRC" O="$OBJ" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" -j"$JOBS"

# ----------------------------------------------------------------- 收集产物
# 产物名随平台变化（sunxi 是 u-boot-sunxi-with-spl.bin），按模式收集而不是写死
log_info "collecting artifacts"
COPIED=0
shopt -s nullglob
ARTIFACTS=(
    "$OBJ"/*with-spl*.bin
    "$OBJ"/u-boot*.bin
    "$OBJ"/u-boot*.img
    "$OBJ"/spl/*.bin
)
shopt -u nullglob
for f in "${ARTIFACTS[@]:-}"; do
    [ -f "$f" ] || continue
    run cp -f "$f" "$OUT/"
    COPIED=$((COPIED + 1))
done
unset ARTIFACTS
[ "$COPIED" -gt 0 ] || die "no u-boot artifact found, the build probably failed"

# 板级 fex -> script.bin（旧版 u-boot 需要；新版用 sys_config.fex）
# fex 属于原厂硬件资料，从板级 hardware 目录取
HW_DIR="$(board_hw_dir "$DEVICE")"
FEX=""
for cand in script.fex sys_config.fex; do
    if [ -f "$HW_DIR/$cand" ]; then FEX="$HW_DIR/$cand"; break; fi
done
if [ -n "$FEX" ] && command -v fex2bin >/dev/null 2>&1; then
    log_info "converting $(basename "$FEX") -> script.bin"
    run fex2bin "$FEX" "$OUT/script.bin"
fi

# 版本戳：只由真正执行该阶段的构建写入，供汇总/配置回填使用
printf '%s\n' "$VERSION" >"$OUT/.version"

log_success "u-boot build finished: $OUT"
ls -1 "$OUT" 2>/dev/null | sed 's/^/  - /' >&2 || true
