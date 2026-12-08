#!/bin/bash
# ============================================================================
# scripts/tools/enter-rootfs.sh —— 手工进入目标 rootfs 装包/调试（不属于编译流程）
#
# 不带 --cmd/--script 时进入交互式 shell。
# 退出/中断时自动卸载 proc/sys/dev/devpts。
# ============================================================================

_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/common.sh
. "$_LIB_DIR/common.sh"

DIR=""
CMD=""
SCRIPT=""

usage() {
    cat <<'EOF'
Usage: enter-rootfs.sh [options]

  --dir PATH     rootfs directory (default: newest under out/rootfs/)
  --cmd "CMD"    run CMD inside the rootfs and exit
  --script FILE  run FILE inside the rootfs and exit

Without --cmd/--script an interactive shell is started.
Mount points are unmounted automatically on exit or interrupt.
EOF
    exit 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dir)    DIR="${2:?}"; shift 2 ;;
        --cmd)    CMD="${2:?}"; shift 2 ;;
        --script) SCRIPT="${2:?}"; shift 2 ;;
        -h|--help) usage ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

if [ -z "$DIR" ]; then
    DIR="$(ls -1dt "$OUT_DIR"/rootfs/*/ 2>/dev/null | head -n1)"
    [ -n "$DIR" ] || die "no rootfs found under $OUT_DIR/rootfs, use --dir to specify one"
fi
[ -d "$DIR" ] || die "rootfs directory not found: $DIR"
DIR="$(cd "$DIR" && pwd)"

if [ -n "$CMD" ] && [ -n "$SCRIPT" ]; then
    die "--cmd and --script cannot be used together"
fi

log_info "rootfs: $DIR"

sudo_prime
mount_chroot_env "$DIR"
prepare_cross_chroot "$DIR"

if [ -n "$SCRIPT" ]; then
    [ -f "$SCRIPT" ] || die "script not found: $SCRIPT"
    log_info "running $SCRIPT inside the rootfs"
    run_root cp -f "$SCRIPT" "$DIR/tmp/enter-script.sh"
    run_root chroot "$DIR" /bin/bash /tmp/enter-script.sh
    run_root rm -f "$DIR/tmp/enter-script.sh"
elif [ -n "$CMD" ]; then
    log_info "running inside the rootfs: $CMD"
    run_root chroot "$DIR" /bin/bash -c "$CMD"
else
    log_info "starting an interactive shell, mount points are cleaned up on exit"
    as_root chroot "$DIR" /bin/bash || true
fi

unmount_chroot_env
log_success "left the rootfs and cleaned up mounts"
