# 无线 CarLife 自动连接：可行路径分析

日期：2026-11-25　　目标固件：`iCASE3_CN_3G8919360FN_S2995`（ICAS3 / ID.6 X 2022）　　分析方式：只读静态分析，未在实车运行

证据分级：**(S)** 静态可证（字节码/机器码/配置文件/签名清单）；**(H)** 合理推断，需实车单变量验证；**(U)** 未证实，明确列为待验证。

本轮把"代码层面的限制"从 1 处扩展到 **2 条自动路径的 2 个独立闸门**，并找到一条**完全不需要改固件**的可行途径（固件自带 `rsi-send` + spi-service 的 VIWI 接口）。三份详细底稿见 §8。

---

## 0. 直接结论

1. **限制确实存在，而且是"设计如此"，不是 bug**：车机把"无线 CarLife"（内部技术枚举 `CL.A.WL` / `CL.I.WL` / `CL.UNKNOWN.WL` = 10 / 12 / 27）从**所有自动路径**里显式剔除，只保留手动点击一条路。所以"手机连上车机热点后会自己连"在这版固件里是被主动禁掉的。(S)
2. **手动点"连接"走的是完全不同的代码路径**（`DcmReconnectorCarLife::execute`），不受这条闸门影响 —— 这就是为什么点一下就能连。(S)
3. **拿到 AGL root 后有三条可行途径**，按推荐顺序：

| 途径 | 改动面 | 是否等价于"用户点连接" | OTA 存活 | 主要风险 | 建议 |
|---|---|---|---|---|---|
| **A. 外部触发**：用固件自带 `rsi-send`（或 `curl`）向 spi-service 的 `phoneconnectionmanager` 发 `connect` | 零（只加脚本/服务） | 是，完全等价 | 会丢（升级后重装脚本即可，不涉及固件） | POST 是否需要注册客户端待实测 (U) | **先做这个** |
| **B. 打 2 个 4 字节补丁**：让 CLWL 走通用自动路径 | 改 `/lge/app_rw/.../sdcm` | 否，走真正的自动重连/自动拉起 | 可能被软件更新覆盖 | 分区可写性、Smack 标签、`FailureAction=reboot-immediate`、下游仍有闸门 | A 验证通过后再考虑 |
| **C. LD_PRELOAD 拦截** | — | — | — | **技术上不可行**（调用在链接期固化为相对跳转，不经 PLT）(S) | 放弃 |
| **D. 改配置文件放开限制** | — | — | — | **不存在这样的配置项**（sdcm/libdcm 无任何 JSON/INI/XML/CFG 解析，闸门是立即数比较）(S) | 放弃 |

4. **顺带纠正一个常见误解**：自动连接的分界线**不是** "CarPlay vs 其它"，而是 **"无线 CarLife vs 其它"**。CarPlay、AndroidAuto、MirrorLink、**有线 CarLife** 都能通过这道闸门。(S)

---

## 0.1 实机验证结果（2026-11-25，root@euto-v9 实测）

车机可 SSH（root@10.173.189.1，Samsung Embedded Linux 2.6.1 / kernel 4.14.137 / aarch64），以下为实测而非推断。

### 0.1.1 硬门槛：**通过**

```text
# /lge/app_ro/bin/rsi-send post /phoneconnectionmanager/connections '{...}' --pretty
status:201
Location:/phoneconnectionmanager/connections/8975251e-...
{"status":"ok"}
```

root（uid 0）直接 POST **返回 201 Created**，没有任何 403/401。`$accessrights` 保留资源在该服务上返回 404（未暴露），所以只能直接试写 —— 结论是**授权层不拦 root，方案 A 可行**。

### 0.1.2 但 201 不等于"连上了"（重要修正）

用不存在的 device uri、甚至 `{"foo":"bar"}` 去 POST，**同样返回 201**，随后该 connection 元素被 DCM 业务层拒绝并自动移除，`connectionNotifications` 也不留记录。

> **结论：不能用 HTTP 状态码判断连接是否成功。** 发完请求必须在 `/phoneconnectionmanager/services`（`connectionState` 变为 `connecting`/`connected`）或 `/connections` 上观察，才算验证。已据此改掉脚本里的成功判据。
> 好消息：无效请求不会残留状态，两次试探之后 `connections` 仍然为空，不影响真实连接。

### 0.1.3 环境实测

| 项 | 实测值 |
|---|---|
| 监听 | `spi-service` 在 `::49531`（**不是仅 loopback**）与 `::49533`；注册表 `::1:80`；`wlanmgr` `::49532` |
| `/lge/app_rw` | `/dev/sda48 … ext4 (rw,noatime,lazytime,data=ordered)` —— **可写**，方案 B 物理可行 |
| wlanmgr 变体 | `/lge/app_rw/wlan/infi/wlanmgr`（**Infineon** 版），btapp 同为 `bt/infi/btapp` |
| 热点 | `wlap` 是桥；`wlap2` = 2.4G AP、`wlap5` = 5G AP，SSID `<车机热点>` / `<车机热点 5 GHz>`，type AP —— **车机 = AP**，本条从 (H) 升为 (S) |
| DHCP | `udp/67` 由 `dhcpd` 提供，配置 `/data/lge/wlan/dhcpd.conf`，子网 **10.173.189.0/24**，池 .10–.100，租期 259200s |
| 租约文件 | **`/var/lib/dhcp/dhcpd.leases`**（root 可读），实测有 2 条 active 租约，含 `client-hostname` 与 `hardware ethernet` |
| `/wifi/clients` | 明明有 active 租约，该资源**返回空** —— 本版本不反映 AP 客户端，**不能当触发源** |
| 手机在线情况 | `Android phone` / `<设备 MAC 已隐藏>` / `vendor-class-identifier "android-dhcp-17"` **确在热点上**，但 `devices`、`services`、`deviceLists` 三个资源全空 —— DCM 尚未识别它（手机端 CarLife 未广播） |

### 0.1.4 由实测得出的触发源排序（修正 §3.3）

1. **轮询/监听 `/var/lib/dhcp/dhcpd.leases`** —— 最可靠，车机自己（`CarLifeUDPMonitor::getDeviceInfoFromDhcpd`）就是这么找手机的；`client-hostname` 还能直接区分 Android/iOS 与设备名。
2. `rsi-subscribe /phoneconnectionmanager/services` —— 语义最准（`baiduCarlifeWireless` + `disconnected`），但需要手机端已经在广播。
3. ~~`/wifi/clients`~~ —— **实测为空，不可用**。

