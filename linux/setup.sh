#!/bin/sh
# Linux 无界面版的安装、更新与卸载。安装包解压后在它所在的目录运行。
#   setup.sh install             安装；已安装时更新
#   setup.sh upgrade             由程序内更新调用，等同 install，不输出初次使用的说明
#   setup.sh uninstall [--purge] 卸载；--purge 同时删除 /var/lib/mihomo（配置、订阅缓存、内核）
set -u

APP=/opt/mihomo-linux
DATA=/var/lib/mihomo
UNITS=/etc/systemd/system
CTL=/usr/local/bin/mihomoctl
SERVICES='mihomo-core.service mihomo-boot.service mihomo-web.service mihomo-sync.service mihomo-sync.timer'

say() { printf '%s\n' "$*"; }
die() { printf '错误：%s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die '需要 root 权限，请用 sudo 运行'

check_system() {
  [ "$(uname -s)" = Linux ] || die '只支持 Linux'
  [ -d /run/systemd/system ] || die '需要 systemd（Debian、Ubuntu、Arch 等默认使用）'
  case "$(uname -m)" in x86_64|amd64|aarch64|arm64) ;; *) die "不支持的架构 $(uname -m)，目前只有 x86_64 与 arm64" ;; esac
}

missing_tools() {
  for tool_name in curl ip nft flock awk tar base64; do
    command -v "$tool_name" >/dev/null 2>&1 || printf '%s ' "$tool_name"
  done
}

install_tools() {
  missing=$(missing_tools)
  [ -n "$missing" ] || return 0
  say "安装依赖：$missing"
  if command -v apt-get >/dev/null 2>&1; then
    { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      curl ca-certificates iproute2 nftables util-linux; } >/dev/null || say '软件源安装依赖失败'
  elif command -v pacman >/dev/null 2>&1; then
    # 不刷新软件源：Arch 只刷新不升级会造成部分升级
    pacman -S --needed --noconfirm curl ca-certificates iproute2 nftables util-linux >/dev/null || say '安装依赖失败，请先运行 pacman -Syu'
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q curl ca-certificates iproute nftables util-linux >/dev/null || say '安装依赖失败'
  fi
  missing=$(missing_tools)
  case " $missing" in
    '  '|' ') ;;
    ' nft ') say '缺少 nftables：仍可使用，但网关与 TUN 方式的部分功能受限' ;;
    *) die "缺少 $missing，请安装后重试" ;;
  esac
}

install_app() {
  here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
  [ -x "$here/bin/mihomo-webd" ] && [ -f "$here/webroot/index.html" ] || die '安装包不完整'
  [ "$here" != "$APP" ] || die '请从解压出来的安装包里运行'
  "$here/bin/mihomo-webd" addrs >/dev/null 2>&1 || die '安装包与这台机器的架构不符'

  first=1; [ ! -f "$DATA/webui.json" ] || first=0
  rm -rf "$APP.new"
  mkdir -p "$APP.new" "$DATA/run" "$DATA/backup" && chmod 700 "$DATA" "$DATA/run" || die '无法创建目录'
  cp -R "$here/." "$APP.new/" || die '复制文件失败'
  chown -R 0:0 "$APP.new" && chmod -R u=rwX,go=rX "$APP.new"
  # 换目录：旧版本留到新版本就位，中途断电也能恢复
  rm -rf "$APP.old"
  [ ! -d "$APP" ] || mv "$APP" "$APP.old" || die '替换旧版本失败'
  mv "$APP.new" "$APP" || { [ ! -d "$APP.old" ] || mv "$APP.old" "$APP"; die '安装失败'; }
  rm -rf "$APP.old"

  for unit in $SERVICES; do cp "$APP/units/$unit" "$UNITS/$unit" || die '安装系统服务失败'; done
  mkdir -p "${CTL%/*}" && ln -sf "$APP/mihomoctl" "$CTL"
  systemctl daemon-reload || die '无法重新加载 systemd'

  if [ "$first" = 1 ]; then
    password=$(od -An -N9 -tx1 /dev/urandom | tr -d ' \n')
    webd="$APP/bin/mihomo-webd"
    "$webd" set -c "$DATA/webui.json" "$(printf '{"enabled":true,"lan":true,"require_password":true}' | base64 | tr -d '\n')" >/dev/null &&
      "$webd" passwd -c "$DATA/webui.json" "$(printf '%s' "$password" | base64 | tr -d '\n')" >/dev/null || die '初始化网页管理失败'
  fi
  # 开机启动只是「检查一下」：是否真的启动代理由「开机自启」设置决定
  systemctl enable --quiet mihomo-boot.service mihomo-web.service mihomo-sync.timer
  systemctl start mihomo-sync.timer
  systemctl restart mihomo-web.service || say '网页管理未能启动，见 journalctl -u mihomo-web'
}

install_core() {
  [ ! -x "$DATA/mihomo" ] || return 0
  say '下载 mihomo 内核…'
  # 国内直连 GitHub 常失败：没有设置过镜像时用内置镜像，不通时会自动换其他镜像与直连
  grep -q '^core_mirror=' "$DATA/settings.ini" 2>/dev/null ||
    sh "$APP/scripts/core.sh" settings - - "${MIRROR:-https://gh-proxy.com/}" >/dev/null
  case "$(sh "$APP/scripts/core.sh" download)" in
    *'"ok":true'*) say '内核已安装' ;;
    *) say '内核下载失败，可稍后在网页里重试，或运行 mihomoctl core update' ;;
  esac
}

uninstall() {
  purge=0; [ "${1:-}" != --purge ] || purge=1
  systemctl disable --quiet mihomo-boot.service mihomo-web.service mihomo-sync.timer 2>/dev/null
  # shellcheck disable=SC2086
  systemctl stop $SERVICES 2>/dev/null
  for unit in $SERVICES; do rm -f "$UNITS/$unit"; done
  systemctl daemon-reload
  [ ! -L "$CTL" ] || rm -f "$CTL"
  rm -rf "$APP"
  if [ "$purge" = 1 ]; then rm -rf "$DATA"; say '已卸载，配置与内核也已删除'
  else say "已卸载。配置保留在 $DATA，重新安装后继续使用；不需要时可手动删除"; fi
}

case "${1:-install}" in
  install|upgrade)
    check_system
    install_tools
    install_app
    install_core
    version=$(sed -n 's/^version=//p' "$APP/module.prop")
    say "完成：mihomo Linux 版 $version"
    # 程序内更新时解压在这里的安装包不再需要
    [ "$here" != "$DATA/run/update/mihomo-linux" ] || rm -rf "$DATA/run/update"
    if [ "${1:-install}" != upgrade ] && [ "$first" = 1 ]; then
      say ''
      say '用浏览器打开下面的地址，按向导完成设置：'
      "$CTL" web | sed 1d
      say "网页密码：$password"
      say '（忘记时运行 sudo mihomoctl password 重设）'
      say ''
      say '也可以全程用命令行：sudo mihomoctl help'
    fi
    ;;
  uninstall) shift; uninstall "$@" ;;
  *) die '用法: setup.sh install|uninstall [--purge]' ;;
esac
