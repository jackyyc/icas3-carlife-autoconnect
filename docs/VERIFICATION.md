# 验证记录

所有时间除注明外均为车机本地时间（UTC）。测试车辆：ID.6 X 2022 / ICAS3 中国版 / 车机软件 2995。

## 1. 结论摘要

| 项目 | 结果 |
|---|---|
| root 侧能否代替用户点“连接” | **能**。`POST /phoneconnectionmanager/connections` 返回 201，无鉴权拦截 |
| 端到端是否真的进 CarLife | **是**。用户确认车机屏幕切进 CarLife 界面，且 `smartphoneIntegrationSessions` 出现 `baiduCarlife` 会话 |
| 触发信号 | 手机发起时向车机热点广播 `UDP 7999`（每 2s，11 字节），连上后自动停止 |
| 实测延时 | 4.4 s（首版）→ 6 s（改为每轮重取设备 uri 后） |
| 开机自启 | **已通过真机重启验证**：重启后单元自动起来，手机发起后自动连接 |
| 手动断开后车机是否自动重连 | **不会**（这是原厂策略，不是本项目缺陷） |

## 2. 关键实测时间线

### 2.1 2026-11-25 11:21 首次端到端成功

```text
发现 devices 资源一次性 GET 永远返回空壳 → 必须订阅
Android phone  uri=/phoneconnectionmanager/devices/<旧设备 UUID>-…  含 baiduCarlifeWireless
POST connections {"type":"connect","serviceType":"baiduCarlife"}
→ 201；connectionState: connecting → connected（约 20s，含首次建会话）
→ smartphoneIntegrationSessions: generalInformation.name=baiduCarlife, currentResolution=availresCL, deviceTrusted=true
用户确认屏幕切进 CarLife
```

### 2.2 2026-11-25 13:25 触发信号改为 7999 广播

```text
13:25:00.567  手机首个 7999 广播
13:25:03      检测到手机发起 → 自动连接
13:25:05      connected（端到端 4.4 s）
13:25:13      手机未在发起，待命   ← 连上后广播停止
```

### 2.3 2026-11-25 14:14 真机重启 + 14:27 自动连接

```text
14:14:49  carlife-autoconnect.service active（wlan_startup.sh → autoconnect-boot.sh → systemd-run；旧做法，11-30 已迁到 hook.sh）
14:15:36 / 14:16:38 / 14:18:39  三次尝试全部失败（"始终未进入 connecting"）
         原因：脚本沿用了重启前的设备 uri，UUID 已变
14:27:34  设备 uri 已更新 → …/devices/<新设备 UUID>-…
14:27:37  connected（端到端 6 s）
```

## 3. 失败与根因（都已修复）

| 现象 | 根因 | 修复 |
|---|---|---|
| `GET /devices` 永远空 | 设备表是订阅时按客户端推送 | 全部改订阅快照 |
| 脚本跑几轮后卡死 | `kill` 后 `wait` 在 busybox 上挂住 | 改为“后台 + 定时 `kill -9`”，不 `wait` |
| 状态永远 `unknown` | `services` 是**整个数组一帧**，解析按行首 `{` 配对失败 | 改为“记住最近一个 `connectionState`，遇 `type=baiduCarlifeWireless` 输出” |
| 选出的 uri 是 `services/<id>` | 每个 service 也有自己的 `uri`，且行尾带逗号 | 只认含 `devices` 的行，去掉 `/ \ " ,` 与空白 |
| 201 却连不上 | 无效 device 也返回 201，随后被静默丢弃 | 成功判据改为状态机 `connected` |
| 开机自启后 `tcpdump` 不在 | `su` 继承的 PATH 缺 `/usr/sbin` | 脚本固定 `PATH` |
| 抓包进程死后脚本“以为还活着” | 子进程变僵尸，`kill -0` 仍成功 | 启动方式改为 reparent 到 init，并显式排除 `Z` 态 |
| 抓包把热点网卡置为混杂模式 | `tcpdump` 默认开 promiscuous | 加 `-p`（实测 `wlap` flags 从 `0x1103` 回到 `0x1003`） |
| 重启后所有尝试失败 | 设备 UUID 跨重启会变（与 VIWI 规格矛盾） | 每轮重新取 `devices` 快照，缓存仅兜底 |

