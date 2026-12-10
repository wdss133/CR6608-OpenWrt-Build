#!/usr/bin/env bash
#
# customize.sh —— 小米 CR6608 定制补丁脚本（幂等 / 耐上游变化 / 万用）
#
# 运行位置：OpenWrt 源码树根目录（即同步下来的上游源码，如 /workdir/openwrt）
# 调用方式：$GITHUB_WORKSPACE/scripts/custom/customize.sh [custom目录]
#
# 设计原则（为了「上游怎么变都能一直用」）：
#   1. 绝不修改本 CI 仓库里的主线文件，所有改动只发生在源码树里（每次都是新克隆，天然干净）；
#   2. 所有写操作幂等，可重复执行；所有删除操作先判断存在性，缺失不报错；
#   3. 外部仓库一律「探测分支 + 失败重试」，上游把默认分支从 master 改成 main 也不会中断；
#   4. 软件包清单集中在 custom/packages.seed，增删包不用改脚本；
#   5. 机型白/黑名单集中在 custom/devices.include / devices.exclude；
#   6. 关键项（argon 主题、kmod-tun）缺失才报错；其余第三方插件缺失只告警并自动降级，
#      绝不因为某个上游插件挂了就把整条流水线打断；
#   7. 按目标架构做兼容性过滤：不支持的插件自动跳过，而不是编译到一半炸掉。
#
set -Eeuo pipefail

CUSTOM_DIR="${1:-${CUSTOM_DIR:-${GITHUB_WORKSPACE:-$PWD}/custom}}"
WORKSPACE="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
# 主线配置：CI 工作区里 .config 的副本（改它不会提交回仓库）
MAIN_CONFIG="${MAIN_CONFIG:-$PWD/.config}"
OUT_DIR="${OUT_DIR:-$WORKSPACE/ci-out}"
PLUGIN_INFO_FILE="${PLUGIN_INFO_FILE:-$OUT_DIR/${ARTIFACT_PREFIX:-CR6608}.plugins.md}"
THIRD_PARTY_SOURCES_FILE="${THIRD_PARTY_SOURCES_FILE:-$OUT_DIR/third-party-sources.txt}"
SOURCE_TMP="${SOURCE_TMP:-$PWD/.custom-src}"

DEFAULT_THEME="${DEFAULT_THEME:-argon}"
EASYTIER_VARIANT="${EASYTIER_VARIANT:-noweb}"   # noweb = 官方预编译（快）；full = 源码编译（慢）
ZEROTIER_SOURCE="${ZEROTIER_SOURCE:-mwarning}"  # mwarning = 新版包；feeds = 用 feeds 自带

