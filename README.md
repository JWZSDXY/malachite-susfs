# malachite-susfs

Redmi Note 14 Pro 5G（`malachite` / MT6788 / Android 15 / HyperOS `OS2.0.213.0.VOOCNXM`）的**隐藏优先**内核构建方案：
小米 alps 6.1 源码 + **SukiSU-Nova** 驱动 + **SUSFS**，目标是在 Maple / 春秋等检测工具下把 root 痕迹压到最低。

## 为什么另起一个仓库

前一个仓库 `malachite-kernel` 只验证了「CI 能编出能用的 Image」（Run 8/9 成功）。
本仓库是**隐藏性版本**：把 SUSFS 真正打进去，并且把"编译产物本身会泄露什么"逐项处理掉。

## 泄露模型：一个 root 内核会在哪些地方留痕

| 层面 | 泄露点 | 本仓库的处理 |
| --- | --- | --- |
| 版本串 | `uname -r` 与原厂不同（多 `+`、多 git hash）→ 检测工具一眼命中 | 清空 `scripts/setlocalversion`，`CONFIG_LOCALVERSION` 写死原厂串，产物必须逐字节等于 `6.1.115-android14-11-gfaa9b1b32a11-ab13269000` |
| 符号表 | `kallsyms` 里出现 `ksu_*` / `susfs_*` | SUSFS `KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS`（新版在 `scripts/kallsyms.c` 生成阶段就删掉，运行时根本不存在） |
| 挂载表 | `/proc/mounts`、`/proc/self/mountinfo` 里的 KSU/SUSFS 挂载点 | `KSU_SUSFS_SUS_MOUNT` + `AUTO_ADD_SUS_KSU_DEFAULT_MOUNT` + `AUTO_ADD_SUS_BIND_MOUNT` |
| 路径 | `/data/adb/`、模块目录、`/sdcard` 里的可疑路径 | `KSU_SUSFS_SUS_PATH`（+ `SUS_PATH_UID_FILTER` 只对指定 uid 生效，降低误伤） |
| stat/kstat | 文件 mtime/size/inode 被改过（hide 类模块的常见破口） | `KSU_SUSFS_SUS_KSTAT` |
| 重定向 | 打开被重定向文件的痕迹 | `KSU_SUSFS_OPEN_REDIRECT` |
| 卸载 | 卸载 KSU 后 mount 残留 | `KSU_SUSFS_TRY_UMOUNT` |
| maps | `/proc/pid/maps` 里的注入库路径 | `KSU_SUSFS_SUS_MAPS` |
| overlayfs | 叠加层路径暴露 | `KSU_SUSFS_SUS_OVERLAYFS` |
| 命令行 | `ro.boot.*` / cmdline 里的解锁、调试标志 | `KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG` |
| 编译信息 | `.debug_*`、BTF、编译机名 | 关 `DEBUG_INFO*`、`DEBUG_INFO_BTF*` |
| vendor 模块 | 245 个原厂 `.ko` 的 vermagic / symbol CRC 必须对得上 | `MODVERSIONS=y` 保持不变、`TRIM_UNUSED_KSYMS` 关闭（不能裁符号） |
| 已知地雷 | `MNT_ID_REORDER` 在 non-GKI 设备上会 bootloop | 强制 `-d KSU_SUSFS_MNT_ID_REORDER` |

## 构建产物

`out/` 里会有：

- `Image` —— 裸内核（30 MB 左右），刷机前要用 `repack_boot.py` 塞回原厂 `boot.img`
- `config-used` —— 实际参与编译的配置（用于核对有没有被 Kconfig 偷偷改掉）
- `build-meta.txt` —— `USE_SUSFS` / `REJECTS` / `kernelrelease`
- `*.rej` —— 补丁被拒的 hunk（有就说明 SUSFS 没打全）

## 刷机（重要）

原厂 `boot.img` 是 **Android boot header v4 + LZ4 legacy 压缩内核**，不能直接塞裸 `Image`。

```bash
# 1) 本地重打包（保留原厂 4KB 头、AVB vbmeta 与 footer 的绝对偏移）
python repack_boot.py boot.img Image boot_new.img

# 2) 刷入（当前 slot 是 _a）
adb reboot bootloader
fastboot flash boot_a boot_new.img
fastboot reboot
```

回滚：

```bash
fastboot flash boot_a boot.img   # 原厂备份
```

## 说明

- 未上锁 BL（`ro.boot.flash.locked=0`）时，AVB 校验失败通常只影响"设备已解锁"警告，不影响启动；如果卡开机，先回滚再排查。
- 补丁若被拒（`REJECTS>0`），`USE_SUSFS=0`，产出的仍是可用的 SukiSU 内核，只是没有 SUSFS 层。