### 0.1.5 还差最后一步（需要你配合）

手机开着 CarLife/Car+ 并在热点上时，DCM 才会把设备放进 `devices`。当前它是空的，所以**无法**验证"有真实设备时 POST 能否真的拉起 CarLife"。请把手机端 CarLife 打开、连上热点后告诉我，我再跑一次 `GET devices` → `POST connect` → 观察 `services`。

---

## 0.2 第二轮实测：手机开了 CarLife，但车机不应答（2026-11-25 11:14）

手机打开 CarLife 后重新实测，得到一个**新的关键事实**，它改变了"只差一步"的判断。

### 0.2.1 实测现象

| 观察 | 结果 |
|---|---|
| 手机是否在热点上 | 是。`ip neigh` = REACHABLE，`ping 10.173.189.10` 收包正常（24–35 ms） |
| 手机是否在发 CarLife 发现 | **是**。12 秒抓到 6 个包，每 2 秒一次：`10.173.189.10.xxxxx > 10.173.189.255.7999 UDP length 11` |
| 车机是否回应 | **完全不应答**。双向抓 `udp port 7999`，只有手机的 6 个包，0 个回应 |
| 车机是否有 7999 监听 | **没有**。`netstat -lnup` 里无 7999；`carlife` 进程（pid 3426）不持有该 UDP socket |
| DCM 侧状态 | `devices` / `services` / `deviceLists` / `connections` / `properties` **全部为空** |
| `dcm.known_devices` | 手机接入那一刻（11:13:47）被改写，说明 DCM 知道"它来了"，但没把它变成可连接设备 |

### 0.2.2 结论：缺的前置条件是蓝牙，不是 Wi-Fi

`7999` 是 Baidu CarLife 的发现端口。手机已经在按协议喊话，**车机这一侧没有接话的 socket**。结合固件结构：

```text
蓝牙（btapp）识别手机 → DCM 建设备条目 → 用户点连接 / 或自动路径
   → DCM 让 carlife 起会话 → carlife 绑定 UDP 7999 → 才回应手机的发现广播
```

也就是说 **`carlife` 的发现监听是"按会话创建"的，不是常驻的**（(H)：由"无 7999 监听 + 手机广播无应答 + 手动点击可用"三者共同支持）。因此：

- 纯 Wi-Fi 侧再怎么弄，手机都不会被 DCM 看见；
- **必须先有蓝牙连接**，才有 `devices` 条目，方案 A 的 POST 才有对象；
- 这也解释了为什么原厂要把自动连接锁死：自动路径的入口本来就依赖蓝牙识别。

> 这条对最终方案有直接影响：**自动连接脚本必须在"手机蓝牙已连车机"之后才有意义**。如果目标是"上车就自动连"，蓝牙也必须自动回连——那是 DCM 的另一条路径（`DcmCMC_BT` / `isTechnologyCLWL` 的蓝牙分支不受本报告两处闸门影响，需单独验证）。

### 0.2.3 下一步（需要你在车上做两步）

1. **手机蓝牙打开并连上车机**（在车机的蓝牙/电话界面能看到这台 Android 手机 已连接）；
2. **车机上打开 App-Connect / 移动设备列表页面**（让 HMI 发起发现），CarLife 保持打开。

然后我立刻重跑 `GET devices` → `POST connect` → 观察 `services` 是否 `connecting → connected`、屏幕是否切到 CarLife。

---

## 0.3 第三轮：**端到端连通成功**（2026-11-25 11:21，root 侧脚本发起）

### 0.3.1 结论

**用户点"连接"这件事，已经可以用 root 侧一条命令完全替代，且实测把 CarLife 投屏会话拉起来了。**

```text
# 1) 设备（订阅快照里拿到，见 0.3.2）
Android phone
  uri:      /phoneconnectionmanager/devices/<重启前设备 UUID>
  services: a2dp, messaging, hfp, addressbook, **baiduCarlifeWireless**
  foregroundPhone: true

# 2) POST
rsi-send post /phoneconnectionmanager/connections \
  '{"device":"/phoneconnectionmanager/devices/<旧设备 UUID>-...","type":"connect","serviceType":"baiduCarlife"}'
→ status:201  Location:/phoneconnectionmanager/connections/248d583f-...

# 3) 状态机（订阅 /services 观察）
connectionState: connecting  →  **connected**   (约 20 秒内)
lastConnected:   false       →  true

# 4) 投屏会话（订阅 /smartphoneintegration/smartphoneIntegrationSessions）
generalInformation.name = "baiduCarlife"
currentResolution       = availresCL
deviceTrusted           = true
deviceLocked            = false
```

### 0.3.2 **重要修正：一次性 GET 读不到列表，必须订阅**

这是本轮最关键的发现，也推翻了我前两轮的一个假设：

| 操作 | 结果 |
|---|---|
| `GET /phoneconnectionmanager/devices` | **永远只返回空壳**（资源自身的 id/name/uri），即使车机上确实有 3 台设备 |
| `GET /connections` / `/services` | 同样只返回空壳 |
| `rsi-subscribe /phoneconnectionmanager/devices --autoSubscribe` | **订阅建立的瞬间，服务端把当前元素全部推下来** |

原因与 sdcm 里的 `sendKnownToNewClients_l` / `DcmKnownDeviceList` 一致：**设备表是"按客户端在注册/订阅时推送"的，不是 GET 出来的快照。** 所以任何自动化都必须用 `rsi-subscribe` 取快照（短订阅 2–3 秒即可），不能用 GET。

同理，之前"`GET connections` 为空 ⇒ 没有残留"的判断也是错的：我早先两条探测性 POST 留下的 pending 元素一直占着**唯一的连接位**，把真实请求挡掉了；用 `POST {"type":"abort"}` 清掉后才连上。

### 0.3.3 时序陷阱（实测）

断开后**立刻**重连，会出现 `connecting` 两秒又退回 `disconnected` —— 手机端还没回到可接受状态。隔一段时间再发就正常。所以自动重连必须有冷却与退避，不能一失败就狂重试。

### 0.3.4 脚本已重写并在实机验证

`carlife-autoconnect.sh` 已按上述事实重写（**订阅快照 + 状态机判据**），部署在车机 `/data/lge/`，实测：

