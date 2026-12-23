#!/bin/bash
set -euo pipefail

REPO_URL="${REPO_URL:-https://github.com/LiBwrt/openwrt-6.x.git}"
REPO_BRANCH="${REPO_BRANCH:-25.12-nss}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPENWRT_DIR="${OPENWRT_DIR:-$PWD/openwrt}"
CONFIG_FILE="${CONFIG_FILE:-$SCRIPT_DIR/configs/zn-m2-nss-sqm.config}"
DIY_SCRIPT="${DIY_SCRIPT:-$SCRIPT_DIR/diy-zn-m2.sh}"
OUT_DIR="${OUT_DIR:-$PWD/output}"
JOBS="${JOBS:-$(nproc)}"
PROXY="${PROXY:-}"

if [ -n "$PROXY" ]; then
  export http_proxy="$PROXY"
  export https_proxy="$PROXY"
  export HTTP_PROXY="$PROXY"
  export HTTPS_PROXY="$PROXY"
  export no_proxy="localhost,127.0.0.1"
  export NO_PROXY="localhost,127.0.0.1"
fi

log() {
  echo "[$(date '+%F %T')] $*"
}

# 被 Ctrl-C / tmux kill-session 中断时直接退出，
# 避免 compile 阶段把中断误判成“并行失败”而自动回退 make -j1 V=s 单线程重跑
trap 'log "Interrupted by signal; aborting without single-threaded retry"; exit 130' INT TERM HUP

stage_clone() {
  if [ ! -d "$OPENWRT_DIR/.git" ]; then
    log "Cloning $REPO_URL ($REPO_BRANCH) into $OPENWRT_DIR"
    git clone --depth 1 -b "$REPO_BRANCH" "$REPO_URL" "$OPENWRT_DIR"
  else
    log "Source already exists at $OPENWRT_DIR, skipping clone"
  fi
  (
    cd "$OPENWRT_DIR"
    git show -s --date=short --format="作者: %an<br/>时间: %cd<br/>内容: %s<br/>hash: %H" > .source_info
    cat .source_info
  )
}

verify_config() {
  local cfg="$OPENWRT_DIR/.config"
  local required=(
    CONFIG_TARGET_qualcommax_ipq60xx_DEVICE_zn_m2
    CONFIG_PACKAGE_sqm-scripts
    CONFIG_PACKAGE_sqm-scripts-nss
    CONFIG_PACKAGE_luci-app-sqm
    CONFIG_PACKAGE_luci-i18n-sqm-zh-cn
    CONFIG_PACKAGE_tc-full
    CONFIG_PACKAGE_ip-full
    CONFIG_PACKAGE_kmod-qca-nss-ecm
    CONFIG_PACKAGE_kmod-qca-nss-drv-qdisc
    CONFIG_PACKAGE_kmod-qca-nss-drv-igs
    CONFIG_PACKAGE_kmod-nss-ifb
    CONFIG_PACKAGE_kmod-ifb
    CONFIG_PACKAGE_kmod-sched-cake
    CONFIG_PACKAGE_easytier-noweb
    CONFIG_PACKAGE_luci-app-easytier
    CONFIG_PACKAGE_luci-i18n-easytier-zh-cn
    CONFIG_PACKAGE_mosdns
    CONFIG_PACKAGE_luci-app-mosdns
    CONFIG_PACKAGE_luci-app-wol
    CONFIG_ALL_KMODS
  )
  local missing=0
  for sym in "${required[@]}"; do
    if ! grep -qx "${sym}=y" "$cfg"; then
      log "ERROR: Required config symbol missing or not =y: ${sym}"
      missing=1
    fi
  done
  if grep -qx "CONFIG_EASYTIER_INCLUDE_WEBCONSOLE=y" "$cfg"; then
    log "ERROR: CONFIG_EASYTIER_INCLUDE_WEBCONSOLE=y must not be enabled"
    missing=1
  fi
  if [ "$missing" -ne 0 ]; then
    exit 1
  fi
  log "All required .config symbols verified."
}

stage_prepare() {
  cd "$OPENWRT_DIR"
  log "Updating feeds"
  ./scripts/feeds update -a
  ./scripts/feeds install -a

  log "Running DIY script: $DIY_SCRIPT"
  bash "$DIY_SCRIPT"

  log "Re-installing feeds (without second update)"
  ./scripts/feeds install -a

  if [ -d "$SCRIPT_DIR/files" ]; then
    log "Syncing custom files"
    rsync -a "$SCRIPT_DIR/files/" "$OPENWRT_DIR/files/"
  fi

  log "Loading config: $CONFIG_FILE"
  cp -f "$CONFIG_FILE" "$OPENWRT_DIR/.config"
  make defconfig

  verify_config

  log "Downloading source packages"
  make download -j8
  find dl -size -1024c -exec ls -l {} \; -exec rm -f {} \;
}

stage_compile() {
  cd "$OPENWRT_DIR"
  export GOPROXY="${GOPROXY:-https://proxy.golang.org,direct}"
  log "Starting compile with JOBS=$JOBS (IGNORE_ERRORS=m BUILD_LOG=1)"
  if ! make -j"$JOBS" IGNORE_ERRORS=m BUILD_LOG=1; then
    log "Parallel build failed; retrying single-threaded with V=s"
    make -j1 V=s IGNORE_ERRORS=m
  fi

  if [ -d logs ]; then
    log "Checking for failed optional (=m) package logs:"
    find logs -name 'compile.txt' -o -name 'configure.txt' 2>/dev/null | sort || true
  fi
}

