# 部署、验证与回退

目标车辆：上汽大众 ID.6 X（2022），ICAS3 中国版，车机软件 2995。已在实车验证；其它车型/版本不要直接套用。

本项目的开机自启挂在本机既有的 `/data/lge/wlan/hook.sh` 上，**不修改原厂 `wlan_startup.sh` 的接线**（它只保留上游文档要求的那一行 hook 调用）。迁移背景与对比见 [自启迁移说明](AUTOSTART-MIGRATION.md)。

## 0. 部署前提

```sh
mount | grep -E ' / | /data | /lge/app_rw '
# 期望: / 为 ro；/data 与 /lge/app_rw 为 rw
```

- `/` 与 `/etc` 只读，无法放 systemd 单元；`/data` 是持久可写分区。
- 车机已按上游文档把 `/data/lge/wlan/hook.sh` 接到开机流程：

```sh
head -3 /lge/app_rw/wlan/wlan_startup.sh
# 1 #!/bin/bash
# 2 /data/lge/wlan/hook.sh >/dev/null 2>&1 &
# 3 （空）
```

## 1. 安装主脚本

```sh
scp src/carlife-autoconnect.sh root@<车机>:/data/lge/carlife-autoconnect.sh
ssh root@<车机> 'chmod +x /data/lge/carlife-autoconnect.sh && sh -n /data/lge/carlife-autoconnect.sh'
```

先单跑一次只看不动：

```sh
ssh root@<车机> '/data/lge/carlife-autoconnect.sh --once --dry-run -v'
```

日志出现 `检测到手机发起` 说明触发与设备识别都正常。

## 2. 安装自启入口

```sh
scp src/carlife-boot.sh root@<车机>:/data/lge/wlan/carlife-boot.sh
ssh root@<车机> 'chmod +x /data/lge/wlan/carlife-boot.sh && sh -n /data/lge/wlan/carlife-boot.sh'
```

它的职责只有一件：幂等地把 `carlife-autoconnect.service` 拉起来。

- 单元已 active → 直接退出；
- 单元存在但处于 failed/inactive（例如曾手工 stop）→ `reset-failed` 后 `start`；
- 单元不存在 → `systemd-run --no-block` 新建。

## 3. 集成到 hook.sh（唯一一处固件侧改动）

`hook.sh` 由 `wlan_startup.sh` 第 2 行以非 root 调用，内部再 `su root`；四个既有项目都挂在这里。把本项目插在**红绿灯（`ID6X_TRAFFIC_V1_AUTOSTART`）块之前**：

```sh
H=/data/lge/wlan/hook.sh
mkdir -p /data/lge/backup
cp -a "$H" "/data/lge/backup/hook.sh.before-carlife-$(date +%Y%m%d-%H%M%S)"

grep -q 'carlife-boot.sh' "$H" && { echo '已有 CarLife 接线，请先检查'; exit 1; }
N=$(grep -n 'BEGIN ID6X_TRAFFIC_V1_AUTOSTART' "$H" | cut -d: -f1)
case "$N" in ''|*[!0-9]*) echo '红绿灯块未找到或不唯一，停止'; exit 1;; esac
{ head -n $((N-1)) "$H"
  printf '%s\n' \
    '# CarLife 自动连接：开机自恢复（幂等；失败由 systemd Restart 每 10s 重试）' \
    'if [ -x /data/lge/wlan/carlife-boot.sh ]; then' \
    '  /bin/sh /data/lge/wlan/carlife-boot.sh </dev/null >/dev/null 2>&1 &' \
    'fi'
  tail -n +$N "$H"
} > /tmp/hook.new

sh -n /tmp/hook.new || { echo "语法检查失败，停止"; exit 1; }
diff "$H" /tmp/hook.new   # 检查输出；diff 有差异时返回 1 属正常
```

确认差异**只有上面 4 行**后，再执行：

```sh
cp /tmp/hook.new "$H"
```

注意事项：