```text
# 已连接时
2026-11-25 11:28:13 CarLife 状态已是 connected，跳过

# 未连接时（真实执行）
2026-11-25 11:25:47 选中设备 uri=/phoneconnectionmanager/devices/<旧设备 UUID>-...
2026-11-25 11:25:47 发起连接: {...}
2026-11-25 11:25:48 status:201
2026-11-25 11:25:52   t+2s state=connecting
```

**用户已确认车机屏幕真的切进了 CarLife 界面** —— 端到端链路（root 命令 → DCM → CarLife 会话 → 屏幕）闭环成立。

### 0.3.5 当前状态与"不自动连接"的现状

会话结束后车机停在：

```text
connectionState       : disconnected
lastConnected         : true
temporaryNotAvailable : false      ← 即"待连接"，可以立刻手动点连接
```

也就是说：**车机确实不会自己连**，与 §2 的两处闸门一致。

**sdcm 的日志取不到**：`/var/volatile/log/messages`（syslog）里没有 sdcm 的任何记录；sdcm 只写 DLT，而本镜像 `/etc/dlt.conf` 是 `LoggingMode = 0`、`/tmp/dlt.log` 不存在，`dlt-receive -a 127.0.0.1` 抓 15 秒为 0 字节。所以**无法在不改配置的前提下拿到 sdcm"拒绝自动重连"的运行时日志**。若需要现场证据，只能临时把 DLT 落盘（改 `LoggingMode`/加接收端，属系统配置变更，需单独授权，且要能回滚）。

### 0.3.6 稳定性测试脚本（未常驻，待授权运行）

`carlife-stability-test.sh`：有界、可中断、退出后不留任何服务或定时器。每轮 `disconnect → settle → connect`，记录从 POST 到 `connected` 的耗时，末尾汇总 PASS/FAIL 与 min/avg/max。已部署到 `/data/lge/` 并通过 `--dry-run` 自检：

```text
设备: /phoneconnectionmanager/devices/<旧设备 UUID>-...
初始状态: disconnected
[dry-run] 将执行 3 轮: disconnect → 等 30s → connect（最长等 45s）
```

默认 3 轮约 4–6 分钟；`--end-disconnected` 可让它收尾在断开状态。**未安装 systemd 单元，未设置任何开机自启。**

---

## 0.4 稳定性测试结果与结论（2026-11-25 12:07，已按用户要求停止）

### 0.4.1 跑出来的数据

| 场景 | 结果 |
|---|---|
| 手机刚接入后的**首次**连接（11:21 手工、11:35 第 1 轮） | **2 秒**到 `connected`，屏幕进入 CarLife |
| 断开后**立刻**重连（11:25 手工） | `connecting` 约 2 秒 → 退回 `disconnected` |
| 断开后 settle 45s 再连（12:07 第 1 轮） | 3 次尝试（间隔 20s、40s，总计约 3 分钟）**全部失败**，始终 `disconnected` |
| 失败期间的状态 | `disconnected` + `temporaryNotAvailable: true`，`connections` 为 0 |

### 0.4.2 结论（13:10–13:15 复测后修正）

> 上一版这里写的"恢复窗口 > 3 分钟"**是错的**，已用下面的对照实验推翻。

| 实验（13:10 之后，手机 CarLife 保持开启） | 结果 |
|---|---|
| 修复版脚本 `--once` 首次连接 | **2 秒**到 `connected` |
| 断开 → 8 秒后立刻重连 | `connecting` 3 秒 → `disconnected`，其后 30 秒仍为 `disconnected` |
| 断开 → **35 秒**后重连 | **成功**，POST 后 3 秒到 `connected` |
| 恢复后状态 | `connected`、`temporaryNotAvailable: false`、`connections` 为 0 |

修正后的结论：

1. **首次连接稳定在秒级**（2–3 秒），端到端到屏幕，这一点反复验证成立。
2. **手动断开后车机同样不会自动重连**（用户实测确认）——这正是那两处闸门的效果，不是我先前猜测的"API 断开才有的窗口"。
3. 事后补发 `connect` 有时会 `connecting→disconnected`，有时秒连；差别在**手机端当时是否刚准备好**（刚连上热点/刚打开 CarLife）。因此触发必须落在"手机刚到"的那一刻，而不是事后补发。
4. 12:07 那轮"3 次全失败"的真正原因是**当时手机端的 CarLife 已经关了**（用户随后离开车辆），与车机策略无关。
5. 这套机制真正的边界不是"重试次数"，而是**触发时机 + 手机端 CarLife 是否在开启状态**；车机侧只能发起，不能代替手机端准备。

### 0.4.3 本轮同时修掉的三个脚本缺陷（都是实机才暴露的）

| # | 缺陷 | 后果 |
|---|---|---|
| 1 | `kill` 后 `wait` 在 busybox 上卡死 | 第 2 轮起脚本挂住，测试没跑完 |
| 2 | 解析按行首 `{`/`}` 配对元素 | `services` 是**整个数组一帧**、元素有缩进 → 永远解析成 `unknown` |
| 3 | 设备 uri 取到了 service 自己的 `uri`，且尾部带逗号 | 选出的 uri 是 service id，POST 必然失败 |

修复要点已写进两个脚本的头部注释：快照用"后台 + 定时 `kill -9`，绝不 `wait`"；状态用"记住最近一个 `connectionState`，遇 `type=baiduCarlifeWireless` 输出"；设备 uri 只认含 `devices` 的行并去掉 `/ \ " ,` 与空白；`connections` 用 `deviceToReplace` 计数。

### 0.4.4 收尾状态

已停止车机上全部测试进程，确认：无残留进程、**未安装任何 systemd 单元**、`connections` 为 0、CarLife 处于 `disconnected`（`temporaryNotAvailable: true`，冷却中）。`/data/lge/` 下只留三个可执行脚本，均未被设为开机启动。

---

## 0.5 目标达成：手机发起即自动连接（2026-11-25 13:25，实测延时 4.4 秒）

### 0.5.1 正确的触发信号（前两轮都选错了）

| 尝试过的信号 | 为什么错 |
|---|---|
| Wi-Fi 到达边沿（MAC 在不在 AP） | 用户实测 **Wi-Fi 和蓝牙一直在线**，变化的是手机端有没有发起 CarLife；而且 ARP 条目长期 `STALE`，`0→1` 边沿根本不出现 |
| 事后补发 `connect` | 手机端 CarLife 关闭时补发会 `connecting→disconnected`，白试 |