## 4. 未验证 / 未覆盖

- 手机在车机完全启动**之前**就完成发起并停止广播时，车机不会补连（需要手机重新发起）。
- 多台设备同时支持 `baiduCarlifeWireless` 时的优先级未定义（当前环境只有一台）。
- 有线 CarLife、CarPlay、AndroidAuto、MirrorLink 未做回归（本项目不触碰这些路径）。
- 长时间连续运行（数天）与多次 OTA 后的表现未验证。

## 5. 2026-11-26 实机复查：三次评审修复的验证

车机脚本已更新为修复版（`/data/lge/carlife-autoconnect.sh`，sha256 `c5d4c6c3…`，与仓库 `main` 一致），并重启单元加载；`--as` 探针与主脚本均通过 `sh -n`。

| 检查 | 方法 | 结果 |
|---|---|---|
| `--dry-run` 不再影响常驻实例 | 记录 pidfile（`11999`）与 tcpdump 进程后跑 `--once --dry-run` | 单元仍 `active`、pidfile 未变、tcpdump 存活 ✔ |
| 探针第 1 步能拿到设备 | 直接运行探针（不带 `--connect`） | 订阅快照返回 `Android phone`（含 `baiduCarlifeWireless`），判读 `OK` ✔ |
| `$accessrights` 不再误判成功 | 同一轮探针 | 404 → 判读 `NOTFOUND`（修复前是 `OK`）✔ |
| 进程树收口 | 造 `sh -c 'sleep 600 & sleep 600'`（wrapper + 2 子进程），调用 `stop_sub` | 3 → 0，wrapper 一并结束 ✔ |
| 探针无副作用 | 运行后检查 | 无残留 `rsi-subscribe`、单元仍 `active`、抓包存活 ✔ |
| `--as` 阶梯现状 | `--as sint_sec_spiservice` | 本机无 `runuser`，按设计 FATAL，退出码 1 ✔ |

未覆盖：`--as` 的成功路径（本机没有 `runuser`，无法进入）、探针的 `--connect`（真实连接动作，本轮未触发）。

## 6. 2026-11-30 自启迁移到 hook.sh 的验证

背景与 diff 见 [自启迁移说明](AUTOSTART-MIGRATION.md)。`wlan_startup.sh` 已恢复上游原样（402 字节，仅 hook 一行），自启改挂 `/data/lge/wlan/hook.sh` 的 4 行（位于红绿灯块之前）。

| 检查 | 结果 |
|---|---|
| `wlan_startup.sh` 状态 | 第 2 行 hook、第 3 行空；不再包含本项目调用 ✔ |
| `hook.sh` 改动范围 | `diff` 仅新增 4 行，其余四个项目的块未变 ✔ |
| 三个脚本语法 | `bash -n` / `sh -n` 全部通过 ✔ |
| 手动 `sh hook.sh` | 单元 active、1 脚本 + 1 tcpdump ✔ |
| 幂等 | 连跑两次，MainPID 不变、单实例 ✔ |
| `systemctl stop` | **0 秒**、`inactive`、`Result=success`、无残留 ✔（迁移前是 90 秒超时 + `failed`） |
| 故障隔离：业务脚本缺失 | hook 退出码 0，`sshd-persistent` 仍 active，22/4445 端口正常 ✔ |
| **真机重启** | uptime 1 分钟后单元 `active`，`ActiveEnterTimestamp` 即开机时刻，tcpdump 在跑，sshd 正常 ✔ |

迁移过程中修掉的两个脚本缺陷（详见迁移文档 §3）：收到 TERM 只清理不退出（导致 stop 挂 90 秒、单元 failed）；`systemd-run` 不能复用同名瞬时单元（导致曾 stop 过就起不来）。
