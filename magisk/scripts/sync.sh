#!/system/bin/sh
# 配置同步：从私有仓库或任意 https 地址取共用配置，与本机设置合并后应用。下载与合并在 mihomo-webd（webd/sync.go）。
#   sync.sh status            {"ok":true,"enabled":...,"url":...,"has_token":...,"hours":...,"last":...}
#   sync.sh set BASE64_JSON   保存设置
#   sync.sh export            输出本机配置里可共用的部分
#   sync.sh run [auto]        同步一次；auto 由 policy.sh 的巡检按计划调用
#   sync.sh due               到了计划时间才同步（Linux 版由 systemd 定时调用；手机上由 policy.sh 的巡检判断）
. "${0%/*}/common.sh"
. "$SCRIPTS/policy-lib.sh"

fail() { json_error "$1"; exit 1; }
sync_tool() { "$MODDIR/bin/mihomo-webd" sync -data "$DATA" "$@"; }

case "$1" in
  status|set|export) sync_tool "$@"; exit $? ;;
  run) ;;
  due)
    read -r sync_at 2>/dev/null <"$DATA/sync.next" || exit 0
    case "$sync_at" in ''|*[!0-9]*) exit 0 ;; esac
    sync_wait=$((sync_at - $(date +%s)))
    # 比现在晚一天以上说明系统时钟改过，也算到期
    if [ "$sync_wait" -gt 0 ] && [ "$sync_wait" -le 90000 ]; then exit 0; fi
    set -- run auto
    ;;
  *) fail '用法: sync.sh status|set|export|run|due' ;;
esac

ensure_dirs || fail '无法创建运行目录'
exec 7>"$RUN_DIR/sync.lock" || fail '无法创建锁文件'
tool flock -n 7 || fail '另一次同步正在进行'
remote=$RUN_DIR/sync.$$.remote
merged=$RUN_DIR/sync.$$.yaml
trap 'rm -f "$RUN_DIR/sync.$$."* "$RUN_DIR/apply.$$."*; unlock_backend' EXIT

# 下载时不占用后台锁；没有写出文件表示不需要应用
result=$(sync_tool download "$remote" ${2:+auto}) || { printf '%s\n' "$result"; exit 1; }
[ -f "$remote" ] || { printf '%s\n' "$result"; exit 0; }
lock_backend || fail '后台忙，请稍后再试'
result=$(sync_tool merge "$remote" "$merged") || { printf '%s\n' "$result"; exit 1; }
[ -f "$merged" ] || { printf '%s\n' "$result"; exit 0; }

# 校验、备份、替换、热重载（不成功则重启），失败时恢复原配置
restart=''; pid_alive && restart=reload
if detail=$(apply_config_file "$merged" "$restart" 2>&1); then
  sync_tool record "$remote" ok >/dev/null
  printf '{"ok":true,"result":"%s"}\n' "$(cat "$RUN_DIR/apply.$$.result" 2>/dev/null)"
else
  sync_tool record "$remote" fail "$detail" >/dev/null
  fail "$detail"
fi
