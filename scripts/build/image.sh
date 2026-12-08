#!/bin/bash
# ============================================================================
# scripts/build/image.sh —— 打包 TF/SD 卡启动镜像
#
# 产物: out/<device>/image/<device>-linux<内核>-ubuntu<版本>-<server|desktop>-tfcard.img
#
# 布局（与 whycan t_4008 的做法一致）:
#   偏移 0            MBR
#   偏移 1MiB         保留区，U-Boot 写在 8KiB（全志 BROM 固定入口）
#   分区1 @1MiB       FAT32，默认 16MiB，boot 分区（zImage / dtb / boot.scr）
#   分区2 @17MiB      ext4，根文件系统
#
# 容量: 默认按 rootfs 实际占用动态计算（--size 可覆盖）。
# 首次启动由 /usr/local/sbin/hh-resize-rootfs.sh 把分区2扩到整卡容量，
# 成功后写 /var/lib/hh-rootfs-resized 标志文件，不再重复执行。
# ============================================================================

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/common.sh
. "$_LIB_DIR/common.sh"
# shellcheck source=../lib/versions.sh
. "$_LIB_DIR/versions.sh"

DEVICE=""
VERSION=""
OUT_OPT=""
ROOTFS_OPT=""
UBOOT_OPT=""
KERNEL_OPT=""
DTB_OPT=""
KERNEL_VER=""
ROOTFS_VER=""
ROOTFS_KIND=""      # server | desktop
# 板级 board.conf 的默认值（命令行 --dtb / --size 仍然优先）
BOARD_DTB_NAME="${DTB_NAME:-}"
SIZE_MIB="${IMAGE_SIZE_MIB:-0}"
BOOT_MIB=16
ROOT_DEV="/dev/mmcblk0p2"
CONSOLE="ttyS0,115200"
# 参数解析会 shift 干净，提权重入时要用原始的一份
ORIG_ARGS=("$@")

usage() {
    cat <<'EOF'
Usage: image.sh --device NAME [options]

  --device NAME      board name (a directory under devices/)
  --version V        version tag (only used for logging)
  --out DIR          output directory (default: out/<device>/image)
  --rootfs DIR       rootfs directory (default: out/<device>/rootfs, the board rootfs)
  --uboot DIR        u-boot artifact dir (default: out/<device>/uboot)
  --kernel DIR       kernel artifact dir (default: out/<device>/kernel)
  --dtb FILE         device tree to put in the boot partition
  --kernel-version V linux version tag in the file name (default: kernel stage stamp)
  --rootfs-version V ubuntu version tag in the file name (default: auto-detected)
  --rootfs-type T    server | desktop, used in the file name (default: auto-detected)
  --size MiB         total image size (default: computed from the rootfs size)
  --boot-size MiB    FAT boot partition size (default: 16)
  --root-dev DEV     kernel root= argument (default: /dev/mmcblk0p2)
  --console SPEC     kernel console= argument (default: ttyS0,115200)
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --device)    DEVICE="${2:?}"; shift 2 ;;
        --version)   VERSION="${2:?}"; shift 2 ;;
        --out)       OUT_OPT="${2:?}"; shift 2 ;;
        --rootfs)    ROOTFS_OPT="${2:?}"; shift 2 ;;
        --uboot)     UBOOT_OPT="${2:?}"; shift 2 ;;
        --kernel)    KERNEL_OPT="${2:?}"; shift 2 ;;
        --dtb)       DTB_OPT="${2:?}"; shift 2 ;;
        --kernel-version) KERNEL_VER="${2:?}"; shift 2 ;;
        --rootfs-version) ROOTFS_VER="${2:?}"; shift 2 ;;
        --rootfs-type)    ROOTFS_KIND="${2:?}"; shift 2 ;;
        --size)      SIZE_MIB="${2:?}"; shift 2 ;;
        --boot-size) BOOT_MIB="${2:?}"; shift 2 ;;
        --root-dev)  ROOT_DEV="${2:?}"; shift 2 ;;
        --console)   CONSOLE="${2:?}"; shift 2 ;;
        -h|--help)   usage ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

