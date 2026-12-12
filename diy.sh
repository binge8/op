#!/bin/bash
# 本脚本由 workflow 复制到 openwrt/.diy/ 后 source 执行，cwd 为 openwrt。
DIY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

merge_package(){
    # 参数1是分支名,参数2是库地址,参数3是子路径。所有文件下载到openwrt/package/openwrt-packages路径。
    # 同一个仓库下载多个文件夹直接在后面跟文件名或路径，空格分开。
    branch=$1 curl=$2 && shift 2
    rootdir=$(pwd)
    localdir=package/openwrt-packages
    [ -d $localdir ] || mkdir -p $localdir
    tmpdir=$(mktemp -d) || exit 1
    git clone -b $branch --depth 1 --filter=blob:none --sparse $curl $tmpdir
    cd $tmpdir
    git sparse-checkout init --cone
    git sparse-checkout set $@
    mv -f $@ $rootdir/$localdir
	cd $rootdir && rm -rf $tmpdir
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

# 临时修复moudns哈希值
# sed -i 's/f4bfe53a63980698addb0505d706422e66df2ea44860bfc52dd8b837b3dc1c5c/0302a685db2a6c3c09af7bf4ff0dffd24f1e583383a47f064564f5270033671b/g' package/openwrt-packages/helloworld/mosdns/Makefile

if [ "${FIRENAME::1}" = "j" ];then
  rm -rf package/openwrt-packages/helloworld
fi

# 利用mnt空间
# dl、feeds 已由工作流在缓存还原前用 sudo 预建（/mnt 属 root），这里只建软链；
# staging_dir、build_dir 无处预建，仍需自己 mkdir。
ln -sf /mnt/openwrt/dl dl
sudo mkdir -p -m 777 /mnt/openwrt/staging_dir && ln -sf /mnt/openwrt/staging_dir staging_dir
ln -sf /mnt/openwrt/feeds feeds
sudo mkdir -p -m 777 /mnt/openwrt/build_dir && ln -sf /mnt/openwrt/build_dir build_dir

# 更新安装feeds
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
useVersionInfo=$(git show -s --date=short --format="编译前的最后一次[➦主源码](https://github.com/coolsnowwolf/lede)更新记录:<br/>更新人: %an<br/>更新时间: %cd<br/>更新内容: %s<br/>哈希值: %H")
echo "Info=$useVersionInfo" >> $GITHUB_ENV
echo "DATE=$(TZ=Asia/Shanghai date +%Y年%m月%d日%H时)" >> $GITHUB_ENV
if [ "$FIRENAME" = "jx64" ];then
  echo "FIRENAME2=x64精简版" >> $GITHUB_ENV
  echo "FIRENAME3=5jx64" >> $GITHUB_ENV
elif [ "$FIRENAME" = "lx64" ];then
  echo "FIRENAME2=x64懒人版" >> $GITHUB_ENV
  echo "FIRENAME3=3lx64" >> $GITHUB_ENV
elif [ "$FIRENAME" = "jarmv8" ];then
  echo "FIRENAME2=armv8精简版" >> $GITHUB_ENV
  echo "FIRENAME3=4jarmv8" >> $GITHUB_ENV
elif [ "$FIRENAME" = "larmv8" ];then
  echo "FIRENAME2=armv8懒人版" >> $GITHUB_ENV
  echo "FIRENAME3=2larmv8" >> $GITHUB_ENV
fi

if [ "$FIRENAME1" = "x64" ];then
  # x86修改固件名显示内核
  sed -i 's/IMG_PREFIX:=/IMG_PREFIX:=k$(LINUX_VERSION)-/g' include/image.mk
  # x86显示CPU型号
  sed -i "s#h=\${g}' - '#h=#g" package/lean/autocore/files/x86/autocore
  # x86使用6.6内核
  #sed -i 's/KERNEL_PATCHVER:=6.1/KERNEL_PATCHVER:=6.6/g' target/linux/x86/Makefile
fi
  # 修改amlogic更新库
if [ "$FIRENAME" = "jarmv8" ];then
  sed -i "s|amlogic_firmware_repo.*|amlogic_firmware_repo 'https://github.com/binge8/op'|g" package/openwrt-packages/luci-app-amlogic/root/etc/config/amlogic
  sed -i "s|ARMv8|4jarmv8|g" package/openwrt-packages/luci-app-amlogic/root/etc/config/amlogic
elif [ "$FIRENAME" = "larmv8" ];then
  sed -i "s|amlogic_firmware_repo.*|amlogic_firmware_repo 'https://github.com/binge8/op'|g" package/openwrt-packages/luci-app-amlogic/root/etc/config/amlogic
  sed -i "s|ARMv8|2larmv8|g" package/openwrt-packages/luci-app-amlogic/root/etc/config/amlogic
fi

# x86首页显示编译时间
if [ "$FIRENAME1" = "x64" ];then
  sed -i 's/LEDE/Bin AutoBuild '"$(TZ=Asia/Shanghai date +%y.%m.%d)"' @ OpenWrt/g' package/lean/default-settings/files/zzz-default-settings
fi

# 修改默认IP
sed -i 's/192.168.1.1/192.168.7.1/g' package/base-files/luci/bin/config_generate

# 修改主机名
sed -i 's/LEDE/Bin-Lean/g' package/base-files/luci/bin/config_generate

# 修改软件源
#sed -i '/check_signature/d' package/system/opkg/Makefile
#sed -i 's#downloads.openwrt.org#downloads.openwrt.org/releases/24.10.1#g' package/lean/default-settings/files/zzz-default-settings
#sed -i 's#mirrors.tencent.com/lede#ipk.bdf6.cn/'"$FIRENAME1"'/bin#g' package/lean/default-settings/files/zzz-default-settings
#sed -i '/openwrt_luci/d' package/lean/default-settings/files/zzz-default-settings

# 修改zerotier，ftp,eqosplus到服务菜单栏
sed -i 's/vpn/services/g' feeds/luci/applications/luci-app-zerotier/root/usr/share/luci/menu.d/luci-app-zerotier.json
sed -i 's/nas/services/g' feeds/luci/applications/luci-app-vsftpd/luasrc/controller/vsftpd.lua
sed -i 's/NAS/Services/g' feeds/luci/applications/luci-app-vsftpd/luasrc/controller/vsftpd.lua
sed -i 's#"Control"#"Services"#g' package/openwrt-packages/luci-app-eqosplus/luasrc/controller/eqosplus.lua
sed -i 's#"control"#"services"#g' package/openwrt-packages/luci-app-eqosplus/luasrc/controller/eqosplus.lua
