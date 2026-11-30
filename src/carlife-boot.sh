#!/bin/sh
# 由 /data/lge/wlan/hook.sh 在 root 上下文调用（hook.sh 内部已 su root）
# 幂等：单元已 active 直接退出；失败/残留状态会被清理后再拉起
set -u
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

U=carlife-autoconnect.service
SCRIPT=/data/lge/carlife-autoconnect.sh

[ -x "$SCRIPT" ] || exit 0
/bin/systemctl is-active --quiet "$U" && exit 0

# 瞬时单元不能像普通 unit 那样重复 systemd-run 创建同名实例：
# 已存在（failed/inactive）时先清状态，再按是否仍存在决定 start 还是新建。
/bin/systemctl reset-failed "$U" >/dev/null 2>&1 || true

if /bin/systemctl cat "$U" >/dev/null 2>&1; then
    /bin/systemctl start "$U" >/dev/null 2>&1 || true
else
    /usr/bin/systemd-run --no-block --unit="$U" \
        --property=Type=simple \
        --property=Restart=always \
        --property=RestartSec=10s \
        --property=Nice=10 \
        "$SCRIPT" >/dev/null 2>&1 || true
fi
exit 0