[ -n "$DEVICE" ] || die "missing --device"
device_exists "$DEVICE" || die "board not found: $DEVICES_DIR/$DEVICE"
load_board_conf "$DEVICE"

UBOOT_DIR="${UBOOT_OPT:-$(uboot_out_dir "$DEVICE")}"
KERNEL_DIR="${KERNEL_OPT:-$(kernel_out_dir "$DEVICE")}"
OUT="${OUT_OPT:-$OUT_DIR/$DEVICE/image}"

# ----------------------------------------------------------------- 输入检查
# u-boot 带 SPL 的镜像名字随平台变化（sunxi 是 u-boot-sunxi-with-spl.bin），按模式找
UBOOT_BIN=""
shopt -s nullglob
_uboot_cands=("$UBOOT_DIR"/*with-spl*.bin "$UBOOT_DIR"/*with-spl*)
shopt -u nullglob
for _c in "${_uboot_cands[@]:-}"; do
    [ -f "$_c" ] || continue
    UBOOT_BIN="$_c"
    break
done
unset _c _uboot_cands
[ -n "$UBOOT_BIN" ] \
    || die "no *with-spl* u-boot image in $UBOOT_DIR (build the uboot stage first)"

# 内核镜像名随架构变化：arm32 是 zImage，arm64 等是 Image
KERNEL_IMAGE=""
for _n in zImage Image vmlinux.bin; do
    if [ -f "$KERNEL_DIR/$_n" ]; then KERNEL_IMAGE="$_n"; break; fi
done
unset _n
[ -n "$KERNEL_IMAGE" ] \
    || die "no kernel image (zImage/Image) in $KERNEL_DIR (build the kernel stage first)"

# rootfs: 必须用板级成品 out/<board>/rootfs（基础包 + overlay + 内核模块）。
# 公共基础包目录只是半成品，拿来打包会产出起不来的镜像，所以这里不做兜底。
if [ -z "$ROOTFS_OPT" ]; then
    BOARD_ROOTFS="$(device_rootfs_dir "$DEVICE")"
    [ -d "$BOARD_ROOTFS/etc" ] \
        || die "board rootfs not found: $BOARD_ROOTFS (run the overlay stage first, or drop --skip-overlay)"
    ROOTFS_OPT="$BOARD_ROOTFS"
fi

SRC_ROOTFS="$ROOTFS_OPT"
[ -d "$SRC_ROOTFS" ] || die "rootfs directory not found: $SRC_ROOTFS"
[ -d "$SRC_ROOTFS/etc" ] || die "not a root filesystem (no /etc): $SRC_ROOTFS"

# ----------------------------------------------------------------- 版本与文件名
# 内核版本：命令行 > kernel 产物里的版本戳
if [ -z "$KERNEL_VER" ] && [ -s "$KERNEL_DIR/.version" ]; then
    KERNEL_VER="$(sed -n '1p' "$KERNEL_DIR/.version")"
fi
# 系统版本与类型：命令行 > 目录名 ubuntu-<ver>-<type>-<arch> > 板级 rootfs 的配方单
if [ -z "$ROOTFS_VER" ]; then
    ROOTFS_VER="$(basename "$SRC_ROOTFS" | sed -n 's/^ubuntu-\([^-]*\)-.*/\1/p')"
fi
if [ -z "$ROOTFS_KIND" ]; then
    ROOTFS_KIND="$(basename "$SRC_ROOTFS" | sed -n 's/^ubuntu-[^-]*-\([^-]*\)-.*/\1/p')"
fi
if [ -s "$(device_rootfs_dir "$DEVICE").stamp" ]; then
    _stamp="$(device_rootfs_dir "$DEVICE").stamp"
    [ -n "$ROOTFS_VER" ]  || ROOTFS_VER="$(sed -n 's/^ubuntu=//p' "$_stamp" | head -n1)"
    [ -n "$ROOTFS_KIND" ] || ROOTFS_KIND="$(sed -n 's/^type=//p' "$_stamp" | head -n1)"
    unset _stamp
fi

IMG="$OUT/$(image_file_name "$DEVICE" "$ROOTFS_VER" "$ROOTFS_KIND" "$KERNEL_VER")"

# dtb: 优先文件名含设备名，其次整个 dtbs/ 只有一棵树时直接用它
# board.conf 的 DTB_NAME 可能只是文件名，补成 kernel 产物里的完整路径
[ -n "$DTB_OPT" ] || DTB_OPT="$BOARD_DTB_NAME"
if [ -n "$DTB_OPT" ] && [ ! -f "$DTB_OPT" ] && [ -f "$KERNEL_DIR/dtbs/$(basename "$DTB_OPT")" ]; then
    DTB_OPT="$KERNEL_DIR/dtbs/$(basename "$DTB_OPT")"
fi
DTB=""
if [ -n "$DTB_OPT" ]; then
    DTB="$DTB_OPT"
elif [ -f "$KERNEL_DIR/dtb.name" ]; then
    # kernel 阶段已经挑好设备树，直接沿用它的选择
    _recorded="$(head -1 "$KERNEL_DIR/dtb.name")"
    if [ -f "$KERNEL_DIR/dtbs/$_recorded" ]; then
        DTB="$KERNEL_DIR/dtbs/$_recorded"
    fi
    unset _recorded
fi
if [ -z "$DTB" ]; then
    shopt -s nullglob
    ALL_DTBS=("$KERNEL_DIR"/dtbs/*.dtb)
    shopt -u nullglob
    [ "${#ALL_DTBS[@]}" -gt 0 ] || die "no dtb found in $KERNEL_DIR/dtbs (build the kernel stage first)"
    MATCHED=()
    for d in "${ALL_DTBS[@]}"; do
        case "$(basename "$d")" in
            *"${DEVICE}"*|*"${DEVICE//-/_}"*) MATCHED+=("$d") ;;
        esac
    done
    if [ "${#MATCHED[@]}" -eq 1 ]; then
        DTB="${MATCHED[0]}"
    elif [ "${#MATCHED[@]}" -gt 1 ]; then
        die "several dtbs match '$DEVICE', pick one with --dtb: $(printf '%s ' "${MATCHED[@]##*/}")"
    elif [ "${#ALL_DTBS[@]}" -eq 1 ]; then
        DTB="${ALL_DTBS[0]}"
    else
        die "cannot pick a dtb automatically, use --dtb: $(printf '%s ' "${ALL_DTBS[@]##*/}")"
    fi
fi
[ -f "$DTB" ] || die "dtb not found: $DTB"
DTB_NAME="$(basename "$DTB")"

require_cmds dd sfdisk losetup mkfs.vfat mkfs.ext4 mount umount mkimage du sha256sum awk

# ----------------------------------------------------------------- 容量计算
# 非 dry-run 必须先提权：du 读不进 root 私有目录（/root、/var/lib/private 等 700），
# 算出的占用会偏小，镜像装不下；后面的 losetup / mkfs / mount 同样需要 root
if [ "$DRY_RUN" != 1 ] && [ "$(id -u)" -ne 0 ]; then
    log_info "image packing needs root, re-executing with sudo"
    exec sudo env DRY_RUN="$DRY_RUN" HH_WORKSPACE="${HH_WORKSPACE:-}" "$0" "${ORIG_ARGS[@]}"
fi

# rootfs 目录占用 + 20% 余量 + 64MiB 弹性，且不小于 256MiB
ROOTFS_USED_MIB="$(du -sm --one-file-system "$SRC_ROOTFS" 2>/dev/null | awk '{print $1}')"
[ -n "$ROOTFS_USED_MIB" ] || die "cannot measure rootfs size: $SRC_ROOTFS"

if [ "$SIZE_MIB" = 0 ]; then
    ROOT_PART_MIB=$(( ROOTFS_USED_MIB + ROOTFS_USED_MIB / 5 + 64 ))
    if [ "$ROOT_PART_MIB" -lt 256 ]; then ROOT_PART_MIB=256; fi
    SIZE_MIB=$(( 1 + BOOT_MIB + ROOT_PART_MIB ))
else
    MIN_MIB=$(( 1 + BOOT_MIB + ROOTFS_USED_MIB ))
    [ "$SIZE_MIB" -ge "$MIN_MIB" ] \
        || die "--size $SIZE_MIB MiB is too small, need at least $MIN_MIB MiB for this rootfs"
fi

UBOOT_SIZE_KIB="$(($(stat -c %s "$UBOOT_BIN") / 1024 + 1))"
[ "$UBOOT_SIZE_KIB" -le 1016 ] \
    || die "$(basename "$UBOOT_BIN") is ${UBOOT_SIZE_KIB}KiB, it would overwrite partition 1 (limit 1016KiB)"

log_info "image            : $IMG"
log_info "versions         : ubuntu ${ROOTFS_VER:-?} ${ROOTFS_KIND:-?} / linux ${KERNEL_VER:-?}"
log_info "u-boot           : $UBOOT_BIN (${UBOOT_SIZE_KIB}KiB)"
log_info "kernel           : $KERNEL_DIR/$KERNEL_IMAGE"
log_info "dtb              : $DTB_NAME"
log_info "rootfs           : $SRC_ROOTFS (${ROOTFS_USED_MIB}MiB used)"
log_info "size             : ${SIZE_MIB}MiB (boot ${BOOT_MIB}MiB + root $((SIZE_MIB - 1 - BOOT_MIB))MiB)"
log_info "kernel args      : console=$CONSOLE root=$ROOT_DEV rootwait rootfstype=ext4"

if [ "$DRY_RUN" = 1 ]; then
    log_info "[dry-run] sfdisk: 1M,${BOOT_MIB}M,c + remaining ext4; u-boot at 8KiB; $KERNEL_IMAGE/dtb/boot.scr -> p1; rootfs -> p2"
    exit 0
fi

# ----------------------------------------------------------------- 清理钩子
_IMG_LOOP=""
_IMG_MOUNTS=()

_cleanup_image() {
    local m
    for m in "${_IMG_MOUNTS[@]}"; do
        [ -n "$m" ] || continue
        if mountpoint -q "$m" 2>/dev/null; then
            sync 2>/dev/null || true
            umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null || true
        fi
    done
    if [ -n "$_IMG_LOOP" ]; then
        losetup -d "$_IMG_LOOP" 2>/dev/null || true
    fi
}
register_cleanup _cleanup_image

# ----------------------------------------------------------------- 建镜像
mkdir -p "$OUT"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hh-image-XXXXXX")"
MKBOOT="$WORK/boot"
MKROOT="$WORK/root"
mkdir -p "$MKBOOT" "$MKROOT"

log_info "creating ${SIZE_MIB}MiB image"
dd if=/dev/zero of="$IMG" bs=1M count="$SIZE_MIB" status=none

log_info "writing partition table (MBR)"
printf '1M,%sM,c\n,,L\n' "$BOOT_MIB" | sfdisk --force --quiet "$IMG" \
    || die "sfdisk failed on $IMG"

log_info "attaching loop device"
_IMG_LOOP="$(losetup --partscan --find --show "$IMG")" || die "losetup failed"
LOOP_P1="${_IMG_LOOP}p1"
LOOP_P2="${_IMG_LOOP}p2"

for i in $(seq 1 50); do
    if [ -b "$LOOP_P1" ] && [ -b "$LOOP_P2" ]; then break; fi
    sleep 0.1
done
if [ ! -b "$LOOP_P1" ] || [ ! -b "$LOOP_P2" ]; then
    partx -u "$_IMG_LOOP" 2>/dev/null || true
    sleep 0.5
fi
[ -b "$LOOP_P1" ] || die "partition node $LOOP_P1 did not appear"
[ -b "$LOOP_P2" ] || die "partition node $LOOP_P2 did not appear"

log_info "formatting boot partition"
mkfs.vfat -F 32 -n BOOT "$LOOP_P1" >/dev/null || die "mkfs.vfat failed"

log_info "formatting root partition"
mkfs.ext4 -F -q -L rootfs -m 0 "$LOOP_P2" >/dev/null || die "mkfs.ext4 failed"

log_info "writing u-boot at 8KiB offset"
dd if="$UBOOT_BIN" of="$_IMG_LOOP" bs=1k seek=8 conv=notrunc,fsync status=none \
    || die "failed to write u-boot into the image"

log_info "mounting partitions"
mount "$LOOP_P1" "$MKBOOT" || die "cannot mount $LOOP_P1"
_IMG_MOUNTS+=("$MKBOOT")
mount "$LOOP_P2" "$MKROOT" || die "cannot mount $LOOP_P2"
_IMG_MOUNTS+=("$MKROOT")

# ----------------------------------------------------------------- boot 分区
# 内核镜像格式决定启动命令与 mkimage 架构标记
case "$KERNEL_IMAGE" in
    zImage) BOOT_CMD="bootz"; MKIMAGE_ARCH="arm"   ;;
    *)      BOOT_CMD="booti"; MKIMAGE_ARCH="arm64" ;;