**正确信号**：手机端 CarLife 进入搜索/发起状态时会持续向车机热点广播 `UDP 7999`（每 2 秒一个 11 字节包），**连上后立即停止**。所以"最近 10 秒内还看到 7999 广播"就等于"手机此刻在发起"。

用户补充的关键前提：**手机端 CarLife 已设置为自动发起**——手机连上 Wi-Fi 和蓝牙后会自动发起，手动断开后也会由手机重新发起。所以车机侧只需要"听到发起 → 替用户点接受"。

### 0.5.2 实测记录

```text
13:25:00.567  手机第一个 7999 广播（抓包毫秒时间戳）
13:25:02.571  手机第二个 7999 广播
13:25:03      检测到手机发起，自动连接: /phoneconnectionmanager/devices/<旧设备 UUID>-...
13:25:04        t+0s state=connecting
13:25:05        t+2s state=connected
13:25:05      已 connected（t+2s）
13:25:13      手机未在发起（无 7999 广播），待命   ← 连上后广播停止，脚本自动静默
```

**端到端延时：约 4.4 秒**（首个广播 → 屏幕进入 CarLife）。分解：
广播等待下一轮 ≤2s + `services` 快照 0.8s + `connections` 快照 0.8s + 连接建立约 2s。

连上后广播消失，脚本自动回到待命，**不会反复打扰**；手机手动断开后由手机重新发起，车机再次响应——与用户要求一致。

### 0.5.3 实现要点（`carlife-autoconnect.sh`）

- 快路径：每 2 秒只看抓包文件的 mtime（一次 `stat`），手机没发起就立刻返回，不做任何订阅快照；
- 只有确实在发起时才做 0.8 秒快照判状态（实测 0.8s 可拿到两遍完整 dump）；
- 设备 uri 用缓存，避免每轮多花一次快照；`connections` 预检防止残留元素占位；
- `tcpdump -i wlap -n -l "udp port 7999"` 由脚本自管，退出时 `trap` 清理。

---

## 0.6 真机重启验证 + 一个跨重启失效的坑（2026-11-25 14:14–14:27）

### 0.6.1 自启在真机重启后成立

```
14:14   车机重启（uptime 2min 时确认）
14:14:49 carlife-autoconnect.service active（由 wlan_startup.sh → autoconnect-boot.sh → systemd-run 拉起；此为当时旧做法，2026-11-30 已迁到 hook.sh，见 AUTOSTART-MIGRATION.md）
         进程 root 3836 + tcpdump 4632 均在，无 PROMISC
14:27:31 手机首个 7999 广播
14:27:37 state=connected      ← 全自动，无人干预
```

**开机自启 → 手机发起 → 车机自动接受** 这条完整链路已在真机重启后验证通过。

### 0.6.2 坑：设备 UUID 跨重启会变（与规格矛盾）

重启后首次上车时"车机显示手机已准备好但不自动进入"。查日志，三次尝试都是：

```
14:15:36 / 14:16:38 / 14:18:39 检测到手机发起，自动连接: .../devices/<旧设备 UUID>-...
                                → status:201，但"始终未进入 connecting"
```

原因是脚本沿用了**重启前缓存的设备 uri**：

| | uri |
|---|---|
| 重启前（缓存） | `<重启前设备 UUID>` |
| 重启后实际 | `<重启后设备 UUID>` |

VIWI 规格写的是"ID 必须跨重启恒定"，但**实测并未遵守**。对不存在的设备 uri 发 connect，DCM 照样返回 **201**、然后静默忽略——这正是 §0.1.2 那条"201 不代表成功"的又一个实例。

修复：**每次都用最新 `devices` 快照取 uri**，缓存只在快照失败时兜底；uri 变化时打日志。修复后同一动作立刻成功：

```
14:27:34 设备 uri 已更新: <空> -> .../devices/<新设备 UUID>-...
14:27:35 检测到手机发起，自动连接
14:27:37 已 connected（t+2s）
```

端到端延时此时约 **6 秒**（比之前 4.4s 多，因为现在每轮都多做一次 devices 快照——这是用 1.6 秒换掉"跨重启必失败"的代价，值得）。

### 0.6.3 已知限制

- `pick_carlife_device` 取"第一个支持 `baiduCarlifeWireless` 的设备"。多台都支持时的优先级未定义（当前环境只有 Android 手机 支持，iPhone 走 CarPlay，故无影响）。要更稳应按 `foregroundPhone: true` 优先。
- 若手机在车机完全启动前就已完成发起并停止广播，车机不会有动作——需要手机重新发起一次。

---

## 1. CarLife 在这套系统里是怎么被拉起来的

### 1.1 服务矩阵（(S)，来自 systemd 单元与 sSOA 签名清单）

| 组件 | 路径 | 运行账号 | 角色 |
|---|---|---|---|
| `sdcm` | `/lge/app_rw/smartlink/dcmanager/sdcm` | `sint_sec_dcmanager` | 设备连接管理器（DCM）：策略、重连、设备列表、连接仲裁 |
| `spi-service` | `/lge/app_rw/smartlink/spi_service/spi-service` | `sint_sec_spiservice` | 对外提供 **VIWI `phoneconnectionmanager` / `smartphoneintegration`**；即 HMI 看到的那个 API |
| `carlife` | `/lge/app_rw/smartlink/carlife/carlife` | `sint_sec_carlife_display` | CarLife 协议引擎（含 UDP 发现、DHCP 租约读取） |
| `wlanmgr` | `/lge/app_rw/wlan/wlanmgr` | `sint_sec_wlanmgr` | Wi-Fi 管理：**开热点（AP）**、上交凭据给 DCM |
| `dhcpd` | `/usr/sbin/dhcpd -cf /data/lge/wlan/dhcpd.conf` | root | 给接入的手机发 IP（**车机是 DHCP server**） |
| `serviceregistry` | `/lge/app_ro/sai/MIB_ServiceRegistryApp` | `sint_sec_service_registry` | 服务注册表，`http://[::1]:80` |
| HMI | Java/OSGi `de.vw.mib.MIBMain` | — | 界面；是 `VIWI#phoneconnectionmanager` 的注册客户端 |

关键端口（(S)，由 `/lge/app_ro/ssoa/manifests/*.mose` 的 JWS 负载解出，全部 `Security: "None"`）：

