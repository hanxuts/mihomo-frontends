# Linux 无界面版的目录，由 common.sh 最先引入。
PLATFORM=linux
MODDIR=${MODDIR:-/opt/mihomo-linux}
MIHOMO_DATA=${MIHOMO_DATA:-/var/lib/mihomo}
# mihomo-webd 按它选择 Linux 版的内核、更新包与初始设置
MIHOMO_PLATFORM=linux
export MIHOMO_PLATFORM MIHOMO_DATA
CORE_UNIT=mihomo-core.service
WEB_UNIT=mihomo-web.service
LC_ALL=C.UTF-8
export LC_ALL
