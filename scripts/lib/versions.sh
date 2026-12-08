#!/bin/bash
# ============================================================================
# scripts/lib/versions.sh —— 设备枚举与版本探测
#
# 约定：仓库分支名 = <device>-<version>，例如
#   linux  : teclast-a10t-v6.0
#   u-boot : teclast-a10t-v2020.10
# defconfig 名 = <device 中的 - 换成 _>_defconfig，例如 teclast_a10t_defconfig
# ============================================================================

# 分支列表缓存（避免每次开菜单都访问 GitHub）
_branch_cache_file() {
    local repo="$1"
    printf '%s/branches/%s.lst\n' "$DL_DIR" "$(basename "${repo%.git}")"
}

# 刷新/读取远端分支列表；网络失败时回退到缓存
list_remote_branches() {
    local repo="$1"
    local cache fail tmp ttl fail_ttl age fail_age

    cache="$(_branch_cache_file "$repo")"
    fail="$cache.fail"
    ttl="${BRANCH_CACHE_TTL:-86400}"
    # 拉取失败后的冷却时间：期间不再联网，避免每个菜单都卡满超时
    fail_ttl="${BRANCH_FAIL_TTL:-300}"
    tmp="$cache.tmp"

    if [ "$DRY_RUN" = 1 ]; then
        if [ -s "$cache" ]; then
            cat "$cache"
        fi
        return 0
    fi

    mkdir -p "$(dirname "$cache")"
    age=999999999
    if [ -s "$cache" ]; then
        age=$(( $(date +%s) - $(stat -c %Y "$cache" 2>/dev/null || echo 0) ))
    fi
    fail_age=999999999
    if [ -f "$fail" ]; then
        fail_age=$(( $(date +%s) - $(stat -c %Y "$fail" 2>/dev/null || echo 0) ))
    fi

    # 刚失败过：有旧缓存就用旧的，没有就返回空，等冷却结束或 --refresh
    # BRANCH_FORCE_FETCH=1 时忽略冷却（启动自检、列表缺失时用）
    if [ "$fail_age" -le "$fail_ttl" ] && [ "${HH_REFRESH_BRANCHES:-0}" != 1 ] \
        && [ "${BRANCH_FORCE_FETCH:-0}" != 1 ]; then
        if [ -s "$cache" ]; then
            cat "$cache"
            return 0
        fi
        log_warn "branch list for $repo is not available yet (retry in ${fail_ttl}s, or pass --refresh)"
        return 0
    fi

    if [ "${HH_REFRESH_BRANCHES:-0}" = 1 ] || [ "${BRANCH_FORCE_FETCH:-0}" = 1 ] \
        || [ ! -s "$cache" ] || [ "$age" -gt "$ttl" ]; then
        require_cmds git
        log_info "fetching branch list: $repo"
        if timeout "${REMOTE_TIMEOUT:-60}" git ls-remote --heads "$repo" >"$tmp" 2>/dev/null; then
            mv -f "$tmp" "$cache"
            rm -f "$fail"
        else
            rm -f "$tmp"
            printf 'unreachable since %s\n' "$(date '+%F %T')" >"$fail" 2>/dev/null || true
            if [ -s "$cache" ]; then
                log_warn "remote unreachable, using cached branch list"
            else
                die "cannot access $repo (network required; or point KERNEL_REPO/UBOOT_REPO to a mirror)"
            fi
        fi
    fi

    cat "$cache"
}

# 缓存是否可用：文件非空且至少含一个分支引用
_branch_cache_ready() {
    local cache
    cache="$(_branch_cache_file "$1")"
    [ -s "$cache" ] || return 1
    grep -q 'refs/heads/' "$cache"
}

# 进入菜单前把所有远端分支列表各取一次，之后菜单不再触发网络请求
# 列表缺失/不完整时忽略失败冷却，强制重拉一次
prefetch_branch_lists() {
    local repo
    for repo in "${UBOOT_REPO:-}" "${KERNEL_REPO:-}"; do
        [ -n "$repo" ] || continue

        if _branch_cache_ready "$repo"; then
            # 子 shell 里跑：某个仓库不可达时只失败这一项，不终止整个脚本
            ( REMOTE_TIMEOUT="${PREFETCH_TIMEOUT:-20}" list_remote_branches "$repo" >/dev/null ) \
                || log_warn "branch list unusable: $repo (using the cached copy)"
        else
            log_info "branch list for $repo is incomplete, refetching"
            ( BRANCH_FORCE_FETCH=1 REMOTE_TIMEOUT="${PREFETCH_TIMEOUT:-20}" \
                list_remote_branches "$repo" >/dev/null ) \
                || log_warn "branch list unavailable: $repo (check the network or the repository URL)"
        fi
    done
}

# 列出某设备在某仓库里已适配的版本（按版本号降序）
list_versions() {
    local repo="$1" device="$2"
    list_remote_branches "$repo" \
        | sed -n "s|^.*refs/heads/${device}-\(v[0-9][0-9.]*\)\$|\1|p" \
        | sort -rV | uniq
}

# 断言分支存在，否则给出可用分支提示
require_branch() {
    local repo="$1" device="$2" version="$3" kind="$4"
    local branches avail

    if [ "$DRY_RUN" = 1 ]; then
        log_info "[dry-run] skip branch check for ${device}-${version}"
        return 0
    fi

    branches="$(list_remote_branches "$repo")"
    if printf '%s\n' "$branches" | grep -q "refs/heads/${device}-${version}\$"; then
        return 0
    fi

    avail="$(list_versions "$repo" "$device" | paste -sd' ' - || true)"
    die "$kind version $version not found in $repo (expected branch ${device}-${version}). available: ${avail:-none}"
}

# defconfig 名规则（与旧脚本一致）
defconfig_name() {
    printf '%s_defconfig\n' "${1//-/_}"
}

# devices/ 下的设备目录枚举
list_devices() {
    [ -d "$DEVICES_DIR" ] || die "devices directory not found: $DEVICES_DIR"
    find "$DEVICES_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort
}

device_exists() {
    [ -d "$DEVICES_DIR/$1" ]
}