| 服务 | 端口 |
|---|---|
| `phoneconnectionmanager`（spi-service） | **49531** |
| `smartphoneintegration` / `SimpleNavigation` | 49533 |
| `wifi`（wlanmgr） | 49532 |
| `gateway`（rsi-gateway） | 50005 |
| `serviceRegistry` | 80 |

### 1.2 数据流

```text
手机 App（CarLife）
   │ 1. 连车机热点（车机 = AP）        ← wlanmgr / wpa_supplicant AP
   │ 2. DHCP 拿地址                    ← dhcpd，租约写 /data/lge/wlan/dhcpd.leases
   ▼
carlife 引擎：CarLifeUDPMonitor 读 dhcpd 租约 + UDP 发现，识别手机
   │ 3. 通过 CarLifeKIPCFromWLAN / CarLifeKIPCFromDCM 上报
   ▼
sdcm（DCM）：把手机放进 discovered/known 设备表 → 通知 spi-service
   ▲                        │
   │ 4. 连接决策（策略/重连）  │
   │                        ▼
   │              spi-service：VIWI phoneconnectionmanager（49531）
   │                        ▲
   │                        │ 5a. 自动路径：被闸门拒绝（见 §2）
   │                        │ 5b. 手动路径：HMI POST connect
   └────────────────────────┘
```

**结论**：真正决定"要不要连"的是 `sdcm`；`spi-service` 只是 HMI 与 `sdcm` 之间的 API 网关。所以从 root 侧"替用户点一下"，打到 `spi-service` 就够了。(S)

---

## 2. 代码层面的限制：确切位置

### 2.1 闸门一 —— 重连循环（开机 / 上次连接恢复）

`DcmReconnectManager::checkAppConnectReconnectionCondition_l`，VA `0x3edfb0`，大小 4576：

```text
0x3ee3c4  bl  0x1df268      ; DcmUtilDevice::isTechnologyCLWL(technology)
0x3ee3c8  tst w0, #0xff
0x3ee3cc  b.ne 0x3ee9b0     ; ← 是无线 CarLife 就跳走（编码 21 2f 00 54）
          ...
0x3eea34  WARN "Not supported CLWL on ReonnectLoop, return false!"
0x3ee9a4  str wzr,[sp,#0x78]   ; 结果槽写 0
0x3ee678  ldrb w0,[sp,#0x78]   ; → 返回 0
```

- `isTechnologyCLWL` 比较的立即数是 `0xa` / `0xc` / `0x1b`，对应枚举 `CL.A.WL`(10) / `CL.I.WL`(12) / `CL.UNKNOWN.WL`(27)。枚举名表在 `0x45b220` 起，实际取值由启动初始化代码 `0x9dd2c`（基址 `0x555030`，步长 `0x20`）恢复。(S)
- 唯一调用点在 `reconnectLoop_l`（`bl` @ `0x3f7430`），由 `executeActionForReconnector_l`（`0x3f9b58`）在 `mAction ∈ {0,1,2}`（`RECACT_START` / `START_BOOT_ON` / `START_LAST_CONNECTED`）时触发。(S)

**上游还有一层前置**：`DcmUtil::checkReconnectStopConditionBase`（`0x1d05c8`）为真时会先打 `"Reconnect is disabled or suspended! Do no more!"` 并直接返回，根本到不了上面这段。也就是说**"自动重连"这个总开关本身必须是开启/未挂起状态**。(S)

### 2.2 闸门二 —— Wi-Fi 发现后的自动拉起（手机刚连上热点那一瞬）

`DcmHandlerWLan::checkWirelessPPInKnown_l`，VA `0x36b430`，大小 2448：

```text
0x36b8f8  bl  0x28e2c8        ; DcmHandler::isTechnologyCLWL
0x36b8fc  tst w0, #0xff
0x36b900  b.ne 0x36b980       ; ← 是无线 CarLife 就跳到旁路（编码 01 04 00 54）
0x36b904  ...                 ; 非 CLWL 继续走正常自动拉起
---
0x36b980  fmov x0, d8
0x36b984  mov  w1, #0x80
0x36b988  movk w1, #1, lsl #16 ; w1 = 0x18000
0x36b98c  bl   0x28e1f8        ; DcmHandler::getSupportedPP(0x18000)
0x36b990  tst  w0, #0xff
0x36b994  b.eq 0x36b904        ; 若该能力查询为真，仍可回到正常路径
0x36ba18  WARN "CLWL is not supported auto-launch"
```

**这一处比闸门一更需要小心**：它不是无条件拒绝，而是给 CLWL 加了一道额外能力查询 `getSupportedPP(0x18000)`；只有该查询失败时才落到 `"CLWL is not supported auto-launch"` 并放弃。所以：

- (S) 这个旁路存在，且只在 CLWL 时进入；
- (H) `getSupportedPP(0x18000)` 对真实手机是否恒为假，本轮**没有证实**。若它本来就会为真，那闸门二其实不拦人，问题只在闸门一。
- 在同一函数与附近还有 `"CLWL is not triggered from wifi"`(`0x477448`)、`"CLWL is not ongoing! Return!"`(`0x477740`) 等分支，说明这条链上还有别的条件，未逐一穷尽。(U)

### 2.3 因此，一个无线 CarLife 手机实际经历的是

| 场景 | 是否自动 | 依据 |
|---|---|---|
| 开机 / 上次连接恢复 | ❌ 静默跳过，只有一条 WARN | 闸门一 (S) |
| 手机刚连上热点 | ❌ 大概率跳过（取决于 0x18000 能力查询） | 闸门二 (S/H) |
| 用户在设备列表点"连接" | ✅ 正常连接 | 走 `DcmReconnectorCarLife::execute`，不经上述两处 (S) |

### 2.4 为什么手动点一下就能连

手动连接经 `ConnectionHandlingController.connectService` → `ConnectionHandlingRSIAccess.requestConnectDevice` → **VIWI POST `phoneconnectionmanager/connections`**（`{"type":"connect","serviceType":"baiduCarlife","device":"<uri>"}`）→ `spi-service` → `sdcm` 的 `DcmReconnectorCarLife::execute`。这条链上没有 `isTechnologyCLWL` 判断。(S)

---

## 3. 方案 A：外部触发（推荐，零改固件）

### 3.1 用哪个接口

固件自带两个命令行客户端，专门用于这个 sSOA/RSI 总线：

```
/lge/app_ro/bin/rsi-send       # 用法见下（文件内 0x8418 处的 usage 文本）
/lge/app_ro/bin/rsi-subscribe  # 订阅，看事件
```

