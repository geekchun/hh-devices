#!/bin/bash
# ============================================================================
# scripts/build/rootfs-overlay.sh —— 由公共基础包派生出某块板子的 rootfs
#
# 输入:
#   基础包        out/rootfs/ubuntu-<ver>-<type>-<arch>.tar.gz  (rootfs.sh 产出)
#   板级配置      devices/<board>/rootfs/{packages.list,overlay/,setup.sh,files.map}
# 输出:
#   out/<board>/rootfs/   完整可用的板级 rootfs（带 .hh-board-stamp 指纹）
#
# 六步: 清空 -> 解压 -> 盖 overlay -> 装包 -> 跑 setup.sh -> 换身份
# ============================================================================

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/common.sh
. "$_LIB_DIR/common.sh"
# shellcheck source=../lib/versions.sh
. "$_LIB_DIR/versions.sh"

DEVICE=""
BASE_TAR=""
OUT_OPT=""
FORCE=0

usage() {
    cat <<'EOF'
Usage: rootfs-overlay.sh --device NAME [options]

  --device NAME      board name (a directory under devices/)
  --base-tar FILE    base rootfs archive (default: out/rootfs/ubuntu-<ver>-<type>-<arch>.tar.gz)
  --out DIR          output rootfs dir (default: out/<board>/rootfs)
  --force            rebuild even if the fingerprint is unchanged

Board config is read from devices/<board>/rootfs/:
  packages.list      extra packages, one per line (# comments allowed)
  overlay/           files copied over the rootfs, paths preserved
  setup.sh           optional hook executed inside the chroot
  files.map          optional "source  target" list (source relative to the repo)
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --device)   DEVICE="${2:?}"; shift 2 ;;
        --base-tar) BASE_TAR="${2:?}"; shift 2 ;;
        --out)      OUT_OPT="${2:?}"; shift 2 ;;
        --force)    FORCE=1; shift ;;
        -h|--help)  usage ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

[ -n "$DEVICE" ] || die "missing --device"
device_exists "$DEVICE" || die "board not found: $DEVICES_DIR/$DEVICE"
load_board_conf "$DEVICE"

CONF_DIR="$(device_rootfs_conf_dir "$DEVICE")"
OUT="${OUT_OPT:-$(device_rootfs_dir "$DEVICE")}"
TMP="${OUT}.tmp.$$"
STAMP="${OUT}.stamp"          # 指纹放在 rootfs 外面，不污染镜像内容

if [ -z "$BASE_TAR" ]; then
    BASE_TAR="$(rootfs_tar_path "${ROOTFS_TYPE:-server}" "${ROOTFS_VERSION:-$UBUNTU_VERSION}" "$UBUNTU_ARCH")"
fi

TARGET_HOSTNAME="${TARGET_HOSTNAME:-$DEVICE}"

# ----------------------------------------------------------------- 指纹
# 基础包配方 + 板级配置内容，任一变化就重做；不靠"目录在不在"判断
_board_recipe() {
    printf 'device=%s\n'   "$DEVICE"
    printf 'hostname=%s\n' "$TARGET_HOSTNAME"
    if [ -f "$BASE_TAR.stamp" ]; then
        printf 'base:\n'
        cat "$BASE_TAR.stamp"
    elif [ -s "$BASE_TAR" ]; then
        printf 'base_sha=%s\n' "$(sha256sum "$BASE_TAR" | awk '{print $1}')"
    fi
    # 板级 board.conf 也参与指纹：改了 hostname/账号要能触发重组装
    [ -f "$DEVICES_DIR/$DEVICE/board.conf" ] \
        && printf 'board_conf_sha=%s\n' "$(sha256sum "$DEVICES_DIR/$DEVICE/board.conf" | awk '{print $1}')"
    local f
    for f in packages.list setup.sh files.map; do
        [ -f "$CONF_DIR/$f" ] \
            && printf '%s_sha=%s\n' "$f" "$(sha256sum "$CONF_DIR/$f" | awk '{print $1}')"
    done
    if [ -d "$CONF_DIR/overlay" ]; then
        # 符号链接按 "路径 -> 目标" 入账：overlay 里常见指向目标系统绝对路径的
        # 链接，在仓库里是断链，sha256sum 读不到内容（既报错又漏算指纹）
        printf 'overlay_sha=%s\n' "$(
            cd "$CONF_DIR/overlay" &&
            find . \( -type f -o -type l \) -print0 | sort -z \
                | xargs -0 -r sh -c '
                    for p in "$@"; do
                        if [ -L "$p" ]; then
                            printf "%s -> %s\n" "$p" "$(readlink "$p")"
                        else
                            sha256sum "$p"
                        fi
                    done
                  ' sh | sha256sum | awk '{print $1}'
        )"
    fi
}

