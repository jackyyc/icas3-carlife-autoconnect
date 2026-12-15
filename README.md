# ICAS3 CarLife Auto Connect

[简体中文](#简体中文) | [English](#english)

中国版 ICAS3 S2995（ID.6 X 2022）**无线 CarLife 上车自动连接**。原厂把无线 CarLife 从所有自动路径中剔除，只能在设备列表手动点“连接”；本项目在已取得 AGL root 的前提下，用固件自带的接口代替这一次点击，**不修改任何厂商二进制**。

依赖 [ICAS3 AGL Root](https://github.com/vw-id-headunit-lab/icas3-agl-root) 一类方法提供的 root 访问。

## 简体中文

**2026-11-25 / 11-26：用户实车确认——开机自启后，上车连上热点与蓝牙、手机自动发起 CarLife，车机无需任何操作即自动进入 CarLife 界面。** 实测端到端约 6 秒。

> 本项目不修改 `sdcm`、`carlife` 或任何厂商二进制，不向只读分区写入内容。开机接线只挂在既有入口 `/data/lge/wlan/hook.sh` 上（4 行），**不修改原厂 `wlan_startup.sh`**。迁移背景见 [自启迁移说明](docs/AUTOSTART-MIGRATION.md)。

### 原厂限制是什么

固件在 `sdcm`（设备连接管理器）里用两处独立判断，把「无线 CarLife」从自动路径中剔除：

| 位置 | 指令 | 拦的是 |
|---|---|---|
| `sdcm` `0x3ee3cc` | `b.ne 0x3ee9b0` | 开机 / 上次连接恢复的重连循环 → `"Not supported CLWL on ReonnectLoop"` |
| `sdcm` `0x36b900` | `b.ne 0x36b980` | 手机刚接入热点后的自动拉起 → `"CLWL is not supported auto-launch"` |

判定依据是技术枚举 10 / 12 / 27（`CL.A.WL` / `CL.I.WL` / `CL.UNKNOWN.WL`）。手动点击走的是另一条路径（`DcmReconnectorCarLife::execute`），因此一直可用。CarPlay、AndroidAuto、MirrorLink 以及**有线** CarLife 不受此限制。

完整证据、地址、补丁备选方案见 [深度分析](docs/ANALYSIS.md)。

### 工作原理

```text
手机端 CarLife（可设自动发起）
   │ 连上车机热点 + 蓝牙
   │ 发起时向热点广播 UDP 7999（每 2 秒，连上即停止）
   ▼
车机 tcpdump 侦测该广播  →  判定"手机此刻在发起"
   │
   ▼
rsi-send POST /phoneconnectionmanager/connections     （spi-service ::49531）
   {"device":"/phoneconnectionmanager/devices/<uuid>","type":"connect","serviceType":"baiduCarlife"}
   │
   ▼
DCM 建立 CarLife 会话 → connectionState: connected → 屏幕进入 CarLife
```

- 触发信号选 `UDP 7999` 而不是 Wi-Fi 连接状态：手机的热点与蓝牙可以一直在线，真正变化的是手机端有没有发起。
- 一次发起只发一次请求；连上后广播停止，脚本自动静默，不会反复打扰。
- 设备 `uuid` **跨重启会变**（与 VIWI 规格不符），所以每轮都重新取 `devices` 快照，不能用缓存。

### 部署

见 [部署、验证与回退](docs/DEPLOYMENT.md)。要点：

1. 主脚本放 `/data/lge/carlife-autoconnect.sh`；
2. 自启入口放 `/data/lge/wlan/carlife-boot.sh`（幂等拉起 `systemd-run` 瞬时单元，带 `Restart=always`）；
3. 在既有入口 `/data/lge/wlan/hook.sh` 里插入 4 行调用，位置在**红绿灯块之前**（**先备份**；`wlan_startup.sh` 保持上游原样，不动）；
4. 先 `--once --dry-run -v` 确认能选中设备，再重启验证。

本机 `/` 与 `/etc` 是只读的，所以不用 `/etc/systemd/system/*.service`，改用瞬时单元。

### 验证状态与范围

| 项目 | 记录 |
|---|---|
| root 侧 POST 是否被鉴权拦截 | 未拦截，返回 201（2026-11-25 实测） |
| 端到端是否真的进入 CarLife | 用户实车确认屏幕切换，且出现 `baiduCarlife` 投屏会话 |
| 手机发起 → 自动连接 | 通过，实测端到端约 6 秒 |
| 真机重启后自启 | 通过（2026-11-25 14:14 重启，14:27 自动连接） |
| 手动断开后车机自动重连 | 不会——这是原厂策略，不是本项目缺陷 |
| 多台设备都支持 CarLife | 优先级未定义，未验证 |
| 长时间运行、OTA 后表现 | 未验证；OTA 会覆盖 `wlan_startup.sh`（hook 接线需重插），`hook.sh` 与脚本在 `/data` 一般不受影响 |

失败记录与根因见 [验证记录](docs/VERIFICATION.md)。

### 目录结构

| 路径 | 用途 |
|---|---|
| `src/carlife-autoconnect.sh` | 主脚本：侦测发起、发请求、观察状态、冷却与退避 |
| `src/carlife-boot.sh` | 开机自启入口（幂等拉起瞬时 systemd 单元；由 `hook.sh` 以 root 调用） |
| `docs/AUTOSTART-MIGRATION.md` | 自启从 `wlan_startup.sh` 迁到 `hook.sh` 的背景、diff 与验证 |
| `src/carlife-permission-probe.sh` | 取证探针：读权限、`$accessrights`、试写 |
| `src/carlife-stability-test.sh` | 有界稳定性测试（多轮 disconnect/connect，不常驻） |
| `docs/ANALYSIS.md` | 固件侧深度分析：两处闸门的指令级证据、接口、备选方案与否决理由 |
| `docs/DEPLOYMENT.md` | 部署、验证、回退与排查 |
| `docs/VERIFICATION.md` | 实测时间线、失败根因、未验证范围 |
| `firmware.json` | 固件身份与关键二进制 SHA-256 |

依赖：固件自带的 `/lge/app_ro/bin/rsi-send`、`rsi-subscribe` 与 `/usr/sbin/tcpdump`，无需安装额外组件。

### 许可证

自编脚本与文档采用 MIT。厂商固件、提取的二进制、签名材料、日志、抓包与凭据不随仓库分发。本项目与大众及供应商无隶属或背书关系。

## English

Adds a root-side "press connect for me" for **wireless CarLife** on the Chinese ICAS3 S2995 headunit (VW ID.6 X 2022). The factory firmware deliberately excludes wireless CarLife from every automatic path — it can only be started by tapping "connect" in the device list — and this project performs that same request through the headunit's own service, **without modifying any vendor binary**.

It relies on root access obtained by an approach such as [ICAS3 AGL Root](https://github.com/vw-id-headunit-lab/icas3-agl-root).

**Validated on the vehicle (2026-11-25/26):** with the autostart enabled, entering the car, letting the phone join the hotspot and Bluetooth and letting the phone initiate CarLife is enough — the headunit enters CarLife by itself in about 6 seconds.

The two gates live in `sdcm` (`0x3ee3cc`, `0x36b900`), both keyed on the CarLife-wireless technology enum values 10/12/27; the manual path (`DcmReconnectorCarLife::execute`) is unaffected, which is why tapping connect always worked. CarPlay, AndroidAuto, MirrorLink and **wired** CarLife are not affected.

Trigger design: the phone broadcasts `UDP 7999` while it is initiating and stops once connected, so the headunit watches that broadcast, then issues a single `POST /phoneconnectionmanager/connections` with `serviceType=baiduCarlife` to the local `spi-service` (`::49531`). Device UUIDs change across reboots (contrary to the VIWI spec), so the device URI is re-read from a fresh subscription snapshot every time.

Autostart is attached to the machine's existing entry point `/data/lge/wlan/hook.sh` (4 lines, inserted before the traffic-light block), **without touching the vendor `wlan_startup.sh`**, because `/` and `/etc` are read-only on this image; a transient `systemd-run` unit provides `Restart=always`. See [autostart migration](docs/AUTOSTART-MIGRATION.md), [deployment and rollback](docs/DEPLOYMENT.md), [verification log](docs/VERIFICATION.md) and [firmware analysis](docs/ANALYSIS.md).

Not covered: priority when several devices support CarLife, behaviour over very long uptime, and re-applying the startup line after an OTA. No vendor binaries are distributed. MIT covers authored code only.

## 赞赏支持

如果这个项目对你有帮助，欢迎用微信扫码赞赏。谢谢支持！

<img src="docs/assets/wechat-reward.png" width="420" alt="微信赞赏码">