esac
if [ "$ARCH" = "arm" ]; then MKIMAGE_ARCH="arm"; fi

# 加载地址直接写进 boot.scr，不再引用 ${kernel_addr_r}/${fdt_addr_r}。
# 这两个变量的默认值来自 sunxi-common.h，按 SUNXI_MINIMUM_DRAM_MB 档位选：
# A10/A13/A33 都是 256MB 档，SDRAM_OFFSET(2000000)/(3000000)，
# 即 0x40000000+0x2000000 / +0x3000000 = 0x42000000 / 0x43000000。
KERNEL_LOAD_ADDR="${KERNEL_LOAD_ADDR:-0x42000000}"
FDT_LOAD_ADDR="${FDT_LOAD_ADDR:-0x43000000}"

BOOT_CMD_SRC="$DEVICES_DIR/$DEVICE/boot.cmd"
if [ -f "$BOOT_CMD_SRC" ]; then
    log_info "using device boot script: $BOOT_CMD_SRC"
    # 设备脚本里的 @XXX@ 是编译期文本替换，产物 boot.scr 中不会残留任何变量；
    # 地址由设备脚本自己写死，这里只替换文件名/控制台这类编译期才知道的值。
    sed -e "s|@KERNEL_IMAGE@|$KERNEL_IMAGE|g" \
        -e "s|@DTB_NAME@|$DTB_NAME|g" \
        -e "s|@CONSOLE@|$CONSOLE|g" \
        -e "s|@ROOT_DEV@|$ROOT_DEV|g" \
        -e "s|@BOOT_CMD@|$BOOT_CMD|g" \
        "$BOOT_CMD_SRC" >"$WORK/boot.cmd"