RECIPE="$(_board_recipe)"

log_info "board            : $DEVICE"
log_info "base archive     : $BASE_TAR"
log_info "board config     : $CONF_DIR"
log_info "output rootfs    : $OUT"

if [ "$DRY_RUN" = 1 ]; then
    log_info "[dry-run] wipe $OUT, extract $BASE_TAR, apply overlay, install packages, run setup.sh, reset identity"
    exit 0
fi

[ -s "$BASE_TAR" ] || die "base rootfs archive not found: $BASE_TAR (build the rootfs stage first)"

if [ "$FORCE" != 1 ] && [ -s "$STAMP" ] && [ "$(cat "$STAMP")" = "$RECIPE" ]; then
    log_success "board rootfs is up to date: $OUT"
    exit 0
fi

require_cmds tar sha256sum
if [ "$(id -u)" -ne 0 ]; then
    require_cmds sudo
fi

# ----------------------------------------------------------------- 组装
trap 'unmount_chroot_env || true' EXIT
safe_rmrf "$TMP"
run_root mkdir -p "$TMP"

log_info "extracting base rootfs"
run_root tar -xzf "$BASE_TAR" -C "$TMP" --strip-components=1 \
    --numeric-owner --xattrs --xattrs-include='*' --acls \
    || die "failed to extract $BASE_TAR"

# 盖 overlay：路径原样铺到根
if [ -d "$CONF_DIR/overlay" ] && [ -n "$(ls -A "$CONF_DIR/overlay" 2>/dev/null)" ]; then
    log_info "applying overlay"
    run_root cp -a "$CONF_DIR/overlay/." "$TMP/"
    # overlay 里的文件在仓库里属于构建用户，目标系统里必须归 root
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        run_root chown -R 0:0 "$TMP/${p#./}" 2>/dev/null || true
    done < <(cd "$CONF_DIR/overlay" && find . -mindepth 1 -maxdepth 1 -printf '%p\n')
fi

