#!/bin/bash
# ============================================================================
# hh-usb-gadget.sh —— 用 configfs 把板子枚举成 USB RNDIS 网卡
# 开机由 hh-usb-gadget.service 调用；手动调试: sudo hh-usb-gadget.sh
# ============================================================================
set -u

NAME="g1"
IFACE="usb0"
ADDR="192.168.137.1"
PREFIX=24
VENDOR_ID="0x0502"
PRODUCT_ID="0x3235"
MAC="02:00:00:00:00:02"
GADGET_ROOT="/sys/kernel/config/usb_gadget"

log() { echo "hh-usb-gadget: $*" >&2; }

# ----------------------------------------------------------------- configfs
if ! grep -qs configfs /proc/mounts; then
    mount -t configfs none /sys/kernel/config 2>/dev/null || true
fi
[ -d "$GADGET_ROOT" ] || { log "configfs 不可用（内核缺 CONFIG_CONFIGFS_FS）"; exit 1; }

modprobe libcomposite 2>/dev/null || true
modprobe usb_f_rndis  2>/dev/null || true

cd "$GADGET_ROOT" || exit 1

# ----------------------------------------------------------------- 创建 gadget
if [ -s "$NAME/UDC" ]; then
    log "gadget $NAME 已绑定 $(cat "$NAME/UDC")，跳过创建"
else
    # 上次异常退出可能留下半成品，尽量清干净（configfs 不支持 rm -rf）
    if [ -d "$NAME" ]; then
        log "清理残留的 $NAME"
        printf '' >"$NAME/UDC" 2>/dev/null || true
        rm -f "$NAME/configs/c1.1/rndis.rn0" 2>/dev/null || true
        rmdir "$NAME/functions/rndis.rn0" "$NAME/configs/c1.1" \
              "$NAME/strings/0x409" "$NAME" 2>/dev/null || true
    fi

    mkdir -p "$NAME" && cd "$NAME" || { log "创建 $NAME 失败"; exit 1; }

    echo "$VENDOR_ID"  >idVendor
    echo "$PRODUCT_ID" >idProduct
    echo 0x0200        >bcdUSB
    echo 0x0100        >bcdDevice

    mkdir -p strings/0x409
    echo "ployer-momo7"   >strings/0x409/serialnumber
    echo "hh-devices" >strings/0x409/manufacturer
    echo "RNDIS"      >strings/0x409/product

    mkdir -p functions/rndis.rn0
    echo "$MAC" >functions/rndis.rn0/dev_addr

    mkdir -p configs/c1.1
    ln -sf functions/rndis.rn0 configs/c1.1/ || { log "创建功能链接失败"; exit 1; }

    UDC_NAME="$(ls /sys/class/udc 2>/dev/null | head -n1)"
    [ -n "$UDC_NAME" ] || { log "找不到 UDC（内核缺 USB gadget 驱动）"; exit 1; }
    echo "$UDC_NAME" >UDC
    log "已绑定 $UDC_NAME"
fi

# ----------------------------------------------------------------- 网络
# usb0 在 rndis 功能绑定后由内核创建，给一点时间
i=0
while [ ! -e "/sys/class/net/$IFACE" ] && [ "$i" -lt 20 ]; do
    sleep 0.5
    i=$((i + 1))
done
[ -e "/sys/class/net/$IFACE" ] || { log "$IFACE 未出现"; exit 1; }

ip link set "$IFACE" up
ip addr replace "$ADDR/$PREFIX" dev "$IFACE"
log "$IFACE = $ADDR/$PREFIX"