```text
usage: rsi-send [-option_flag [option value]] command path[ payload]
  -i 交互  -v 详细  -t 跟踪  -c gzip|deflate  -h host  -p port
  -a key:value  加 HTTP 头   -n 已注册到 ServiceRegistry 的客户端名
  --debug  --pretty
commands: get | post | put | delete
path:  /service_name/resource_name[/element_id]
```

不经过注册表直连也可以（`Security: "None"`）：

```
curl -s 'http://[::1]:49531/phoneconnectionmanager/devices'
```

### 3.2 请求形状（(S) 来自 VIWI 规格）

`GET /phoneconnectionmanager/devices` → 每个设备有 `uri` / `id` / `bluetoothDeviceAddress` / `wlanMacAddress` / `services[]` / `supportedServicesTypes[]`。

`POST /phoneconnectionmanager/connections`，必填 `device`（`format: uri`，用设备返回的 `uri` 原文）与 `type`：

```json
{ "device": "<devices 里该手机的 uri 原文>",
  "type": "connect",
  "serviceType": "baiduCarlife" }
```

> `connections.serviceType` 的枚举只有 `baiduCarlife`（没有 wireless/wired 变体）；有线/无线由 `sdcm` 按设备能力自决。`baiduCarlifeWired` / `baiduCarlifeWireless` 只出现在**读**侧（`services.type`、`supportedServicesTypes`），用来挑设备和验证结果。(S)

**约束**：`connections` 同时只允许 1 个元素 —— 发之前先 `GET /phoneconnectionmanager/connections` 确认为空，否则请求会被忽略（HMI 侧同样有这个前置判断）。(S)

### 3.3 触发源怎么选

| 触发源 | 时机 | 评价 |
|---|---|---|
| 订阅 `/phoneconnectionmanager/services`，等 `type=="baiduCarlifeWireless" && connectionState=="disconnected"` | **正好是"用户此刻能手动点"的那一瞬**，且自带 device uri | **首选**，最贴语义、无需自己猜设备 |
| 订阅 `/wifi/clients`（`connected`/`macAddress`/`hostName`，`systemTriggeredEvents: ["resource","element"]`） | 最早（802.11 关联即推） | 作**预热**用；热点与上网热点共用，任何乘客手机都会触发，不能直接发动作 |
| `rsi-send get /wifi/clients --pretty` 轮询 | 次早 | 兜底 |
| `iw dev wlapX station dump` / `wpa_cli all_sta` / `/data/lge/wlan/dhcpd.leases` | 关联/租约 | 仅作诊断，不要作为唯一触发 |

建议：**订阅 `services` 为主，`wifi/clients` 做预热**；同一 MAC 10 s 去重，动作前确认 `accessPointManagers.state == "on"` 且 `connections` 为空；失败按 5/10/20 s 重试 3 次；用户主动断开后静默 5 min（订阅 `/phoneconnectionmanager/connectionNotifications`）。

### 3.4 落地脚本

同目录两个文件：

- `carlife-autoconnect.sh` —— 轮询 `/phoneconnectionmanager`，在"设备在列 + 无会话"时发 `connect`；带冷却、重试、dry-run。**默认不发请求，先 `--once --dry-run` 确认它选中了哪台设备**。
- `carlife-autoconnect.service` —— 让脚本开机自启、崩溃自拉起。

安装（脚本和日志都放 `/data`，可写、不掉电丢失、不随软件更新被覆盖）：

```sh
mkdir -p /data/lge
cp carlife-autoconnect.sh /data/lge/ && chmod +x /data/lge/carlife-autoconnect.sh
cp carlife-autoconnect.service /etc/systemd/system/
systemctl daemon-reload
# 1) 先只看不动
/data/lge/carlife-autoconnect.sh --once --dry-run
# 2) 确认无误后单次真实执行
/data/lge/carlife-autoconnect.sh --once
# 3) 满意再常驻
systemctl enable --now carlife-autoconnect.service
journalctl -u carlife-autoconnect -f
```

**已知不足**：模板没有实现"用户主动断开后静默一段时间"，需要订阅 `/phoneconnectionmanager/connectionNotifications` 再判断；否则用户手动断开后会被立刻重新连上。若在意这一点，先在 `--once` 模式下手动验证，再补这段逻辑。

### 3.5 失败判读

| 现象 | 含义 |
|---|---|
| `RsiForbiddenException` / HTTP 403 | 权限层拦了：POST 需要注册客户端 → 改用 `-n <已注册客户端名>`，或退到方案 B |
| `Unable to resolve the service` | 没走对注册表 → 显式 `-h 127.0.0.1 -p 49531` |
| `errorInvalidDeviceID` | `device` 传的不是 `uri`（或已被移除）→ 重新 GET devices |
| `errorServiceNotSupported` | 该设备的 `supportedServicesTypes` 里没有 CarLife |
| 请求成功但无反应 | 看 `journalctl -u spi-service -f` 与 DLT 的 `[SPI][Kipc][Appc] SendConnection` |

### 3.6 唯一硬门槛：POST 的客户端鉴权（机制已查清，结论待实测）

**(U) 未注册的 root 客户端能否 POST？** 这是方案 A 唯一的硬门槛。本轮把机制挖到了可以"一条命令判定"的程度：

| 事实 | 依据 |
|---|---|
| `permission` 服务**与本题无关** | `/lge/app_ro/permission/schema.json` 里只有 Android 应用的位置/麦克风/相机/移动数据权限，不涉及 sSOA 客户端 |
| `phoneconnectionmanager` 在签名清单里声明 `Security: "None"` | `extra\...spi_service.sSOA.MEB.dev.mose` 的 JWS 负载 |
| 但 RSI 确实有完整鉴权层 | `librsi.so.0.1` 含 `403:HTTP_FORBIDDEN`、`401:HTTP_UNAUTHORIZED`、`RsiForbiddenException`、`RsiUnAuthorizedException`、`Insufficient Access right. %s:%s`、`sendForbidden` |
| 客户端身份来自**连接的 UID**，不是自报的名字 | `SAI::Security::RsiNetInfo::getOSUserName(uint)`、`RsiNetInfo::updateUsernameMap(map<uint,string>)`、`RsiNetInfo::NS_IDX_UID`、日志 `UID (%u) was identified` |
| "车内/车外"两条鉴权路径 | `RsiService::onReadVehicleInternalAccessRights(JSON)` vs `onReadVehicleExternalAccessRights(JSON, RsiClientInformation)`；`RsiSecurity::isVehicleInternalInterface(iface)`。loopback 大概率算车内 |
| 有保留资源可以直接问"我能干什么" | `RsiRequest::RESERVED_ACCESSRIGHTS` = `$accessrights`，即 `GET /phoneconnectionmanager/$accessrights` |
| root 与各服务各自有 uid→别名 | `/lge/app_ro/ssoa/configs/static_alias_collection.cnf`：`(,978,100) spi_service.0108`、`(,980,100) wlanmgr.0108`、`(,943,100) http_gateway.0108`、`(,0,0) 0_0.0108`、`= default_unknown.0108`（JVM 那行是注释掉的，说明它本来没配 uid/gid） |

