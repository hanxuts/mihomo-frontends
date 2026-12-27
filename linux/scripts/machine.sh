#!/bin/sh
# 仅 Linux 版：这台机器用哪种透明代理方式，以及作为网关时的转发规则。
#   machine.sh get                       {"ok":true,"mode":"auto","active":"ebpf","ebpf":true,"ebpf_reason":"","tun":true,"nft":true,
#                                         "gateway":false,"gateway_interfaces":"","upstream":"eth0"}
#   machine.sh set auto|ebpf|tun|off     换方式；运行中立即生效，不成功时换回原来的
#   machine.sh net-up | net-down         由 mihomo-core.service 在启动后、停止后调用
#   machine.sh wait-gateway              由 mihomo-boot.service 在自动启动前调用
. "${0%/*}/common.sh"
. "$SCRIPTS/policy-lib.sh"

fail() { json_error "$1"; exit 1; }

NFT_TABLE=mihomo_linux
# 从外面连进来的连接打的标记（只用一位，不碰别的程序的标记）与对应的路由规则优先级（排在 TUN 的 9000 之前）
REPLY_MARK=0x40000000
REPLY_PREF=8900

get_machine() {
  host=$(machine_tool probe) || fail '无法检测本机'
  policy_load || fail '设置文件损坏'
  active=''; if pid_alive; then active=$(runtime_info mode); fi
  gateway=false; [ "$policy_tethering" = 1 ] && gateway=true
  nft=false; has_nft && nft=true
  # probe 的输出是单行 JSON：去掉末尾的 } 接上其余字段
  printf '%s,"mode":"%s","active":"%s","nft":%s,"gateway":%s,"gateway_interfaces":"%s","upstream":"%s"}\n' \
    "${host%\}}" "$(json_escape "$(proxy_mode)")" "$active" "$nft" "$gateway" \
    "$(json_escape "$(policy_shared_interfaces)")" "$(json_escape "$(default_interface)")"
}

set_machine() {
  machine_tool modes "$1" >/dev/null 2>"$RUN_DIR/machine.$$.err" || fail "$(cat "$RUN_DIR/machine.$$.err")"
  old_mode=$(proxy_mode)
  setting_set proxy_mode "$1" || fail '保存设置失败'
  pid_alive || { echo '{"ok":true}'; exit 0; }
  [ "$old_mode" != "$1" ] || { echo '{"ok":true}'; exit 0; }
  # 重新启动而不是热重载：两种方式的内核资源不同，启动时还会在 eBPF 挂不上时改用 TUN
  rm -f "$DATA/proxy.active"
  if stop_core && detail=$(start_core 2>&1); then echo '{"ok":true,"result":"restarted"}'; exit 0; fi
  setting_set proxy_mode "$old_mode"
  if start_core 2>/dev/null; then fail "$detail；已换回原来的方式"; fi
  fail "$detail；原来的方式也未能恢复"
}

# ---------- 转发规则 ----------

# Docker 等会把转发默认设为丢弃，网关的直连流量要单独放行
forward_rules() { # add|del 网卡列表
  command -v iptables >/dev/null 2>&1 || return 0
  # 先清掉旧的
  iptables -S FORWARD 2>/dev/null | grep -- '--comment mihomo-linux' | sed 's/^-A/-D/' | while IFS= read -r old_rule; do
    # shellcheck disable=SC2086 # iptables -S 的输出按空白拆成参数；注释里没有空格
    iptables $old_rule 2>/dev/null
  done
  [ "$1" = add ] || return 0
  iptables -S FORWARD 2>/dev/null | grep -qx -- '-P FORWARD DROP' || return 0
  for forward_if in $(printf '%s' "$2" | tr ',' ' '); do
    iptables -I FORWARD -i "$forward_if" -m comment --comment mihomo-linux -j ACCEPT
    iptables -I FORWARD -o "$forward_if" -m conntrack --ctstate RELATED,ESTABLISHED -m comment --comment mihomo-linux -j ACCEPT
  done
}

net_down() {
  if command -v nft >/dev/null 2>&1; then nft delete table inet $NFT_TABLE 2>/dev/null; fi
  for family in -4 -6; do
    while ip $family rule del pref $REPLY_PREF 2>/dev/null; do :; done
  done
  forward_rules del
  return 0
}

