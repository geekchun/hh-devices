#!/bin/bash
# ============================================================================
# scripts/lib/common.sh —— 公共函数库
#
# 被 build.sh / scripts/build/*.sh / scripts/tools/*.sh source，不单独执行。
# 职责：目录布局、日志、root 提权、挂载安全、下载校验、源码树准备
# 所有运行时提示使用英文。
# ============================================================================

set -Eeuo pipefail

# ----------------------------------------------------------------- 目录布局
# 使用 BASH_SOURCE 定位，任何 cwd 下都成立
COMMON_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "$COMMON_LIB_DIR/.." && pwd)"
WORKSPACE="${HH_WORKSPACE:-$(cd "$SCRIPTS_DIR/.." && pwd)}"

OUT_DIR="$WORKSPACE/out"
# 上游源码树也放在 out/ 下，工作区根目录只保留脚本与设备定义
SRC_DIR="$OUT_DIR/src"
DL_DIR="$OUT_DIR/dl"
LOG_DIR="$OUT_DIR/logs"
# devices/ 一板一目录：构建定义（board.conf / rootfs/）+ 硬件与逆向资料（hardware/）
DEVICES_DIR="$WORKSPACE/devices"
BUILD_SCRIPTS_DIR="$SCRIPTS_DIR/build"
TOOLS_SCRIPTS_DIR="$SCRIPTS_DIR/tools"
CONFIG_FILE="$WORKSPACE/config/build.conf"

if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG_FILE"
fi

# ----------------------------------------------------------------- 板级配置
# devices/<board>/board.conf 覆盖 config/build.conf 的同名字段，
# 没写的字段沿用公共值。各脚本在解析出 --device 之后调用。
BOARD_CONF=""
load_board_conf() {
    local dev="${1:-}"
    [ -n "$dev" ] || return 0
    BOARD_CONF="$DEVICES_DIR/$dev/board.conf"
    [ -f "$BOARD_CONF" ] || return 0

    # shellcheck disable=SC1090
    . "$BOARD_CONF"

    # BOARD_ARCH 是组合简写：一次决定 ARCH / CROSS_COMPILE / UBUNTU_ARCH，
    # 避免三者配错组合（例如 arm64 内核配 armhf 用户态）
    case "${BOARD_ARCH:-}" in
        "") ;;
        armhf)
            ARCH=arm
            CROSS_COMPILE=arm-linux-gnueabihf-
            UBUNTU_ARCH=armhf
            ;;
        arm64)
            ARCH=arm64
            CROSS_COMPILE=aarch64-linux-gnu-
            UBUNTU_ARCH=arm64
            ;;
        *)
            die "board.conf($dev): unknown BOARD_ARCH='${BOARD_ARCH}' (expected armhf|arm64)"
            ;;
    esac
}

DRY_RUN="${DRY_RUN:-0}"

# ----------------------------------------------------------------- 日志
if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RED=$'\033[0;31m'
    C_GRN=$'\033[0;32m'
    C_YEL=$'\033[0;33m'
    C_BLU=$'\033[0;34m'
    C_ORG=$'\033[38;5;214m'    # 橙黄：构建过程
    C_TEAL=$'\033[38;5;79m'    # 青绿：完成
    C_DIM=$'\033[2m'
    C_NC=$'\033[0m'
else
    C_RED=''; C_GRN=''; C_YEL=''; C_BLU=''; C_ORG=''; C_TEAL=''; C_DIM=''; C_NC=''
fi

_log() {
    local color="$1" tag="$2"
    shift 2
    printf '%s%s%s [%s%s%s]%s %s\n' \
        "$C_DIM" "$(date '+%H:%M:%S')" "$C_NC" \
        "$color" "$tag" "$C_NC" "$C_NC" "$*" >&2
}

log_info()    { _log "$C_ORG"  INFO  "$@"; }
log_warn()    { _log "$C_YEL"  WARN  "$@"; }
log_error()   { _log "$C_RED"  ERROR "$@"; }
log_success() { _log "$C_TEAL" OK    "$@"; }

die() { log_error "$@"; exit 1; }

# ----------------------------------------------------------------- 前置检查
require_cmds() {
    local m
    local missing=()
    for m in "$@"; do
        command -v "$m" >/dev/null 2>&1 || missing+=("$m")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        die "missing command(s): ${missing[*]}"
    fi
}

# ----------------------------------------------------------------- root 提权
as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

# dry-run 感知的命令执行包装
run() {
    if [ "$DRY_RUN" = 1 ]; then
        log_info "[dry-run] $*"
        return 0
    fi
    "$@"
}

