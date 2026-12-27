#!/bin/sh
# Linux 版脚本测试：用假的 systemctl、ip、curl 检查网卡选择、方式回退与运行配置。不改动系统。
set -u
ROOT=$(CDPATH= cd -- "${0%/*}/../.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
webd=${MIHOMO_WEBD_BIN:-}
if [ -z "$webd" ]; then webd=$work/webd; (cd "$ROOT/magisk/webd" && CGO_ENABLED=0 go build -buildvcs=false -o "$webd" .) || exit 1; fi

app=$work/app; data=$work/data; bin=$work/bin; net=$work/net
mkdir -p "$app/scripts" "$app/bin" "$data/run" "$bin" "$net"
cp "$ROOT"/magisk/scripts/*.sh "$ROOT"/magisk/scripts/*.awk "$ROOT"/linux/scripts/*.sh "$app/scripts/"
cp "$webd" "$app/bin/mihomo-webd"
printf 'version=t\nversionCode=1\n' >"$app/module.prop"
nic() { mkdir -p "$net/$1"; echo "${2:-1}" >"$net/$1/type"; }

cat >"$bin/ip" <<'EOF'
#!/bin/sh
case "$*" in
  *'route show default'*) [ -z "$UPSTREAM" ] || echo "default via 10.0.0.1 dev $UPSTREAM proto dhcp" ;;
  *'addr show dev'*) case " $ADDRESSED " in *" $6 "*) echo "2: $6 inet 10.0.0.2/24" ;; esac ;;
esac
EOF
# start 时按运行配置的方式决定能否启动：FAIL_MODES 里的方式内核在运行，但入站报错
cat >"$bin/systemctl" <<'EOF'
#!/bin/sh
echo "$*" >>"$STATE/calls"
case "$1" in
  start) sed -n '1s/^# mode=\([a-z]*\).*/\1/p' "$DATA_DIR/run/config.yaml" >"$STATE/running" ;;
  stop) rm -f "$STATE/running" ;;
  show) case "$3" in
      MainPID) if [ -f "$STATE/running" ]; then echo 1; else echo 0; fi ;;
      InvocationID) echo abc ;;
    esac ;;