else
    cat >"$WORK/boot.cmd" <<EOF
setenv bootargs 'console=$CONSOLE root=$ROOT_DEV rootwait rootfstype=ext4 loglevel=7'
load mmc 0:1 $KERNEL_LOAD_ADDR $KERNEL_IMAGE
load mmc 0:1 $FDT_LOAD_ADDR $DTB_NAME
$BOOT_CMD $KERNEL_LOAD_ADDR - $FDT_LOAD_ADDR
EOF
fi

mkimage -C none -A "$MKIMAGE_ARCH" -T script -d "$WORK/boot.cmd" "$WORK/boot.scr" >/dev/null \
    || die "mkimage failed to build boot.scr"

cp -f "$KERNEL_DIR/$KERNEL_IMAGE" "$MKBOOT/$KERNEL_IMAGE" \
    || die "cannot copy $KERNEL_IMAGE into the boot partition"
cp -f "$DTB" "$MKBOOT/$DTB_NAME" || die "cannot copy $DTB_NAME into the boot partition"
cp -f "$WORK/boot.scr" "$MKBOOT/boot.scr" || die "cannot copy boot.scr into the boot partition"

for extra in splash.bmp uEnv.txt; do
    if [ -f "$DEVICES_DIR/$DEVICE/$extra" ]; then
        log_info "adding $extra to the boot partition"
        cp -f "$DEVICES_DIR/$DEVICE/$extra" "$MKBOOT/$extra"
    fi
