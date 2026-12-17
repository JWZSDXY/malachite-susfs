#!/usr/bin/env bash
# malachite (Redmi Note 14 Pro 5G / MT6788) 6.1 内核：ReSukiSU(原生 SUSFS) + SUSFS 内核补丁
#
# 为什么用 ReSukiSU 而不是 SukiSU-Nova 驱动：
#   susfs4ksu 的 KernelSU 侧补丁是照着官方 KernelSU 生成的（实测 0 个 hunk 失败），
#   而 SukiSU-Nova 的树已经分叉（syscall_hook_manager/lsm_hook/app_profile 等），实测 11 个 hunk 失败。
#   ReSukiSU 把 SUSFS 集成直接写进驱动（feature/selinux_hide_susfs.c 等），不需要再打 KSU 侧补丁。
#
# 设计原则（见 README 泄露模型）：
#   1. 版本串与原厂逐字节一致（setlocalversion 置空）
#   2. 编译配置 = 设备 /proc/config.gz 原样，只动必须动的项
#   3. SUSFS 全套开关打开；MNT_ID_REORDER 关闭（non-GKI 会 bootloop）
#   4. 打完补丁先单文件快检，几十秒暴露冲突
set -euo pipefail

WORK=${WORK:-$(pwd)}
KROOT=$WORK/linux
BRANCH=${BRANCH:-malachite-u-oss}
SUSFS_BRANCH=${SUSFS_BRANCH:-gki-android14-6.1}
KSU_REPO=${KSU_REPO:-https://github.com/ReSukiSU/ReSukiSU}
KSU_REF=${KSU_REF:-963810b}   # 固定到验证过的提交，避免上游 HEAD 变动导致不可复现
TARGET_SUBLEVEL=${TARGET_SUBLEVEL:-115}
TARGET_LOCAL=${TARGET_LOCAL:--android14-11-gfaa9b1b32a11-ab13269000}
USE_SUSFS=0
REJECTS=0
export LOCALVER="$TARGET_LOCAL"

# 编译者身份/时间对齐原厂 banner（原厂：build-user@build-host，#1 ... Tue Mar 25 14:48:16 UTC 2025）
export KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-build-user}
export KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-build-host}
export KBUILD_BUILD_VERSION=${KBUILD_BUILD_VERSION:-1}
export KBUILD_BUILD_TIMESTAMP=${KBUILD_BUILD_TIMESTAMP:-"Tue Mar 25 14:48:16 UTC 2025"}

# 编译器版本串也照抄原厂：banner 里 (Android (...) clang version 17.0.2 (...), LLD 17.0.2)
# 前一段是 Makefile 的 CC_VERSION_TEXT（对应 CONFIG_CC_VERSION_TEXT）；
# 注意不要在这里带 ", LLD x.y.z"，那一段由 mkcompile_h 用 `$LD -v` 自己拼（见下面 ld.lld 壳）。
CC_TEXT=${CC_TEXT:-'Android (10087095, +pgo, +bolt, +lto, -mlgo, based on r487747c) clang version 17.0.2 (https://android.googlesource.com/toolchain/llvm-project d9f89f4d16663d5012e5c09495f3b30ece3d2362)'}
export CC_VERSION_TEXT="$CC_TEXT"

log(){ echo -e "\n==== $* ===="; }

stage_source(){
  log "1/7 拉取小米 alps 源码 ($BRANCH)"
  if [ ! -d "$KROOT" ]; then
    git clone --depth 1 -b "$BRANCH" https://github.com/MiCode/Xiaomi_Kernel_OpenSource.git "$KROOT"
  fi
  grep -E '^(VERSION|PATCHLEVEL|SUBLEVEL) ' "$KROOT/Makefile"
  rm -rf "$KROOT/.git"
  # 版本串只由 LOCALVER 环境变量决定：把 setlocalversion 换成纯回显壳。
  # 注意：auto.conf 里的字符串可能不带引号，读文件去猜容易翻车（Run 9 就是这么挂的），
  # 所以直接从环境变量取，值就是 TARGET_LOCAL。
  cat > "$KROOT/scripts/setlocalversion" <<'EOS'
#!/bin/sh
# 只回显构建脚本给定的后缀，屏蔽 git/scm 自动后缀（'-dirty'、'+'、'-g<hash>'）
printf '%s' "${LOCALVER:-}"
EOS
  chmod +x "$KROOT/scripts/setlocalversion"
  echo "setlocalversion 已替换为 LOCALVER 回显壳（LOCALVER=$LOCALVER）"
}

