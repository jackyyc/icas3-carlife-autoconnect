#!/bin/sh
# 开机自启入口：由 /lge/app_rw/wlan/wlan_startup.sh 以非 root 调用
# 作用：以 root 拉起 /data/lge/carlife-autoconnect.sh，并获得 systemd 的 Restart 监护
#
# 为什么不用 /etc/systemd/system/*.service：
#   本机 / 是 ext4 ro（/dev/dm-0），/etc 只读，单元文件放不进去。
#   故沿用本机已有做法（见 /data/lge/wlan/hook.sh）：用 systemd-run 建瞬时单元，
#   同样能拿到 Restart=always，且重启后由本脚本重新创建。
echo | /bin/busybox.suid su root -c '
  U=carlife-autoconnect.service
  [ -x /data/lge/carlife-autoconnect.sh ] || exit 0
  /bin/systemctl is-active --quiet "$U" && exit 0
  /usr/bin/systemd-run --no-block --unit="$U" \
    --property=Type=simple \
    --property=Restart=always \
    --property=RestartSec=10s \
    --property=Nice=10 \
    /data/lge/carlife-autoconnect.sh >/dev/null 2>&1
  exit 0
'
