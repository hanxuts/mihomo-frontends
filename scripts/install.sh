#!/bin/sh
# mihomo eBPF Android 模块一键安装 / 更新
#   Android：安装或更新 Magisk / KernelSU / APatch 模块（需要 root）
#
# 用法：
#   curl -fsSL https://github.com/hanxuts/mihomo-frontends/releases/latest/download/install.sh | su -c sh
# 国内网络可以经镜像下载脚本，并用 MIRROR 让脚本里的下载也走镜像：
#   curl -fsSL https://gh-proxy.com/https://github.com/hanxuts/mihomo-frontends/releases/latest/download/install.sh | su -c 'MIRROR=https://gh-proxy.com/ sh'
# 其它环境变量：FORCE=1 版本相同也重新安装；DRY_RUN=1 只下载校验，不安装
set -u

REPO=hanxuts/mihomo-frontends
MANIFEST_URL=https://github.com/$REPO/releases/latest/download/update.json
PKG_PREFIX=https://github.com/$REPO/releases/download/
# 内置镜像：依次尝试
MIRRORS='https://gh-proxy.com/ https://gh-proxy.org/ https://ghproxy.net/'
MODID=mihomo-ebpf
MIRROR=${MIRROR:-}
FORCE=${FORCE:-0}
DRY_RUN=${DRY_RUN:-0}

say() { printf '%s\n' "$*"; }
die() { printf '错误：%s\n' "$*" >&2; exit 1; }

WORK=$(mktemp -d 2>/dev/null || { d=/tmp/mihomo-install.$$; mkdir -p "$d" && echo "$d"; }) || die '无法创建临时目录'
trap 'rm -rf "$WORK"' EXIT INT TERM

# ---------- 下载 ----------

BUSYBOX=
for b in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
	[ -x "$b" ] && BUSYBOX=$b && break
done

# 在 Termux 里用 su 运行时，root 的 PATH 里通常没有 curl：借用 Termux 的
TERMUX=/data/data/com.termux/files/usr
termux_curl() { LD_LIBRARY_PATH=$TERMUX/lib "$TERMUX/bin/curl" "$@"; }

fetch_one() { # <url> <输出文件>
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL --connect-timeout 10 --max-time 300 -o "$2" "$1"
	elif [ -x "$TERMUX/bin/curl" ]; then
		termux_curl -fsSL --connect-timeout 10 --max-time 300 -o "$2" "$1"
	elif command -v wget >/dev/null 2>&1; then
		wget -q -T 30 -O "$2" "$1"
	elif [ -n "$BUSYBOX" ]; then
		"$BUSYBOX" wget -q -T 30 -O "$2" "$1"
	else
		die '没有 curl 或 wget，无法下载'
	fi
}

fetch_via() { # <镜像前缀，空为直连> <url> <输出文件>
	rm -f "$3"
	fetch_one "$1$2" "$3" && [ -s "$3" ]
}

# 指定了 MIRROR 时先走它；否则先直连。失败后依次试内置镜像，成功的那个留给后面的下载用
fetch() { # <url> <输出文件>
	fetch_via "$MIRROR" "$1" "$2" && return 0
	for m in $MIRRORS; do
		[ "$m" = "$MIRROR" ] && continue
		say "下载失败，改用镜像 $m"
		fetch_via "$m" "$1" "$2" && { MIRROR=$m; return 0; }
	done
	[ -n "$MIRROR" ] && fetch_via '' "$1" "$2" && return 0
	rm -f "$2"
	return 1
}

sha256_of() {
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
	elif [ -n "$BUSYBOX" ]; then "$BUSYBOX" sha256sum "$1" | cut -d' ' -f1
	else die '没有 sha256sum，无法校验'
	fi
}

# ---------- update.json ----------

