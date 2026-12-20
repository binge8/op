#!/bin/bash
# 本脚本由 workflow 复制到 openwrt/.diy/ 后 source 执行，cwd 为 openwrt。
DIY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 仅当目标文件存在时执行 sed；上游路径变动或对应包未装入时跳过，避免在 set -e 下中断脚本。
safe_sed() {
    local expr="$1" file="$2"
    if [ -f "$file" ]; then
        sed -i "$expr" "$file"
    fi
}

merge_package() {
    # 参数1是分支名，参数2是库地址，其后为子路径；所有文件下载到 package/openwrt-packages。
    local branch="$1" repo="$2"
    shift 2
    local rootdir localdir tmpdir
    rootdir="$(pwd)"
    localdir=package/openwrt-packages
    [ -d "$localdir" ] || mkdir -p "$localdir"
    tmpdir="$(mktemp -d)" || return 1
    git clone -b "$branch" --depth 1 --filter=blob:none --sparse "$repo" "$tmpdir"
    cd "$tmpdir" || return 1
    git sparse-checkout init --cone
    git sparse-checkout set "$@"
    mv -f "$@" "$rootdir/$localdir"
    cd "$rootdir" || return 1
    rm -rf "$tmpdir"
}

# 下载额外软件
merge_package main https://github.com/ophub/luci-app-amlogic luci-app-amlogic
merge_package main https://github.com/Openwrt-Passwall/openwrt-passwall luci-app-passwall
merge_package main https://github.com/Openwrt-Passwall/openwrt-passwall2 luci-app-passwall2
merge_package master https://github.com/lisaac/luci-app-dockerman applications/luci-app-dockerman
merge_package master https://github.com/lisaac/luci-lib-docker collections/luci-lib-docker
git clone --depth=1 -b master https://github.com/fabled/lua-maxminddb package/openwrt-packages/lua-maxminddb
# git clone --depth=1 -b dev https://github.com/fw876/helloworld package/openwrt-packages/helloworld
git clone --depth=1 -b main https://github.com/Openwrt-Passwall/openwrt-passwall-packages package/openwrt-packages/openwrt-passwall-packages
git clone --depth=1 -b main https://github.com/sirpdboy/luci-app-eqosplus package/openwrt-packages/luci-app-eqosplus
#git clone --depth=1 -b master https://github.com/tty228/luci-app-wechatpush package/openwrt-packages/luci-app-wechatpush

# 更新安装 feeds
./scripts/feeds update -a
./scripts/feeds install -a

# 删除重复软件包
rm -rf feeds/luci/applications/luci-app-passwall feeds/luci/applications/luci-app-passwall2 feeds/luci/applications/luci-app-dockerman
rm -f feeds/luci/applications/luci-app-airplay2/root/etc/config/shairport-sync \
      feeds/luci/applications/luci-app-airplay2/root/etc/init.d/shairport-sync

# 组装配置文件：基础配置 + j/l 片段
{ cat "$DIY_DIR/config/$FIRENAME1"; echo; cat "$DIY_DIR/config/${FIRENAME::1}g"; } > .config
chmod 775 .config

# 设置变量
# 用 heredoc 写入，避免提交说明含特殊字符或换行时破坏 GITHUB_ENV 的 KEY=VALUE 格式
{
  echo "Info<<EOF_INFO"
  git show -s --date=short --format="编译前的最后一次[➦主源码](https://github.com/coolsnowwolf/lede)更新记录:<br/>更新人: %an<br/>更新时间: %cd<br/>更新内容: %s<br/>哈希值: %H"
  echo "EOF_INFO"
} >> "$GITHUB_ENV"
echo "DATE=$(TZ=Asia/Shanghai date +%Y年%m月%d日%H时)" >> "$GITHUB_ENV"
if [ "$FIRENAME" = "jx64" ]; then
  echo "FIRENAME2=x64精简版" >> "$GITHUB_ENV"
  echo "FIRENAME3=5jx64" >> "$GITHUB_ENV"
elif [ "$FIRENAME" = "lx64" ]; then
  echo "FIRENAME2=x64懒人版" >> "$GITHUB_ENV"
  echo "FIRENAME3=3lx64" >> "$GITHUB_ENV"
elif [ "$FIRENAME" = "jarmv8" ]; then
  echo "FIRENAME2=armv8精简版" >> "$GITHUB_ENV"
  echo "FIRENAME3=4jarmv8" >> "$GITHUB_ENV"
elif [ "$FIRENAME" = "larmv8" ]; then
  echo "FIRENAME2=armv8懒人版" >> "$GITHUB_ENV"
  echo "FIRENAME3=2larmv8" >> "$GITHUB_ENV"
fi

if [ "$FIRENAME1" = "x64" ]; then
  # x86 修改固件名显示内核
  safe_sed 's/IMG_PREFIX:=/IMG_PREFIX:=k$(LINUX_VERSION)-/g' include/image.mk
  # x86 显示 CPU 型号
  safe_sed "s#h=\${g}' - '#h=#g" package/lean/autocore/files/x86/autocore
  # x86 使用 6.6 内核
  #safe_sed 's/KERNEL_PATCHVER:=6.1/KERNEL_PATCHVER:=6.6/g' target/linux/x86/Makefile