stage_ksu(){
  log "2/7 集成 ReSukiSU 驱动（自带 SUSFS 集成）"
  if [ ! -d "$KROOT/KernelSU" ]; then
    git clone "$KSU_REPO.git" "$KROOT/KernelSU"
  fi
  ( cd "$KROOT/KernelSU" && git checkout "$KSU_REF" 2>/dev/null || true )
  # 复用其 setup.sh 只做"接线"（软链 + Kbuild/Kconfig 注册），它自带的 clone 地址在本仓库里指向自己
  ( cd "$KROOT" && sh "$KROOT/KernelSU/kernel/setup.sh" main ) || true
  if [ ! -e "$KROOT/drivers/kernelsu" ]; then
    echo "!! setup.sh 未建立软链，手工接管"
    ln -sf ../KernelSU/kernel "$KROOT/drivers/kernelsu"
    grep -q kernelsu "$KROOT/drivers/Makefile" || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$KROOT/drivers/Makefile"
    grep -q 'drivers/kernelsu/Kconfig' "$KROOT/drivers/Kconfig" || sed -i '/endmenu/i\source "drivers/kernelsu/Kconfig"' "$KROOT/drivers/Kconfig"
  fi
  ls -l "$KROOT/drivers/kernelsu"
  git -C "$KROOT/KernelSU" log -1 --oneline || true
  echo "--- 驱动自带 SUSFS 痕迹 ---"
  grep -rl "susfs" "$KROOT/KernelSU/kernel" --include=*.c --include=*.h 2>/dev/null | head -8 || true
}

