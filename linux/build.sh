#!/bin/sh
# 打包 Linux 无界面版：dist/mihomo-linux-<amd64|arm64>-<版本>.tar.gz
# 与手机模块共用后台脚本、网页与 mihomo-webd，只换掉 linux/scripts 里的部分。先构建 WebUI（wasmJsBrowserDistribution）。
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
web="$root/magisk/webui/build/dist/wasmJs/productionExecutable"
dist="$root/dist"
fail() { printf '%s\n' "$*" >&2; exit 1; }
for name in index.html mihomo.js backend.js config.js template.yaml; do
  [ -s "$web/$name" ] || fail "缺少网页产物 $name，请先构建 wasmJsBrowserDistribution"
done
[ -n "$(find "$web" -name '*.wasm' ! -size 0)" ] || fail '网页产物缺少 wasm'
command -v go >/dev/null 2>&1 || fail '缺少 go'
version=$(sed -n 's/^version=//p' "$root/magisk/module.prop" | tr -d '\r')
code=$(sed -n 's/^versionCode=//p' "$root/magisk/module.prop" | tr -d '\r')
mkdir -p "$dist"
stage=$(mktemp -d "$dist/.linux.XXXXXX")
trap 'rm -rf "$stage"' 0
trap 'exit 130' INT TERM HUP

app="$stage/mihomo-linux"
mkdir -p "$app/scripts" "$app/bin" "$app/webroot"
printf 'version=%s\nversionCode=%s\n' "$version" "$code" >"$app/module.prop"
cp -R "$web/." "$app/webroot/"
find "$app/webroot" -type f \( -name '*.map' -o -name '*.gz' \) -exec rm -f {} +
# 网页据此隐藏手机专用的功能
sed -i 's/<html /<html data-platform="linux" /' "$app/webroot/index.html"
grep -q 'data-platform="linux"' "$app/webroot/index.html" || fail 'index.html 没有写入平台标记'
for name in apply backup common core discovery host mihomo module-update onboarding policy policy-lib sync tailscale webui webui-lib; do
  cp "$root/magisk/scripts/$name.sh" "$app/scripts/"
done
cp "$root"/magisk/scripts/discovery-*.awk "$app/scripts/"
cp "$root"/linux/scripts/*.sh "$app/scripts/"
cp "$root/linux/setup.sh" "$root/linux/mihomoctl" "$app/"
cp -R "$root/linux/units" "$app/units"
# 手机上的 sh 在 /system/bin
sed -i '1s|^#!/system/bin/sh|#!/bin/sh|' "$app"/scripts/*.sh
if grep -rlI "$(printf '\r')" "$app/scripts" "$app/units" "$app/setup.sh" "$app/mihomoctl"; then fail '脚本含有 CRLF 换行'; fi
{
  for item in "mihomo-webd 的 Go 依赖:$root/magisk/webd/THIRD-PARTY-NOTICES.txt" "Noto Sans CJK（界面字体子集）:$app/webroot/FONT-LICENSE.txt" \
    "yaml:$app/webroot/vendor/YAML-LICENSE.txt" "qrcode:$app/webroot/vendor/QRCODE-LICENSE.txt"; do
    printf '==================== %s ====================\n\n' "${item%%:*}"
    tr -d '\r' <"${item#*:}"
    printf '\n\n'
  done
} >"$app/THIRD-PARTY-LICENSES.txt"
rm -f "$app/webroot/FONT-LICENSE.txt" "$app/webroot/vendor/YAML-LICENSE.txt" "$app/webroot/vendor/QRCODE-LICENSE.txt"
# 网页服务直接发送预压缩的副本
find "$app/webroot" -type f \( -name '*.js' -o -name '*.wasm' -o -name '*.html' -o -name '*.yaml' -o -name '*.otf' \) -exec gzip -9 -n -k {} +
chmod 755 "$app/setup.sh" "$app/mihomoctl" "$app"/scripts/*.sh

for arch in ${ARCHES:-amd64 arm64}; do
  (cd "$root/magisk/webd" && GOOS=linux GOARCH=$arch CGO_ENABLED=0 go build -trimpath -buildvcs=false -ldflags '-s -w' -o "$app/bin/mihomo-webd" .)
  chmod 755 "$app/bin/mihomo-webd"
  out="$dist/mihomo-linux-$arch-$version.tar.gz"
  tar -C "$stage" --owner=0 --group=0 --numeric-owner -czf "$stage/out.tar.gz" mihomo-linux
  mv -f "$stage/out.tar.gz" "$out"
  printf '已生成 %s\n' "$out"
done