run_root() {
    if [ "$DRY_RUN" = 1 ]; then
        log_info "[dry-run] (root) $*"
        return 0
    fi
    as_root "$@"
}

# ----------------------------------------------------------------- 退出清理
_CLEANUP_FUNCS=()

register_cleanup() {
    _CLEANUP_FUNCS+=("$1")
}

_cleanup_all() {
    [ "${#_CLEANUP_FUNCS[@]}" -gt 0 ] || return 0
    local i fn
    for (( i=${#_CLEANUP_FUNCS[@]}-1; i>=0; i-- )); do
        fn="${_CLEANUP_FUNCS[i]}"
        "$fn" || true
    done
}

_on_exit() {
    _cleanup_all
}

_on_signal() {
    log_warn "received SIG$1, cleaning up before exit"
    trap - EXIT INT TERM
    _cleanup_all
    exit 130
}

trap '_on_exit' EXIT
trap '_on_signal INT' INT
trap '_on_signal TERM' TERM

# ----------------------------------------------------------------- sudo 提权与会话保活
_SUDO_KEEPALIVE_PID=""

_stop_sudo_keepalive() {
    if [ -n "${_SUDO_KEEPALIVE_PID:-}" ]; then
        kill "$_SUDO_KEEPALIVE_PID" 2>/dev/null || true
        _SUDO_KEEPALIVE_PID=""
    fi
}

_start_sudo_keepalive() {
    if [ "$(id -u)" -eq 0 ]; then
        return 0
    fi
    ( while sleep 30; do sudo -n true 2>/dev/null || exit 0; done ) &
    _SUDO_KEEPALIVE_PID=$!
    register_cleanup _stop_sudo_keepalive
}

# 交互式获取 sudo 凭据（长构建期间自动续期）
# 写法参照 OrangePi_Build/lib/general.sh 的 get_root()：passwordbox + sudo -lS 校验，最多 5 次
sudo_prime() {
    if [ "$(id -u)" -eq 0 ]; then
        log_info "running as root, sudo is not required"
        return 0
    fi
    if sudo -n true 2>/dev/null; then
        log_info "valid sudo credentials already cached"
        _start_sudo_keepalive
        return 0
    fi

    local i pw
    for ((i = 0; i < 5; i++)); do
        if command -v whiptail >/dev/null 2>&1 && [ -t 0 ]; then
            pw="$(whiptail --title "${MENU_TITLE:-hh-devices Build System}" \
                    --cancel-button "Exit" --ok-button "OK" \
                    --passwordbox "Enter your sudo password for $(id -un)" \
                    10 60 3>&1 1>&2 2>&3)" || die "cancelled by user"
        else
            read -r -s -p "  [sudo] password for $(id -un): " pw || die "no password read"
            echo >&2
        fi

        sudo -k
        if sudo -lS 2>/dev/null <<EOF
$pw
EOF
        then
            printf '%s\n' "$pw" | sudo -S -v 2>/dev/null || true
            unset pw
            _start_sudo_keepalive
            log_success "sudo credentials acquired (auto-renewed while building)"
            return 0
        fi

        if command -v whiptail >/dev/null 2>&1 && [ -t 0 ]; then
            whiptail --title "${MENU_TITLE:-hh-devices Build System}" \
                --msgbox "Invalid password, please input the correct password" 10 50 || true
        else
            log_warn "incorrect sudo password, please try again"
        fi
    done

    die "invalid sudo password"
}

# ----------------------------------------------------------------- 路径约定
rootfs_path() {
    local type="${1:-server}"
    local ver="${2:-$UBUNTU_VERSION}"
    local arch="${3:-$UBUNTU_ARCH}"
    printf '%s/rootfs/ubuntu-%s-%s-%s\n' "$OUT_DIR" "$ver" "$type" "$arch"
}

# 板级 rootfs 配置目录（overlay / packages.list / setup.sh / files.map）
device_rootfs_conf_dir() { printf '%s/%s/rootfs\n' "$DEVICES_DIR" "$1"; }

# 板级 rootfs 成品目录（基础包解压 + overlay + 个性化后的结果）
device_rootfs_dir() { printf '%s/%s/rootfs\n' "$OUT_DIR" "$1"; }

# 基础包归档（tar.gz）及其"配方单"（记录构建配方，判断是否需要重做）
rootfs_tar_path()   { printf '%s/rootfs/ubuntu-%s-%s-%s.tar.gz' "$OUT_DIR" "$2" "$1" "$3"; }
rootfs_stamp_path() { printf '%s.stamp' "$(rootfs_tar_path "$@")"; }

# TF 卡镜像文件名：<board>-linux<内核>-ubuntu<系统>-<server|desktop>-tfcard.img
# 例如 fspad-733-linux6.18-ubuntu22.04.5-server-tfcard.img
# 顺序固定 linux → ubuntu → tfcard；缺哪段就少哪段，全缺退回 <board>-tfcard.img
image_file_name() {
    local dev="$1" rv="${2:-}" rt="${3:-}" kv="${4:-}"
    local u="" l="" name
    rv="${rv//[^A-Za-z0-9._-]/}"
    rt="${rt//[^A-Za-z0-9._-]/}"
    kv="${kv//[^A-Za-z0-9._-]/}"
    kv="${kv#v}"                      # linux6.18 比 linuxv6.18 顺眼

    [ -n "$kv" ] && l="linux$kv"
    if [ -n "$rv" ]; then
        u="ubuntu$rv"
        [ -n "$rt" ] && u="$u-$rt"
    fi

    name="$dev"
    [ -n "$l" ] && name="$name-$l"
    [ -n "$u" ] && name="$name-$u"
    printf '%s-tfcard.img\n' "$name"
}

# 板级硬件/逆向资料目录：devices/<board>/hardware（脚本只读，不写入）
board_hw_dir() { printf '%s/%s/hardware\n' "$DEVICES_DIR" "$1"; }

kernel_out_dir() { printf '%s/%s/kernel\n' "$OUT_DIR" "$1"; }
uboot_out_dir()  { printf '%s/%s/uboot\n'  "$OUT_DIR" "$1"; }

# 中间产物（out-of-tree 编译目录），源码树保持干净
uboot_obj_dir()  { printf '%s/%s/obj/uboot\n'  "$OUT_DIR" "$1"; }
kernel_obj_dir() { printf '%s/%s/obj/kernel\n' "$OUT_DIR" "$1"; }

# TF 卡整盘镜像（MBR + U-Boot@8KiB + FAT boot + ext4 rootfs）
image_out_dir()  { printf '%s/%s/image\n'  "$OUT_DIR" "$1"; }
image_out_path() { printf '%s/%s\n' "$(image_out_dir "$1")" "$(image_file_name "$1" "${2:-}" "${3:-}" "${4:-}")"; }

# ----------------------------------------------------------------- 挂载安全
CHROOT_ROOTFS=""

# 幂等卸载：反复执行、被 trap 调用都安全
ensure_unmounted() {
    local target="$1"
    local i
    for i in 1 2 3 4 5; do
        mountpoint -q "$target" 2>/dev/null || return 0
        log_warn "stale mount detected at $target, trying to unmount"
        if [ "$DRY_RUN" = 1 ]; then
            log_info "[dry-run] would umount -R $target"
            return 0
        fi
        # 挂载是 sudo 做的，卸载同样需要 root，否则永远卸不掉
        as_root umount -R "$target" 2>/dev/null || as_root umount -l "$target" 2>/dev/null || true
        sleep 0.3
    done
    if mountpoint -q "$target" 2>/dev/null; then
        die "cannot unmount $target, please fix it manually"
    fi
    return 0
}

# 挂载 proc/sys/dev/devpts 并注册卸载清理
mount_chroot_env() {
    local rootfs="$1"
    [ -d "$rootfs" ] || die "rootfs directory not found: $rootfs"
    rootfs="$(cd "$rootfs" && pwd)"
    require_cmds mount mountpoint

    # rootfs 是 sudo 解压出来的，属主是 root，普通用户在这里 mkdir 会 Permission denied
    run_root mkdir -p "$rootfs/proc" "$rootfs/sys" "$rootfs/dev/pts"
    # 防止重复挂载叠加（旧脚本的隐患）
    ensure_unmounted "$rootfs/dev/pts"
    ensure_unmounted "$rootfs/dev"
    ensure_unmounted "$rootfs/sys"
    ensure_unmounted "$rootfs/proc"

    run_root mount -t proc proc "$rootfs/proc"
    run_root mount --bind /sys "$rootfs/sys"
    run_root mount --bind /dev "$rootfs/dev"
    run_root mount --bind /dev/pts "$rootfs/dev/pts"

    CHROOT_ROOTFS="$rootfs"
    register_cleanup unmount_chroot_env
    log_info "chroot environment mounted: $rootfs"
}

unmount_chroot_env() {
    [ -n "${CHROOT_ROOTFS:-}" ] || return 0
    local rootfs="$CHROOT_ROOTFS"
    local p
    for p in dev/pts dev sys proc; do
        ensure_unmounted "$rootfs/$p" || true
    done
    CHROOT_ROOTFS=""
}

# 删除保护：拒绝删除关键路径、拒绝删除仍含挂载点的目录
safe_rmrf() {
    local target="$1"
    [ -n "$target" ] || die "safe_rmrf: empty path"

    case "$target" in
        /|/dev|/proc|/sys|/boot|/etc|/usr|/var|/root|"${HOME:-__none__}")
            die "safe_rmrf: refusing to delete critical path $target" ;;
    esac
    case "$target" in
        "$OUT_DIR"/*|"$SRC_DIR"/*|"$DL_DIR"/*) ;;
        *) die "safe_rmrf: path is outside src/dl/out: $target" ;;
    esac

    if mountpoint -q "$target" 2>/dev/null; then
        die "safe_rmrf: $target is itself a mountpoint, refusing to delete"
    fi
    if findmnt -rn -o TARGET 2>/dev/null \
        | awk -v p="$target" 'index($0, p"/")==1 {found=1} END{exit !found}'; then
        die "safe_rmrf: mountpoint(s) still present under $target, refusing to delete"
    fi

    run_root rm -rf -- "$target"
}

# ----------------------------------------------------------------- 下载与校验
download() {
    local url="$1" dest="$2"
    if [ -s "$dest" ]; then
        log_info "cached, skipping download: $(basename "$dest")"
        return 0
    fi
    require_cmds wget
    mkdir -p "$(dirname "$dest")"
    log_info "downloading $(basename "$dest")"
    run wget --tries=3 --timeout=30 --progress=dot:giga -c -O "$dest.part" "$url" \
        || die "download failed: $url"
    run mv -f "$dest.part" "$dest"
}

# 校验成功返回 0，无法校验返回 1（由调用方决定是否致命）
verify_sha256() {
    local sums_file="$1" file="$2"
    local want got
    [ -s "$sums_file" ] || return 1
    want="$(awk -v f="$(basename "$file")" '$2 == f {print $1}' "$sums_file" | head -n1)"
    [ -n "$want" ] || return 1
    got="$(sha256sum "$file" | awk '{print $1}')"
    [ "$want" = "$got" ]
}

# ----------------------------------------------------------------- 源码树
# 幂等：已存在则复用并校正 remote；缺少分支则补拉
git_ensure_src() {
    local repo="$1" dir="$2" branch="$3"

    if [ "$DRY_RUN" = 1 ]; then
        log_info "[dry-run] git clone --depth=1 --branch $branch $repo $dir"
        return 0
    fi

    require_cmds git
    if [ -d "$dir/.git" ]; then
        log_info "reusing existing source tree: $dir"
        run git -C "$dir" remote set-url origin "$repo"
        if ! git -C "$dir" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null; then
            log_info "fetching branch $branch"
            run git -C "$dir" fetch --depth=1 origin "$branch"
            run git -C "$dir" branch -f "$branch" FETCH_HEAD
        fi
    else
        mkdir -p "$(dirname "$dir")"
        log_info "cloning $repo ($branch)"
        run git clone --depth=1 --single-branch --branch "$branch" "$repo" "$dir"
    fi
    run git -C "$dir" checkout -f "$branch"
}

# ----------------------------------------------------------------- chroot 执行准备
# armhf rootfs 在 x86 上需要 qemu + binfmt_misc
prepare_cross_chroot() {
    local rootfs="$1"
    local qemu=""

    case "${UBUNTU_ARCH:-armhf}" in
        armhf)         qemu="qemu-arm-static" ;;
        arm64|arm64v8) qemu="qemu-aarch64-static" ;;
        *) log_warn "unsupported arch ${UBUNTU_ARCH}, skipping qemu setup"; return 0 ;;
    esac

    [ -x "/usr/bin/$qemu" ] || die "/usr/bin/$qemu not found (apt install qemu-user-static)"
    run_root cp -f "/usr/bin/$qemu" "$rootfs/usr/bin/"
    run_root chmod +x "$rootfs/usr/bin/$qemu"

    if [ "$DRY_RUN" = 1 ]; then
        return 0
    fi

    # chroot 本身需要 root，非 root 身份探测会永远失败
    if run_root chroot "$rootfs" /bin/true >/dev/null 2>&1; then
        return 0
    fi

    log_warn "cannot execute ${UBUNTU_ARCH} binaries in chroot, registering binfmt_misc"
    if [ ! -e /proc/sys/fs/binfmt_misc/register ]; then
        run_root mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc || true
    fi
    if command -v update-binfmts >/dev/null 2>&1; then
        run_root update-binfmts --enable "${qemu%-static}" || true
    fi

    run_root chroot "$rootfs" /bin/true >/dev/null 2>&1 \
        || die "still cannot run ${UBUNTU_ARCH} binaries in chroot; enable binfmt_misc first (update-binfmts --enable ${qemu%-static})"
}