**由此得出的判定阶梯**（同目录 `carlife-permission-probe.sh` 已把这三步串成一条命令）：

| 步 | 命令 | 说明 |
|---|---|---|
| 1 | `rsi-send get /phoneconnectionmanager/devices --pretty` | 证明寻址与读权限没问题（预期必过） |
| 2 | `rsi-send get '/phoneconnectionmanager/$accessrights' --pretty` | **直接问服务端"我这个 uid 能做什么"** —— 比盲试 POST 信息量大得多 |
| 3 | `rsi-send post /phoneconnectionmanager/connections '{...}'` | 真正的答案 |

失败后的备选阶梯（按代价从小到大，**都不需要改 sdcm**）：

1. `-n` 指定已注册别名（如 `-n spi_service`）—— 若服务端只校验 header；
2. 以已注册 uid 的身份运行，使 uid→别名成立：
   `runuser -u sint_sec_spiservice -- /lge/app_ro/bin/rsi-send -n spi_service post ...`
   （`static_alias_collection.cnf` 里 `spi_service` = uid 978，`http_gateway` = 943，都是普通服务账号，跑一个 HTTP 客户端没有副作用）
3. 若仍 403，说明该资源对这三个 uid 之外的客户端一律只读 → 只能回到方案 B（改 sdcm）或改成"由已有客户端代发"（例如让 `rsi_gateway`/`http_gateway` 的接口转发，属未验证的额外工作量）。

> 注意：`-n` 只是 HTTP 头的 `user_name`；如果服务端就是靠 UID 判定，光加 `-n` 不会生效 —— 这也正是第 2 条要连 uid 一起换的原因。

---

## 4. 方案 B：两个 4 字节补丁（真自动，但有代价）

### 4.1 补丁表

两处都满足 `VA == 文件偏移`（第一个 `PT_LOAD` 的 vaddr/offset 均为 0，已断言）。

| # | 位置 | 原字节 | 补丁 | 作用 |
|---|---|---|---|---|
| P1 | `0x3ee3cc` | `21 2f 00 54`（`b.ne 0x3ee9b0`） | `1f 20 03 d5`（`nop`） | CLWL 不再短路，继续走通用检查；若通过则由 `reconnectLoop_l` → `startReconnectAppConnect_l` → `DcmReconnectorCarLife` 无线分支接管 |
| P2 | `0x36b900` | `01 04 00 54`（`b.ne 0x36b980`） | `1f 20 03 d5`（`nop`） | 手机刚连上热点时，CLWL 直接走正常自动拉起，不再依赖 `getSupportedPP(0x18000)` |

- 影响面仅为 CLWL 三个枚举值；CarPlay / AA / MirrorLink / 有线 CarLife 的判定路径不变（它们本来就不命中这两个分支）。(S)
- 只打 P1 就能覆盖"开机/上次连接恢复"；只打 P2 覆盖"连上热点即拉起"。**要"手机一上车就连"，两个都要**。
- P1 补丁后整文件 sha256：`67f4414177c760eb0a52283496ef2dab7a37c063d6b74814d465a99730921e8a`（原文件 `38e595a5…`）。

**不推荐的做法**：直接改 `isTechnologyCLWL` 本体让其恒假 —— 该函数有 8 个调用点，且至少 5 处内联副本各自做 `{0xa,0xc,0x1b}` 比较，既波及面大又改不干净。(S)

### 4.2 应用与回滚

```sh
# 车机上（建议先在 /data 做副本并校验）
cp -a /lge/app_rw/smartlink/dcmanager/sdcm /data/lge/sdcm.orig
# 打补丁（两处各 4 字节）
python3 - <<'EOF'
p='/lge/app_rw/smartlink/dcmanager/sdcm'
d=bytearray(open(p,'rb').read())
for off in (0x3ee3cc, 0x36b900):
    assert d[off:off+4] in (b'\x21\x2f\x00\x54', b'\x01\x04\x00\x54'), hex(off)
    d[off:off+4] = bytes.fromhex('1f2003d5')
open(p,'wb').write(d)
EOF
sync; systemctl restart sdcm.service
# 回滚
cp -a /data/lge/sdcm.orig /lge/app_rw/smartlink/dcmanager/sdcm && systemctl restart sdcm.service
```

### 4.3 前提与风险（务必先读）

1. **分区可写性 (U)**：`/etc/fstab` 里 `/lge/app_rw` 那一行是**注释掉的**，挂载由更早的启动阶段完成，因此看不到实际挂载选项；历史上写的是 `defaults`（可读写）且未见 dm-verity 配置。上车先 `mount | grep app_rw` 确认不是 `ro`。
2. **(S) `sdcm.service` 带 `FailureAction=reboot-immediate`** —— 补丁一旦让它崩溃，表现是**车机反复重启**。必须准备好串口/ADB 或可回滚的路径再动手。
3. **(H) Smack 标签**：`/etc/smack/conf/dcmanager.sh` 用 `chsmack -e dcmanager::sub /lge/app_rw/smartlink/dcmanager` 给**目录**设执行标签，`smack-setup.service` 每次开机重新执行。所以替换文件后标签通常随目录恢复；但保险起见替换后检查 `attr -Sq -g SMACK64EXEC` 并手工 `chsmack -e dcmanager::sub`。
4. **(S) 无自检**：sdcm 没有自身哈希/签名校验（`VerifyCMac` 是 SPI 报文 CMAC），不会因为改了文件而拒绝启动。
5. **(H) 下游可能仍有闸门**：条件函数第 9 步 `isTechnologyAvailable_l` 会判断"本技术或其配对技术是否处于期望会话状态"。若对"当前离线"的设备返回 false，P1 之后会停在 `"isTechnologyAvailable_l() false. return ~"` —— **这是补丁后第一个要看的日志**。
6. **OTA**：软件更新会覆盖 `/lge/app_rw`，补丁需重打；方案 A 的脚本不受影响。

