#!/bin/sh
# 配置同步测试用的 curl：把 run/remote.yaml 当作远端文件，记下参数与 -H @文件 的内容。remote.code 存在时按该状态码失败
R=/tmp/mlt/run
printf '%s\n' "$*" >>"$R/curl.args"
while [ $# -gt 0 ]; do
	case $1 in
		-o) out=$2; shift ;;
		-H) cat "${2#@}" >>"$R/curl.head"; stat -c '%a' "${2#@}" >>"$R/curl.head"; shift ;;
	esac
	shift
done
if [ -f "$R/remote.code" ]; then
	echo "curl: (22) The requested URL returned error: $(cat "$R/remote.code")" >&2
	exit 22
fi
cp "$R/remote.yaml" "$out"
