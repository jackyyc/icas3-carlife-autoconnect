# 部署、验证与回退

目标车辆：上汽大众 ID.6 X（2022），ICAS3 中国版，车机软件 2995。已在实车验证；其它车型/版本不要直接套用。

## 0. 部署前提

- 已按 [ICAS3 AGL Root](https://github.com/vw-id-headunit-lab/icas3-agl-root) 一类方法取得 AGL root 并可 SSH 登录。
- 车机已能正常连手机热点/蓝牙，手机端 CarLife 设置为**自动发起连接**。
- 确认 `/data` 与 `/lge/app_rw` 可写、`/` 与 `/etc` 只读（本机固件即如此）。

```sh
mount | grep -E ' / | /data | /lge/app_rw '
# 期望: / ro …，/data rw …，/lge/app_rw rw …
```

## 1. 安装主脚本

```sh
# 在电脑上
scp src/carlife-autoconnect.sh root@<车机>:/data/lge/carlife-autoconnect.sh
ssh root@<车机> 'chmod +x /data/lge/carlife-autoconnect.sh && sh -n /data/lge/carlife-autoconnect.sh'
```

先单独跑一次只看不动，确认能选中正确设备：

```sh
ssh root@<车机> '/data/lge/carlife-autoconnect.sh --once --dry-run -v'
```

此时若手机正在发起（日志出现 `检测到手机发起`），说明触发与设备识别都正常。

## 2. 安装自启入口

```sh
scp src/carlife-autoconnect-boot.sh root@<车机>:/lge/app_rw/wlan/autoconnect-boot.sh
ssh root@<车机> 'chmod +x /lge/app_rw/wlan/autoconnect-boot.sh && sh -n /lge/app_rw/wlan/autoconnect-boot.sh'
```

## 3. 挂到开机流程（唯一一处对固件脚本的改动）

`/lge/app_rw/wlan/wlan_startup.sh` 是 `wlanmgr.service` 的 `ExecStart`，本机在开机时执行。在文件第 2 行后插入一行：

```sh
S=/lge/app_rw/wlan/wlan_startup.sh
mkdir -p /data/lge/backup
cp -a "$S" "/data/lge/backup/wlan_startup.sh.orig-$(date +%Y%m%d-%H%M%S)"
grep -q autoconnect-boot.sh "$S" || {
  { head -n 2 "$S"; echo '/lge/app_rw/wlan/autoconnect-boot.sh >/dev/null 2>&1 &'; tail -n +3 "$S"; } > /tmp/ws.new
  bash -n /tmp/ws.new && cp /tmp/ws.new "$S"
}
```

**注意**：`/lge/app_rw` 属于可写分区，软件升级会覆盖该脚本，升级后需要重新插入这一行。

## 4. 启动并验证（不重启车机）

```sh
ssh root@<车机> 'su -s /bin/sh -c /lge/app_rw/wlan/autoconnect-boot.sh sint_sec_wlanmgr'
ssh root@<车机> 'systemctl is-active carlife-autoconnect; ps -ef | grep -E "[c]arlife-autoconnect|[t]cpdump"'
```

期望：单元 `active`，有一个 `carlife-autoconnect.sh` 和一个 `tcpdump -i wlap … -p udp port 7999` 进程。

再验证监护与无副作用：

```sh
# 杀掉主进程，应在 ~10s 内被 systemd 拉起
ssh root@<车机> 'kill -9 $(systemctl show -p MainPID --value carlife-autoconnect); sleep 14; systemctl is-active carlife-autoconnect'
# 不应把热点网卡置为混杂模式（0x100 位）
ssh root@<车机> 'for i in wlap wlap2 wlap5; do echo "$i $(cat /sys/class/net/$i/flags)"; done'
```

## 5. 真机重启验证

```sh
ssh root@<车机> 'reboot'
# 回来后：
ssh root@<车机> 'uptime; systemctl is-active carlife-autoconnect; tail -n 20 /data/lge/carlife-autoconnect.log'
```

上车、手机连热点并自动发起后，日志应出现 `检测到手机发起，自动连接` → `已 connected`。

## 6. 回退

```sh
# 1) 恢复开机脚本（用你自己的备份文件名）
cp /data/lge/backup/wlan_startup.sh.orig-<时间戳> /lge/app_rw/wlan/wlan_startup.sh

# 2) 停掉瞬时单元与抓包
systemctl stop carlife-autoconnect
pkill -f 'tcpdump -i wlap .*udp port 7999'

# 3) 可选：删除脚本与运行态
rm -f /data/lge/carlife-autoconnect.sh /lge/app_rw/wlan/autoconnect-boot.sh
rm -f /data/lge/carlife-autoconnect.state /tmp/carlife-7999.log /tmp/carlife-tcpdump.pid
```

回退不影响车机其它功能：本项目没有修改 `sdcm`、`carlife` 或任何厂商二进制，也没有向只读分区写入任何内容（见 `docs/ANALYSIS.md` §0.6 的核对结果）。

## 7. 排查

| 现象 | 先看什么 |
|---|---|
| 单元没起来 | `systemctl is-active carlife-autoconnect`；`journalctl -u carlife-autoconnect -n 50` |
| 起来了但车机没反应 | `/data/lge/carlife-autoconnect.log` 最后几行；`/tmp/carlife-7999.log` 是否还在增长 |
| 日志「手机未在发起」 | 手机上 CarLife 未在搜索状态；重新打开 CarLife |
| 日志「始终未进入 connecting」 | 多半是设备 uri 失效；脚本已改为每次取最新快照，检查日志里 `设备 uri 已更新` 一行 |
| 日志「DCM 里查不到设备」 | 手机蓝牙未连上车机，`devices` 里没有该设备 |
| `tcpdump` 不在 | 检查 PATH 是否被裁剪；脚本已固定 `PATH=/usr/sbin:/usr/bin:/sbin:/bin` |