- `hook.sh` 的 `su root -c '...'` 是**单引号字符串**，插入内容里不能出现单引号。
- `head`/`tail` **必须带文件名参数**，否则它们会读标准输入，把调用脚本本身吃掉。
- 插入后 `diff` 只能显示新增的 4 行，其余块一行不动。

## 4. 不重启先验证

```sh
# 1) 语法
ssh root@<车机> 'bash -n /lge/app_rw/wlan/wlan_startup.sh; sh -n /data/lge/wlan/hook.sh; sh -n /data/lge/wlan/carlife-boot.sh'

# 2) 手动跑一次 hook（模拟开机）
ssh root@<车机> 'sh /data/lge/wlan/hook.sh; sleep 6; systemctl is-active carlife-autoconnect'

# 3) 幂等：再跑一次，MainPID 不应变化
ssh root@<车机> 'sh /data/lge/wlan/hook.sh; sleep 4; systemctl show -p MainPID --value carlife-autoconnect'

# 4) 停止必须干净（0 秒、inactive、无残留）
ssh root@<车机> 'time systemctl stop carlife-autoconnect; systemctl is-active carlife-autoconnect'

```

期望：4) 是 `0s` + `inactive`（不是 `failed`）。故障隔离测试涉及停服务和移动脚本，应仅在可回退的测试环境中单独执行。

## 5. 真机重启验证

**需要用户明确同意后执行**（重启会打断车机使用）。

```sh
ssh root@<车机> 'sync; systemctl reboot'
# 回来后：
ssh root@<车机> 'uptime; systemctl is-active carlife-autoconnect; \
  systemctl show -p MainPID -p ActiveEnterTimestamp --value carlife-autoconnect; \
  ps -ef | grep -E "[c]arlife-autoconnect.sh|[t]cpdump -i wlap"'
```

上车、手机连热点并自动发起后，`/data/lge/carlife-autoconnect.log` 应出现 `检测到手机发起，自动连接` → `已 connected`。

## 6. 回退

恢复整个 `hook.sh` 备份前，先比较当前文件与备份；如果安装后其他项目有更新，应只移除本项目的 4 行，避免覆盖其他项目的改动。

```sh
# 1) 恢复 hook.sh（用插入前的备份）
cp /data/lge/backup/hook.sh.before-carlife-<时间戳> /data/lge/wlan/hook.sh

# 2) 停掉瞬时单元
systemctl stop carlife-autoconnect

# 3) 可选：删除脚本与运行态
rm -f /data/lge/carlife-autoconnect.sh /data/lge/wlan/carlife-boot.sh
rm -f /data/lge/carlife-autoconnect.state /tmp/carlife-7999.log /tmp/carlife-tcpdump.pid
```

`wlan_startup.sh` **不需要回退**：本项目从未改动它（旧方案曾加过一行，已于 2026-11-30 移除）。

## 7. 排查

| 现象 | 先看什么 |
|---|---|
| 重启后单元没起来 | `grep -n carlife-boot /data/lge/wlan/hook.sh`；`head -3 /lge/app_rw/wlan/wlan_startup.sh` |
| 单元起不来且报 unit 已存在 | 瞬时单元不能重复 `systemd-run` 创建；`carlife-boot.sh` 已处理（reset-failed → start 或新建） |
| `systemctl stop` 卡 90 秒、单元变 failed | 脚本收到 TERM 未退出。当前实现是“清理后自杀于 TERM”，stop 应在 0 秒内完成 |
| 单元 active 但车机没反应 | `/data/lge/carlife-autoconnect.log` 尾部；`/tmp/carlife-7999.log` 是否在增长 |
| 日志「手机未在发起」 | 手机端 CarLife 不在搜索状态，重新打开 CarLife |
| 日志「始终未进入 connecting」 | 多半是设备 uri 变更；看日志里 `设备 uri 已更新` 一行 |
| 日志「DCM 里查不到设备」 | 手机蓝牙未连上车机，`devices` 里没有该设备 |
| `tcpdump` 不在 | PATH 是否被裁剪；脚本已固定 `PATH=/usr/sbin:/usr/bin:/sbin:/bin` |
