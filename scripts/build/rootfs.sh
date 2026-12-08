#!/bin/bash
# ============================================================================
# scripts/build/rootfs.sh —— 构建 Ubuntu base 目标 rootfs
#
# 账号信息通过环境变量传入（避免出现在进程列表里）:
#   TARGET_HOSTNAME / TARGET_USER / TARGET_ROOT_PASSWORD / TARGET_USER_PASSWORD
# ============================================================================

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/common.sh
. "$_LIB_DIR/common.sh"

TYPE="server"
VERSION="$UBUNTU_VERSION"
ARCH_OPT="$UBUNTU_ARCH"
DIR=""
FORCE=0
MAKE_TAR=1

usage() {
    cat <<'EOF'
Usage: rootfs.sh --type server|desktop [options]

  --type TYPE        server (default) | desktop
  --version V        Ubuntu base version, default 22.04.5
  --arch ARCH        target arch, default armhf
  --dir PATH         rootfs directory (default out/rootfs/ubuntu-<ver>-<type>-<arch>)
  --force            rebuild even if the directory already exists
  --tar / --no-tar   create / skip the tar.gz archive (default: create)

A desktop archive is derived from the server base: if the server archive is
missing it is built first, then the desktop package set is installed on top.

Account settings are read from the environment:
  TARGET_HOSTNAME, TARGET_USER, TARGET_ROOT_PASSWORD, TARGET_USER_PASSWORD
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --type)      TYPE="${2:?}"; shift 2 ;;
        --version)   VERSION="${2:?}"; shift 2 ;;
        --arch)      ARCH_OPT="${2:?}"; shift 2 ;;
        --dir)       DIR="${2:?}"; shift 2 ;;
        --force)     FORCE=1; shift ;;
        --tar)       MAKE_TAR=1; shift ;;
        --no-tar)    MAKE_TAR=0; shift ;;
        -h|--help)   usage ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

case "$TYPE" in
    server|desktop) ;;
    *) die "--type must be 'server' or 'desktop', got: $TYPE" ;;
esac

ARCHIVE="ubuntu-base-${VERSION}-base-${ARCH_OPT}.tar.gz"
BASE_URL="$UBUNTU_BASE_URL/$VERSION/release"
URL="$BASE_URL/$ARCHIVE"
SUMS_URL="$BASE_URL/SHA256SUMS"
DIR="${DIR:-$(rootfs_path "$TYPE" "$VERSION" "$ARCH_OPT")}"

TARGET_HOSTNAME="${TARGET_HOSTNAME:-JujubePi}"
TARGET_USER="${TARGET_USER:-}"
TARGET_ROOT_PASSWORD="${TARGET_ROOT_PASSWORD:-}"
TARGET_USER_PASSWORD="${TARGET_USER_PASSWORD:-}"

# ----------------------------------------------------------------- 包集合
PKGS="${ROOTFS_PKGS_BASE[*]}"
PKGS_EXTRA=""
if [ "$TYPE" = desktop ]; then
    PKGS_EXTRA="${ROOTFS_PKGS_DESKTOP[*]}"
fi

log_info "rootfs type  : $TYPE"
log_info "ubuntu       : $VERSION ($UBUNTU_RELEASE) / $ARCH_OPT"
log_info "target dir   : $DIR"
log_info "base packages: $PKGS"
if [ -n "$PKGS_EXTRA" ]; then
    log_info "extra packages: $PKGS_EXTRA"
fi

# ----------------------------------------------------------------- 配方单
# 基础包 = 目录 + tar.gz + .stamp。stamp 记录"这份包是怎么做出来的"，
# 配方不变就直接复用；绝不靠"文件在不在"判断（那样改了包列表也不会重建）。
ROOTFS_RECIPE_VER=1     # 改动下面 setup 脚本的逻辑时手动 +1
TAR_FILE="$OUT_DIR/rootfs/ubuntu-${VERSION}-${TYPE}-${ARCH_OPT}.tar.gz"
STAMP_FILE="$TAR_FILE.stamp"

