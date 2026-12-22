#!/bin/bash
set -euo pipefail

# 修改默认 LAN IP 为 10.1.0.1
sed -i 's/192.168.1.1/10.1.0.1/g' package/base-files/files/bin/config_generate

# 清理 feeds 中冲突的 mosdns 源码及悬空软链接
rm -rf package/luci-app-mosdns package/mosdns package/geo2txt
rm -rf feeds/luci/applications/luci-app-mosdns feeds/packages/net/mosdns
rm -rf package/feeds/luci/luci-app-mosdns package/feeds/packages/mosdns

# 引入 sbwml/luci-app-mosdns (v5)
git clone --depth=1 -b v5 --single-branch --filter=blob:none --sparse \
  https://github.com/sbwml/luci-app-mosdns.git mosdns-src
(
  cd mosdns-src
  git sparse-checkout set luci-app-mosdns mosdns geo2txt
)
mv -f mosdns-src/luci-app-mosdns mosdns-src/mosdns mosdns-src/geo2txt package/
rm -rf mosdns-src

# 引入 EasyTier（仅保留 easytier-noweb 与 luci-app-easytier，排除 easytier-web）
rm -rf package/easytier-pkg package/luci-app-easytier package/easytier package/easytier-noweb
git clone --depth=1 https://github.com/EasyTier/luci-app-easytier.git package/easytier-pkg
rm -rf package/easytier-pkg/easytier package/easytier-pkg/.git
