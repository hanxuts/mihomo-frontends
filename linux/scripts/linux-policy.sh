# Linux 无界面版：替换 policy-lib.sh 里与 Android 有关的函数，由 policy-lib.sh 末尾引入。
# 内核由 systemd 的 mihomo-core.service 运行；开机时 mihomo-boot.service 调用 mihomo.sh autostart。

DEFAULT_INTERFACES=

machine_tool() { "$MODDIR/bin/mihomo-webd" machine -data "$DATA" "$@"; }

module_enabled() { :; }
module_status() { :; }
current_ssid() { :; }
policy_allowed() { current_wifi_ssid=''; }
policy_cached_status() { allowed=true; current_wifi_ssid=''; }

unit_pid() { systemctl show -p MainPID --value "$1" 2>/dev/null; }

pid_alive() {
  running_pid=$(unit_pid "$CORE_UNIT")
  case "$running_pid" in ''|0|*[!0-9]*) return 1 ;; esac
  [ -d "/proc/$running_pid" ]
}

# ---------- 网卡 ----------

default_interface() {
  ip -4 route show default 2>/dev/null | awk '{ for (pos=1; pos<NF; pos++) if ($pos == "dev") { print $(pos+1); exit } }'
}

# 有 IPv4 地址的局域网网卡：实体网卡、网桥、VLAN 与链路聚合；不含 Docker、虚拟机、隧道等虚拟网卡
lan_candidates() {
  for net_path in "${MIHOMO_DISCOVERY_SYS_NET:-/sys/class/net}"/*; do
    net_name=${net_path##*/}
    case "$net_name" in
      ''|*[!a-zA-Z0-9_.-]*|lo|docker*|br-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*|veth*|virbr*|vnet*|tun*|tap*|wg*|tailscale*|zt*|mihomo*|dummy*|ifb*|cni*|flannel*|cali*|lxc*|podman*|mhsb*) continue ;;
    esac
    [ "${#net_name}" -le 15 ] && [ "$(cat "$net_path/type" 2>/dev/null)" = 1 ] || continue
    # 已经加入网桥或聚合的成员口，由上层网卡代表
    [ ! -e "$net_path/master" ] || continue
    ip -4 -o addr show dev "$net_name" scope global 2>/dev/null | grep -q . || continue
    printf '%s\n' "$net_name"
  done
}

# 作为网关时接管哪些网卡（逗号分隔）。全部：除上网出口以外的局域网网卡；只有一张网卡时就是它（旁路网关）
policy_shared_interfaces() {
  if [ "$policy_tether_mode" = only ] && [ -n "$policy_interfaces" ]; then printf '%s' "$policy_interfaces"; return; fi
  shared_upstream=$(default_interface)
  lan_candidates | awk -v upstream="$shared_upstream" -v excluded="$([ "$policy_tether_mode" = exclude ] && printf '%s' "$policy_excludes")" '
    BEGIN { count=split(excluded, list, ","); for (pos=1; pos<=count; pos++) skip[list[pos]]=1 }
    $0 in skip { next }
    $0 == upstream { fallback=$0; next }
    { printf "%s%s", (found++ ? "," : ""), $0 }
    END { if (!found && fallback != "") printf "%s", fallback }
  '
}

# ---------- 运行配置 ----------

proxy_mode() { setting_get proxy_mode auto "${1:-$SETTINGS}"; }

# 运行配置首行记录的方式、是否网关、网卡
runtime_info() { sed -n "1s/^# .*$1=\([^ ]*\).*/\1/p" "${2:-$RUNTIME}" 2>/dev/null; }

has_nft() { command -v nft >/dev/null 2>&1 && nft list tables >/dev/null 2>&1; }

# render_mode 由 start_core 指定；其他情况运行中沿用当前方式，否则取第一个可用的
policy_render() (
  policy_load "${3:-$SETTINGS}" || { echo '策略文件损坏' >&2; exit 1; }
  mode=${render_mode:-}
  if [ -z "$mode" ]; then
    modes=$(machine_tool modes "$(proxy_mode "${3:-$SETTINGS}")") || exit 1
    mode=${modes%% *}
    if pid_alive; then
      active=$(runtime_info mode)
      case " $modes " in *" $active "*) mode=$active ;; esac
    fi
  fi
  shared=''; gateway=0
  if [ "$policy_tethering" = 1 ]; then
    shared=$(policy_shared_interfaces)
    # 网卡没插线、没拿到地址时本机仍要能用代理
    if [ -n "$shared" ]; then gateway=1; else echo '没有找到连接局域网的网卡，网关暂不生效' >&2; fi
  fi
  nft=0; if has_nft; then nft=1; fi
  machine_tool render "$1" "$2" "$mode" "$gateway" "$shared" "$nft"
)