done

sync

# ----------------------------------------------------------------- root 分区
log_info "unpacking rootfs (this takes a while)"
tar -C "$SRC_ROOTFS" -cf - . | tar -C "$MKROOT" -xpf - \
    || die "failed to unpack the rootfs into the root partition"

# 首次启动自动扩容：把分区2扩到整卡容量，完成后写标志文件
install_resize_hook() {
    local root="$1"
    mkdir -p "$root/usr/local/sbin" "$root/var/lib"

    cat >"$root/usr/local/sbin/hh-resize-rootfs.sh" <<'EOS'
#!/bin/sh
# 由 hh-devices 打包时写入：首次启动把根分区扩到整卡容量
set -e

FLAG=/var/lib/hh-rootfs-resized
STAGE=/run/hh-resize-rootfs.stage
DEV=/dev/mmcblk0
PART=2
ROOTDEV="${DEV}p${PART}"

if [ -f "$FLAG" ]; then
    exit 0
fi

CUR="$(findmnt -n -o SOURCE / 2>/dev/null || echo)"
if [ "$CUR" != "$ROOTDEV" ]; then
    echo "hh-resize: root is '$CUR', not $ROOTDEV, skip" >&2
    exit 0
fi

# 第二阶段：分区表已重读，直接在线扩容
if [ -f "$STAGE" ]; then
    resize2fs "$ROOTDEV"
    touch "$FLAG"
    rm -f "$STAGE"
    exit 0
fi

echo ", +" | sfdisk --force -N "$PART" --no-reread "$DEV" >/dev/null
sync

# 分区表能在线重读就一次做完，否则记下阶段标志并重启
if partx -u "$DEV" 2>/dev/null; then
    resize2fs "$ROOTDEV"
    touch "$FLAG"
    exit 0
fi

touch "$STAGE"
reboot
EOS

    # 设备名与分区号从 --root-dev 推导，不写死 mmcblk0 / 2
    local rdev rpart
    rdev="$(printf '%s' "$ROOT_DEV" | sed 's/p\{0,1\}[0-9][0-9]*$//')"
    rpart="$(printf '%s' "$ROOT_DEV" | sed 's/.*[^0-9]\([0-9][0-9]*\)$/\1/')"
    case "$rpart" in
        ''|*[!0-9]*) log_warn "cannot derive the partition number from '$ROOT_DEV', keeping the default"; rpart="" ;;
    esac
    if [ -n "$rdev" ] && [ -n "$rpart" ]; then
        sed -i "s|^DEV=.*|DEV=$rdev|; s|^PART=.*|PART=$rpart|" \
            "$root/usr/local/sbin/hh-resize-rootfs.sh"
    fi

    chmod 0755 "$root/usr/local/sbin/hh-resize-rootfs.sh"

    if [ -d "$root/etc/systemd/system" ]; then
        cat >"$root/etc/systemd/system/hh-resize-rootfs.service" <<'EOS'