# desktop 从 server 派生：server 基础包是它的前置层
SERVER_TAR="$(rootfs_tar_path server "$VERSION" "$ARCH_OPT")"
SERVER_STAMP="$SERVER_TAR.stamp"
DERIVE_FROM_SERVER=0
if [ "$TYPE" = desktop ] && [ "$MAKE_TAR" = 1 ]; then
    DERIVE_FROM_SERVER=1
fi

_rootfs_recipe() {
    printf 'recipe_ver=%s\n'   "$ROOTFS_RECIPE_VER"
    printf 'ubuntu=%s\n'       "$VERSION"
    printf 'release=%s\n'      "$UBUNTU_RELEASE"
    printf 'arch=%s\n'         "$ARCH_OPT"
    printf 'type=%s\n'         "$TYPE"
    printf 'mirror=%s\n'       "$UBUNTU_MIRROR"
    printf 'base_url=%s\n'     "$BASE_URL"
    printf 'pkgs=%s\n'         "$PKGS"
    printf 'pkgs_extra=%s\n'   "$PKGS_EXTRA"
    # desktop = server + 桌面包：把 server 的配方一起算进来，
    # server 一变 desktop 的配方就跟着变，不会被静默复用旧底座
    if [ "$DERIVE_FROM_SERVER" = 1 ]; then
        printf 'derived_from=server\n'
        if [ -f "$SERVER_STAMP" ]; then
            sed 's/^/  server_/' "$SERVER_STAMP"
        else
            printf '  server_<missing>\n'
        fi
    fi
}
RECIPE="$(_rootfs_recipe)"

RECIPE_FRESH=0
if [ "$MAKE_TAR" = 1 ] && [ "$FORCE" != 1 ] && [ -s "$TAR_FILE" ] \
    && [ -f "$STAMP_FILE" ] && [ "$(cat "$STAMP_FILE")" = "$RECIPE" ]; then
    RECIPE_FRESH=1
fi

if [ "$DRY_RUN" = 1 ]; then
    if [ "$RECIPE_FRESH" = 1 ]; then
        log_info "[dry-run] base rootfs is up to date, nothing to do: $TAR_FILE"
    else
        log_info "[dry-run] recipe changed or archive missing, would rebuild $TAR_FILE"
        if [ "$DERIVE_FROM_SERVER" = 1 ]; then
            if [ -s "$SERVER_TAR" ]; then
                log_info "[dry-run] would derive from server base: $SERVER_TAR"
            else
                log_info "[dry-run] server base missing, would build it first: $SERVER_TAR"
            fi
            log_info "[dry-run] then install desktop packages on top"
        else
            log_info "[dry-run] download $URL"
            log_info "[dry-run] extract into $DIR and install the package set above inside chroot"
        fi
    fi
    exit 0
fi

if [ "$RECIPE_FRESH" = 1 ]; then
    log_success "base rootfs is up to date (recipe unchanged): $TAR_FILE"
    exit 0
fi

[ -n "$TARGET_USER" ] || die "TARGET_USER is not set (build.sh asks for it interactively)"
[ -n "$TARGET_ROOT_PASSWORD" ] || die "TARGET_ROOT_PASSWORD is not set"
[ -n "$TARGET_USER_PASSWORD" ] || die "TARGET_USER_PASSWORD is not set"

require_cmds tar cpio
if [ "$DERIVE_FROM_SERVER" != 1 ]; then
    require_cmds wget sha256sum
fi