fi

# 修改 amlogic 更新库
if [ "$FIRENAME" = "jarmv8" ]; then
  safe_sed "s|amlogic_firmware_repo.*|amlogic_firmware_repo 'https://github.com/binge8/op'|g" package/openwrt-packages/luci-app-amlogic/root/etc/config/amlogic
  safe_sed "s|ARMv8|4jarmv8|g" package/openwrt-packages/luci-app-amlogic/root/etc/config/amlogic
elif [ "$FIRENAME" = "larmv8" ]; then
  safe_sed "s|amlogic_firmware_repo.*|amlogic_firmware_repo 'https://github.com/binge8/op'|g" package/openwrt-packages/luci-app-amlogic/root/etc/config/amlogic
  safe_sed "s|ARMv8|2larmv8|g" package/openwrt-packages/luci-app-amlogic/root/etc/config/amlogic
fi

# x86 首页显示编译时间
if [ "$FIRENAME1" = "x64" ]; then
  safe_sed 's/LEDE/Bin AutoBuild '"$(TZ=Asia/Shanghai date +%y.%m.%d)"' @ OpenWrt/g' package/lean/default-settings/files/zzz-default-settings
fi

# 修改默认 IP
safe_sed 's/192.168.1.1/192.168.7.1/g' package/base-files/luci/bin/config_generate

# 修改主机名
safe_sed 's/LEDE/Bin-Lean/g' package/base-files/luci/bin/config_generate

# 修改软件源
#safe_sed '/check_signature/d' package/system/opkg/Makefile
#safe_sed 's#downloads.openwrt.org#downloads.openwrt.org/releases/24.10.1#g' package/lean/default-settings/files/zzz-default-settings
#safe_sed 's#mirrors.tencent.com/lede#ipk.bdf6.cn/'"$FIRENAME1"'/bin#g' package/lean/default-settings/files/zzz-default-settings
#safe_sed '/openwrt_luci/d' package/lean/default-settings/files/zzz-default-settings

# 修改 zerotier、ftp、eqosplus 到服务菜单栏
safe_sed 's/vpn/services/g' feeds/luci/applications/luci-app-zerotier/root/usr/share/luci/menu.d/luci-app-zerotier.json
safe_sed 's/nas/services/g' feeds/luci/applications/luci-app-vsftpd/luasrc/controller/vsftpd.lua
safe_sed 's/NAS/Services/g' feeds/luci/applications/luci-app-vsftpd/luasrc/controller/vsftpd.lua
safe_sed 's#"Control"#"Services"#g' package/openwrt-packages/luci-app-eqosplus/luasrc/controller/eqosplus.lua
safe_sed 's#"control"#"services"#g' package/openwrt-packages/luci-app-eqosplus/luasrc/controller/eqosplus.lua

# ===== armv8: 修复新内核 xor-neon(-arm64) 模块漏打包 =====
# 现象：package/kernel/linux 打包报 “kmod-lib-xor is missing dependencies ... xor-neon-arm64.ko”。
# 原因：lede 的 lib.mk 仅按旧名 xor-neon.ko 探测；新内核改名/迁移后探测落空，FILES 只剩 xor.ko。
# 做法：编译前把 lib-xor 的 FILES 改为多路径通配，覆盖新旧命名与目录；幂等，失败仅告警不中断。
if [ "${FIRENAME1:-}" = "armv8" ]; then
  XOR_MK="package/kernel/linux/modules/lib.mk"
  if [ -f "$XOR_MK" ] && ! grep -q "XOR_NEON_GLOB" "$XOR_MK"; then
    if python3 - "$XOR_MK" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
if "XOR_NEON_GLOB" in s:
    print("already patched")
    sys.exit(0)
new = r'''define KernelPackage/lib-xor
  SUBMENU:=$(LIB_MENU)
  TITLE:=XOR blocks algorithm support
  HIDDEN:=1
  KCONFIG:=CONFIG_XOR_BLOCKS
  XOR_CORE_GLOB:=$(wildcard $(LINUX_DIR)/crypto/xor.ko $(LINUX_DIR)/lib/raid/xor/xor.ko)
  XOR_NEON_GLOB:=$(wildcard $(LINUX_DIR)/arch/$(LINUX_KARCH)/lib/xor-neon*.ko $(LINUX_DIR)/lib/raid/xor/xor-neon*.ko $(LINUX_DIR)/lib/raid/xor/$(LINUX_KARCH)/xor-neon*.ko)
  FILES:=$(XOR_CORE_GLOB) $(XOR_NEON_GLOB)
  AUTOLOAD:=$(call AutoProbe,xor)
endef'''
s2, n = re.subn(r"define KernelPackage/lib-xor\b.*?\nendef", new, s, count=1, flags=re.S)
assert n == 1, f"lib-xor block match={n}"
open(p, "w", encoding="utf-8").write(s2)
print("xor-neon packaging patched")
PY
    then
      echo "::notice::已修正 kmod-lib-xor 打包清单（xor-neon 通配）"
    else
      echo "::warning::kmod-lib-xor 补丁未应用（上游可能已调整），不中断编译"
    fi
  fi
fi