log()  { printf '[custom] %s\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }
die()  { printf '::error::%s\n' "$*" >&2; exit 1; }

mkdir -p "$OUT_DIR" "$SOURCE_TMP"
[ -s "$THIRD_PARTY_SOURCES_FILE" ] || printf 'Repository\tBranch\tCommit\tLocalDate\n' > "$THIRD_PARTY_SOURCES_FILE"

############################ 通用工具 ############################

# 探测外部仓库实际存在的分支（按候选顺序），上游改分支名也不会失败
detect_branch() {
  local repo_url="$1"
  shift
  local candidate
  for candidate in "$@"; do
    if git ls-remote --exit-code --heads "$repo_url" "$candidate" >/dev/null 2>&1; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

git_date() { git -C "$1" log -1 --format=%cs 2>/dev/null || true; }

record_revision() {
  local repo_url="$1" branch="$2" dir="$3" commit
  commit="$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)"
  grep -Fq -- "$repo_url	$branch	$commit" "$THIRD_PARTY_SOURCES_FILE" 2>/dev/null && return 0
  printf '%s\t%s\t%s\t%s\n' "$repo_url" "$branch" "${commit:-unknown}" "$(git_date "$dir")" >> "$THIRD_PARTY_SOURCES_FILE"
}

# fetch_repo <url> <临时目录> <候选分支...>
fetch_repo() {
  local url="$1" dest="$2"
  shift 2
  local branch attempt
  branch="$(detect_branch "$url" "$@")" || { warn "分支探测失败（候选: $*）: $url"; return 1; }
  rm -rf "$dest"
  for ((attempt = 1; attempt <= 3; attempt++)); do
    if git clone --depth=1 --no-tags --single-branch --branch "$branch" "$url" "$dest" >/dev/null 2>&1; then
      record_revision "$url" "$branch" "$dest"
      log "已获取 $url [$branch] @ $(git -C "$dest" rev-parse --short HEAD)"
      return 0
    fi
    warn "克隆失败，重试 ${attempt}/3: $url"
    sleep $((attempt * 5))
  done
  warn "克隆最终失败: $url"
  return 1
}

# config_set <config文件> <符号> <y|n|m>
config_set() {
  local file="$1" symbol="$2" value="$3"
  [ -f "$file" ] || { warn "配置文件不存在，跳过: $file"; return 0; }
  if grep -Eq "^${symbol}=|^#[[:space:]]+${symbol}[[:space:]]+is[[:space:]]+not[[:space:]]+set" "$file"; then
    sed -i -E "s|^(${symbol})=.*|\1=${value}|; s|^#[[:space:]]+(${symbol})[[:space:]]+is[[:space:]]+not[[:space:]]+set|\1=${value}|" "$file"
  else
    printf '%s=%s\n' "$symbol" "$value" >> "$file"
  fi
}

# 目录存在就删，不存在也不报错
safe_rm() {
  local target
  for target in "$@"; do
    rm -rf "$target" 2>/dev/null || true
  done
}

# 手工 seed 在这里只有 ramips/mt7621/设备三行，架构要等 make defconfig 后才有。
# 不再从尚不存在的 CONFIG_TARGET_ARCH_PACKAGES 猜架构：CR6608 固定为 mipsel_24kc。
ARCH_NAME="mipsel"
if grep -qE '^CONFIG_TARGET_ramips_mt7621=y$' "$MAIN_CONFIG"; then
  ARCH_NAME="mipsel"
else
  warn "当前配置不是已验证的 ramips/mt7621，第三方预编译包将按 unknown 处理"
  ARCH_NAME="unknown"
fi
log "目标架构: ${ARCH_NAME}（CR6608 = mipsel_24kc）"

############################ 通用兼容性工具库 ############################
# 提供 Go 版本兼容守卫 ensure_go_compatible() 等，详见 lib-compat.sh 头部说明。
# 作用：第三方 Go 插件跟进新版 Go 导致「requires go >= X」编译失败时，自动回退到兼容版本。
for lib in "$WORKSPACE/scripts/custom/lib-compat.sh" "$(dirname "${BASH_SOURCE[0]}")/lib-compat.sh"; do
  if [ -f "$lib" ]; then . "$lib"; break; fi
done
command -v ensure_go_compatible >/dev/null 2>&1 || die "无法加载 lib-compat.sh（ensure_go_compatible 未定义）"

############################ 1. 定制清单写入配置副本 ############################

log "应用定制清单: ${CUSTOM_DIR}/packages.seed"
if [ -f "${CUSTOM_DIR}/packages.seed" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%$'\r'}"
    case "$line" in
      '') continue ;;
    esac
    if [[ "$line" =~ ^[[:space:]]*# ]]; then
      # 只有 "# CONFIG_xxx is not set" 是有效指令，其余说明文字静默跳过
      if [[ "$line" =~ ^#[[:space:]]+(CONFIG_[A-Za-z0-9_.-]+)[[:space:]]+is[[:space:]]+not[[:space:]]+set ]]; then
        config_set "$MAIN_CONFIG" "${BASH_REMATCH[1]}" n
      fi
      continue
    fi
    if [[ "$line" =~ ^(CONFIG_[A-Za-z0-9_.-]+)=(y|n|m)$ ]]; then
      config_set "$MAIN_CONFIG" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    elif [[ "$line" =~ ^(CONFIG_[A-Za-z0-9_.-]+)=(.*)$ ]]; then
      config_set "$MAIN_CONFIG" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    else
      warn "无法解析的定制行，已忽略: $line"
    fi
  done < "${CUSTOM_DIR}/packages.seed"
else
  warn "未找到 ${CUSTOM_DIR}/packages.seed，跳过清单应用"
fi

# 硬需求：不管 seed 怎么写都强制生效（这些缺了固件就不符合要求）
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-theme-argon y
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_kmod-tun y
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-theme-aurora n
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-aurora-config n

# 用户要求移除 AdGuardHome，禁止从 seed/上游依赖重新拉回。
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_adguardhome n
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-adguardhome n
log "已强制禁用 AdGuardHome（释放固件/overlay 空间）"

# 桥接防火墙硬需求：透明网桥 / 上游 DHCP 屏蔽需要 nft bridge 和 ebtables。
# 即使 packages.seed 被上游或手工改漏，这里也会在每次源码同步后重新写回。
for sym in \
  kmod-nft-bridge \
  kmod-ebtables \
  kmod-ebtables-ipv4 \
  kmod-ebtables-ipv6 \
  kmod-br-netfilter \
  ebtables-legacy \
  ebtables-legacy-utils
do
  config_set "$MAIN_CONFIG" "CONFIG_PACKAGE_${sym}" y
done
log "已强制启用桥接防火墙模块（nft bridge / ebtables / br_netfilter）"

############################ 2. 移除 Aurora 主题 ############################
# CR6608 当前用的是 argon，正常情况下这里没有可删的；
# 保留该逻辑是为了「上游/别人换成 aurora 时也能一直用」。

log "确保 Aurora 主题及其配置插件不存在"
safe_rm \
  feeds/luci/themes/luci-theme-aurora \
  feeds/luci/applications/luci-app-aurora-config \
  package/feeds/luci/luci-theme-aurora \
  package/feeds/luci/luci-app-aurora-config \
  package/luci-theme-aurora \
  package/luci-app-aurora-config

while IFS= read -r leftover; do
  safe_rm "$leftover"
done < <(find package feeds -maxdepth 4 -type d \( -name 'luci-theme-aurora' -o -name 'luci-app-aurora-config' \) -print 2>/dev/null || true)

############################ 3. 拉取第三方软件包（带架构兼容性过滤）############################

log "拉取第三方软件包（架构: ${ARCH_NAME}）"

# --- EasyTier（含 luci-app-easytier）---
ez_dir="$SOURCE_TMP/easytier"
if fetch_repo https://github.com/EasyTier/luci-app-easytier.git "$ez_dir" main master; then
  ez_variant_dir="$ez_dir/easytier-${EASYTIER_VARIANT}"
  ez_pkg_mk="$ez_variant_dir/Makefile"
  # 兼容性过滤：包声明的架构白名单里必须有本架构，且 Makefile 里有对应的 APP_ARCH 映射
  if [ -f "$ez_pkg_mk" ] \
     && grep -qE "@\([^)]*\b${ARCH_NAME}\b[^)]*\)" "$ez_pkg_mk" \
     && grep -qE "ifeq[[:space:]]*\(\\\$\(ARCH\),${ARCH_NAME}\)" "$ez_pkg_mk"; then
    safe_rm package/easytier
    mkdir -p package/easytier
    cp -a "$ez_dir/." package/easytier/
    safe_rm package/easytier/.git package/easytier/.github
    if [ "$EASYTIER_VARIANT" = "noweb" ]; then
      safe_rm package/easytier/easytier
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier-noweb y
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier n
    else
      safe_rm package/easytier/easytier-noweb
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier y
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier-noweb n
      # 源码编译版同样是 Go 包，做同一套 Go 版本守卫
      if ! ensure_go_compatible package/easytier/easytier/Makefile EasyTier/EasyTier v; then
        warn "easytier 源码版与当前 golang 不兼容，改用预编译版 easytier-noweb"
        config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier n
        config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier-noweb y
      fi
    fi
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-easytier y
    log "  已加入 EasyTier（${EASYTIER_VARIANT}，支持 ${ARCH_NAME}）"
  else
    warn "EasyTier 不支持当前架构 ${ARCH_NAME}（或包结构变化），本次跳过"
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier-noweb n
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier n
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-easytier n
  fi
else
  warn "EasyTier 获取失败，本次编译将不含 EasyTier（ZeroTier 仍可用）"
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_easytier-noweb n
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-easytier n
fi

# --- ZeroTier（可选：用 mwarning 维护的新版包替换 feeds 旧版；失败自动回退）---
zt_dir="$SOURCE_TMP/zerotier"
zt_backup="feeds/packages/net/zerotier.cifeedbackup"
if [ "$ZEROTIER_SOURCE" = "mwarning" ]; then
  if fetch_repo https://github.com/mwarning/zerotier-openwrt.git "$zt_dir" master main; then
    if [ -d "$zt_dir/zerotier" ] && [ -f "$zt_dir/zerotier/Makefile" ]; then
      # 先把 feeds 版备份起来，方便后面校验失败时回退
      if [ -d feeds/packages/net/zerotier ] && [ ! -d "$zt_backup" ]; then
        cp -a feeds/packages/net/zerotier "$zt_backup" 2>/dev/null || true
      fi
      safe_rm feeds/packages/net/zerotier package/feeds/packages/zerotier package/zerotier
      mv "$zt_dir/zerotier" package/zerotier
      printf 'ZEROTIER_BACKUP=%s\n' "$zt_backup" > "$OUT_DIR/zerotier-fallback.env"
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_zerotier y
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-zerotier y
      log "  已用 mwarning/zerotier-openwrt 替换 feeds 版 zerotier"
    else
      warn "zerotier 包目录结构变化，未找到 zerotier/Makefile，回退 feeds 版"
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_zerotier y
    fi
  else
    warn "ZeroTier 新版包获取失败，回退 feeds 自带版本"
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_zerotier y
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-zerotier y
  fi
fi
if [ "$ZEROTIER_SOURCE" = "feeds" ]; then
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_zerotier y
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-zerotier y
  log "  按配置使用 feeds 自带 zerotier"
fi

# --- ddns-go ---
ddns_dir="$SOURCE_TMP/ddns-go"
if fetch_repo https://github.com/sirpdboy/luci-app-ddns-go.git "$ddns_dir" main master; then
  safe_rm feeds/packages/net/ddns-go package/feeds/packages/ddns-go package/ddns-go
  safe_rm feeds/luci/applications/luci-app-ddns-go package/feeds/luci/luci-app-ddns-go package/luci-app-ddns-go
  added=0
  if [ -d "$ddns_dir/ddns-go" ]; then mv "$ddns_dir/ddns-go" package/ddns-go; added=1; fi
  if [ -d "$ddns_dir/luci-app-ddns-go" ]; then mv "$ddns_dir/luci-app-ddns-go" package/luci-app-ddns-go; added=1; fi
  if [ "$added" -eq 1 ]; then
    # Go 版本兼容守卫：上游 ddns-go 已要求 go >= 1.25，24.10 只有 1.23 → 自动回退到兼容版本
    if ensure_go_compatible package/ddns-go/Makefile jeessy2/ddns-go v; then
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_ddns-go y
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-ddns-go y
      log "  已加入 ddns-go"
    else
      warn "ddns-go 与当前 golang 不兼容，本次跳过（luci 界面也一并跳过）"
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_ddns-go n
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-ddns-go n
    fi
  else
    warn "ddns-go 仓库结构变化，未找到子目录，本次跳过"
  fi
else
  warn "ddns-go 获取失败，本次编译将不含 ddns-go"
fi

# --- FRP（frpc/frps）：使用 laipeng668 的 mipsle 预编译包，避免 Go 1.26 源码编译 ---
frp_dir="$SOURCE_TMP/frp-packages"
frp_luci_dir="$SOURCE_TMP/frp-luci"
if fetch_repo https://github.com/laipeng668/packages.git "$frp_dir" frp-binary; then
  if [ -f "$frp_dir/net/frp/Makefile" ]; then
    safe_rm feeds/packages/net/frp package/feeds/packages/frp package/frp
    cp -a "$frp_dir/net/frp" package/frp
    rm -rf package/frp/.git
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_frpc y
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_frps y
    log "  已加入 frpc/frps（laipeng668/packages frp-binary，mipsle 预编译）"
  else
    warn "FRP 包目录结构变化，未找到 net/frp/Makefile，跳过 FRP"
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_frpc n
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_frps n
  fi
else
  warn "FRP 包源获取失败，本次编译将不含 FRP"
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_frpc n
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_frps n
fi

if fetch_repo https://github.com/laipeng668/luci.git "$frp_luci_dir" frp; then
  for pkg in luci-app-frpc luci-app-frps; do
    if [ -f "$frp_luci_dir/applications/$pkg/Makefile" ]; then
      safe_rm "feeds/luci/applications/$pkg" "package/feeds/luci/$pkg" "package/$pkg"
      cp -a "$frp_luci_dir/applications/$pkg" "package/$pkg"
      rm -rf "package/$pkg/.git"
      # 原 Makefile 在 feeds/luci/applications 下使用 ../../luci.mk；
      # 移到 package/ 顶层后要指向实际 feeds/luci/luci.mk。
      sed -i 's|include ../../luci.mk|include $(TOPDIR)/feeds/luci/luci.mk|' "package/$pkg/Makefile"
      config_set "$MAIN_CONFIG" "CONFIG_PACKAGE_$pkg" y
      log "  已加入 $pkg"
    else
      warn "FRP LuCI 缺少 $pkg/Makefile，跳过该界面"
      config_set "$MAIN_CONFIG" "CONFIG_PACKAGE_$pkg" n
    fi
  done
else
  warn "FRP LuCI 源获取失败，本次编译将不含 FRP 界面"
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-frpc n
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-frps n
fi

# --- yq-bin：Clashoo 的 YAML 合并依赖，24.10 feeds 里没有，取官方 mipsle 预编译 ---
yq_dir="$SOURCE_TMP/yq-bin"
if [ "$ARCH_NAME" = "mipsel" ]; then
  mkdir -p "$yq_dir" package/yq-bin/files
  yq_ok=0
  # 优先用仓库内置的 soft-float 二进制。
  # 背景：MT7621 是 MIPS 1004Kc（无 FPU），而 mikefarah 官方 yq_linux_mipsle
  # 是 hard-float 编译的，在本机上执行浮点指令会 SIGILL（"Illegal instruction"）。
  # Clashoo 的所有 yq 调用点都有 `command -v yq` 守卫，但坏掉的二进制会让守卫
  # 误判为「已安装」，进而走进崩溃分支，整个服务起不来。
  #
  # 仓库里存的是 gzip 压缩版（16MB → 5.3MB）：git 推大文件经代理会 HTTP 408，
  # 压缩后能稳定推上去，构建时再解压。
  if [ -f "${CUSTOM_DIR}/yq-bin/yq.gz" ] && [ -s "${CUSTOM_DIR}/yq-bin/yq.gz" ]; then
    if gzip -dc "${CUSTOM_DIR}/yq-bin/yq.gz" > package/yq-bin/files/yq 2>/dev/null \
       && [ -s package/yq-bin/files/yq ]; then
      chmod 0755 package/yq-bin/files/yq
      yq_ok=1
      log "  yq: 使用仓库内置 soft-float 二进制（${CUSTOM_DIR}/yq-bin/yq.gz）"
    else
      warn "yq 内置压缩包解压失败，回退到在线下载"
    fi
  fi
  # 兜底：从 GitHub 拉官方 hard-float 版（仅当内置文件缺失时）。
  # 官方版在本机不能跑，仅作最后保险，且会在下方标记为「可能不可用」。
  if [ "$yq_ok" -ne 1 ]; then
    for yq_url in \
      "https://github.com/mikefarah/yq/releases/download/v4.54.3/yq_linux_mipsle" \
      "https://gh-proxy.com/https://github.com/mikefarah/yq/releases/download/v4.54.3/yq_linux_mipsle"
    do
      if curl -fLsS --connect-timeout 30 --retry 3 "$yq_url" -o "$yq_dir/yq"; then
        # 官方版是 hard-float，在无 FPU 的 MT7621 上会 SIGILL。
        # 但构建机是 x86_64，无法在构建期判断目标机能否执行，
        # 所以这里明确告警：固件装上后若 Clashoo 起不来，先查这里。
        cp -f "$yq_dir/yq" package/yq-bin/files/yq
        chmod 0755 package/yq-bin/files/yq
        yq_ok=1
        warn "yq 用了官方 hard-float 二进制：MT7621(1004Kc) 无 FPU 会 SIGILL，Clashoo 可能起不来；请在 custom/yq-bin/yq.gz 放入 soft-float 版本"
        break
      fi
      warn "yq 下载失败，尝试下一个地址: $yq_url"
    done
  fi
  if [ "$yq_ok" -eq 1 ]; then
    cat > package/yq-bin/Makefile <<'EOF'
include $(TOPDIR)/rules.mk

PKG_NAME:=yq-bin
PKG_VERSION:=4.54.3
PKG_RELEASE:=1
PKG_LICENSE:=MIT

include $(INCLUDE_DIR)/package.mk

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
endef

define Package/yq-bin
	SECTION:=utils
	CATEGORY:=Utilities
	TITLE:=yq YAML processor (prebuilt, soft-float)
	DEPENDS:=@mipsel
	PKGARCH:=$(ARCH_PACKAGES)
endef

define Package/yq-bin/description
	Prebuilt yq 4.54.3 (mipsle soft-float) used by Clashoo for config merging.
	Soft-float build is required on MIPS 1004Kc (no FPU).
endef

define Package/yq-bin/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(CURDIR)/files/yq $(1)/usr/bin/yq
endef

$(eval $(call BuildPackage,yq-bin))
EOF
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_yq-bin y
    log "  已加入 yq 4.54.3 预编译二进制"
  else
    warn "yq 全部下载失败，Clashoo 将无法合并配置"
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_yq-bin n
  fi
else
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_yq-bin n
fi

# --- Clashoo（mihomo + sing-box 双内核面板）替代 OpenClash ---
# 24.10 树里没有 clashoo 的 feed；从源码编 mihomo 要 Go 1.23+ 加 gvisor，慢且易炸，
# 所以直接取 kenzok8 发布的 mipsel_24kc 预编译包，拆出 data.tar.gz 落成本地包。
# 该包封了两层：tar.gz( tar( debian-binary + control.tar.gz + data.tar.gz ) )
clashoo_ver="2026.11.29.1.19.34-r1"
clashoo_luci_ver="1.32.0-r3"
clashoo_dir="$SOURCE_TMP/clashoo"
clashoo_ok=0
if [ "$ARCH_NAME" = "mipsel" ]; then
  safe_rm package/clashoo
  mkdir -p "$clashoo_dir" "$clashoo_dir/luci" "$clashoo_dir/i18n" package/clashoo/files

  for base in \
    "https://github.com/kenzok8/openwrt-clashoo/releases/download/v2026.11.29" \
    "https://gh-proxy.com/https://github.com/kenzok8/openwrt-clashoo/releases/download/v2026.11.29"
  do
    if curl -fLsS --connect-timeout 30 --retry 3 \
         "$base/clashoo_${clashoo_ver}_mipsel_24kc.ipk" -o "$clashoo_dir/clashoo.ipk" \
       && tar -xzf "$clashoo_dir/clashoo.ipk" -C "$clashoo_dir" 2>/dev/null \
       && tar -xzf "$clashoo_dir/data.tar.gz" -C package/clashoo/files 2>/dev/null; then
      clashoo_ok=1
      break
    fi
    warn "Clashoo 内核包下载/解包失败，尝试下一个地址: $base"
  done

  if [ "$clashoo_ok" -eq 1 ]; then
    # LuCI 界面（0.39MB）叠加进同一个包：少一个包，少一处依赖，少一处失败点
    luci_ok=0
    for base in \
      "https://github.com/kenzok8/openwrt-clashoo/releases/download/v2026.11.29" \
      "https://gh-proxy.com/https://github.com/kenzok8/openwrt-clashoo/releases/download/v2026.11.29"
    do
      if curl -fLsS --connect-timeout 30 --retry 3 \
           "$base/luci-app-clashoo_${clashoo_luci_ver}_all.ipk" -o "$clashoo_dir/luci.ipk" \
         && tar -xzf "$clashoo_dir/luci.ipk" -C "$clashoo_dir/luci" 2>/dev/null \
         && tar -xzf "$clashoo_dir/luci/data.tar.gz" -C package/clashoo/files 2>/dev/null; then
        luci_ok=1
        break
      fi
      warn "Clashoo LuCI 包下载/解包失败，尝试下一个地址: $base"
    done

    # 中文语言包（luci-i18n-clashoo-zh-cn）同样合并进 clashoo 包。
    # 官方单独提供 all 架构的 ipk，内容只有
    #   /usr/lib/lua/luci/i18n/clashoo.zh-cn.lmo
    # 不内置的话，Clashoo 界面全是英文（截图里「客户端 / 正在下载客户端」那段）。
    # 合并进主包而不是做成独立包：省一个包、少一处 Depends 解析失败点。
    i18n_ok=0
    for base in \
      "https://github.com/kenzok8/openwrt-clashoo/releases/download/v2026.11.29" \
      "https://gh-proxy.com/https://github.com/kenzok8/openwrt-clashoo/releases/download/v2026.11.29"
    do
      if curl -fLsS --connect-timeout 30 --retry 3 \
           "$base/luci-i18n-clashoo-zh-cn_${clashoo_luci_ver}_all.ipk" -o "$clashoo_dir/i18n.ipk" \
         && tar -xzf "$clashoo_dir/i18n.ipk" -C "$clashoo_dir/i18n" 2>/dev/null \
         && tar -xzf "$clashoo_dir/i18n/data.tar.gz" -C package/clashoo/files 2>/dev/null \
         && [ -f package/clashoo/files/usr/lib/lua/luci/i18n/clashoo.zh-cn.lmo ]; then
        i18n_ok=1
        break
      fi
      warn "Clashoo 中文语言包下载/解包失败，尝试下一个地址: $base"
    done

    mkdir -p package/clashoo/files/etc/uci-defaults \
             package/clashoo/files/usr/share/clashoo/config/custom \
             package/clashoo/files/usr/share/clashoo/ruleset
    if [ -f "$CUSTOM_DIR/clashoo/cr6608-policy.yaml" ]; then
      cp -f "$CUSTOM_DIR/clashoo/cr6608-policy.yaml" \
            package/clashoo/files/usr/share/clashoo/config/custom/cr6608-policy.yaml
    fi
    # 国内直连 / 非国内分流用的 mrs 规则集（mihomo 只认 mrs，不认 srs）
    if [ -d "$CUSTOM_DIR/clashoo/ruleset" ]; then
      cp -f "$CUSTOM_DIR/clashoo/ruleset/"*.mrs \
            package/clashoo/files/usr/share/clashoo/ruleset/ 2>/dev/null || true
    fi
    if [ -f "$CUSTOM_DIR/clashoo/99-clashoo-cr6608" ]; then
      cp -f "$CUSTOM_DIR/clashoo/99-clashoo-cr6608" \
            package/clashoo/files/etc/uci-defaults/99-clashoo-cr6608
      chmod 0755 package/clashoo/files/etc/uci-defaults/99-clashoo-cr6608
    fi
    # 守护脚本：清理 PassWall 残留的 nft 表 + 保证 dnsmasq 上游可用
    if [ -f "$CUSTOM_DIR/clashoo/99-clashoo-guard.sh" ]; then
      cp -f "$CUSTOM_DIR/clashoo/99-clashoo-guard.sh" \
            package/clashoo/files/usr/share/clashoo/99-clashoo-guard.sh
      chmod 0755 package/clashoo/files/usr/share/clashoo/99-clashoo-guard.sh
    fi
    # 服务默认状态：预装但默认不自启（PassWall / haproxy-lb / wechatpush / frps / zerotier）
    if [ -f "$CUSTOM_DIR/clashoo/98-service-defaults" ]; then
      cp -f "$CUSTOM_DIR/clashoo/98-service-defaults" \
            package/clashoo/files/etc/uci-defaults/98-service-defaults
      chmod 0755 package/clashoo/files/etc/uci-defaults/98-service-defaults
    fi

    cat > package/clashoo/Makefile <<'EOF'
include $(TOPDIR)/rules.mk

PKG_NAME:=clashoo
PKG_VERSION:=2026.11.29
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0

include $(INCLUDE_DIR)/package.mk

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
endef

define Package/clashoo
	SECTION:=net
	CATEGORY:=Network
	TITLE:=Clashoo (Mihomo / Sing-box) proxy for OpenWrt
	DEPENDS:=@mipsel +ca-bundle +curl +yq-bin +firewall4 +ip-full \
		+coreutils-nohup +coreutils-timeout +kmod-inet-diag +kmod-nft-socket \
		+kmod-nft-tproxy +kmod-tun +unzip +luci-base
	PROVIDES:=mihomo clash-meta
	CONFLICTS:=mihomo-core
	PKGARCH:=$(ARCH_PACKAGES)
endef

define Package/clashoo/description
	Prebuilt Mihomo core, runtime scripts and LuCI app for Clashoo (mipsle softfloat).
endef

define Package/clashoo/conffiles
/etc/config/clashoo
endef

define Package/clashoo/install
	$(CP) $(CURDIR)/files/* $(1)/
	-$(TARGET_CROSS)strip $(1)/usr/libexec/clashoo/mihomo-stable >/dev/null 2>&1 || true
endef

$(eval $(call BuildPackage,clashoo))
EOF
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_clashoo y
    log "  已加入 Clashoo（mihomo 内核 + LuCI，预编译落位）"
    if [ "$luci_ok" -eq 1 ]; then
      log "    LuCI 界面已合并"
    else
      warn "    LuCI 界面未合并成功，Clashoo 将没有 Web 管理页"
    fi
    if [ "$i18n_ok" -eq 1 ]; then
      log "    中文语言包已合并（clashoo.zh-cn.lmo）"
    else
      warn "    中文语言包未合并成功，Clashoo 界面将显示英文"
    fi
  else
    warn "Clashoo 预编译包全部失败，本次固件不含 Clashoo"
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_clashoo n
  fi
else
  warn "当前架构 ${ARCH_NAME} 不是 mipsel，跳过 Clashoo"
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_clashoo n
fi

# 双保险：ImmortalWrt 的 distfeeds 里就带 immortalwrt_openclash 源，
# luci-app-openclash 在源码树默认 =y。只删 vernesong 的 feed 拦不住它，
# 必须在 .config 里显式 not set（2026-12-05 那次构建就是漏了这一步）。
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-openclash n
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_mihomo-core n

# --- PassWall 最新插件 + Xray/Sing-box 预编译核心 ---
# 新版 PassWall 的 Xray/Sing-box 源码包要求 Go 1.27+，而 24.10 只有 Go 1.23；
# 因此插件用最新源码，核心改为官方 mipsle 预编译二进制，避免源码编译失败。
passwall_dir="$SOURCE_TMP/passwall-latest"
if fetch_repo https://github.com/Openwrt-Passwall/openwrt-passwall.git "$passwall_dir" main; then
  if [ -f "$passwall_dir/luci-app-passwall/Makefile" ]; then
    safe_rm feeds/luci/applications/luci-app-passwall package/feeds/luci/luci-app-passwall package/luci-app-passwall
    cp -a "$passwall_dir/luci-app-passwall" package/luci-app-passwall
    rm -rf package/luci-app-passwall/.git package/luci-app-passwall/.github
    config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-passwall y
    for opt in INCLUDE_Xray INCLUDE_SingBox INCLUDE_Hysteria INCLUDE_Geoview; do
      config_set "$MAIN_CONFIG" "CONFIG_PACKAGE_luci-app-passwall_${opt}" n
    done
    log "  已更新 luci-app-passwall 到官方 main"
  else
    warn "PassWall 仓库结构变化，未找到 luci-app-passwall/Makefile，保留当前版本"
  fi
else
  warn "PassWall 最新源码获取失败，保留 feed 当前版本"
fi

# 旧 xray-core/sing-box 包会安装旧二进制并与预编译核心冲突，明确关闭。
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_xray-core n
config_set "$MAIN_CONFIG" CONFIG_PACKAGE_sing-box n

xray_dir="$SOURCE_TMP/xray-bin"
if [ "$ARCH_NAME" = "mipsel" ]; then
  mkdir -p "$xray_dir" package/xray-bin/files
  if curl -fLsS --connect-timeout 30 --retry 3 \
      "https://github.com/XTLS/Xray-core/releases/download/v26.11.9/Xray-linux-mips32le.zip" \
      -o "$xray_dir/xray.zip"; then
    if unzip -p "$xray_dir/xray.zip" xray_softfloat > package/xray-bin/files/xray 2>/dev/null \
       || unzip -p "$xray_dir/xray.zip" xray > package/xray-bin/files/xray 2>/dev/null; then
      chmod 0755 package/xray-bin/files/xray
      cat > package/xray-bin/Makefile <<'EOF'
include $(TOPDIR)/rules.mk

PKG_NAME:=xray-bin
PKG_VERSION:=26.11.9
PKG_RELEASE:=1
PKG_LICENSE:=MPL-2.0

include $(INCLUDE_DIR)/package.mk

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
endef

define Package/xray-bin
	SECTION:=net
	CATEGORY:=Network
	TITLE:=Xray-core prebuilt binary for PassWall
	DEPENDS:=@mipsel +ca-bundle
	PKGARCH:=$(ARCH_PACKAGES)
endef

define Package/xray-bin/description
	Prebuilt Xray-core 26.11.9 (mips32le softfloat) for PassWall.
endef

define Package/xray-bin/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(CURDIR)/files/xray $(1)/usr/bin/xray
	-$(TARGET_CROSS)strip $(1)/usr/bin/xray >/dev/null 2>&1 || true
endef

$(eval $(call BuildPackage,xray-bin))
EOF
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_xray-bin y
      log "  已加入 Xray 26.11.9 预编译核心"
    else
      die "Xray 压缩包中未找到可执行文件"
    fi
  else
    die "Xray 26.11.9 mips32le 下载失败"
  fi
else
  warn "当前架构不是 mipsel，跳过 Xray 预编译核心"
fi

singbox_dir="$SOURCE_TMP/sing-box-bin"
if [ "$ARCH_NAME" = "mipsel" ]; then
  mkdir -p "$singbox_dir" package/sing-box-bin/files
  if curl -fLsS --connect-timeout 30 --retry 3 \
      "https://github.com/SagerNet/sing-box/releases/download/v1.14.4/sing-box-1.14.4-linux-mipsle-softfloat.tar.gz" \
      -o "$singbox_dir/sing-box.tar.gz"; then
    mkdir -p "$singbox_dir/extract"
    tar -xzf "$singbox_dir/sing-box.tar.gz" -C "$singbox_dir/extract"
    singbox_bin="$(find "$singbox_dir/extract" -type f -name sing-box -print -quit)"
    if [ -n "$singbox_bin" ]; then
      cp -f "$singbox_bin" package/sing-box-bin/files/sing-box
      chmod 0755 package/sing-box-bin/files/sing-box
      cat > package/sing-box-bin/Makefile <<'EOF'
include $(TOPDIR)/rules.mk

PKG_NAME:=sing-box-bin
PKG_VERSION:=1.14.4
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0

include $(INCLUDE_DIR)/package.mk

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Compile
endef

define Package/sing-box-bin
	SECTION:=net
	CATEGORY:=Network
	TITLE:=sing-box prebuilt binary for PassWall
	DEPENDS:=@mipsel +ca-bundle
	PKGARCH:=$(ARCH_PACKAGES)
endef

define Package/sing-box-bin/description
	Prebuilt sing-box 1.14.4 (mipsle softfloat) for PassWall.
endef

define Package/sing-box-bin/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(CURDIR)/files/sing-box $(1)/usr/bin/sing-box
	-$(TARGET_CROSS)strip $(1)/usr/bin/sing-box >/dev/null 2>&1 || true
endef

$(eval $(call BuildPackage,sing-box-bin))
EOF
      config_set "$MAIN_CONFIG" CONFIG_PACKAGE_sing-box-bin y
      log "  已加入 sing-box 1.14.4 预编译核心"
    else
      die "sing-box 压缩包中未找到可执行文件"
    fi
  else
    die "sing-box 1.14.4 mipsle 下载失败"
  fi
else
  warn "当前架构不是 mipsel，跳过 sing-box 预编译核心"
fi

# --- iStore：4 个子包放到 package/ 顶层（与参考项目已验证的落位一致）---
istore_src="$SOURCE_TMP/istore"
if fetch_repo https://github.com/linkease/istore.git "$istore_src" main master; then
  istore_ok=1
  for pkg in luci-app-store luci-lib-taskd luci-lib-xterm taskd; do
    if [ -d "$istore_src/luci/$pkg" ]; then
      safe_rm "package/$pkg"
      cp -a "$istore_src/luci/$pkg" "package/$pkg"
      # 去掉本构建里无法满足的依赖：libuci-lua(24.10 已移除) / tar / mount-utils(本 profile 未选)
      # 这些会生成 select PACKAGE_xxx，目标未定义时会让该包在 defconfig 阶段被静默丢弃
      find "package/$pkg" -name Makefile -exec sed -i -E 's/[[:space:]]*\+(libuci-lua|tar|mount-utils)//g' {} + 2>/dev/null || true
      log "  已放入 package/$pkg"
    else
      warn "istore 缺少子包 luci/$pkg"; istore_ok=0
    fi
  done
  if [ "$istore_ok" -eq 1 ]; then
    for sym in luci-app-store luci-lib-taskd luci-lib-xterm taskd luci-compat luci-lua-runtime; do
      config_set "$MAIN_CONFIG" "CONFIG_PACKAGE_$sym" y
    done
    log "  iStore 已加入"
  fi
else
  warn "iStore 获取失败，本次编译将不含 iStore"
fi

# --- luci-app-wechatpush（微信 / Telegram / 邮件 推送通知）---
wxp_dir="$SOURCE_TMP/wechatpush"
if fetch_repo https://github.com/tty228/luci-app-wechatpush.git "$wxp_dir" master main; then
  safe_rm package/luci-app-wechatpush
  mkdir -p package/luci-app-wechatpush
  cp -a "$wxp_dir/." package/luci-app-wechatpush/
  rm -rf package/luci-app-wechatpush/.git package/luci-app-wechatpush/.github
  config_set "$MAIN_CONFIG" CONFIG_PACKAGE_luci-app-wechatpush y
  for dep in iputils-arping curl jq bash luci-lua-runtime luci-compat; do
    config_set "$MAIN_CONFIG" "CONFIG_PACKAGE_$dep" y
  done
  log "  已加入 luci-app-wechatpush"
else
  warn "wechatpush 获取失败，本次编译将不含该插件"
fi

############################ 3.5 记录各插件版本与上游更新时间 ############################
# 生成 markdown 表，随固件一起打包，并由 Release 脚本写入发布说明。

pkg_ver() {
  local f v
  for f in "$@"; do
    [ -f "$f" ] || continue
    v="$(grep -m1 -E '^[[:space:]]*PKG_VERSION[[:space:]]*:?=' "$f" 2>/dev/null | sed -E 's/^[^=]*=[[:space:]]*//' | tr -d ' \r')"
    [ -n "$v" ] || continue
    # 处理 $(or $(X),1.2.3) 这类 make 表达式：取最后一个逗号后的真实版本号
    case "$v" in *'$('*) v="$(printf '%s' "$v" | sed -E 's/.*,([^,()]+)\)[^,()]*$/\1/')" ;; esac
    printf '%s' "$v"; return 0
  done
}

{
  printf '| 插件 | 版本 | 上游最近更新 | 仓库 |\n'
  printf '|---|---|---|---|\n'
} > "$PLUGIN_INFO_FILE"
plugin_row() {
  printf '| %s | %s | %s | %s |\n' "$1" "${2:-(见固件清单)}" "${3:-(未知)}" "$4" >> "$PLUGIN_INFO_FILE"
}

plugin_row "kmod-tun" \
  "$(pkg_ver "$(find package feeds -path '*kmod-tun/Makefile' -print -quit 2>/dev/null || true)")" \
  "(随内核)" "openwrt base"
plugin_row "EasyTier (luci-app-easytier)" \
  "$(pkg_ver "package/easytier/luci-app-easytier/Makefile" "package/easytier/easytier-${EASYTIER_VARIANT}/Makefile")" \
  "$(git_date "$ez_dir")" "https://github.com/EasyTier/luci-app-easytier"
plugin_row "ZeroTier" \
  "$(pkg_ver "package/zerotier/Makefile" "feeds/packages/net/zerotier/Makefile")" \
  "$(git_date "$zt_dir")" "https://github.com/mwarning/zerotier-openwrt"
plugin_row "ddns-go" \
  "$(pkg_ver "package/ddns-go/Makefile")" \
  "$(git_date "$ddns_dir")" "https://github.com/sirpdboy/luci-app-ddns-go"
plugin_row "FRP frpc/frps" \
  "$(pkg_ver "package/frp/Makefile")" \
  "$(git_date "${frp_dir:-}")" "https://github.com/laipeng668/packages (frp-binary)"
plugin_row "LuCI FRP" \
  "$(pkg_ver "package/luci-app-frpc/Makefile" "package/luci-app-frps/Makefile")" \
  "$(git_date "${frp_luci_dir:-}")" "https://github.com/laipeng668/luci (frp)"
plugin_row "Clashoo (Mihomo)" \
  "2026.11.29 / mihomo 1.19.34" \
  "预编译 mipsel_24kc" "https://github.com/kenzok8/openwrt-clashoo"
plugin_row "Xray-core" \
  "26.11.9" \
  "预编译 mips32le" "https://github.com/XTLS/Xray-core"
plugin_row "sing-box" \
  "1.14.4" \
  "预编译 mipsle-softfloat" "https://github.com/SagerNet/sing-box"
plugin_row "iStore (luci-app-store)" \
  "$(pkg_ver "package/luci-app-store/Makefile")" \
  "$(git_date "$istore_src")" "https://github.com/linkease/istore"
plugin_row "wechatpush (luci-app-wechatpush)" \
  "$(pkg_ver "package/luci-app-wechatpush/Makefile")" \
  "$(git_date "$wxp_dir")" "https://github.com/tty228/luci-app-wechatpush"
plugin_row "Argon 主题" \
  "$(pkg_ver "feeds/luci/themes/luci-theme-argon/Makefile" "package/luci-theme-argon/Makefile")" \
  "(随 feeds)" "https://github.com/jerrykuku/luci-theme-argon"

log "已生成插件版本信息: $PLUGIN_INFO_FILE"

safe_rm "$SOURCE_TMP"

############################ 4. 默认主题切换为 argon ############################

log "默认主题由 diy-part2.sh 的 uci-defaults 设置为 ${DEFAULT_THEME}"
# 不再递归修改所有含 mediaurlbase 的上游文件，主题只在首次启动时写入。
uci_dir="package/base-files/files/etc/uci-defaults"
mkdir -p "$uci_dir"
cat > "${uci_dir}/99_custom_default_theme" <<EOF
#!/bin/sh
# 由 customize.sh 注入：把 LuCI 默认主题固定为 ${DEFAULT_THEME}
[ -x /bin/uci ] || [ -x /sbin/uci ] || exit 0
[ -f /etc/config/luci ] || touch /etc/config/luci
uci -q set luci.main=core
uci -q set luci.main.mediaurlbase='/luci-static/${DEFAULT_THEME}'
uci -q commit luci
exit 0
EOF
chmod +x "${uci_dir}/99_custom_default_theme"
log "  已注入 uci-defaults 主题脚本"

if [ ! -d "feeds/luci/themes/luci-theme-argon" ] && [ ! -d "package/luci-theme-argon" ]; then
  die "未找到 luci-theme-argon 源码，无法设置默认主题"
fi

############################ 5. 机型筛选（白名单优先，其次黑名单）############################

include_file="${CUSTOM_DIR}/devices.include"
if [ -f "$include_file" ] && grep -qvE '^[[:space:]]*(#|$)' "$include_file"; then
  keep_list=()
  while IFS= read -r device || [ -n "$device" ]; do
    device="${device%%$'\r'}"
    case "$device" in
      ''|\#*) continue ;;
    esac
    keep_list+=("$device")
  done < "$include_file"

  if [ "${#keep_list[@]}" -gt 0 ]; then
    # 先把所有机型置为未选中，再逐个放行
    sed -i -E '/^CONFIG_TARGET_DEVICE_/s/^/# /' "$MAIN_CONFIG"
    sed -i -E '/^CONFIG_TARGET_[A-Za-z0-9_]+_DEVICE_/s/^/# /' "$MAIN_CONFIG"
    for device in "${keep_list[@]}"; do
      if grep -qE "^# CONFIG_TARGET_[A-Za-z0-9_]+_DEVICE_${device}=y" "$MAIN_CONFIG"; then
        sed -i -E "/^# (CONFIG_TARGET_[A-Za-z0-9_]+_DEVICE_${device})=y/s/^# //" "$MAIN_CONFIG"
        log "白名单放行机型: $device"
      else
        warn "devices.include 中的 $device 在当前配置里不存在，已忽略"
      fi
    done
  fi
fi

exclude_file="${CUSTOM_DIR}/devices.exclude"
if [ -f "$exclude_file" ] && grep -qvE '^[[:space:]]*(#|$)' "$exclude_file"; then
  while IFS= read -r device || [ -n "$device" ]; do
    device="${device%%$'\r'}"
    case "$device" in
      ''|\#*) continue ;;
    esac
    before_count="$(grep -cE "^CONFIG_TARGET_[A-Za-z0-9_]+_DEVICE_" "$MAIN_CONFIG" || true)"
    sed -i -E "/^CONFIG_TARGET_[A-Za-z0-9_]+_DEVICE_${device}=y/d" "$MAIN_CONFIG"
    after_count="$(grep -cE "^CONFIG_TARGET_[A-Za-z0-9_]+_DEVICE_" "$MAIN_CONFIG" || true)"
    [ "$before_count" != "$after_count" ] && log "已剔除机型: $device"
  done < "$exclude_file"
fi

dev_selected="$(grep -cE '^CONFIG_TARGET_[A-Za-z0-9_]+_DEVICE_.*=y' "$MAIN_CONFIG" || true)"
log "当前选中的机型数量: $dev_selected"
[ "$dev_selected" -eq 1 ] || die "必须且只能选中一个机型，当前为 ${dev_selected}，请检查 devices.include"
grep -q '^CONFIG_TARGET_ramips_mt7621_DEVICE_xiaomi_mi-router-cr6608=y$' "$MAIN_CONFIG" \
  || die "未选中 CR6608；禁止用其他机型的镜像冒充 CR6608 固件"

############################ 6. 刷新索引并自检 ############################

# 强制 make defconfig 重新扫描 package/ 树，保证新加入的包能被识别
safe_rm tmp/.packageinfo tmp/.targetinfo tmp/.packageauxvars

log "定制完成，当前关键项："
grep -E '^CONFIG_PACKAGE_(kmod-tun|clashoo|yq-bin|xray-bin|sing-box-bin|kmod-nft-bridge|kmod-ebtables|kmod-ebtables-ipv4|kmod-ebtables-ipv6|kmod-br-netfilter|ebtables-legacy|ebtables-legacy-utils|luci-theme-argon|luci-app-argon-config|luci-theme-aurora|zerotier|luci-app-zerotier|easytier|easytier-noweb|luci-app-easytier|ddns-go|luci-app-ddns-go|frpc|frps|luci-app-frpc|luci-app-frps|luci-app-store|luci-app-wechatpush|xray-core|v2ray-core)=' "$MAIN_CONFIG" || true