stage_susfs(){
  log "3/7 打 SUSFS 内核补丁 ($SUSFS_BRANCH)"
  set +e
  rm -rf /tmp/susfs
  git clone --depth 1 -b "$SUSFS_BRANCH" https://gitlab.com/simonpunk/susfs4ksu.git /tmp/susfs
  if [ ! -d /tmp/susfs/kernel_patches ]; then
    echo "!! SUSFS 仓库拉取失败，本轮只出 ReSukiSU 内核"; set -e; return 0
  fi

  cp /tmp/susfs/kernel_patches/fs/susfs.c "$KROOT/fs/" 2>/dev/null
  mkdir -p "$KROOT/include/linux"
  cp /tmp/susfs/kernel_patches/include/linux/*.h "$KROOT/include/linux/" 2>/dev/null

  local npat
  npat=$(ls /tmp/susfs/kernel_patches/50_add_susfs_in_*.patch 2>/dev/null | head -1)
  [ -n "${npat:-}" ] || { echo "!! 缺内核侧补丁"; set -e; return 0; }
  ( cd "$KROOT" && patch -p1 -F3 --forward < "$npat" ) > /tmp/kp.log 2>&1
  REJECTS=$( (cd "$KROOT" && find . -name '*.rej' | wc -l) )
  echo "上游补丁被拒 hunk 数: $REJECTS（已知只有 fs/namespace.c 的 #1，由 patches/ 修掉）"

  # 打我们自己的修补补丁
  for f in "$WORK"/patches/*.patch; do
    [ -e "$f" ] || continue
    echo "应用 $f"
    ( cd "$KROOT" && patch -p1 -F3 --forward < "$f" ) || echo "!! $f 应用失败"
  done
  REJECTS=$( (cd "$KROOT" && find . -name '*.rej' | wc -l) )

  # GKI 专属宏兼容：susfs 上游补丁在 open_redirect 分支里用了 VMA_PAD_START()，
  # 那是 Google GKI 的「VMA padding」特性宏（alps/小米树没有该特性，全树搜不到定义）。
  # 无 padding 的内核里，映射区间就是 vm_start..vm_end，故等价替换。
  if grep -q "VMA_PAD_START" "$KROOT/fs/proc/task_mmu.c" 2>/dev/null; then
    sed -i 's/end = VMA_PAD_START(vma);/end = vma->vm_end;/' "$KROOT/fs/proc/task_mmu.c"
    echo "已替换 VMA_PAD_START -> vma->vm_end（GKI 专属宏）"
  fi
  if grep -rn "VMA_PAD_START" "$KROOT/fs" "$KROOT/mm" 2>/dev/null | head -3 | grep -q .; then
    echo "!! 仍有 VMA_PAD_START 残留"
    grep -rn "VMA_PAD_START" "$KROOT/fs" "$KROOT/mm" | head -3
  fi

  # susfs_def.h 必须存在，否则 namespace.c 编不过
  if [ -f "$KROOT/include/linux/susfs_def.h" ] && [ -f "$KROOT/fs/susfs.c" ]; then USE_SUSFS=1; fi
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
  want="6.1.${TARGET_SUBLEVEL}${TARGET_LOCAL}"
  got="$(make -s ARCH=arm64 LLVM=1 kernelrelease)"
  if [ "$got" != "$want" ]; then
    echo "!! 版本串不符：期望 $want，实际 $got（会泄露出自编译，必须修）"
    exit 1
  fi
  echo "版本串与原厂一致：$got"
  grep -E '^CONFIG_(MODVERSIONS|LOCALVERSION|TRIM_UNUSED_KSYMS|CFI_CLANG|KSU|KSU_SUSFS)' .config || true
}

stage_quickcheck(){
  log "5/7 快检：先生成 flask.h，再编 susfs 与整个驱动目录"
  cd "$KROOT"
  # flask.h / av_permissions.h 是 security/selinux 目录自己的生成物（genheaders），
  # `make prepare` 不生成它；而 kernelsu 驱动 include 了 security/selinux/ss/policydb.h，
  # 依赖 flask.h。所以必须先编一遍 security/selinux/，顺带也消除全量并行编译的竞态。
  make -j"$(nproc)" ARCH=arm64 LLVM=1 security/selinux/ > /tmp/qc0.log 2>&1 \
    || { echo "!! security/selinux 编译失败"; grep -E 'error|Error' /tmp/qc0.log | head -20; exit 1; }
  ls -l security/selinux/flask.h
  # 注意：selinux_hide_susfs.c 开头写明 "MUST be include by selinux_hide.c"，
  # 它不是独立编译单元，只能通过 drivers/kernelsu/ 目录整体编译来验证。
  make -j"$(nproc)" ARCH=arm64 LLVM=1 fs/susfs.o drivers/kernelsu/ > /tmp/qc.log 2>&1 \
    || { echo "!! 快检失败"; grep -E 'error|Error' /tmp/qc.log | head -30; tail -40 /tmp/qc.log; exit 1; }
  echo "快检通过：flask.h 就绪 + susfs.o + 整个 kernelsu 驱动目录编译成功"
}

stage_build(){
  log "6/7 全量编译 Image"
  cd "$KROOT"
  mkdir -p "$WORK/out"
  # 完整日志必须落盘：只 tail 会把真正的报错吞掉（并行编译的报错可能很早出现）
  set +e
  # -k：一次编译把所有报错都吐出来，避免"改一个坑、再等十分钟、再发现下一个坑"
  # CC_VERSION_TEXT 走命令行覆盖，确保 include/generated/compile.h 里的编译器串 = 原厂
  # mkcompile_h 用 `$LD -v` 取链接器版本拼进 banner（", LLD 17.0.6"），
  # 所以给 ld.lld 套一层只改 -v/--version 输出的壳，其余参数原样透传。
  REAL_LD="$(command -v ld.lld || true)"
  if [ -n "$REAL_LD" ]; then
    mkdir -p "$HOME/wrap"
    cat > "$HOME/wrap/ld.lld" <<EOS
#!/bin/sh
case "\$1" in
  -v|--version) echo "LLD 17.0.2 (compatible with GNU linkers)"; exit 0 ;;
esac
exec "$REAL_LD" "\$@"
EOS
    chmod +x "$HOME/wrap/ld.lld"
    export PATH="$HOME/wrap:$PATH"
    echo "ld.lld 版本串已伪装为 LLD 17.0.2（真实: $REAL_LD）"
  fi
  make -k -j"$(nproc)" ARCH=arm64 LLVM=1 CC_VERSION_TEXT="$CC_TEXT" Image > /tmp/build.log 2>&1
  rc=$?
  set -e
  cp /tmp/build.log "$WORK/out/build.log"
  tail -25 /tmp/build.log
  if [ "$rc" -ne 0 ]; then
    echo "!! 编译失败，抽取真实错误（去重）："
    grep -h -E "error:|fatal error|undefined reference|No rule to make" /tmp/build.log | sed 's/^[[:space:]]*//' | sort -u | head -60
    exit 1
  fi
  ls -lh arch/arm64/boot/Image
  echo "--- 版本串自检 ---"
  get_banner(){ grep -a -o 'Linux version [^[:cntrl:]]*' arch/arm64/boot/Image | head -1; }
  get_banner || true
  EXPECTED='Linux version 6.1.115-android14-11-gfaa9b1b32a11-ab13269000 (build-user@build-host) (Android (10087095, +pgo, +bolt, +lto, -mlgo, based on r487747c) clang version 17.0.2 (https://android.googlesource.com/toolchain/llvm-project d9f89f4d16663d5012e5c09495f3b30ece3d2362), LLD 17.0.2) #1 SMP PREEMPT Tue Mar 25 14:48:16 UTC 2025'
  ACTUAL="$(get_banner)"
  if [ "$ACTUAL" = "$EXPECTED" ]; then
    echo "banner 与原厂逐字节一致（$(printf '%s' "$ACTUAL" | wc -c) 字节）"
  else
    echo "!! banner 与原厂不一致："
    echo "  期望: $EXPECTED"
    echo "  实际: $ACTUAL"
  fi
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
