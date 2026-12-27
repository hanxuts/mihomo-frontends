# Linux 无界面版：网页管理由 systemd 的 mihomo-web.service 运行，由 webui-lib.sh 末尾引入。
webd_alive() {
  webd_pid=$(systemctl show -p MainPID --value "$WEB_UNIT" 2>/dev/null)
  case "$webd_pid" in ''|0|*[!0-9]*) return 1 ;; esac
}
webd_stop() { systemctl stop "$WEB_UNIT"; }
webd_start() {
  webd_alive && return 0
  systemctl reset-failed "$WEB_UNIT" 2>/dev/null
  systemctl start "$WEB_UNIT" || { echo '网页管理服务未能启动，见 journalctl -u mihomo-web' >&2; return 1; }
}