[Unit]
Description=Expand the root filesystem to fill the SD card (first boot only)
ConditionPathExists=!/var/lib/hh-rootfs-resized
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/hh-resize-rootfs.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOS
        mkdir -p "$root/etc/systemd/system/multi-user.target.wants"
        ln -sf ../hh-resize-rootfs.service \
            "$root/etc/systemd/system/multi-user.target.wants/hh-resize-rootfs.service"
        log_info "first-boot resize hook installed (systemd)"
    else
        log_warn "no systemd in the rootfs, skipping the first-boot resize hook"
    fi
}

install_resize_hook "$MKROOT"

sync

# ----------------------------------------------------------------- 收尾
log_info "unmounting"
umount "$MKBOOT" && _IMG_MOUNTS=("$MKROOT")
umount "$MKROOT" && _IMG_MOUNTS=()
losetup -d "$_IMG_LOOP" && _IMG_LOOP=""

rm -rf "$WORK"

(cd "$OUT" && sha256sum "$(basename "$IMG")" >"$(basename "$IMG").sha256")

log_success "image ready: $IMG"
ls -lh "$IMG" 2>/dev/null | sed 's/^/  /' >&2 || true
cat <<EOF

Write it to a card with:
  sudo dd if=$IMG of=/dev/sdX bs=4M status=progress conv=fsync
  (double-check /dev/sdX first: everything on it will be erased)

Kernel command line baked into boot.scr:
  console=$CONSOLE root=$ROOT_DEV rootwait rootfstype=ext4
EOF