# 硬件资料搬运：files.map 每行 "<源>  <目标绝对路径>"
if [ -s "$CONF_DIR/files.map" ]; then
    log_info "installing files from files.map"
    while read -r src dst; do
        case "$src" in ''|'#'*) continue ;; esac
        [ -n "$dst" ] || die "files.map: missing target for '$src'"
        case "$src" in /*) ;; *) src="$WORKSPACE/$src" ;; esac
        [ -e "$src" ] || die "files.map: source not found: $src"
        run_root install -D -m 0644 "$src" "$TMP$dst"
    done <"$CONF_DIR/files.map"
fi

# ----------------------------------------------------------------- chroot 阶段
PKGS="$(sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e '/^$/d' "$CONF_DIR/packages.list" 2>/dev/null \
    | paste -sd' ' - || true)"
HAS_HOOK=0
[ -s "$CONF_DIR/setup.sh" ] && HAS_HOOK=1

if [ -n "$PKGS" ] || [ "$HAS_HOOK" = 1 ]; then
    mount_chroot_env "$TMP"
    prepare_cross_chroot "$TMP"

    WRAP="$(mktemp)"
    {
        echo '#!/bin/bash'
        echo 'set -e'
        echo 'export DEBIAN_FRONTEND=noninteractive'
        echo 'export LC_ALL=C'
        echo "export HH_DEVICE='$DEVICE'"
        echo "export HH_HOSTNAME='$TARGET_HOSTNAME'"
        if [ -n "$PKGS" ]; then
            echo 'echo "[overlay] installing extra packages"'
            echo 'apt-get update'
            echo "apt-get install -y $PKGS"
        fi
        if [ "$HAS_HOOK" = 1 ]; then
            echo 'echo "[overlay] running board setup.sh"'
            echo 'bash /tmp/hh-setup.sh'
        fi
        echo 'apt-get clean || true'
        echo 'rm -rf /var/lib/apt/lists/*'
        echo 'rm -f /tmp/hh-setup.sh'
        echo 'echo "[overlay] done"'
    } >"$WRAP"

    run_root install -m 700 "$WRAP" "$TMP/tmp/hh-overlay.sh"
    rm -f "$WRAP"
    if [ "$HAS_HOOK" = 1 ]; then
        run_root install -m 700 "$CONF_DIR/setup.sh" "$TMP/tmp/hh-setup.sh"
    fi

    log_info "entering chroot (packages / setup.sh)"
    run_root chroot "$TMP" /bin/bash /tmp/hh-overlay.sh
    run_root rm -f "$TMP/usr/bin/qemu-arm-static" "$TMP/usr/bin/qemu-aarch64-static" || true
    unmount_chroot_env
fi

# ----------------------------------------------------------------- 换身份
# 同一份基础包派生的机器不能共用身份，否则同网冲突
log_info "resetting machine identity"
run_root rm -f "$TMP/etc/machine-id" "$TMP/var/lib/dbus/machine-id"
run_root touch "$TMP/etc/machine-id"                      # 空文件，首次启动由 systemd 生成
run_root rm -f "$TMP"/etc/ssh/ssh_host_*                   # 首次启动由 ssh-keygen -A 生成
printf '%s\n' "$TARGET_HOSTNAME" | run_root tee "$TMP/etc/hostname" >/dev/null
printf '127.0.0.1   localhost\n127.0.1.1   %s\n' "$TARGET_HOSTNAME" \
    | run_root tee "$TMP/etc/hosts" >/dev/null

# ----------------------------------------------------------------- setuid 自检
# 部分文件系统或跨层复制会静默丢弃 setuid 位，现象是普通用户执行 sudo 报
# "/usr/bin/sudo must be owned by uid 0 and have the setuid bit set"，
# 而这时 su 也已经不可用，只能回到构建机的镜像层面修。
# 这里在收尾统一补齐，避免一次构建出来的镜像永久失去提权能力。
for p in usr/bin/sudo usr/bin/su usr/bin/passwd usr/bin/chpasswd \
         usr/bin/gpasswd usr/bin/chsh usr/bin/chfn usr/bin/newgrp \
         usr/bin/mount usr/bin/umount usr/bin/fusermount3 usr/bin/pkexec \
         usr/libexec/polkit-agent-helper-1 usr/lib/openssh/ssh-keysign \
         usr/lib/dbus-1.0/dbus-daemon-launch-helper; do
    [ -e "$TMP/$p" ] || continue
    if [ ! -u "$TMP/$p" ]; then
        run_root chmod u+s "$TMP/$p"
        log_warn "setuid bit was missing on $p, restored"
    fi
done

# ----------------------------------------------------------------- 原子替换
if [ -d "$OUT" ]; then
    safe_rmrf "$OUT"
fi
mkdir -p "$(dirname "$OUT")"
run_root mv "$TMP" "$OUT"
# 目录可能是旧构建留下的 root 属主，写指纹统一走 root
printf '%s\n' "$RECIPE" | run_root tee "$STAMP" >/dev/null

log_success "board rootfs ready: $OUT"
