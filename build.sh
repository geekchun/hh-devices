#!/bin/bash
# ============================================================================
# hh-devices 构建入口
#
# 流程: 获取 root 权限 -> 安装编译依赖
#       -> 菜单选择: 设备 -> 编译类目 -> 逐项选择版本
#       -> 保存配置 -> 依次调用 scripts/build/{uboot,kernel,rootfs}.sh
#
# 版本来源: 仓库中 <device>-v* 分支（kernel: geekchun/linux，u-boot: geekchun/u-boot）
# 所有运行时提示使用英文。
#
# 目录布局:
#   src/                源码树（src/kernel-<device>-<ver>、src/uboot-<device>-<ver>）
#   out/dl/             下载缓存
#   out/logs/           构建日志
#   out/configs/        菜单选择的构建配置（可用 --config 复用）
#   out/rootfs/         目标 rootfs 及其归档
#   out/<device>/       kernel 与 u-boot 产物
# ============================================================================

set -Eeuo pipefail

SELF_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# shellcheck source=scripts/lib/common.sh
. "$SELF_DIR/scripts/lib/common.sh"
# shellcheck source=scripts/lib/versions.sh
. "$SELF_DIR/scripts/lib/versions.sh"
# shellcheck source=scripts/lib/menu.sh
. "$SELF_DIR/scripts/lib/menu.sh"

# ----------------------------------------------------------------- 默认值
BUILD_TARGET=""
DEVICE=""
UBOOT_VERSION=""
KERNEL_VERSION=""
ROOTFS_VERSION="$UBUNTU_VERSION"
ROOTFS_TYPE="server"
ROOTFS_DIR_OPT=""
TARGET_USER_NAME="${TARGET_USER:-geekchun}"
TARGET_PASS="${HH_TARGET_PASSWORD:-}"
SKIP_ROOTFS=0
SKIP_OVERLAY=0
SKIP_UBOOT=0
SKIP_KERNEL=0
SKIP_MODULES=0
SKIP_IMAGE=0
DO_DEPS=1
NO_MENU=0
LIST_MODE=""
CONFIG_IN=""
CLEAN_MODE=0
CLEAN_ALL=0
REUSE_LAST=0

# 命令行显式给过的值：配置文件 / last.conf 加载后要再用它盖回去。
# 不能靠"变量非空"判断——ROOTFS_TYPE 之类的默认值永远非空，
# 那样会把 desktop 悄悄重置成 server。
declare -A CLI_VAL=()

# 阶段开关（由 BUILD_TARGET 推导，--skip-* 可再关闭）
DO_UBOOT=0
DO_KERNEL=0
DO_ROOTFS=0
DO_OVERLAY=0
DO_MODULES=0
DO_IMAGE=0