# 透明代理是否就绪：eBPF 看入站，TUN 看网卡，仅端口看控制器
ebpf_ready_once() {
  ready_mode=$(runtime_info mode)
  case "$ready_mode" in
    ebpf)
      tool curl -sS --max-time 2 --unix-socket "$CONTROL_SOCKET" http://localhost/ebpf/summary 2>/dev/null |
        grep -Eq '"inbounds"[[:space:]]*:[[:space:]]*\[[[:space:]]*\{' || return 1
      ;;
    tun)
      tool curl -sS --max-time 2 --unix-socket "$CONTROL_SOCKET" http://localhost/configs 2>/dev/null |
        grep -Eq '"tun"[[:space:]]*:[[:space:]]*\{[^{}]*"enable"[[:space:]]*:[[:space:]]*true' || return 1
      ;;
    *) tool curl -sS --max-time 2 --unix-socket "$CONTROL_SOCKET" http://localhost/version >/dev/null 2>&1 || return 1 ;;
  esac
}

mode_name() {
  case "$1" in ebpf) printf 'eBPF' ;; tun) printf 'TUN' ;; *) printf '仅代理端口' ;; esac
}

# 内核最近这次运行的日志
core_log() {
  core_invocation=$(systemctl show -p InvocationID --value "$CORE_UNIT" 2>/dev/null)
  [ -n "$core_invocation" ] || return 0
  journalctl "_SYSTEMD_INVOCATION_ID=$core_invocation" -o cat --no-pager 2>/dev/null
}

inbound_failed() { core_log | grep -Eq 'Listener .* listen err:|Start TUN listening error'; }

core_errors() {
  core_log | grep -E 'level=(error|fatal)|panic:' | tail -n 3 | cut -c1-400
}

stop_core() {
  systemctl stop "$CORE_UNIT" || return 1
  rm -f "$CONTROL_SOCKET"
}

start_core() {
  pid_alive && return 0
  [ -x "$BIN" ] || { echo "未安装内核 $BIN" >&2; return 1; }
  [ -s "$CONFIG" ] || { echo '缺少源配置 config.yaml' >&2; return 1; }
  start_modes=$(machine_tool modes "$(proxy_mode)") || return 1
  start_errors=''
  for render_mode in $start_modes; do
    policy_render "$CONFIG" "$RUNTIME.$$.tmp" && validate_runtime "$RUNTIME.$$.tmp" || { rm -f "$RUNTIME.$$.tmp"; render_mode=''; return 1; }
    mv -f "$RUNTIME.$$.tmp" "$RUNTIME" || return 1
    rm -f "$CONTROL_SOCKET"
    systemctl reset-failed "$CORE_UNIT" 2>/dev/null
    if systemctl start "$CORE_UNIT"; then
      start_wait=0; start_failed=0
      while [ "$start_wait" -lt "$START_TIMEOUT" ]; do
        if pid_alive && ebpf_ready_once; then
          atomic_text "$DATA/proxy.active" "$render_mode $(uname -r)"
          render_mode=''
          return 0
        fi
        # 内核启动后立即退出（端口被占用等）时不必等满
        [ "$start_wait" -lt 3 ] || pid_alive || break
        # 透明代理挂不上时内核仍在运行：看到入站报错后再等两秒，仍未就绪就换下一种方式
        if inbound_failed; then
          start_failed=$((start_failed + 1))
          [ "$start_failed" -lt 3 ] || break
        fi
        start_wait=$((start_wait + 1))
        sleep 1
      done
    fi
    start_errors="$start_errors$(mode_name "$render_mode") 方式启动失败：$(core_errors)
"
    stop_core
  done
  render_mode=''
  printf '%s详细日志：mihomoctl logs\n' "$start_errors" >&2
  return 1
}

reconcile_policy() {
  boot_intent || return 1
  case "$(cat "$INTENT" 2>/dev/null)" in
    manual|auto) start_core ;;
    *) stop_core ;;
  esac
}

# 热重载后转发规则跟着新的运行配置重设
after_reload() { sh "$SCRIPTS/machine.sh" net-up; }
