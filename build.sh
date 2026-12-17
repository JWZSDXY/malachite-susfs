#!/usr/bin/env bash
# malachite (Redmi Note 14 Pro 5G / MT6788) 6.1 内核：SukiSU-Nova + SUSFS，面向"隐藏性最好"
#
# 设计原则（每一条都是为了少留痕迹，见 README 的"泄露模型"）：
#   1. 版本串与原厂逐字节一致（setlocalversion 直接neutered，杜绝 '+'/git 后缀）
#   2. 编译配置 = 设备 /proc/config.gz 原样，只动"必须动"的几项
#   3. SUSFS 全套开关打开；MNT_ID_REORDER 关闭（non-GKI 会 bootloop）
#   4. 打完补丁先单文件编译 touched 对象，几十秒内暴露冲突，不浪费 20 分钟全量编译
set -euo pipefail

WORK=${WORK:-$(pwd)}
KROOT=$WORK/linux
BRANCH=${BRANCH:-malachite-u-oss}
SUSFS_BRANCH=${SUSFS_BRANCH:-gki-android14-6.1}
KSU_REPO=${KSU_REPO:-https://github.com/SukiSU-Nova/SukiSU-Nova}
KSU_REF=${KSU_REF:-main}
TARGET_SUBLEVEL=${TARGET_SUBLEVEL:-115}
TARGET_LOCAL=${TARGET_LOCAL:--android14-11-gfaa9b1b32a11-ab13269000}
USE_SUSFS=0
REJECTS=0

log(){ echo -e "\n==== $* ===="; }

stage_source(){
  log "1/7 拉取小米 alps 源码 ($BRANCH)"
  if [ ! -d "$KROOT" ]; then
    git clone --depth 1 -b "$BRANCH" https://github.com/MiCode/Xiaomi_Kernel_OpenSource.git "$KROOT"
  fi
  grep -E '^(VERSION|PATCHLEVEL|SUBLEVEL) ' "$KROOT/Makefile"
  rm -rf "$KROOT/.git"          # 否则 Kbuild 会给版本串加 '+' 或 git 后缀
  # 彻底钉死版本串来源
  printf '#!/bin/sh\nexit 0\n' > "$KROOT/scripts/setlocalversion"
  chmod +x "$KROOT/scripts/setlocalversion"
  echo "setlocalversion 已置空"
}

stage_ksu(){
  log "2/7 集成 SukiSU-Nova 驱动 ($KSU_REF)"
  # setup.sh 里硬编码了作者自建 git 服务器，CI 连不上：先自己从 GitHub 克隆好
  if [ ! -d "$KROOT/KernelSU" ]; then
    git clone "$KSU_REPO.git" "$KROOT/KernelSU"
  fi
  ( cd "$KROOT/KernelSU" && git fetch --unshallow 2>/dev/null || true; git checkout "$KSU_REF" 2>/dev/null || true )
  ( cd "$KROOT" && sh "$KROOT/KernelSU/kernel/setup.sh" "$KSU_REF" ) || true
  if [ ! -e "$KROOT/drivers/kernelsu" ]; then
    echo "!! setup.sh 未建立软链，手工接管"
    ln -sf ../KernelSU/kernel "$KROOT/drivers/kernelsu"
    grep -q kernelsu "$KROOT/drivers/Makefile" || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KROOT/drivers/Makefile"
    grep -q 'drivers/kernelsu/Kconfig' "$KROOT/drivers/Kconfig" || sed -i '/endmenu/i\source "drivers/kernelsu/Kconfig"' "$KROOT/drivers/Kconfig"
  fi
  ls -l "$KROOT/drivers/kernelsu"
  git -C "$KROOT/KernelSU" log -1 --oneline || true
}

# 打补丁：git apply -3 能自动吃上下文漂移；失败再退回 patch -F3
apply_patch(){
  local dir=$1 pat=$2 name=$3
  ( cd "$dir" && git apply --3way "$pat" ) 2>/tmp/ap.log && { echo "[+] $name: git apply -3 成功"; return 0; }
  ( cd "$dir" && patch -p1 -F3 --forward < "$pat" ) >/tmp/ap2.log 2>&1 && { echo "[+] $name: patch -F3 成功"; return 0; }
  local n
  n=$( (cd "$dir" && find . -name '*.rej' | wc -l) )
  echo "!! $name: 仍有 $n 个 hunk 被拒"
  ( cd "$dir" && find . -name '*.rej' | head -10 )
  grep -E 'FAILED|error:' /tmp/ap.log /tmp/ap2.log | head -20 || true
  REJECTS=$((REJECTS + n))
  return 1
}

stage_susfs(){
  log "3/7 应用 SUSFS 补丁 ($SUSFS_BRANCH)"
  set +e
  rm -rf /tmp/susfs
  git clone --depth 1 -b "$SUSFS_BRANCH" https://gitlab.com/simonpunk/susfs4ksu.git /tmp/susfs
  if [ ! -d /tmp/susfs/kernel_patches ]; then
    echo "!! SUSFS 仓库拉取失败，本轮只出 SukiSU 内核"; set -e; return 0
  fi
  ls /tmp/susfs/kernel_patches /tmp/susfs/kernel_patches/KernelSU

  local kp npat ok=1
  kp=$(ls /tmp/susfs/kernel_patches/KernelSU/*.patch 2>/dev/null | head -1)
  npat=$(ls /tmp/susfs/kernel_patches/50_add_susfs_in_*.patch 2>/dev/null | head -1)
  [ -n "${kp:-}" ] || { echo "!! 缺 KernelSU 侧补丁"; set -e; return 0; }
  [ -n "${npat:-}" ] || { echo "!! 缺内核侧补丁"; set -e; return 0; }

  apply_patch "$KROOT/KernelSU" "$kp" "KernelSU 侧" || ok=0
  cp /tmp/susfs/kernel_patches/fs/susfs.c "$KROOT/fs/" 2>/dev/null
  mkdir -p "$KROOT/include/linux"
  cp /tmp/susfs/kernel_patches/include/linux/*.h "$KROOT/include/linux/" 2>/dev/null
  apply_patch "$KROOT" "$npat" "内核侧" || ok=0

  if [ "$ok" = 1 ] && [ "$REJECTS" = 0 ]; then USE_SUSFS=1; fi
  set -e
  echo "USE_SUSFS=$USE_SUSFS REJECTS=$REJECTS"
}

stage_config(){
  log "4/7 配置对齐（只动必须动的项）"
  cp "$WORK/config-6.1.115" "$KROOT/.config"
  sed -i "s|^SUBLEVEL = .*|SUBLEVEL = $TARGET_SUBLEVEL|" "$KROOT/Makefile"
  sed -i "s|^CONFIG_LOCALVERSION=.*|CONFIG_LOCALVERSION=\"$TARGET_LOCAL\"|" "$KROOT/.config"
  sed -i 's|^CONFIG_LOCALVERSION_AUTO=y|# CONFIG_LOCALVERSION_AUTO is not set|' "$KROOT/.config"
  # 只出 Image：不能裁符号，原厂 245 个 .ko 全靠它
  sed -i 's|^CONFIG_TRIM_UNUSED_KSYMS=y|# CONFIG_TRIM_UNUSED_KSYMS is not set|' "$KROOT/.config"
  # CI 空间：去掉调试信息（不动 ABI/vermagic）
  for k in DEBUG_INFO DEBUG_INFO_DWARF4 DEBUG_INFO_BTF DEBUG_INFO_BTF_MODULES; do
    sed -i "s|^CONFIG_${k}=y|# CONFIG_${k} is not set|" "$KROOT/.config"
  done

  cd "$KROOT"
  ./scripts/config --file .config -e MODVERSIONS -e KSU
  if [ "$USE_SUSFS" = 1 ]; then
    ./scripts/config --file .config -e KSU_SUSFS \
      -e KSU_SUSFS_SUS_PATH -e KSU_SUSFS_SUS_MOUNT -e KSU_SUSFS_SUS_KSTAT \
      -e KSU_SUSFS_SUS_OVERLAYFS -e KSU_SUSFS_OPEN_REDIRECT -e KSU_SUSFS_TRY_UMOUNT \
      -e KSU_SUSFS_SUS_SU -e KSU_SUSFS_SUS_MAPS -e KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG \
      -e KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS -e KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT \
      -e KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT -e KSU_SUSFS_SUS_PATH_UID_FILTER \
      -d KSU_SUSFS_MNT_ID_REORDER
  fi
  make ARCH=arm64 LLVM=1 olddefconfig >/dev/null
  ./scripts/config --file .config -d KSU_SUSFS_MNT_ID_REORDER 2>/dev/null || true
  make ARCH=arm64 LLVM=1 olddefconfig >/dev/null

  echo "kernelrelease: $(make -s ARCH=arm64 LLVM=1 kernelrelease)"
  grep -E '^CONFIG_(MODVERSIONS|LOCALVERSION|TRIM_UNUSED_KSYMS|CFI_CLANG|KSU|KSU_SUSFS)' .config || true
}

stage_quickcheck(){
  log "5/7 快检：只编译被补丁改到的对象（几十秒暴露冲突）"
  cd "$KROOT"
  make -j"$(nproc)" ARCH=arm64 LLVM=1 \
    fs/susfs.o drivers/kernelsu/core/init.o drivers/kernelsu/runtime/ksud_integration.o \
    > /tmp/qc.log 2>&1 || { echo "!! 快检失败"; tail -60 /tmp/qc.log; exit 1; }
  echo "快检通过"
}

stage_build(){
  log "6/7 全量编译 Image"
  cd "$KROOT"
  make -j"$(nproc)" ARCH=arm64 LLVM=1 Image 2>&1 | tail -40
  ls -lh arch/arm64/boot/Image
  echo "--- 版本串自检 ---"
  strings arch/arm64/boot/Image | grep -m1 '^Linux version' || true
}

stage_out(){
  log "7/7 收集产物"
  mkdir -p "$WORK/out"
  cp "$KROOT/arch/arm64/boot/Image" "$WORK/out/" 2>/dev/null || true
  cp "$KROOT/.config" "$WORK/out/config-used" 2>/dev/null || true
  { echo "USE_SUSFS=$USE_SUSFS"; echo "REJECTS=$REJECTS";
    ( cd "$KROOT" && make -s ARCH=arm64 LLVM=1 kernelrelease ); } > "$WORK/out/build-meta.txt" 2>/dev/null || true
  find "$KROOT" -name '*.rej' -exec cp --parents {} "$WORK/out/" \; 2>/dev/null || true
  ls -lh "$WORK/out"
}

stage_source
stage_ksu
stage_susfs
stage_config
stage_quickcheck
stage_build
stage_out
echo -e "\n完成。SUSFS=$USE_SUSFS，被拒 hunk=$REJECTS"
