#!/bin/bash
# ============================================================================
# scripts/tools/sync-sysroot.sh —— 从开发板拉取 sysroot（不属于编译流程）
#
# 默认只做演练（rsync --dry-run）并打印摘要，加 --apply 才真正同步。
# --delete 必须显式开启。
# ============================================================================

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/common.sh
. "$_LIB_DIR/common.sh"

HOST=""
PORT="22"
RPATH="/"
DEST=""
APPLY=0
DELETE=0
DEREF=0

usage() {
    cat <<'EOF'
Usage: sync-sysroot.sh --host user@IP [options]

  --host USER@IP    remote board address (required)
  --port PORT       ssh port, default 22
  --path PATH       remote root path, default /
  --dest PATH       local destination, default ./sysroot
  --apply           actually sync (default only prints a dry-run plan)
  --delete          delete local files missing on the board (opt-in, dangerous)
  --dereference     follow symlinks (-L); keeps real copies instead of links
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --host)        HOST="${2:?}"; shift 2 ;;
        --port)        PORT="${2:?}"; shift 2 ;;
        --path)        RPATH="${2:?}"; shift 2 ;;
        --dest)        DEST="${2:?}"; shift 2 ;;
        --apply)       APPLY=1; shift ;;
        --delete)      DELETE=1; shift ;;
        --dereference) DEREF=1; shift ;;
        -h|--help)     usage ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

[ -n "$HOST" ] || die "missing --host user@IP"
DEST="${DEST:-$WORKSPACE/sysroot}"

require_cmds rsync ssh

# 免密：没有 key 才生成（旧脚本无条件 ssh-keygen 会交互卡死）
if [ ! -f "$HOME/.ssh/id_rsa" ]; then
    log_warn "no ~/.ssh/id_rsa found, generating a key without passphrase"
    run ssh-keygen -t rsa -b 4096 -N '' -f "$HOME/.ssh/id_rsa"
fi

# 连通性检测；未配置免密时给出提示而不是交互
if ! ssh -p "$PORT" -o BatchMode=yes -o ConnectTimeout=10 "$HOST" true 2>/dev/null; then
    log_warn "cannot log into $HOST without a password"
    log_info "run this once manually:  ssh-copy-id -p $PORT $HOST"
    die "passwordless login is not ready, aborting"
fi

RSYNC_OPTS=(-a --info=progress2)
if [ "$DEREF" = 1 ]; then
    RSYNC_OPTS+=(-L)
fi
if [ "$DELETE" = 1 ]; then
    RSYNC_OPTS+=(--delete)
fi
if [ "$APPLY" = 0 ]; then
    RSYNC_OPTS+=(--dry-run)
fi

mkdir -p "$DEST/lib" "$DEST/usr/lib" "$DEST/usr/include" 2>/dev/null || true

log_info "source  : $HOST:$RPATH"
log_info "target  : $DEST"
log_info "mode    : $([ "$APPLY" = 1 ] && echo "apply" || echo "dry-run (add --apply to sync)")"
log_info "delete  : $([ "$DELETE" = 1 ] && echo enabled || echo disabled)"
log_info "deref   : $([ "$DEREF" = 1 ] && echo enabled || echo disabled)"

for sub in lib usr/lib usr/include; do
    log_info "syncing /$sub"
    rsync "${RSYNC_OPTS[@]}" -e "ssh -p $PORT" \
        "$HOST:$RPATH$sub/" "$DEST/$sub/" \
        || die "failed to sync /$sub"
done

if [ "$APPLY" = 1 ]; then
    DANGLING=$(find "$DEST" -xtype l 2>/dev/null | wc -l)
    if [ "$DANGLING" -gt 0 ]; then
        log_warn "$DANGLING dangling symlink(s) under $DEST (usually harmless for a sysroot)"
    fi
    log_success "sysroot synced to $DEST"
else
    log_info "dry-run finished, re-run with --apply to really sync"
fi