net_up() {
  net_down
  mode=$(runtime_info mode); gateway=$(runtime_info gateway); interfaces=$(runtime_info interfaces)
  rules=''
  if [ "$mode" = tun ] && has_nft; then
    # TUN 接管默认路由后，从公网连进来的连接（SSH、网站、Docker 端口）的回包也会被送进代理，连接就断了。
    # 记下「目的地是本机」的入站连接，回包走原来的路由
    rules="chain mark_in { type filter hook prerouting priority -152; policy accept;
        iifname != { \"lo\", \"$(tun_device)\" } ct state new fib daddr type local ct mark set ct mark | $REPLY_MARK
        ct direction reply ct mark & $REPLY_MARK != 0 meta mark set meta mark | $REPLY_MARK; }
      chain mark_out { type route hook output priority -152; policy accept;
        ct direction reply ct mark & $REPLY_MARK != 0 meta mark set meta mark | $REPLY_MARK; }"
    for family in -4 -6; do ip $family rule add pref $REPLY_PREF fwmark $REPLY_MARK/$REPLY_MARK lookup main 2>/dev/null; done
  fi
  if [ "$gateway" = 1 ] && [ -n "$interfaces" ]; then
    echo 1 >/proc/sys/net/ipv4/ip_forward 2>/dev/null || echo '无法打开 IPv4 转发' >&2
    # 旁路网关：设备与真正的路由器在同一网段，不要让系统通知设备绕过本机
    echo 0 >/proc/sys/net/ipv4/conf/all/send_redirects 2>/dev/null
    list=''
    for gateway_if in $(printf '%s' "$interfaces" | tr ',' ' '); do
      echo 0 >"/proc/sys/net/ipv4/conf/$gateway_if/send_redirects" 2>/dev/null
      list="$list${list:+, }\"$gateway_if\""
    done
    # 直连流量由系统转发，换成本机地址出去，回包才会回到本机；同网卡内互访的地址不换
    rules="$rules
      chain gateway_in { type filter hook forward priority -5; policy accept;
        iifname { $list } ct state new ct mark set ct mark | 0x20000000; }
      chain gateway_out { type nat hook postrouting priority 99; policy accept;
        meta nfproto ipv4 ct mark & 0x20000000 != 0 oifname != \"$(tun_device)\" masquerade; }"
    forward_rules add "$interfaces"
    has_nft || echo '缺少 nftables，直连流量可能无法转发，请安装 nftables' >&2
  fi
  [ -n "$rules" ] || return 0
  has_nft || return 0
  printf 'table inet %s {\n%s\n}\n' $NFT_TABLE "$rules" | nft -f - || { echo '设置转发规则失败' >&2; return 1; }
}

# 开机时网卡可能还没拿到地址：开启了网关就最多等 30 秒
wait_gateway() {
  autostart && policy_load && [ "$policy_tethering" = 1 ] || return 0
  waited=0
  while [ "$waited" -lt 30 ] && [ -z "$(policy_shared_interfaces)" ]; do sleep 1; waited=$((waited + 1)); done
}

tun_device() {
  device=$(awk '/^tun:/ { inside=1; next } inside && /^[^ ]/ { exit } inside && $1 == "device:" { gsub(/["'"'"']/, "", $2); print $2; exit }' "$RUNTIME" 2>/dev/null)
  case "$device" in ''|*[!a-zA-Z0-9_.-]*) device=mihomo ;; esac
  printf '%s' "$device"
}

case "${1:-}" in
  get) get_machine ;;
  set)
    [ "$#" = 2 ] || fail '缺少代理方式'
    lock_backend || fail '后台忙'
    trap 'rm -f "$RUN_DIR/machine.$$.err" "$RUN_DIR/settings.$$.tmp"; unlock_backend' EXIT
    set_machine "$2"
    ;;
  net-up) net_up ;;
  net-down) net_down ;;
  wait-gateway) wait_gateway ;;
  *) fail '用法: machine.sh get|set|net-up|net-down|wait-gateway' ;;
esac