# ----------------------------------------------------------------- 0. 派生底座
# desktop 不在源头重复下载解压：server 基础包就是它的前置层。
# server 包不在就先按 server 配方做一份（同一脚本递归一次），再在其上装桌面。
if [ "$DERIVE_FROM_SERVER" = 1 ]; then
    log_info "desktop is derived from the server base: $SERVER_TAR"
    TARGET_HOSTNAME="$TARGET_HOSTNAME" \
    TARGET_USER="$TARGET_USER" \
    TARGET_ROOT_PASSWORD="$TARGET_ROOT_PASSWORD" \
    TARGET_USER_PASSWORD="$TARGET_USER_PASSWORD" \
    "$0" --type server --version "$VERSION" --arch "$ARCH_OPT" --tar \
        || die "failed to prepare the server base: $SERVER_TAR"
    [ -s "$SERVER_TAR" ] || die "server base still missing after build: $SERVER_TAR"
    # server 包可能刚被重建，配方单里的 server_* 要以最新的为准
    RECIPE="$(_rootfs_recipe)"
    log_success "server base ready: $SERVER_TAR"
fi

# ----------------------------------------------------------------- 1. 下载
if [ "$DERIVE_FROM_SERVER" = 1 ]; then
    log_info "skipping the upstream download (server base is reused)"
else
    download "$URL" "$DL_DIR/$ARCHIVE"
    mkdir -p "$DL_DIR"
    if [ ! -s "$DL_DIR/SHA256SUMS-$VERSION" ]; then
        wget -q -T 30 -O "$DL_DIR/SHA256SUMS-$VERSION" "$SUMS_URL" 2>/dev/null || true
    fi
    if verify_sha256 "$DL_DIR/SHA256SUMS-$VERSION" "$DL_DIR/$ARCHIVE"; then
        log_success "SHA256 verified"
    else
        log_warn "cannot verify SHA256 (no SHA256SUMS entry), continuing"
    fi
fi

# ----------------------------------------------------------------- 2. 解压
# 上次异常退出（Ctrl+C / kill / 断电）可能留下 proc/sys/dev 挂载，
# 解压前先清掉，避免 tar 写进挂载点
if [ -d "$DIR" ]; then
    for _m in dev/pts dev sys proc; do
        ensure_unmounted "$DIR/$_m"
    done
    unset _m
fi

if [ -d "$DIR" ] && [ -n "$(run_root ls -A "$DIR" 2>/dev/null)" ]; then
    if [ "$FORCE" = 1 ]; then
        log_warn "$DIR already exists, rebuilding because of --force"
        safe_rmrf "$DIR"
    elif [ "$MAKE_TAR" = 1 ]; then
        log_warn "base rootfs recipe changed, rebuilding $DIR"
        safe_rmrf "$DIR"
    else
        die "$DIR already exists and is not empty (use --force to rebuild)"
    fi
fi
run_root mkdir -p "$DIR"
if [ "$DERIVE_FROM_SERVER" = 1 ]; then
    # server 包里是 ubuntu-<ver>-server-<arch>/ 这一层，剥掉再铺到 desktop 目录
    log_info "extracting the server base rootfs"
    run_root tar -xzf "$SERVER_TAR" -C "$DIR" --numeric-owner --strip-components=1
else
    log_info "extracting base rootfs"
    run_root tar -xzf "$DL_DIR/$ARCHIVE" -C "$DIR" --numeric-owner
fi

# ----------------------------------------------------------------- 3. 准备 chroot
if [ -s /etc/resolv.conf ]; then
    run_root cp -f /etc/resolv.conf "$DIR/etc/resolv.conf"
fi

mount_chroot_env "$DIR"
prepare_cross_chroot "$DIR"

# ----------------------------------------------------------------- 4. 生成 setup 脚本与变量（密码不进 argv/日志）
ENV_LOCAL="$(mktemp)"
{
    printf 'TARGET_HOSTNAME=%q\n' "$TARGET_HOSTNAME"
    printf 'TARGET_USER=%q\n'     "$TARGET_USER"
    printf 'ROOT_PASSWORD=%q\n'   "$TARGET_ROOT_PASSWORD"
    printf 'USER_PASSWORD=%q\n'   "$TARGET_USER_PASSWORD"
    printf 'MIRROR=%q\n'          "$UBUNTU_MIRROR"
    printf 'RELEASE=%q\n'         "$UBUNTU_RELEASE"
    printf 'ROOTFS_TYPE=%q\n'     "$TYPE"
    printf 'PKGS=%q\n'            "$PKGS"
    printf 'PKGS_EXTRA=%q\n'      "$PKGS_EXTRA"
    printf 'DERIVED=%q\n'         "$DERIVE_FROM_SERVER"
} >"$ENV_LOCAL"

