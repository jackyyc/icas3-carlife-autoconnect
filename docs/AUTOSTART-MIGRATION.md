# 自启迁移：从 `wlan_startup.sh` 改挂 `hook.sh`

日期：2026-11-30。迁移原因：上游文档要求开机接线只加在 `hook.sh` 这一处；本项目此前额外往原厂 `wlan_startup.sh` 加了一行，属于绕过约定。

## 1. 迁移前（旧做法）

```
wlan_startup.sh（原厂，/lge/app_rw）
  1  #!/bin/bash
  2  /data/lge/wlan/hook.sh >/dev/null 2>&1 &          ← 上游文档要求的唯一一行
  3  /lge/app_rw/wlan/autoconnect-boot.sh >/dev/null 2>&1 &   ← 本项目私自加的一行
```

问题：

- 原厂脚本被改了两处，OTA 覆盖后需要重新插入两行；
- `hook.sh` 已经是本机约定的多项目入口（traffic-v1、sshd-persistent、http-gateway v5、ivi-overlay 都挂在这里），单开一条支线难以统一回退；
- 多一个需要提权的入口脚本（`autoconnect-boot.sh` 自己再 `su root`），多一层失败面。

## 2. 迁移后（现状）

```
wlan_startup.sh（恢复上游状态，只有一行 hook）
  2  /data/lge/wlan/hook.sh >/dev/null 2>&1 &
        └─ hook.sh（su root 内）
             ├─ CarLife 自动连接：carlife-boot.sh   ← 本项目，放在红绿灯块之前
             ├─ BEGIN ID6X_TRAFFIC_V1_AUTOSTART（红绿灯）
             ├─ sshd-persistent
             ├─ http-gateway v5
             └─ ivi-package-overlay
                  └─ carlife-boot.sh → systemd-run 瞬时单元 → carlife-autoconnect.sh
```

- `wlan_startup.sh` 回到 402 字节、只有 hook 一行；
- 新增 `/data/lge/wlan/carlife-boot.sh`，不再自己提权（已被 hook 的 `su` 带成 root）；
- 删除旧入口 `/lge/app_rw/wlan/autoconnect-boot.sh`（备份在 `/data/lge/backup/autoconnect-boot.sh.retired`）。

`hook.sh` 中插入的 4 行（`diff` 只允许出现这 4 行）：

```sh
# CarLife 自动连接：开机自恢复（幂等；失败由 systemd Restart 每 10s 重试）
if [ -x /data/lge/wlan/carlife-boot.sh ]; then
  /bin/sh /data/lge/wlan/carlife-boot.sh </dev/null >/dev/null 2>&1 &
fi
```

位置选择：放在**红绿灯块之前**（用户要求），且 `&` 立即返回，不占原厂启动路径的时间预算。`hook.sh` 的 `su -c` 是单引号字符串，插入内容不含单引号。

## 3. 迁移过程中发现并修掉的两个缺陷

| # | 缺陷 | 现象 | 修法 |
|---|---|---|---|
| 1 | 脚本收到 TERM 只清理、不退出 | `systemctl stop` 挂 90 秒后被 SIGKILL，单元标成 `failed (Result: timeout)`，抓包成孤儿 | 改为 `trap 'stop_capture' EXIT` + `trap 'stop_capture; trap - TERM; kill -TERM $$' TERM`：先清理再自杀于信号。实测 stop **0 秒**、状态 `inactive`、`Result=success`、无残留 |
| 2 | `carlife-boot.sh` 只判断 `is-active` | 单元处于 failed/inactive 时，`systemd-run` 因同名瞬时单元已存在而失败，重启不了 | 先 `reset-failed`；若单元仍在则 `systemctl start`，否则 `systemd-run` 新建 |

第 1 条尤其重要：`exit 143` 虽然能退出，但 systemd 会把这次停止记成 `failed`（普通退出码 ≠ 死于信号），因此必须自杀于 TERM。

## 4. 验证记录（2026-11-30，真机）

| 检查 | 结果 |
|---|---|
| `wlan_startup.sh` 回到上游状态 | 402 字节，第 2 行 hook、第 3 行空 ✔ |
| `hook.sh` 只多 4 行 | `diff` 仅显示该 4 行，位置在红绿灯块前 ✔ |
| 三个脚本语法 | `bash -n` / `sh -n` 全部通过 ✔ |
| 手动 `sh hook.sh` 拉起单元 | unit active、1 个脚本 + 1 个 tcpdump ✔ |
| 幂等 | 连跑两次 `hook.sh`，MainPID 不变、仍单实例 ✔ |
| `systemctl stop` | **0 秒**、`inactive`、`Result=success`、无残留进程 ✔ |
| 故障隔离（业务脚本缺失） | hook 退出码 0、`sshd-persistent` 仍 active、22 与 4445 端口正常 ✔ |
| **真机重启** | uptime 1 分钟后 unit `active`，`ActiveEnterTimestamp` 即开机时刻，tcpdump 在跑，sshd 正常 ✔ |

重启后自启链路：`wlan_startup.sh → hook.sh → carlife-boot.sh → systemd-run` —— 与 `wlan_startup.sh` 里那行额外调用无关。

## 5. 遗留风险

- `hook.sh` 是多项目共享文件，改它等于动其它四个项目的地基；每次改动都要备份 + `sh -n` + `diff` 只保留预期差异。
- `hook.sh` 与 `carlife-boot.sh` 在 `/data`：OTA 一般不覆盖，但 `/data` 被格式化或换车即丢失。
- `wlan_startup.sh` 在 `/lge/app_rw`：OTA 会覆盖，届时 hook 接线消失，`head -3` 需复查并重插。
- 重启验证已做过一次；后续再改 `hook.sh` 后仍应重新做一次重启验证。