esac
EOF
cat >"$bin/journalctl" <<'EOF'
#!/bin/sh
case " $FAIL_MODES " in *" $(cat "$STATE/running" 2>/dev/null) "*) echo 'level=error msg="Listener ebpf-in listen err: attach failed"' ;; esac
EOF
cat >"$bin/curl" <<'EOF'
#!/bin/sh
mode=$(cat "$STATE/running" 2>/dev/null); [ -n "$mode" ] || exit 7
case " $FAIL_MODES " in *" $mode "*) echo '{}'; exit ;; esac
case "$*" in *ebpf/summary*) echo '{"inbounds":[{"name":"ebpf-in"}]}' ;; *configs*) echo '{"tun":{"enable":true}}' ;; *) echo '{}' ;; esac
EOF
printf '#!/bin/sh\nexit 1\n' >"$bin/nft"
printf '#!/bin/sh\nexit 0\n' >"$data/mihomo"
chmod 755 "$bin"/* "$data/mihomo"
printf 'rules: ["MATCH,DIRECT"]\n' >"$data/config.yaml"

STATE=$work DATA_DIR=$data MODDIR=$app MIHOMO_DATA=$data MIHOMO_DISCOVERY_SYS_NET=$net PATH=$bin:$PATH
UPSTREAM='' ADDRESSED='' FAIL_MODES=''
export STATE DATA_DIR MODDIR MIHOMO_DATA MIHOMO_DISCOVERY_SYS_NET PATH UPSTREAM ADDRESSED FAIL_MODES

passed=0; failed=0
is() { if [ "$2" = "$3" ]; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL $1：得到「$2」，应为「$3」"; fi; }
# 在引入了脚本库的子 shell 里运行；MODES 替换本机检测的结果
lib() { SCRIPTS=$app/scripts MODES=${MODES:-} sh -c '
  . "$SCRIPTS/common.sh"; . "$SCRIPTS/policy-lib.sh"
  [ -z "$MODES" ] || machine_tool() { if [ "$1" = modes ]; then echo "$MODES"; else "$MODDIR/bin/mihomo-webd" machine -data "$DATA" "$@"; fi; }
  policy_load; '"$1" 2>&1; }
settings() { printf 'tethering=%s\ntethering_mode=%s\ntethering_interfaces=%s\ntethering_exclude=%s\n' "$@" >"$data/settings.ini"; }

# ---------- 网关网卡 ----------
for name in eth0 eth1 eth2 docker0 br-0a1b2c3d4e5f wlan0 tun0 br-dmz; do nic "$name"; done
nic ppp0 512; nic slave0; mkdir -p "$net/slave0/master"
export UPSTREAM=eth0 ADDRESSED='eth0 eth1 docker0 br-0a1b2c3d4e5f tun0 ppp0 slave0 br-dmz'
settings 1 all '' ''
is '自动：不含出口、虚拟网卡与没有地址的网卡' "$(lib policy_shared_interfaces)" br-dmz,eth1
settings 1 exclude '' br-dmz
is '排除' "$(lib policy_shared_interfaces)" eth1
settings 1 only eth0,eth2 ''
is '仅所选' "$(lib policy_shared_interfaces)" eth0,eth2
settings 1 all '' ''; ADDRESSED=eth0
is '只有一张网卡时用出口网卡' "$(lib policy_shared_interfaces)" eth0

# ---------- 运行配置 ----------
render() { MODES="$1" lib 'policy_render "$CONFIG" "$DATA/out.yaml"' >"$work/render.log"; head -n 1 "$data/out.yaml"; }
is '网关写入运行配置' "$(render ebpf)" '# mode=ebpf gateway=1 interfaces=eth0'
UPSTREAM='' ADDRESSED=''
is '没有网卡时不当网关，仍可启动' "$(render tun)" '# mode=tun gateway=0 interfaces='
is '说明原因' "$(cat "$work/render.log")" '没有找到连接局域网的网卡，网关暂不生效'
settings 0 all '' ''

# ---------- 启动与回退 ----------
start() { rm -f "$work/running" "$work/calls"; MODES="$1" lib start_core >"$work/start.log"; echo "$? $(cat "$work/running" 2>/dev/null)"; }
kernel=$(uname -r)
is '优先 eBPF' "$(start 'ebpf tun')" '0 ebpf'
is '记下成功的方式' "$(cat "$data/proxy.active")" "ebpf $kernel"
FAIL_MODES=ebpf
is 'eBPF 挂不上时改用 TUN' "$(start 'ebpf tun')" '0 tun'
is '记下 TUN' "$(cat "$data/proxy.active")" "tun $kernel"
is '指定 eBPF 时不改用其他方式' "$(start ebpf)" '1 '
is '报错里有方式与原因' "$(grep -c 'eBPF 方式启动失败：.*attach failed' "$work/start.log")" 1
FAIL_MODES='ebpf tun'
is '都不行时停下' "$(start 'ebpf tun')" '1 '
is '列出两种方式的原因' "$(grep -c 方式启动失败 "$work/start.log")" 2
FAIL_MODES=''
is '仅端口' "$(start off)" '0 off'

# ---------- 定时同步 ----------
due() { rm -f "$work/ran"; sed "s|^sync_tool() .*|sync_tool() { echo run >\"$work/ran\"; echo '{\"ok\":true,\"unchanged\":true}'; }|" "$app/scripts/sync.sh" >"$app/scripts/sync-t.sh"
  sh "$app/scripts/sync-t.sh" due >/dev/null 2>&1; if [ -f "$work/ran" ]; then echo 执行; else echo 跳过; fi; }
rm -f "$data/sync.next"; is '没有计划时跳过' "$(due)" 跳过
echo $(($(date +%s) + 600)) >"$data/sync.next"; is '没到时间时跳过' "$(due)" 跳过
echo $(($(date +%s) - 5)) >"$data/sync.next"; is '到时间时执行' "$(due)" 执行
echo $(($(date +%s) + 900000)) >"$data/sync.next"; is '时钟改过时执行' "$(due)" 执行

if [ "$failed" = 0 ]; then echo "PASSED $passed/$passed"; else echo "FAILED $failed/$((passed + failed))"; exit 1; fi
