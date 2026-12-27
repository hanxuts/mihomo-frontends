#!/bin/sh
# 配置同步：下载（假 curl）、合并、策略渲染、应用与失败处理，以及巡检里的到期判断
set -eu

ROOT=$(CDPATH= cd -- "${0%/*}/.." && pwd)
FIXTURES=$ROOT/../luci/tests/fixtures/share
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT HUP INT TERM
mkdir -p "$TEST_DIR/module/scripts" "$TEST_DIR/bin" "$TEST_DIR/data/run"
for script in "$ROOT"/scripts/*.sh "$ROOT"/scripts/policy-*.awk "$ROOT"/scripts/discovery-*.awk; do
  tr -d '\r' <"$script" >"$TEST_DIR/module/scripts/${script##*/}"
done
. "$ROOT/tests/webd-bin.sh"
install_webd "$TEST_DIR/module"
export MODDIR=$TEST_DIR/module SCRIPTS=$TEST_DIR/module/scripts MIHOMO_DATA=$TEST_DIR/data TEST_DIR ASH_STANDALONE=0
export PATH=$TEST_DIR/bin:$PATH
passed=0
check() { if "$@"; then passed=$((passed+1)); else echo "FAIL: $*" >&2; cat "$TEST_DIR/result" >&2 || :; exit 1; fi; }
refuse() { if "$@"; then echo "FAIL: 应当失败: $*" >&2; cat "$TEST_DIR/result" >&2; exit 1; else passed=$((passed+1)); fi; }
contains() { grep -Fq -- "$2" "$1"; }
sync() { sh "$SCRIPTS/sync.sh" "$@" >"$TEST_DIR/result"; }
set_sync() { sync set "$(printf '%s' "$1" | base64 | tr -d '\r\n')"; }

cat >"$TEST_DIR/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$TEST_DIR/curl.args"
cat >"$TEST_DIR/curl.config"
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift ;; esac; shift; done
[ ! -f "$TEST_DIR/code" ] || { cat "$TEST_DIR/code"; exit 22; }
cp "$TEST_DIR/remote" "$out"; printf 200
EOF
chmod +x "$TEST_DIR/bin/curl"
cat >>"$SCRIPTS/common.sh" <<'EOF'

boot_intent() { [ -f "$INTENT" ] || atomic_text "$INTENT" stopped; }
pid_alive() { [ -f "$RUN_DIR/fake-running" ]; }
EOF
cat >>"$SCRIPTS/policy-lib.sh" <<'EOF'

validate_runtime() { if grep -q INVALID_CORE "$1"; then echo '找不到策略组 "x"' >&2; return 1; fi; }
stop_core() { rm -f "$RUN_DIR/fake-running"; }
start_core() { policy_render "$CONFIG" "$RUNTIME" || return 1; touch "$RUN_DIR/fake-running"; }
reload_core() { cp "$RUNTIME" "$RUN_DIR/reloaded"; }
EOF

config=$MIHOMO_DATA/config.yaml
cp "$FIXTURES/merge-phone/shared.yaml" "$TEST_DIR/remote"

refuse sync run
check contains "$TEST_DIR/result" '请先填写'
check set_sync '{"enabled":true,"url":"https://github.com/o/r","token":"ghp_TOKEN","hours":6}'
check contains "$TEST_DIR/result" 'https://raw.githubusercontent.com/o/r/HEAD/config.yaml'
refuse contains "$TEST_DIR/result" ghp_TOKEN
check test "$(stat -c %a "$MIHOMO_DATA/sync.json")" = 600
refuse sync run
check contains "$TEST_DIR/result" '先完成首次设置'

# 合并后热重载；运行配置由策略渲染，说明合并出的入站写法模块能识别
cp "$FIXTURES/merge-phone/local.yaml" "$config"
touch "$MIHOMO_DATA/run/fake-running"
check sync run
check contains "$TEST_DIR/result" '"result":"reloaded"'
check contains "$config" '🚀 节点选择'
check contains "$config" 'hostname: my-phone'
check contains "$config" 'mixed-port: 7890'
refuse contains "$config" 'ghfast.top'
check contains "$MIHOMO_DATA/run/reloaded" 'mode: local'
check contains "$MIHOMO_DATA/run/reloaded" 'dns-mode: respect_policy'
check test "$(ls "$MIHOMO_DATA/backup" | wc -l)" = 1
check contains "$TEST_DIR/curl.config" 'Bearer ghp_TOKEN'
refuse contains "$TEST_DIR/curl.args" ghp_TOKEN
check test -z "$(ls "$MIHOMO_DATA/run" | grep '^sync\.[0-9]\|^apply\.' || :)"

check sync run auto
check contains "$TEST_DIR/result" '"unchanged":true'
check sync run
check contains "$TEST_DIR/result" '"unchanged":true'

# 新版本过不了校验：原配置不变，定时任务不再重试，状态里有原因
cp "$config" "$TEST_DIR/before"
sed 's/^rules:/# INVALID_CORE\nrules:/' "$FIXTURES/merge-phone/shared.yaml" >"$TEST_DIR/remote"
refuse sync run auto
check contains "$TEST_DIR/result" '找不到策略组'
check cmp "$config" "$TEST_DIR/before"
check sync run auto
check sync status
check contains "$TEST_DIR/result" '"error":"找不到策略组 \"x\""'
printf '404' >"$TEST_DIR/code"
refuse sync run
check contains "$TEST_DIR/result" '404'
rm -f "$TEST_DIR/code"

check sync export
check contains "$TEST_DIR/result" '节点选择'
refuse contains "$TEST_DIR/result" 'my-phone'

# 巡检：到期才同步，关闭后不再同步
cp "$FIXTURES/merge-phone/shared.yaml" "$TEST_DIR/remote"
: >"$TEST_DIR/curl.args"
watch_once() {
  MIHOMO_POLICY_INTERVAL=1 sh "$SCRIPTS/policy.sh" watch >/dev/null 2>&1 &
  watcher=$!
  sleep "$1"
  kill "$watcher"
  wait "$watcher" 2>/dev/null || :
  # 巡检留下的 sleep 还占着 watch.lock
  sleep 1.5
}
watch_once 2
check test ! -s "$TEST_DIR/curl.args"
echo 1000 >"$MIHOMO_DATA/sync.next"
watch_once 3
check test "$(wc -l <"$TEST_DIR/curl.args")" = 1
check test "$(cat "$MIHOMO_DATA/sync.next")" -gt "$(date +%s)"
check set_sync '{"enabled":false,"url":"https://github.com/o/r","hours":6}'
check test ! -e "$MIHOMO_DATA/sync.next"
echo "sync tests passed: $passed"