---

## 5. 方案 C / D：为什么否决

| 方案 | 否决依据 |
|---|---|
| **C. LD_PRELOAD 拦截** `isTechnologyCLWL` | 符号虽在 `.dynsym` 且 `GLOBAL/DEFAULT`，但 sdcm 内部 8/8 调用点都是 PC 相对 `bl`/`b` 直接跳转（例 `0x3ee3c4 a9c3f797 bl #0x1df268`），`.rela.plt`/`.rela.dyn` 无相关重定位，也没有取过函数地址；且 `DT_BIND_NOW` + 全 RELRO。动态链接器不参与，预加载同名符号不会被命中。(S) |
| **D. 配置文件放开** | sdcm 与 libdcm 都没有 JSON/INI/XML/CFG 解析，没有 `sqlite3_*`/`getenv` 相关导入；CLWL 分支就是一条立即数条件跳转。`/data/lge/dcm/` 下只有 `dcm.known_devices`、`dcm.discovered_devices(_meta)`、`dcm.version`、`dcm.semaphore`、`sdcm_known_devices.db`（非 SQLite），都是设备列表持久化，不含任何"允许无线 CarLife 自动连接"的开关。(S) |

---

## 6. 上实车前必须先做的只读取证（按顺序）

全部只读，不改任何东西。做完这 6 步，方案 A 的不确定性基本清零。

> 第 0、1、2、3 步已封装成 `carlife-permission-probe.sh`（默认只跑 0–2，无副作用；加 `--connect` 才真正 POST）。它会把"读 / `$accessrights` / 写"三个结果汇总成 PASS、DENIED、ADDR、BIZ 四种结论之一，并在 DENIED 时打印下一级要跑的命令。

| # | 车机上执行 | 期望 / 判读 |
|---|---|---|
| 1 | `mount \| grep app_rw` | 是否 `rw`；决定方案 B 是否物理可行 |
| 2 | `/lge/app_ro/bin/rsi-send get /phoneconnectionmanager/devices --pretty` | 能列设备 ⇒ 读权限通、路径名对、能看到 `uri` 与 `supportedServicesTypes` |
| 3 | 同上但 `post`：`rsi-send post /phoneconnectionmanager/connections '{"device":"<上面抄的 uri>","type":"connect","serviceType":"baiduCarlife"}'` | 成功/`RsiForbiddenException` ⇒ **决定 A 是否可行** |
| 4 | `rsi-send get /wifi/clients --pretty`（或 `rsi-subscribe /wifi/clients`） | 确认手机接入能被观测到；记下 MAC/主机名出现到可连的时延 |
| 5 | `rsi-subscribe /phoneconnectionmanager/connections` + `/services`，然后**手动点一次连接** | 录下真实报文，作为脚本的模板与校验基线（规格对 POST 只显式列了 `type`/`device`，实际字段以录到的为准） |
| 6 | `lsmod \| grep -E 'bcmdhd\|mlan'`；`ss -ltnp \| grep 49531` | 确认用的是 NXP 还是 Infineon 版 wlanmgr（影响租约文件路径）；确认 49531 的监听地址 |

诊断备用：`/lge/app_rw/wlan/wpa_cli -p /var/run/wpa_supplicant -i wlapX all_sta`（**必须用 LGE 这一份 159888 字节的 `wpa_cli`**，`/usr/sbin/wpa_cli` 是另一个构建）；租约 `/data/lge/wlan/dhcpd.leases`（NXP）或 `/var/lib/dhcp/dhcpd.leases`（Infineon）。

---

## 7. 边界与未证实项

1. **(U) 未注册 root 客户端能否 POST** —— 方案 A 的唯一硬门槛，§6 第 3 步一测即知。
2. **(U) `getSupportedPP(0x18000)` 对真实手机是否为真** —— 决定闸门二是否真的拦人（§2.2）。
3. **(U) `/lge/app_rw` 是否可写、是否受完整性保护** —— 决定方案 B 是否可行；`ivi_hash.img` 的用途本轮未确认，不能据此断言有 dm-verity。
4. **(H) `isTechnologyAvailable_l` 是否成为补丁后的新卡点**（§4.3 第 5 条）。
5. **(U) `devices` 的 `uri` 末段格式**（`Device-` 前缀已证实，后缀未定）—— 用 §6 第 2 步的实测输出为准，不要按规格猜。
6. 本文的静态结论全部来自提取的二进制、配置文件与签名清单，未执行包里任何 ELF/APK；**后续的实车验证结果另见 [`docs/VERIFICATION.md`](VERIFICATION.md)**（含触发信号、延时与失败根因）。

---

## 8. 参考文件索引

本仓库内的对应材料：

- 主脚本与部署方式：[`src/carlife-autoconnect.sh`](../src/carlife-autoconnect.sh)、[`docs/DEPLOYMENT.md`](DEPLOYMENT.md)
- 验证时间线与实测数据：[`docs/VERIFICATION.md`](VERIFICATION.md)
- 固件身份与关键二进制摘要：[`firmware.json`](../firmware.json)
- 取证探针：[`src/carlife-permission-probe.sh`](../src/carlife-permission-probe.sh)、[`src/carlife-stability-test.sh`](../src/carlife-stability-test.sh)

固件侧原始依据（需自行从对应固件包提取，不随仓库分发）：

- `agl-lge_custom` 分区内 `viwi.service.phoneconnectionmanager-0.8.1.json` —— `connections` / `devices` / `services` 资源定义与枚举
- `agl-lge_custom` 内的 sSOA 签名清单 `*spi_service*.mose`、`*wlanmgr*.mose`、`*MIB_ServiceRegistryApp*.mose` —— 端口与 `Security: "None"`（JWS，负载为 base64url JSON）
- `/lge/app_ro/bin/rsi-send`、`rsi-subscribe` —— 命令行用法文本
- 主 RootFS 内 `/lib/systemd/system/*.service`、`/etc/smack/conf/*.sh`、`/etc/dbus-1/system.d/com.lge.dcm_communicator.conf`
- `/lge/app_rw/smartlink/dcmanager/sdcm` —— 闸门与补丁点所在二进制（摘要见 `firmware.json`）