stage_package() {
  local target_bin="$OPENWRT_DIR/bin/targets/qualcommax/ipq60xx"
  local file_date
  file_date="$(date +%Y.%m.%d)"

  rm -rf "$OUT_DIR"
  mkdir -p "$OUT_DIR"

  log "Copying ZN-M2 firmware images and metadata to $OUT_DIR"
  cp -f "$target_bin"/*zn_m2* "$OUT_DIR/"
  cp -f "$target_bin/sha256sums" "$OUT_DIR/"
  cp -f "$target_bin"/*.manifest "$OUT_DIR/"
  cp -f "$OPENWRT_DIR/.config" "$OUT_DIR/build.config"

  log "Copying every file referenced by sha256sums (buildinfo / profiles)"
  local _sum _name _f
  while read -r _sum _name; do
    _f="${_name#\*}"
    [ -n "$_f" ] || continue
    if [ -f "$target_bin/$_f" ]; then
      cp -f "$target_bin/$_f" "$OUT_DIR/"
    else
      log "WARNING: $_f listed in sha256sums but not found in $target_bin"
    fi
  done < "$target_bin/sha256sums"

  log "Packaging matching apk repository (preserving packages.adb structure)"
  tar -C "$OPENWRT_DIR/bin" -czf "$OUT_DIR/apk-repo-zn-m2-${file_date}.tar.gz" \
    targets/qualcommax/ipq60xx/packages \
    packages/aarch64_cortex-a53

  log "Running post-build verification"
  local sysupgrade_count
  sysupgrade_count="$(find "$OUT_DIR" -maxdepth 1 -name '*zn_m2*sysupgrade*' | wc -l)"
  if [ "$sysupgrade_count" -lt 1 ]; then
    log "ERROR: zn_m2 sysupgrade image not found in $OUT_DIR"
    exit 1
  fi

  if [ ! -f "$target_bin/packages/packages.adb" ]; then
    log "ERROR: $target_bin/packages/packages.adb not found"
    exit 1
  fi
  local kmod_count
  kmod_count="$(find "$target_bin/packages" -maxdepth 1 -name 'kmod-*.apk' | wc -l)"
  log "Found ${kmod_count} kmod-*.apk packages with packages.adb"

  local manifest
  manifest="$(find "$OUT_DIR" -maxdepth 1 -name '*.manifest' | head -n 1)"
  local expected_pkgs=(
    sqm-scripts-nss
    luci-app-sqm
    tc-full
    easytier-noweb
    luci-app-easytier
    mosdns
    luci-app-mosdns
    luci-app-wol
    kmod-qca-nss-ecm
    kmod-qca-nss-drv-qdisc
    kmod-qca-nss-drv-igs
    kmod-nss-ifb
    kmod-ifb
    kmod-sched-cake
  )
  local missing_pkg=0
  for pkg in "${expected_pkgs[@]}"; do
    if ! grep -q "^${pkg} " "$manifest"; then
      log "ERROR: Package missing from manifest: $pkg"
      missing_pkg=1
    fi
  done
  if [ "$missing_pkg" -ne 0 ]; then
    exit 1
  fi

  local rootfs_bin
  rootfs_bin="$(find "$OPENWRT_DIR/build_dir" -maxdepth 4 -type d -path '*/root-*/usr/bin' | head -n 1)"
  if [ -n "$rootfs_bin" ]; then
    if [ ! -f "$rootfs_bin/easytier-core" ] || [ ! -f "$rootfs_bin/easytier-cli" ]; then
      log "ERROR: easytier-core or easytier-cli missing from $rootfs_bin"
      exit 1
    fi
    if [ -f "$rootfs_bin/easytier-web" ] || [ -f "$rootfs_bin/easytier-web-embed" ]; then
      log "ERROR: easytier-web should not exist in $rootfs_bin"
      exit 1
    fi
    log "Verified easytier-core and easytier-cli present, no easytier-web."
  else
    log "WARNING: root-qualcommax/usr/bin directory not found for binary check"
  fi

  log "Verifying sha256sums in $OUT_DIR"
  if ! ( cd "$OUT_DIR" && sha256sum -c sha256sums >/dev/null 2>&1 ); then
    log "ERROR: sha256sums verification failed in $OUT_DIR"
    ( cd "$OUT_DIR" && sha256sum -c sha256sums ) || true
    exit 1
  fi
  log "sha256sums verified."

  if [ -d "$OPENWRT_DIR/logs" ]; then
    log "Failed optional (=m) packages:"
    find "$OPENWRT_DIR/logs" -name 'error.txt' -exec cat {} + 2>/dev/null | sed 's/^/  /' || true
  fi

  log "Packaging complete. Artifacts in $OUT_DIR:"
  ls -lh "$OUT_DIR"
}

STAGE="${1:-all}"
case "$STAGE" in
  clone) stage_clone ;;
  prepare) stage_prepare ;;
  compile) stage_compile ;;
  package) stage_package ;;
  all)
    stage_clone
    stage_prepare
    stage_compile
    stage_package
    ;;
  *)
    echo "Usage: $0 [all|clone|prepare|compile|package]"
    exit 1
    ;;
esac