# update.json 是每个字段一行的格式：展开成 a.b.c=值 的形式，便于用 sed 取值
flatten() {
	awk '
	/^[[:space:]]*"[^"]+"[[:space:]]*:[[:space:]]*\{/ { match($0, /"[^"]+"/); stack[++d] = substr($0, RSTART + 1, RLENGTH - 2); next }
	/^[[:space:]]*\}/ { if (d > 0) d--; next }
	/^[[:space:]]*"[^"]+"[[:space:]]*:/ {
		match($0, /"[^"]+"/); k = substr($0, RSTART + 1, RLENGTH - 2)
		v = $0; sub(/^[^:]*:[[:space:]]*/, "", v); sub(/,[[:space:]]*$/, "", v); gsub(/^"|"$/, "", v)
		p = ""; for (i = 1; i <= d; i++) p = p stack[i] "."
		print p k "=" v
	}' "$1"
}

get() { sed -n "s/^$1=//p" "$WORK/manifest" | head -n 1; }

check_pkg() { # <地址> <sha256>
	case "$1" in "$PKG_PREFIX"*.zip) ;; *) die "更新信息里的下载地址不是本项目的 release：$1" ;; esac
	case "$1" in *..*|*' '*) die '更新信息里的下载地址无效' ;; esac
	printf '%s' "$2" | grep -Eq '^[0-9a-f]{64}$' || die '更新信息缺少有效的 sha256'
}

download_verified() { # <地址> <sha256> <输出文件>
	say "下载 ${1##*/}"
	fetch "$1" "$3" || die '下载失败，请检查网络，或设置 MIRROR=镜像地址 后重试'
	[ "$(sha256_of "$3")" = "$2" ] || die 'sha256 校验失败，文件不完整或已被篡改'
	say 'sha256 校验通过'
}

# ---------- Android ----------

install_android() {
	[ "$(id -u)" = 0 ] || die '需要 root 权限：请用 su 运行'
	if [ -x /data/adb/ksud ]; then installer='/data/adb/ksud module install'; name=KernelSU
	elif [ -x /data/adb/apd ]; then installer='/data/adb/apd module install'; name=APatch
	elif command -v magisk >/dev/null 2>&1; then installer='magisk --install-module'; name=Magisk
	else die '没有找到 KernelSU、APatch 或 Magisk'
	fi
	url=$(get zipUrl)
	sha=$(get zipSha256)
	check_pkg "$url" "$sha"
	prop=/data/adb/modules/$MODID/module.prop
	code=$(sed -n 's/^versionCode=//p' "$prop" 2>/dev/null | tr -d '\r')
	cur=$(sed -n 's/^version=//p' "$prop" 2>/dev/null | tr -d '\r')
	say "已安装：${cur:-无}　最新：$latest"
	if [ -n "$code" ] && [ "$code" -ge "$latest_code" ] 2>/dev/null && [ "$FORCE" != 1 ]; then
		say '已是最新版本。需要重新安装时加 FORCE=1'
		return 0
	fi
	zip=$WORK/mihomo-ebpf.zip
	download_verified "$url" "$sha" "$zip"
	[ "$DRY_RUN" = 1 ] && { say 'DRY_RUN=1，跳过安装'; return 0; }
	say "用 $name 安装模块…"
	$installer "$zip" </dev/null || die '安装失败'
	if [ -n "$code" ]; then
		say '完成：已更新，几秒后自动生效，不用重启'
	else
		say '完成：重启手机后，在模块列表里打开 WebUI 按向导完成设置'
	fi
}

# ---------- 入口 ----------

[ -d /data/adb ] || [ -f /system/build.prop ] || die '只支持已 root 的 Android'

say '获取最新版本信息…'
fetch "$MANIFEST_URL" "$WORK/update.json" || die '获取更新信息失败，请检查网络，或设置 MIRROR=镜像地址 后重试'
flatten "$WORK/update.json" >"$WORK/manifest"
latest=$(get version)
latest_code=$(get versionCode)
case "$latest_code" in ''|*[!0-9]*) die '更新信息格式不对' ;; esac

install_android
