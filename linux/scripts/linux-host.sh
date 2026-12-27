# Linux 无界面版：替换 host.sh 里读取 Android 信息的函数，由 host.sh 引入。
os_name() { sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /etc/os-release 2>/dev/null | head -n 1; }

probe() {
  memory=$(mem_mb); case "$memory" in ''|*[!0-9]*) memory=0 ;; esac
  cpus=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null); case "$cpus" in ''|*[!0-9]*) cpus=0 ;; esac
  core_ok=false
  if [ -x "$BIN" ] && "$BIN" -v 2>/dev/null | grep -q ' linux '; then core_ok=true; fi
  printf '{"ok":true,"platform":"linux","abi":"%s","kernel":"%s","sdk":0,"android":"","model":"%s","cpus":%s,"mem_mb":%s,' \
    "$(json_escape "$(uname -m)")" "$(json_escape "$(uname -r)")" "$(json_escape "$(os_name)")" "$cpus" "$memory"
  printf '"btf":%s,"cgroup2":%s,"bpffs":%s,"kernel_ok":%s,"ipv6":%s,"upstream":"%s","ssid":"","core":%s,"root":"","mirror":"%s","has_config":%s}\n' \
    "$(json_bool has_btf)" "$(json_bool has_cgroup2)" "$(json_bool has_bpf_fs)" "$(json_bool kernel_at_least 5 10)" \
    "$(json_bool ipv6_upstream)" "$(json_escape "$(default_interface)")" "$core_ok" \
    "$(json_escape "$(core_mirror)")" "$(json_bool test -s "$CONFIG")"
}

logs() {
  case "$1" in ''|*[!0-9]*) fail '行数无效' ;; esac
  [ "$1" -ge 1 ] && [ "$1" -le 10000 ] || fail '行数须为 1–10000'
  journalctl -u "$CORE_UNIT" -n "$1" -o cat --no-pager 2>/dev/null
  exit 0
}

diag() {
  section() { printf '\n== %s ==\n' "$1"; }
  section 系统
  printf '%s  内核 %s  %s\n' "$(os_name)" "$(uname -r)" "$(uname -m)"
  printf '虚拟化: %s\n' "$(systemd-detect-virt 2>/dev/null)"
  section 管理程序
  grep -E '^(version|versionCode)=' "$MODDIR/module.prop" 2>/dev/null
  grep -vE '^(wifi_|bypass_packages)' "$SETTINGS" 2>/dev/null | head -n 60
  sh "$SCRIPTS/machine.sh" get
  section 内核
  if [ -x "$BIN" ]; then "$BIN" -v 2>/dev/null | head -n 2; else echo '未安装'; fi
  systemctl status mihomo-core.service mihomo-web.service --no-pager -n 0 2>/dev/null | head -n 40
  section 网络
  ip -o addr show 2>/dev/null | awk '{print $2, $3, $4}' | head -n 40
  echo '-- ip rule'
  ip rule show 2>/dev/null | head -n 40
  echo '-- 默认路由'
  ip route show table all 2>/dev/null | grep -E '^default' | head -n 10
  echo "-- ip_forward: $(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)"
  section 最近日志
  journalctl -u "$CORE_UNIT" -n "$1" -o cat --no-pager 2>/dev/null
  exit 0
}

tether() { fail 'Linux 版没有热点功能'; }
