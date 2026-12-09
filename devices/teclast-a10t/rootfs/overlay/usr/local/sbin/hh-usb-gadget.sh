#!/bin/sh
# hh-usb-gadget.sh —— 把板子枚举成 USB RNDIS 网卡
# 开机由 hh-usb-gadget.service 调用；手动调试: sudo hh-usb-gadget.sh
# 配置参考: https://whycan.com/t_6242.html
set -u

G=/sys/kernel/config/usb_gadget/g1
MAC=02:00:00:00:00:03

log() { echo "hh-usb-gadget: $*" >&2; }

for m in sunxi configfs libcomposite u_ether usb_f_rndis; do
    modprobe "$m" 2>/dev/null || true
done
grep -qs configfs /proc/mounts || mount -t configfs none /sys/kernel/config 2>/dev/null || true
[ -d /sys/kernel/config/usb_gadget ] || { log "内核缺 configfs"; exit 1; }

if [ -s "$G/UDC" ]; then
    log "已绑定 $(cat "$G/UDC")"
else
    # 上次异常退出可能留下半成品；configfs 不能 rm -rf，只能自底向上 rmdir
    if [ -d "$G" ]; then
        printf '' >"$G/UDC" 2>/dev/null || true
        rm -f "$G/configs/c1.1/rndis.rn0" 2>/dev/null || true
        rmdir "$G"/functions/rndis.rn0 "$G"/configs/c1.1 "$G" 2>/dev/null || true
    fi

    mkdir -p "$G" && cd "$G" || { log "创建 $G 失败"; exit 1; }

    # Linux-USB Ethernet/RNDIS Gadget 的标准 ID。
    # Windows 的 RNDIS INF 是按这个硬件 ID 匹配的，比 usbser 的兼容 ID 优先级高。
    echo 0x0525 > idVendor
    echo 0xa4a2 > idProduct

    mkdir -p strings/0x409
    echo "teclast-a10t"   > strings/0x409/serialnumber
    echo "hh-devices" > strings/0x409/manufacturer
    echo "RNDIS"      > strings/0x409/product

    mkdir -p functions/rndis.rn0
    echo "$MAC" > functions/rndis.rn0/dev_addr

    mkdir -p configs/c1.1
    ln -s functions/rndis.rn0 configs/c1.1/

    UDC=$(ls /sys/class/udc 2>/dev/null | head -n1)
    [ -n "$UDC" ] || { log "找不到 UDC（内核缺 gadget 驱动）"; exit 1; }
    echo "$UDC" > UDC
    log "已绑定 $UDC"
fi

# usb0 由 rndis 功能创建，等它出现即可；地址交给 systemd-networkd 分配
# （/etc/systemd/network/10-usb0.network，DHCP=ipv4）
i=0
while [ ! -e /sys/class/net/usb0 ] && [ "$i" -lt 20 ]; do
    sleep 0.5
    i=$((i + 1))
done
[ -e /sys/class/net/usb0 ] || { log "usb0 未出现"; exit 1; }
log "usb0 已就绪，等待 systemd-networkd 分配地址"