usage() {
    cat <<'EOF'
Usage: ./build.sh [options]

Run without options to use the interactive menu.

Options:
  --device NAME            board name (a directory under devices/)
  --target ITEM            full | uboot | kernel | rootfs | modules
  --uboot-version V        u-boot version, e.g. v2020.10
  --kernel-version V       kernel version, e.g. v6.0
  --rootfs-version V       Ubuntu base version (default 22.04.5)
  --rootfs-type TYPE       server | desktop (default server)
  --rootfs-dir DIR         rootfs directory to install kernel modules into
  --username NAME          target system user name (default geekchun)
  --password PASS          target system password (or env HH_TARGET_PASSWORD)
  --jobs N                 parallel build jobs
  --config FILE            load a previously saved build config
  --skip-rootfs            skip the rootfs stage
  --skip-overlay           skip the per-board rootfs overlay stage
  --skip-kernel            skip the kernel stage
  --skip-uboot             skip the u-boot stage
  --skip-modules           skip the module install stage
  --skip-image             skip the TF card image packing stage
  --no-menu                no interactive menu (device and versions required)
  --skip-deps              do not install build dependencies
  --refresh                force refresh of the remote branch list
  --dry-run                only print what would be done
  --list-devices           list boards under devices/
  --list-versions          list available versions (requires --device)
  -h, --help               show this help

Subcommands:
  clean                    remove build artifacts only: out/<board>/*, out/logs/*,
                           extracted base rootfs. Keeps out/src (source trees),
                           out/dl (download cache), out/configs, out/rootfs/*.tar.gz
  clean all                remove the whole out/ tree (artifacts, logs, configs,
                           download cache, src/ source trees)
                           add --dry-run to only print what would be removed

Examples:
  ./build.sh
  ./build.sh --config out/configs/last.conf
  ./build.sh --no-menu --target kernel --device teclast-a10t --kernel-version v6.0
EOF
    exit 0
}

# 板级配置优先于公共配置：先预扫 --device 把 board.conf 读进来，
# 再走正常参数解析，这样命令行仍然能覆盖板级值
for ((_i = 1; _i <= $#; _i++)); do
    if [ "${!_i}" = "--device" ]; then
        _j=$((_i + 1))
        if [ "$_j" -le $# ]; then load_board_conf "${!_j}"; fi
        break
    fi
done
unset _i _j

# board.conf 可能改了 TARGET_USER，重新取一次默认值（--username 仍在后面覆盖）
if [ -n "${TARGET_USER:-}" ]; then
    TARGET_USER_NAME="$TARGET_USER"
fi

while [ $# -gt 0 ]; do
    case "$1" in
        --device)          DEVICE="${2:?}"; CLI_VAL[DEVICE]="$DEVICE"; shift 2 ;;
        --target)          BUILD_TARGET="${2:?}"; CLI_VAL[BUILD_TARGET]="$BUILD_TARGET"; shift 2 ;;
        --uboot-version)   UBOOT_VERSION="${2:?}"; CLI_VAL[UBOOT_VERSION]="$UBOOT_VERSION"; shift 2 ;;
        --kernel-version)  KERNEL_VERSION="${2:?}"; CLI_VAL[KERNEL_VERSION]="$KERNEL_VERSION"; shift 2 ;;
        --rootfs-version)  ROOTFS_VERSION="${2:?}"; CLI_VAL[ROOTFS_VERSION]="$ROOTFS_VERSION"; shift 2 ;;
        --rootfs-type)     ROOTFS_TYPE="${2:?}"; CLI_VAL[ROOTFS_TYPE]="$ROOTFS_TYPE"; shift 2 ;;
        --rootfs-dir)      ROOTFS_DIR_OPT="${2:?}"; shift 2 ;;
        --username)        TARGET_USER_NAME="${2:?}"; CLI_VAL[TARGET_USER_NAME]="$TARGET_USER_NAME"; shift 2 ;;
        --password)        TARGET_PASS="${2:?}"; shift 2 ;;
        --jobs)            JOBS="${2:?}"; CLI_VAL[JOBS]="$JOBS"; shift 2 ;;
        --config)          CONFIG_IN="${2:?}"; shift 2 ;;
        --skip-rootfs)     SKIP_ROOTFS=1; shift ;;
        --skip-overlay)    SKIP_OVERLAY=1; shift ;;
        --skip-kernel)     SKIP_KERNEL=1; shift ;;
        --skip-uboot)      SKIP_UBOOT=1; shift ;;
        --skip-modules)    SKIP_MODULES=1; shift ;;
        --skip-image)      SKIP_IMAGE=1; shift ;;
        --no-menu)         NO_MENU=1; shift ;;
        --skip-deps)       DO_DEPS=0; shift ;;
        --refresh)         export HH_REFRESH_BRANCHES=1; shift ;;
        --dry-run)         export DRY_RUN=1; shift ;;
        --list-devices)    LIST_MODE="devices"; shift ;;
        --list-versions)   LIST_MODE="versions"; shift ;;
        clean)             CLEAN_MODE=1; shift
                           if [ "${1:-}" = "all" ]; then CLEAN_ALL=1; shift; fi ;;
        --yes|-y)          shift ;;   # 兼容旧命令：clean 不再需要确认
        -h|--help)         usage ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

# 配置文件 / last.conf 加载完之后，把命令行显式给过的值盖回去
_apply_cli_overrides() {
    local _v
    for _v in "${!CLI_VAL[@]}"; do
        printf -v "$_v" '%s' "${CLI_VAL[$_v]}"
    done
}

# ----------------------------------------------------------------- clean 子命令
# 公共：chroot 异常退出会留下 proc/sys/dev 挂载点，不先卸掉就删不掉
_clean_unmount_leftovers() {
    local mounts=() m
    mapfile -t mounts < <(findmnt -rn -o TARGET 2>/dev/null \
        | awk -v p="$OUT_DIR" 'index($0, p"/")==1' | sort -r || true)
    if [ "${#mounts[@]}" -gt 0 ]; then
        log_warn "leftover mountpoints under $OUT_DIR:"
        printf '  - %s\n' "${mounts[@]}" >&2
    fi
    if [ "$DRY_RUN" = 1 ]; then
        [ "${#mounts[@]}" -eq 0 ] || log_info "[dry-run] would unmount the leftovers above"
        return 0
    fi
    for m in "${mounts[@]:-}"; do
        [ -n "$m" ] || continue
        log_info "unmounting $m"
        umount -R "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
    done
}

# clean all：删掉整个 out/（产物、日志、配置、下载缓存、源码树）
do_clean_all() {
    log_info "clean target: $OUT_DIR (everything)"
    if [ ! -d "$OUT_DIR" ]; then
        log_success "nothing to clean: $OUT_DIR does not exist"
        return 0
    fi

    du -sh "$OUT_DIR" 2>/dev/null | sed 's/^/  size: /' >&2 || true
    ls -1 "$OUT_DIR" 2>/dev/null | sed 's/^/  - /' >&2 || true

    _clean_unmount_leftovers
    if [ "$DRY_RUN" = 1 ]; then
        log_info "[dry-run] would remove every entry under $OUT_DIR"
        return 0
    fi

    local entries=() p
    shopt -s nullglob dotglob
    entries=("$OUT_DIR"/*)
    shopt -u nullglob dotglob
    for p in "${entries[@]:-}"; do
        [ -n "$p" ] || continue
        safe_rmrf "$p"
    done

    log_success "removed: $OUT_DIR (empty directory kept)"
}

# clean：只删编译产物
#   删除: out/<板>/*（uboot/kernel/obj/image/rootfs）、out/logs/*、解压出来的基础 rootfs
#   保留: out/src 源码树、out/dl 下载缓存、out/configs 构建配置、out/rootfs/*.tar.gz
do_clean_artifacts() {
    log_info "clean target: $OUT_DIR (artifacts only)"
    if [ ! -d "$OUT_DIR" ]; then
        log_success "nothing to clean: $OUT_DIR does not exist"
        return 0
    fi

    _clean_unmount_leftovers
    if [ "$DRY_RUN" = 1 ]; then
        log_info "[dry-run] would remove: out/<board>/*, out/logs/*, extracted base rootfs"
        log_info "[dry-run] would keep  : out/src, out/dl, out/configs, out/rootfs/*.tar.gz"
        return 0
    fi

    local p name
    shopt -s nullglob dotglob

    # 1. 每块板的产物
    for p in "$OUT_DIR"/*/; do
        p="${p%/}"
        name="$(basename "$p")"
        case "$name" in
            src|dl|configs|rootfs|logs) continue ;;
        esac
        log_info "removing board output: $p"
        safe_rmrf "$p"
    done

    # 2. 日志
    for p in "$OUT_DIR"/logs/*; do
        [ -e "$p" ] || continue
        safe_rmrf "$p"
    done

    # 3. 解压出来的基础 rootfs 目录（tar.gz 和 .stamp 留着）
    for p in "$OUT_DIR"/rootfs/*; do
        case "$p" in
            *.tar.gz|*.stamp) continue ;;
        esac
        [ -e "$p" ] || continue
        log_info "removing extracted rootfs: $p"
        safe_rmrf "$p"
    done

    shopt -u nullglob dotglob

    log_success "artifacts removed; kept src/, dl/, configs/ and rootfs archives"
}

if [ "$CLEAN_MODE" = 1 ]; then
    if [ "$(id -u)" -ne 0 ] && [ "$DRY_RUN" != 1 ]; then
        sudo_prime
    fi
    if [ "$CLEAN_ALL" = 1 ]; then
        do_clean_all
    else
        do_clean_artifacts
    fi
    exit 0
fi

# ----------------------------------------------------------------- 依赖安装
install_deps() {
    local missing=() p st
    local deps=("${BUILD_DEPS[@]}")

    # 交叉工具链随目标架构走（board.conf 的 BOARD_ARCH 决定 ARCH）
    case "$ARCH" in
        arm)   deps+=(gcc-arm-linux-gnueabihf binutils-arm-linux-gnueabihf) ;;
        arm64) deps+=(gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu) ;;
    esac

    for p in "${deps[@]}"; do
        st="$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null || true)"
        case "$st" in
            *"install ok installed"*) ;;
            *) missing+=("$p") ;;
        esac
    done

    if [ "${#missing[@]}" -eq 0 ]; then
        log_success "all build dependencies are already installed"
        return 0
    fi

    log_info "installing ${#missing[@]} missing package(s): ${missing[*]}"
    run_root apt-get update -qq || die "apt-get update failed"
    run_root env DEBIAN_FRONTEND=noninteractive \
        apt-get install -y --no-install-recommends "${missing[@]}" \
        || die "failed to install build dependencies"
    log_success "build dependencies installed"
}

# ----------------------------------------------------------------- 列表模式
if [ "$LIST_MODE" = devices ]; then
    list_devices
    exit 0
fi

if [ "$LIST_MODE" = versions ]; then
    [ -n "$DEVICE" ] || die "--list-versions requires --device"
    device_exists "$DEVICE" || die "board not found: $DEVICES_DIR/$DEVICE"
    printf 'u-boot (%s):\n' "$UBOOT_REPO"
    list_versions "$UBOOT_REPO" "$DEVICE" | sed 's/^/  uboot-/'
    printf 'kernel (%s):\n' "$KERNEL_REPO"
    list_versions "$KERNEL_REPO" "$DEVICE" | sed 's/^/  kernel-/'
    printf 'rootfs:\n  rootfs-ubuntu-%s\n' "$UBUNTU_VERSION"
    exit 0
fi

# ----------------------------------------------------------------- 读取已保存配置
if [ -n "$CONFIG_IN" ]; then
    [ -f "$CONFIG_IN" ] || die "config file not found: $CONFIG_IN"
    # shellcheck disable=SC1090
    . "$CONFIG_IN"
    # 配置文件里的值不能压过命令行显式参数
    _apply_cli_overrides
    log_info "loaded build config: $CONFIG_IN"
    # 配置里带 DEVICE 时立刻读板级配置，命令行 --device 已在预扫阶段读过
    if [ -n "$DEVICE" ]; then
        load_board_conf "$DEVICE"
    fi
fi

# ----------------------------------------------------------------- 编译类目 -> 阶段
resolve_stages() {
    local target="$1"
    DO_UBOOT=0; DO_KERNEL=0; DO_ROOTFS=0; DO_OVERLAY=0; DO_MODULES=0; DO_IMAGE=0
    case "$target" in
        full)    DO_UBOOT=1; DO_KERNEL=1; DO_ROOTFS=1; DO_MODULES=1; DO_IMAGE=1 ;;
        uboot)   DO_UBOOT=1 ;;
        kernel)  DO_KERNEL=1 ;;
        rootfs)  DO_ROOTFS=1 ;;
        modules) DO_MODULES=1 ;;
        "")      DO_UBOOT=1; DO_KERNEL=1; DO_ROOTFS=1; DO_MODULES=1; DO_IMAGE=1; BUILD_TARGET="full" ;;
        *) die "--target must be full|uboot|kernel|rootfs|modules, got: $target" ;;
    esac
    if [ "$SKIP_UBOOT" = 1 ]; then DO_UBOOT=0; fi
    if [ "$SKIP_KERNEL" = 1 ]; then DO_KERNEL=0; fi
    if [ "$SKIP_ROOTFS" = 1 ]; then DO_ROOTFS=0; fi
    if [ "$SKIP_MODULES" = 1 ]; then DO_MODULES=0; fi
    if [ "$SKIP_IMAGE" = 1 ]; then DO_IMAGE=0; fi

    # 板级 rootfs（基础包 + overlay）是 modules/image 的输入，自动带上
    if [ "$DO_ROOTFS" = 1 ] || [ "$DO_MODULES" = 1 ] || [ "$DO_IMAGE" = 1 ]; then
        DO_OVERLAY=1
    fi
    if [ "$SKIP_OVERLAY" = 1 ]; then DO_OVERLAY=0; fi
}

# ----------------------------------------------------------------- 交互选择
TARGET_KEYS=(full uboot kernel rootfs modules)
TARGET_DESCS=(
    "Build full image(uboot+kernel+rootfs+tfcard.img)"
    "Build uboot only"
    "Build kernel only"
    "Build rootfs only"
    "Install kernel modules into rootfs"
)

# 说明: pick_* 直接设置全局变量、在父 shell 中运行，取消(Finish/ESC)时调用
# menu_abort 结束整个脚本；不能写成 X="$(pick_xxx)"，否则 exit 只退出子 shell。

# 菜单序号 -> 数组下标，非法输入直接放弃（避免 idx 为空时 -1 取到末项）
_menu_index() {
    local idx="$1" count="$2"
    case "$idx" in
        ''|*[!0-9]*) die "invalid menu selection: '$idx'" ;;
    esac
    [ "$idx" -ge 1 ] && [ "$idx" -le "$count" ] \
        || die "invalid menu selection: $idx (expected 1..$count)"
    printf '%s\n' "$((idx - 1))"
}

pick_device() {
    local devices=() args=() i=1 d idx
    mapfile -t devices < <(list_devices)
    [ "${#devices[@]}" -gt 0 ] || die "no board directory found under $DEVICES_DIR"

    MENU_DEFAULT=""
    for d in "${devices[@]}"; do
        args+=("$i" "$d")
        if [ "$d" = "$DEVICE" ]; then
            MENU_DEFAULT="$i"
        fi
        i=$((i + 1))
    done

    idx="$(menu_select "Select Board" "Please select the target board" \
            "${#devices[@]}" "${args[@]}")" || menu_abort
    MENU_DEFAULT=""
    DEVICE="${devices[$(_menu_index "$idx" "${#devices[@]}")]}"
    # 菜单选完板子必须立刻读 board.conf：后面的 hostname / ARCH / DTB 都靠它
    load_board_conf "$DEVICE"
}

pick_target() {
    local args=() i idx
    MENU_DEFAULT=""
    for ((i = 0; i < ${#TARGET_KEYS[@]}; i++)); do
        args+=("$((i + 1))" "${TARGET_DESCS[$i]}")
        if [ "${TARGET_KEYS[$i]}" = "$BUILD_TARGET" ]; then
            MENU_DEFAULT="$((i + 1))"
        fi
    done

    idx="$(menu_select "Build Option" "Please select build option" \
            "${#TARGET_KEYS[@]}" "${args[@]}")" || menu_abort
    MENU_DEFAULT=""
    BUILD_TARGET="${TARGET_KEYS[$(_menu_index "$idx" "${#TARGET_KEYS[@]}")]}"
}

# pick_version <kind> <repo> <current>；结果写入 PICKED_VERSION
pick_version() {
    local kind="$1" repo="$2" current="$3"
    local versions=() args=() i idx
    mapfile -t versions < <(list_versions "$repo" "$DEVICE")
    if [ "${#versions[@]}" -eq 0 ]; then
        if ! _branch_cache_ready "$repo"; then
            die "branch list for $repo is unavailable (network or wrong URL); fix it or pass --refresh"
        fi
        die "no ${DEVICE}-v* branch found in $repo, cannot pick a $kind version"
    fi

    MENU_DEFAULT=""
    for ((i = 0; i < ${#versions[@]}; i++)); do
        args+=("$((i + 1))" "${kind}-${versions[$i]}")
        if [ "${versions[$i]}" = "$current" ]; then
            MENU_DEFAULT="$((i + 1))"
        fi
    done

    idx="$(menu_select "Select ${kind} Version" \
            "Please select ${kind} version for ${DEVICE}" \
            "${#versions[@]}" "${args[@]}")" || menu_abort
    MENU_DEFAULT=""
    PICKED_VERSION="${versions[$(_menu_index "$idx" "${#versions[@]}")]}"
}

# rootfs 一步选择：ubuntu-<ver>-server / ubuntu-<ver>-desktop
pick_rootfs() {
    local idx menu_default=1
    if [ "$ROOTFS_TYPE" = "desktop" ]; then
        menu_default=2
    fi

    MENU_DEFAULT="$menu_default"
    idx="$(menu_select "Select Rootfs" "Please select rootfs" 2 \
            "1" "ubuntu-${UBUNTU_VERSION}-server" \
            "2" "ubuntu-${UBUNTU_VERSION}-desktop")" || menu_abort
    MENU_DEFAULT=""

    if [ "$(_menu_index "$idx" 2)" = "1" ]; then
        ROOTFS_TYPE="desktop"
    else
        ROOTFS_TYPE="server"
    fi
    ROOTFS_VERSION="$UBUNTU_VERSION"
}

if [ "$NO_MENU" = 0 ]; then
    require_menu_tty
fi

# 菜单之前一次性拉取远端分支列表（每个仓库最多一次），避免在每个版本菜单里联网
if [ "$NO_MENU" = 0 ]; then
    prefetch_branch_lists
fi

# 发现上次构建配置时询问是否沿用；沿用的值只作为菜单默认项，仍可修改
LAST_CONF="$OUT_DIR/configs/last.conf"
if [ "$NO_MENU" = 0 ] && [ -z "$CONFIG_IN" ] && [ -f "$LAST_CONF" ]; then
    _last_summary="$(grep -E '^(DEVICE|BUILD_TARGET|UBOOT_VERSION|KERNEL_VERSION|ROOTFS_VERSION|ROOTFS_TYPE)=' \
        "$LAST_CONF" 2>/dev/null | sed 's/^/  /' || true)"
    if [ -n "$_last_summary" ] && menu_confirm "Previous Build" \
        "A previous build config was found:

$_last_summary

Build with this config now, or choose again?
(Build = reuse and start building, Cancel = pick device/version again)"; then
        # shellcheck disable=SC1090
        . "$LAST_CONF"
        # 配置里存的是 TARGET_USER，映射回内部变量名；命令行 --username 优先
        if [ -n "${TARGET_USER:-}" ] && [ -z "${CLI_VAL[TARGET_USER_NAME]:-}" ]; then
            TARGET_USER_NAME="$TARGET_USER"
        fi
        # 命令行显式给过的值盖回文件值，其余沿用文件
        _apply_cli_overrides
        REUSE_LAST=1
        # 复用上次配置时 DEVICE 来自文件，同样要读一次 board.conf
        if [ -n "$DEVICE" ]; then
            load_board_conf "$DEVICE"
        fi
        log_info "reusing previous build config: $LAST_CONF"
    else
        log_info "starting from scratch (previous config ignored)"
    fi
    unset _last_summary
fi

# 1) root 权限（菜单之前拿到，安装依赖时不再打断交互）
# 依赖本身要等 board.conf 读完再装：BOARD_ARCH 决定装哪套交叉工具链
sudo_prime

# 2) 菜单: 设备 -> 编译类目 -> 逐项版本
if [ "$REUSE_LAST" = 1 ]; then
    # 沿用上次配置：跳过设备/类目/版本选择，只在缺少密码时补问
    log_info "reusing the previous selection, skipping the selection menus"
    resolve_stages "$BUILD_TARGET"
    [ -n "$DEVICE" ] || die "the saved config has no device; start from scratch instead"
    if [ "$DO_UBOOT" = 1 ] && [ -z "$UBOOT_VERSION" ]; then
        die "the saved config has no u-boot version; start from scratch instead"
    fi
    if { [ "$DO_KERNEL" = 1 ] || [ "$DO_MODULES" = 1 ]; } && [ -z "$KERNEL_VERSION" ]; then
        die "the saved config has no kernel version; start from scratch instead"
    fi
    if [ "$DO_ROOTFS" = 1 ] && [ -z "$TARGET_PASS" ]; then
        _picked="$(menu_password "Target Password" "Please set the password for root and $TARGET_USER_NAME")" \
            || menu_abort
        TARGET_PASS="$_picked"
        unset _picked
    fi
elif [ "$NO_MENU" = 0 ]; then
    pick_device
    pick_target
    resolve_stages "$BUILD_TARGET"

    if [ "$DO_UBOOT" = 1 ]; then
        pick_version "uboot" "$UBOOT_REPO" "$UBOOT_VERSION"
        UBOOT_VERSION="$PICKED_VERSION"
    fi
    if [ "$DO_KERNEL" = 1 ] || [ "$DO_MODULES" = 1 ]; then
        pick_version "kernel" "$KERNEL_REPO" "$KERNEL_VERSION"
        KERNEL_VERSION="$PICKED_VERSION"
    fi
    if [ "$DO_ROOTFS" = 1 ]; then
        pick_rootfs
        _picked="$(menu_input "Target User" "Please input target user name" "$TARGET_USER_NAME")" \
            || menu_abort
        TARGET_USER_NAME="$_picked"
        [ -n "$TARGET_USER_NAME" ] || die "target user name must not be empty"
        unset _picked
        if [ -z "$TARGET_PASS" ]; then
            _picked="$(menu_password "Target Password" "Please set the password for root and $TARGET_USER_NAME")" \
                || menu_abort
            TARGET_PASS="$_picked"
            unset _picked
        fi
    fi
else
    [ -n "$DEVICE" ] || die "--no-menu requires --device"
    resolve_stages "$BUILD_TARGET"
    if [ "$DO_UBOOT" = 1 ] && [ -z "$UBOOT_VERSION" ]; then
        die "--no-menu requires --uboot-version"
    fi
    if { [ "$DO_KERNEL" = 1 ] || [ "$DO_MODULES" = 1 ]; } && [ -z "$KERNEL_VERSION" ]; then
        die "--no-menu requires --kernel-version"
    fi
    if [ "$DO_ROOTFS" = 1 ] && [ -z "$TARGET_PASS" ]; then
        die "--no-menu requires --password or HH_TARGET_PASSWORD"
    fi
fi

# ----------------------------------------------------------------- 校验选择
device_exists "$DEVICE" || die "board not found: $DEVICES_DIR/$DEVICE"
# 兜底：不管 DEVICE 来自命令行、菜单还是配置文件，走到这里板级配置必须是已加载状态
load_board_conf "$DEVICE"

# 依赖在 board.conf 之后安装：BOARD_ARCH 决定用哪套交叉工具链
if [ "$DO_DEPS" = 1 ]; then
    install_deps
else
    log_warn "dependency installation skipped (--skip-deps)"
fi

if [ "$DO_UBOOT" = 1 ]; then
    require_branch "$UBOOT_REPO" "$DEVICE" "$UBOOT_VERSION" "u-boot"
fi
if [ "$DO_KERNEL" = 1 ]; then
    require_branch "$KERNEL_REPO" "$DEVICE" "$KERNEL_VERSION" "kernel"
fi

# 板级 rootfs：out/<board>/rootfs（基础包解压 + overlay 后的成品）
ROOTFS_DIR_PATH="${ROOTFS_DIR_OPT:-$(device_rootfs_dir "$DEVICE")}"
# 公共基础包：out/rootfs/ubuntu-<ver>-<type>-<arch>.tar.gz
ROOTFS_BASE_TAR="${ROOTFS_BASE_TAR:-$(rootfs_tar_path "$ROOTFS_TYPE" "$ROOTFS_VERSION" "$UBUNTU_ARCH")}"

# modules / image 都吃板级成品目录，跳过 overlay 就必须自己先准备好它
if { [ "$DO_MODULES" = 1 ] || [ "$DO_IMAGE" = 1 ]; } && [ "$DO_OVERLAY" = 0 ]; then
    [ -d "$ROOTFS_DIR_PATH" ] \
        || die "board rootfs not found: $ROOTFS_DIR_PATH (run the overlay stage first, or drop --skip-overlay)"
fi

if [ "$DO_IMAGE" = 1 ] && [ "$DO_UBOOT" = 0 ]; then
    [ -f "$(uboot_out_dir "$DEVICE")/u-boot-sunxi-with-spl.bin" ] \
        || die "u-boot artifact not found: $(uboot_out_dir "$DEVICE")/u-boot-sunxi-with-spl.bin"
fi
if [ "$DO_IMAGE" = 1 ] && [ "$DO_KERNEL" = 0 ]; then
    [ -f "$(kernel_out_dir "$DEVICE")/zImage" ] \
        || die "kernel artifact not found: $(kernel_out_dir "$DEVICE")/zImage"
fi

# ----------------------------------------------------------------- 保存配置
mkdir -p "$OUT_DIR/configs" "$SRC_DIR" "$DL_DIR" "$LOG_DIR"

CONFIG_OUT="$OUT_DIR/configs/build-${DEVICE}-$(date +%Y%m%d-%H%M%S).conf"

# 本次没参与构建的版本沿用上次配置，避免只跑 image/rootfs 时把 last.conf 里的版本清空
_OLD_LAST="$OUT_DIR/configs/last.conf"
_old_val() {
    local key="$1" f v d
    # 首选产物目录里的版本戳：只有真正跑过该阶段才会写入，最可靠
    if [ "$key" = "UBOOT_VERSION" ] && [ -s "$(uboot_out_dir "$DEVICE")/.version" ]; then
        sed -n '1p' "$(uboot_out_dir "$DEVICE")/.version"; return 0
    fi
    if [ "$key" = "KERNEL_VERSION" ] && [ -s "$(kernel_out_dir "$DEVICE")/.version" ]; then
        sed -n '1p' "$(kernel_out_dir "$DEVICE")/.version"; return 0
    fi
    # last.conf 可能属于别的板子，只认同一 DEVICE 的配置
    for f in "$_OLD_LAST" $(ls -t "$OUT_DIR"/configs/build-${DEVICE}-*.conf 2>/dev/null | head -5); do
        [ -f "$f" ] || continue
        d="$(sed -n 's/^DEVICE=//p' "$f" 2>/dev/null | tail -1 | tr -d "\"'")"
        [ "$d" = "$DEVICE" ] || continue
        # %q 写出的空值是 ''，两种引号都要去掉
        v="$(sed -n "s/^$key=//p" "$f" 2>/dev/null | tail -1 | tr -d "\"'")"
        if [ -n "$v" ]; then printf '%s\n' "$v"; return 0; fi
    done
}
UBOOT_VERSION="${UBOOT_VERSION:-$(_old_val UBOOT_VERSION)}"
KERNEL_VERSION="${KERNEL_VERSION:-$(_old_val KERNEL_VERSION)}"
unset -f _old_val

if [ "$DRY_RUN" = 1 ]; then
    log_info "[dry-run] build config not saved (would be $CONFIG_OUT)"
else
    {
        echo "# hh-devices build config"
        echo "# generated: $(date '+%Y-%m-%d %H:%M:%S')"
        printf 'BUILD_TARGET=%q\n'  "$BUILD_TARGET"
        printf 'DEVICE=%q\n'        "$DEVICE"
        printf 'UBOOT_VERSION=%q\n' "$UBOOT_VERSION"
        printf 'KERNEL_VERSION=%q\n' "$KERNEL_VERSION"
        printf 'ROOTFS_VERSION=%q\n' "$ROOTFS_VERSION"
        printf 'ROOTFS_TYPE=%q\n'   "$ROOTFS_TYPE"
        printf 'TARGET_USER=%q\n'   "$TARGET_USER_NAME"
        printf 'TARGET_HOSTNAME=%q\n' "$TARGET_HOSTNAME"
        printf 'BOARD_ARCH=%q\n'    "${BOARD_ARCH:-}"
        printf 'JOBS=%q\n'          "$JOBS"
    } >"$CONFIG_OUT"
    cp -f "$CONFIG_OUT" "$OUT_DIR/configs/last.conf"
    log_info "build config saved: $CONFIG_OUT"
fi

# ----------------------------------------------------------------- 计划确认
STAGE_LIST=""
if [ "$DO_UBOOT" = 1 ];   then STAGE_LIST+="uboot "; fi
if [ "$DO_KERNEL" = 1 ];  then STAGE_LIST+="kernel "; fi
if [ "$DO_ROOTFS" = 1 ];  then STAGE_LIST+="rootfs "; fi
if [ "$DO_OVERLAY" = 1 ]; then STAGE_LIST+="overlay "; fi
if [ "$DO_MODULES" = 1 ]; then STAGE_LIST+="modules "; fi
if [ "$DO_IMAGE" = 1 ];   then STAGE_LIST+="image"; fi

PLAN="Target      : $BUILD_TARGET
Device      : $DEVICE
u-boot      : ${UBOOT_VERSION:-<not used>}
kernel      : ${KERNEL_VERSION:-<not used>}
rootfs      : Ubuntu $ROOTFS_VERSION $UBUNTU_ARCH / $ROOTFS_TYPE
rootfs base : $ROOTFS_BASE_TAR
rootfs dir  : $ROOTFS_DIR_PATH
arch        : $ARCH / $UBUNTU_ARCH ($CROSS_COMPILE)
hostname    : $TARGET_HOSTNAME
board conf  : ${BOARD_CONF:-<none>}
image       : $(image_out_path "$DEVICE" "$ROOTFS_VERSION" "$ROOTFS_TYPE" "$KERNEL_VERSION") (size auto)
accounts    : root + $TARGET_USER_NAME
jobs        : $JOBS
output      : $OUT_DIR/$DEVICE
config      : $CONFIG_OUT

Stages      : $STAGE_LIST"

if [ "$NO_MENU" = 0 ]; then
    menu_confirm "Confirm Build" "$PLAN" || menu_abort
else
    printf '\n%s\n\n' "$PLAN" >&2
fi

# ----------------------------------------------------------------- 执行
LOG_FILE="$LOG_DIR/build-${DEVICE}-$(date +%Y%m%d-%H%M%S).log"
log_info "build log: $LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

# 账号信息通过环境变量传给子脚本（不出现在 argv 中）
export TARGET_USER="$TARGET_USER_NAME"
export TARGET_ROOT_PASSWORD="$TARGET_PASS"
export TARGET_USER_PASSWORD="$TARGET_PASS"
export TARGET_HOSTNAME
export DRY_RUN
# 板级 board.conf 可能改了这些，子脚本（kernel/uboot/rootfs/image）要能看到
export ARCH CROSS_COMPILE UBUNTU_ARCH

TOTAL_STAGES=0
STAGE_IDX=0
for flag in "$DO_UBOOT" "$DO_KERNEL" "$DO_ROOTFS" "$DO_OVERLAY" "$DO_MODULES" "$DO_IMAGE"; do
    if [ "$flag" = 1 ]; then TOTAL_STAGES=$((TOTAL_STAGES + 1)); fi
done
[ "$TOTAL_STAGES" -gt 0 ] || die "nothing to build (all stages disabled)"

# 阶段计时：进入下一阶段时结算上一阶段耗时
STAGE_NAMES=()
STAGE_SECS=()
STAGE_START_TS=0
CURRENT_STAGE=""

fmt_dur() {
    local s="$1"
    if [ "$s" -ge 60 ]; then
        printf '%dm%02ds' $((s / 60)) $((s % 60))
    else
        printf '%ds' "$s"
    fi
}

_stage_close() {
    [ -n "$CURRENT_STAGE" ] || return 0
    local secs=$(( $(date +%s) - STAGE_START_TS ))
    STAGE_NAMES+=("$CURRENT_STAGE")
    STAGE_SECS+=("$secs")
    log_success "stage '$CURRENT_STAGE' done in $(fmt_dur "$secs")"
    CURRENT_STAGE=""
}

next_stage() {
    _stage_close
    CURRENT_STAGE="$1"
    STAGE_START_TS=$(date +%s)
    STAGE_IDX=$((STAGE_IDX + 1))
    printf '\n%s─── [%d/%d] %s %s%s\n' \
        "$C_ORG" "$STAGE_IDX" "$TOTAL_STAGES" "$1" \
        "────────────────────────────" "$C_NC" >&2
}

build_fail() {
    printf '\n%s  BUILD FAILED%s   stage: %s%s%s\n' \
        "$C_RED" "$C_NC" "$C_YEL" "$1" "$C_NC" >&2
    printf '  %slog: %s%s\n\n' "$C_DIM" "$LOG_FILE" "$C_NC" >&2
    exit 1
}

START_TS=$(date +%s)

if [ "$DO_UBOOT" = 1 ]; then
    next_stage "u-boot"
    "$BUILD_SCRIPTS_DIR/uboot.sh" \
        --device "$DEVICE" \
        --version "$UBOOT_VERSION" \
        --jobs "$JOBS" \
        || build_fail "u-boot"
fi

if [ "$DO_KERNEL" = 1 ]; then
    next_stage "kernel"
    "$BUILD_SCRIPTS_DIR/kernel.sh" \
        --device "$DEVICE" \
        --version "$KERNEL_VERSION" \
        --jobs "$JOBS" \
        || build_fail "kernel"
fi

if [ "$DO_ROOTFS" = 1 ]; then
    next_stage "rootfs base"
    "$BUILD_SCRIPTS_DIR/rootfs.sh" \
        --type "$ROOTFS_TYPE" \
        --version "$ROOTFS_VERSION" \
        --dir "$(rootfs_path "$ROOTFS_TYPE" "$ROOTFS_VERSION" "$UBUNTU_ARCH")" \
        || build_fail "rootfs"
fi

if [ "$DO_OVERLAY" = 1 ]; then
    next_stage "rootfs overlay ($DEVICE)"
    "$BUILD_SCRIPTS_DIR/rootfs-overlay.sh" \
        --device "$DEVICE" \
        --base-tar "$ROOTFS_BASE_TAR" \
        --out "$ROOTFS_DIR_PATH" \
        || build_fail "rootfs overlay"
fi

if [ "$DO_MODULES" = 1 ]; then
    next_stage "kernel modules -> rootfs"
    "$BUILD_SCRIPTS_DIR/kernel.sh" \
        --device "$DEVICE" \
        --version "$KERNEL_VERSION" \
        --jobs "$JOBS" \
        --install-only \
        --rootfs "$ROOTFS_DIR_PATH" \
        || build_fail "kernel modules"
fi

if [ "$DO_IMAGE" = 1 ]; then
    next_stage "tf card image"
    IMAGE_ARGS=(--device "$DEVICE")
    if [ -n "$UBOOT_VERSION" ]; then IMAGE_ARGS+=(--version "$UBOOT_VERSION"); fi
    if [ -n "$KERNEL_VERSION" ]; then IMAGE_ARGS+=(--kernel-version "$KERNEL_VERSION"); fi
    if [ -n "$ROOTFS_VERSION" ]; then IMAGE_ARGS+=(--rootfs-version "$ROOTFS_VERSION"); fi
    if [ -n "$ROOTFS_TYPE" ]; then IMAGE_ARGS+=(--rootfs-type "$ROOTFS_TYPE"); fi
    if [ -d "$ROOTFS_DIR_PATH" ]; then IMAGE_ARGS+=(--rootfs "$ROOTFS_DIR_PATH"); fi
    "$BUILD_SCRIPTS_DIR/image.sh" "${IMAGE_ARGS[@]}" \
        || build_fail "image"
    unset IMAGE_ARGS
fi

# ----------------------------------------------------------------- 汇总（只保留必要信息）
_stage_close
ELAPSED=$(( $(date +%s) - START_TS ))

# 路径显示成相对工作区，短一点
_rel() { printf '%s' "${1#"$WORKSPACE"/}"; }

RULE="${C_DIM}────────────────────────────────────────────────────────────${C_NC}"
printf '\n%s\n' "$RULE"
printf '  %sBUILD SUCCEEDED%s   %s%s%s\n' \
    "$C_TEAL" "$C_NC" "$C_YEL" "$(fmt_dur "$ELAPSED")" "$C_NC"
printf '  %s%s%s · u-boot %s · kernel %s · rootfs %s\n' \
    "$C_DIM" "$DEVICE" "$C_NC" "${UBOOT_VERSION:--}" "${KERNEL_VERSION:--}" "$ROOTFS_VERSION"

if [ "${#STAGE_NAMES[@]}" -gt 0 ]; then
    _stages=""
    for i in "${!STAGE_NAMES[@]}"; do
        if [ -n "$_stages" ]; then _stages+=" · "; fi
        _stages+="${STAGE_NAMES[$i]} $(fmt_dur "${STAGE_SECS[$i]}")"
    done
    printf '  %sstages%s  %s\n' "$C_DIM" "$C_NC" "$_stages"
    unset _stages
fi

printf '%s\n' "$RULE"
if [ "$DO_IMAGE" = 1 ]; then
    printf '  %simage%s   %s\n' "$C_DIM" "$C_NC" "$(_rel "$(image_out_path "$DEVICE" "$ROOTFS_VERSION" "$ROOTFS_TYPE" "$KERNEL_VERSION")")"
    printf '  %swrite%s   dd if=%s of=/dev/sdX bs=4M status=progress conv=fsync\n' \
        "$C_DIM" "$C_NC" "$(_rel "$(image_out_path "$DEVICE" "$ROOTFS_VERSION" "$ROOTFS_TYPE" "$KERNEL_VERSION")")"
fi
printf '  %slog%s     %s\n' "$C_DIM" "$C_NC" "$(_rel "$LOG_FILE")"
printf '%s\n\n' "$RULE"
