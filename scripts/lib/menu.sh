#!/bin/bash
# ============================================================================
# scripts/lib/menu.sh —— 交互菜单
#
# 界面写法完全对齐 orangepi-xunlong/OrangePi_Build（Build_OrangePi.sh / lib/general.sh）：
#   - whiptail，只用 --title，不覆盖任何主题配色（用 whiptail 默认主题）
#   - 菜单项为 "数字 tag" + "名称描述"
#   - --cancel-button Finish --ok-button Select
#   - 窗口小尺寸，宽度 60
#   - 选择结果用 "3>&1 1>&2 2>&3" 捕获
# ============================================================================

MENU_TITLE="hh-devices Build System"
MENU_WIDTH=60

# whiptail 在用户按 Finish(取消按钮) / ESC 时返回非 0。此时绝不能让空值当成
# 选中结果继续往下走（空 tag 会让 $((idx - 1)) 变成 -1，取到数组最后一项，
# 表现为"点了 Finish 反而跳到下一页"）。统一由 menu_abort 正常结束脚本。
menu_abort() {
    printf '\n' >&2
    if declare -F log_info >/dev/null 2>&1; then
        log_info "cancelled by user (Finish), exit"
    else
        printf 'cancelled by user (Finish), exit\n' >&2
    fi
    exit 0
}

_whiptail_guard() {
    command -v whiptail >/dev/null 2>&1 \
        || die "whiptail is required for the interactive menu (apt install whiptail)"
    [ -t 0 ] || die "no interactive terminal; pass options on the command line (see build.sh --help)"
}

require_menu_tty() {
    command -v whiptail >/dev/null 2>&1 \
        || die "whiptail is required for the interactive menu (apt install whiptail)"
    [ -t 0 ] || die "no interactive terminal; pass options on the command line (see build.sh --help)"
}

_menu_height() {
    local list_h="$1"
    local lines=24
    if command -v tput >/dev/null 2>&1; then
        lines="$(tput lines 2>/dev/null || echo 24)"
    fi
    case "$lines" in ''|*[!0-9]*) lines=24 ;; esac

    local height=$((list_h + 8))
    if [ "$height" -gt "$((lines - 2))" ]; then
        height=$((lines - 2))
    fi
    if [ "$height" -lt 10 ]; then
        height=10
    fi
    printf '%s\n' "$height"
}

# menu_show <title> <message> [height] [width]
menu_show() {
    local title="$1" message="$2" height="${3:-12}" width="${4:-$MENU_WIDTH}"
    _whiptail_guard
    whiptail --title "$title" --msgbox "$message" "$height" "$width" || true
}

# menu_select <title> <prompt> <list-height> <tag1> <desc1> [tag2 desc2 ...]
# 返回被选中项的 tag；用户取消（Finish/ESC）时返回 1 且不输出任何内容
menu_select() {
    local title="$1" prompt="$2" list_h="$3"
    shift 3
    [ "$#" -ge 2 ] || die "menu_select: at least one item pair is required"

    _whiptail_guard

    local height
    height="$(_menu_height "$list_h")"

    local def_args=()
    if [ -n "${MENU_DEFAULT:-}" ]; then
        def_args=(--default-item "$MENU_DEFAULT")
    fi

    local out
    if ! out="$(whiptail --title "$title" \
            "${def_args[@]}" \
            --cancel-button "Finish" --ok-button "Select" \
            --menu "$prompt" "$height" "$MENU_WIDTH" "$list_h" \
            "$@" 3>&1 1>&2 2>&3)"; then
        MENU_DEFAULT=""
        return 1
    fi
    if [ -z "$out" ]; then
        MENU_DEFAULT=""
        return 1
    fi

    printf '%s\n' "$out"
}

# menu_input <title> <prompt> <default>
# 返回输入内容；用户取消（Finish/ESC）时返回 1
menu_input() {
    local title="$1" prompt="$2" default="${3:-}"
    _whiptail_guard

    local out
    if ! out="$(whiptail --title "$title" \
            --cancel-button "Finish" --ok-button "OK" \
            --inputbox "$prompt" 10 "$MENU_WIDTH" "$default" 3>&1 1>&2 2>&3)"; then
        return 1
    fi
    printf '%s\n' "$out"
}

# menu_password <title> <prompt>：输入并确认，不回显
# 返回密码；用户取消（Finish/ESC）时返回 1
menu_password() {
    local title="$1" prompt="$2"
    _whiptail_guard

    local p1 p2
    if ! p1="$(whiptail --title "$title" \
            --cancel-button "Finish" --ok-button "OK" \
            --passwordbox "$prompt" 10 "$MENU_WIDTH" 3>&1 1>&2 2>&3)"; then
        return 1
    fi
    if ! p2="$(whiptail --title "$title" \
            --cancel-button "Finish" --ok-button "OK" \
            --passwordbox "Please input the password again" 10 "$MENU_WIDTH" 3>&1 1>&2 2>&3)"; then
        return 1
    fi

    [ -n "$p1" ] || die "password must not be empty"
    [ "$p1" = "$p2" ] || die "passwords do not match"
    printf '%s\n' "$p1"
}

# menu_confirm <title> <body> —— 返回 0 表示确认
menu_confirm() {
    local title="$1" body="$2"
    _whiptail_guard
    whiptail --title "$title" \
        --cancel-button "Cancel" --yes-button "Build" \
        --yesno "$body" 20 "$MENU_WIDTH" 3>&1 1>&2 2>&3
}
