#!/bin/sh
# 在本机真实安装 Linux 版，检查两种代理方式、开机服务、更新与卸载。会改动系统，只在 CI 或一次性的虚拟机里运行：
#   sudo env ALLOW_INSTALL=1 sh linux/tests/install.sh dist/mihomo-linux-amd64-*.tar.gz
set -u
[ "${ALLOW_INSTALL:-}" = 1 ] || { echo '会改动系统，确认后设置 ALLOW_INSTALL=1' >&2; exit 2; }
[ ! -e /opt/mihomo-linux ] && [ ! -e /var/lib/mihomo ] || { echo '本机已经装过，不在这里测试' >&2; exit 2; }
work=$(mktemp -d); failed=0; count=0
cleanup() {
  [ "$failed" = 0 ] || { mihomoctl logs 40; journalctl -u mihomo-web -n 20 -o cat --no-pager; } 2>&1 | cut -c1-300
  [ ! -f /opt/mihomo-linux/setup.sh ] || sh /opt/mihomo-linux/setup.sh uninstall --purge >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
check() { # 名称 实际 应当包含
  count=$((count + 1))
  case "$2" in *"$3"*) echo "ok   $1" ;; *) echo "FAIL $1：得到「$2」，应含「$3」"; failed=$((failed + 1)) ;; esac
}

tar -xzf "$1" -C "$work" || exit 1
MIRROR=${MIRROR-} sh "$work/mihomo-linux/setup.sh" install >"$work/install.log" 2>&1
check 安装 "$(cat "$work/install.log")" 网页密码
check 内核 "$(mihomoctl core)" Mihomo
check 网页 "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9099/login)" 200
check 未登录不能操作 "$(curl -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:9099/api/run)" 4

# 只有一条规则：被接管的连接都会被拒绝，据此判断透明代理是否生效
cat >"$work/config.yaml" <<'EOF'
mixed-port: 7890
mode: rule
log-level: info
dns: {enable: true, enhanced-mode: fake-ip, nameserver: [1.1.1.1]}
rules: ["DOMAIN,blocked.example.com,REJECT", "IP-CIDR,192.0.2.1/32,REJECT,no-resolve", "MATCH,DIRECT"]
EOF
check 导入 "$(mihomoctl import "$work/config.yaml" 2>&1)" 已保存
for mode in ebpf tun auto; do
  mihomoctl mode "$mode" >/dev/null 2>&1
  check "$mode 启动" "$(mihomoctl start 2>&1)" 已启动
  curl -s -m 5 http://192.0.2.1/ >/dev/null 2>&1
  curl -s -m 5 http://blocked.example.com/ >/dev/null 2>&1
  log=$(mihomoctl logs 60)
  check "$mode 接管 IP" "$log" '192.0.2.1:80 match'
  check "$mode 接管域名" "$log" 'blocked.example.com:80 match'
  mihomoctl stop >/dev/null
done
check 停止后规则清空 "x$(nft list tables | grep mihomo)$(ip rule | grep 8900)" x
[ -z "$(nft list tables | grep mihomo)$(ip rule | grep 8900)" ] || failed=$((failed + 1))

mihomoctl enable >/dev/null
systemctl restart mihomo-boot.service
check 开机自启 "$(mihomoctl status)" 运行中
pid=$(systemctl show -p MainPID --value mihomo-core.service)
check "内核进程" "$([ "${pid:-0}" -gt 1 ] && echo 存在)" 存在
sh "$work/mihomo-linux/setup.sh" upgrade >/dev/null 2>&1
check 更新不断代理 "$(systemctl show -p MainPID --value mihomo-core.service)" "$pid"
sh /opt/mihomo-linux/setup.sh uninstall --purge >/dev/null 2>&1
if ls -d /opt/mihomo-linux /var/lib/mihomo /usr/local/bin/mihomoctl /etc/systemd/system/mihomo-* >/dev/null 2>&1; then
  echo 'FAIL 卸载后仍有残留'; failed=$((failed + 1))
fi
echo "共 $count 项，失败 $failed 项"
[ "$failed" = 0 ]
