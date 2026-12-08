# HH-DEVICES

![kernel](https://img.shields.io/badge/kernel-geekchun%2Flinux-blue?style=flat-square)
![u-boot](https://img.shields.io/badge/u--boot-geekchun%2Fu--boot-blue?style=flat-square)
![ubuntu](https://img.shields.io/badge/ubuntu-22.04.5-E95420?style=flat-square)
![arch](https://img.shields.io/badge/arch-armhf%20%7C%20arm64-informational?style=flat-square)

</div>

这是一个对各种电子垃圾设备进行主线linux系统适配的仓库，可以通过build.sh一键构建出可以启动的tf卡镜像。
---

## 快速开始

```bash
git clone https://github.com/geekchun/hh-devices.git
cd hh-devices
./build.sh
```

进入图形化界面选择各组件版本，自动开始全流程构建。

依赖由 `build.sh` 自行检查安装，手动装：

```bash
sudo apt install -y build-essential bc bison flex libssl-dev libncurses-dev \
  libgnutls28-dev uuid-dev swig python3-dev python3-setuptools python3-pyelftools \
  device-tree-compiler u-boot-tools sunxi-tools \
  gcc-arm-linux-gnueabihf binutils-arm-linux-gnueabihf \
  wget curl rsync xz-utils cpio kmod qemu-user-static binfmt-support whiptail
```

`arm64` 板子把 `gcc-arm-linux-gnueabihf` 换成 `gcc-aarch64-linux-gnu`。

---

## 编译命令

| 命令 | 作用 |
|---|---|
| `./build.sh` | 交互菜单 |
| `./build.sh --config out/configs/last.conf` | 复用上次配置 |
| `./build.sh --target full --device fspad-733 --password ***` | 一条命令出完整镜像 |
| `./build.sh --no-menu --target kernel --device fspad-733 --kernel-version v6.18` | 全参数指定 |
| `./build.sh --dry-run` | 只打印计划 |
| `./build.sh --list-devices` | 列出板子 |
| `./build.sh --list-versions --device fspad-733` | 列出可用版本 |
| `./build.sh clean` | 删构建产物，保留源码树、下载缓存、基础包 |
| `./build.sh clean all` | 删整个 `out/` |

---

## 仓库结构

| 路径 | 职责 |
|---|---|
| `build.sh` | 构建入口，菜单 + 命令行 |
| `config/build.conf` | 公共配置：仓库地址、镜像源、包集合、宿主依赖 |
| `devices/<board>/board.conf` | 板级配置，覆盖 `build.conf` 同名字段 |
| `devices/<board>/hardware/` | 设备逆向资料 |
| `devices/<board>/rootfs/` | `packages.list` / `overlay/` / `setup.sh` / `files.map` |
| `scripts/build/uboot.sh` | U-Boot + SPL |
| `scripts/build/kernel.sh` | 内核 + DTB + 模块安装 |
| `scripts/build/rootfs.sh` | 公共基础包（server / desktop） |
| `scripts/build/rootfs-overlay.sh` | 基础包 → 板级成品 |
| `scripts/build/image.sh` | 打包 TF 卡镜像 |
| `scripts/lib/common.sh` | 目录布局、日志、提权、挂载、下载 |
| `scripts/lib/versions.sh` | 远端分支列表与缓存 |
| `scripts/lib/menu.sh` | whiptail 菜单封装 |
| `scripts/tools/enter-rootfs.sh` | 挂载并进入板级 rootfs |
| `scripts/tools/sync-sysroot.sh` | 同步 sysroot 到宿主机 |
| `out/` | 构建产物，`.gitignore` 已忽略 |

---

## 构建流水线

| 阶段 | 输入 | 输出 |
|---|---|---|
| ① uboot | `geekchun/u-boot` 分支 | `out/<board>/uboot/` |
| ② kernel | `geekchun/linux` 分支 | `out/<board>/kernel/` |
| ③ rootfs | Ubuntu Base + 包集合 | `out/rootfs/*.tar.gz` |
| ④ overlay | ③ 的 tar + 板级配置 + ② 的模块 | `out/<board>/rootfs/` |
| ⑤ image | ④ 的目录 + ①② 的产物 | `out/<board>/image/*.img` |

基础包按 `(ubuntu 版本, server|desktop, 架构)` 隔离。`desktop` 从 `server` 派生。

---

## 构建产物

```
out/
├── dl/                             # 下载缓存
├── src/                            # 上游源码树（内核 / U-Boot）
├── logs/                           # 阶段日志
├── configs/                        # 保存的构建配置 + last.conf
├── rootfs/                         # 公共基础包
│   ├── ubuntu-22.04.5-server-armhf.tar.gz
│   ├── ubuntu-22.04.5-server-armhf.tar.gz.stamp
│   ├── ubuntu-22.04.5-desktop-armhf.tar.gz
│   └── ubuntu-22.04.5-desktop-armhf.tar.gz.stamp
└── <board>/
    ├── obj/{kernel,uboot}/         # out-of-tree 构建树
    ├── kernel/{zImage,dtbs,modules,.version}
    ├── uboot/{u-boot-sunxi-with-spl.bin,.version}
    ├── rootfs/                     # 板级成品
    ├── rootfs.stamp
    └── image/<board>-linux<ver>-ubuntu<ver>-<server|desktop>-tfcard.img
```

---

## TF 卡镜像

```
┌─────────────┬──────────────────────┬─────────────────────────────────┐
│    MBR      │   U-Boot @ 8 KiB     │ p1: boot (FAT) │ p2: rootfs    │
│  512 bytes  │   含 SPL，随平台命名  │ 默认 16 MiB    │ ext4          │
└─────────────┴──────────────────────┴─────────────────────────────────┘
```
首次启动会自动扩容。
---

## 板级配置

`devices/<board>/board.conf` 只写板子固有属性，没写的沿用 `config/build.conf`。

| 字段 | 说明 |
|---|---|
| `BOARD_ARCH` | `armhf` / `arm64`，一次决定 `ARCH`、`CROSS_COMPILE`、`UBUNTU_ARCH` |
| `TARGET_HOSTNAME` | 目标系统主机名 |
| `TARGET_USER` | 目标用户，缺省取公共值 |
| `KERNEL_DEFCONFIG` | 缺省 `<板名，- 换 _>_defconfig` |
| `UBOOT_DEFCONFIG` | 同上 |
| `DTB_NAME` | 打进 boot 分区的设备树文件名 |
| `IMAGE_SIZE_MIB` | 镜像总容量，留空按 rootfs 占用自动算 |

---

## 自定义

| 需求 | 做法 |
|---|---|
| 新增一块板 | 建 `devices/<board>/`，写 `board.conf`，建 `rootfs/`；内核 / U-Boot 仓库需有对应 `<board>-v*` 分支 |
| 改公共软件包 | 改 `config/build.conf` 的 `ROOTFS_PKGS_BASE` / `ROOTFS_PKGS_DESKTOP` |
| 加板级软件包 | 写 `devices/<board>/rootfs/packages.list`，一行一个，`#` 注释 |
| 替换板级文件 | 放进 `devices/<board>/rootfs/overlay/`，路径原样铺到根目录，属主自动改 root |
| 加板级初始化逻辑 | 写 `devices/<board>/rootfs/setup.sh`，chroot 内以 root 执行 |
| 搬硬件资料进系统 | 写 `devices/<board>/rootfs/files.map`，每行 `<源> <目标绝对路径>` |
| 换内核 / U-Boot 版本 | 菜单选，或 `--kernel-version` / `--uboot-version` |
| 改基础系统版本 | 改 `UBUNTU_VERSION` / `UBUNTU_RELEASE`，或 `--rootfs-version` |

---