SETUP_LOCAL="$(mktemp)"
cat >"$SETUP_LOCAL" <<'SETUP_EOF'
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C
. /tmp/setup.env

echo "[rootfs] configuring hostname and hosts"
echo "$TARGET_HOSTNAME" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1   localhost
127.0.1.1   $TARGET_HOSTNAME
EOF

echo "[rootfs] configuring APT mirror: $MIRROR"
cat > /etc/apt/sources.list <<EOF
deb http://$MIRROR/ubuntu-ports $RELEASE main restricted universe multiverse
deb http://$MIRROR/ubuntu-ports $RELEASE-updates main restricted universe multiverse
deb http://$MIRROR/ubuntu-ports $RELEASE-backports main restricted universe multiverse
deb http://$MIRROR/ubuntu-ports $RELEASE-security main restricted universe multiverse
EOF
rm -rf /etc/apt/sources.list.d/*

apt-get update

if [ "$DERIVED" = 1 ]; then
    echo "[rootfs] base packages already installed in the server base"
else
    echo "[rootfs] installing base packages"
    apt-get install -y $PKGS
fi
if [ -n "$PKGS_EXTRA" ]; then
    echo "[rootfs] installing desktop packages"
    echo "lightdm shared/default-x-display-manager select lightdm" | debconf-set-selections
    apt-get install -y $PKGS_EXTRA
fi

echo "[rootfs] configuring accounts"
echo "root:$ROOT_PASSWORD" | chpasswd
if ! id "$TARGET_USER" >/dev/null 2>&1; then
    useradd -m -s /bin/bash "$TARGET_USER"
    echo "[rootfs] user $TARGET_USER created"
else
    echo "[rootfs] user $TARGET_USER already exists"
fi
echo "$TARGET_USER:$USER_PASSWORD" | chpasswd
if getent group sudo >/dev/null 2>&1; then
    usermod -aG sudo "$TARGET_USER"
    echo "[rootfs] $TARGET_USER added to the sudo group"
else
    echo "[rootfs] warning: group 'sudo' does not exist (package 'sudo' not installed), skipped"
fi

echo "[rootfs] cleaning up"
apt-get clean
rm -rf /var/lib/apt/lists/*
rm -f /tmp/setup.env

echo "[rootfs] done"
SETUP_EOF

run_root install -m 600 "$ENV_LOCAL"   "$DIR/tmp/setup.env"
run_root install -m 700 "$SETUP_LOCAL" "$DIR/tmp/setup-rootfs.sh"
rm -f "$ENV_LOCAL" "$SETUP_LOCAL"

# ----------------------------------------------------------------- 5. 执行 chroot
log_info "entering chroot to install packages (this takes a while)"
run_root chroot "$DIR" /bin/bash /tmp/setup-rootfs.sh

run_root rm -f "$DIR/usr/bin/qemu-arm-static" "$DIR/usr/bin/qemu-aarch64-static" || true

# ----------------------------------------------------------------- 6. 卸载与打包
unmount_chroot_env

if [ "$MAKE_TAR" = 1 ]; then
    log_info "packing $TAR_FILE"
    # 目录用普通权限建（属主是构建用户），tar 本身用 root 写
    mkdir -p "$OUT_DIR/rootfs"
    run_root tar --numeric-owner --xattrs --xattrs-include='*' --acls \
        -C "$OUT_DIR/rootfs" -czf "$TAR_FILE" "$(basename "$DIR")"
    # 目录可能是旧构建留下的 root 属主，写 stamp 统一走 root
    printf '%s\n' "$RECIPE" | run_root tee "$STAMP_FILE" >/dev/null
    log_success "rootfs archive: $TAR_FILE"
    log_info "recipe stamp    : $STAMP_FILE"
fi

log_success "rootfs build finished: $DIR"
