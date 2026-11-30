#!/bin/sh
# carlife-autoconnect.sh — 手机发起 CarLife 时，车机自动点"连接"
#
# 触发信号：手机端 CarLife 进入搜索/发起状态时，会持续向车机热点广播
#           UDP 7999（实测每 2 秒一个包）；一旦连上就停止广播。
#           所以"最近 N 秒内还看到 7999 广播" == "手机此刻在发起"。
#           这比盯 Wi-Fi 连接状态准：Wi-Fi/蓝牙可以一直在线，
#           真正在变的是手机端有没有发起 CarLife。
#
# 行为：检测到手机在发起 + DCM 里已有该设备 + 当前未连接 -> 发一次 connect。
#       连上后广播自动停止，脚本随之静默，不会反复打扰。
#
# 【实机验证过的事实（2026-11-25, root@euto-v9）】
#   1. 一次性 GET 读不到 elements：GET /devices /services /connections 永远是空壳，
#      必须用 rsi-subscribe 订阅快照。
#   2. 不要用 `-i N`：devices 每设备一帧、services 整表一帧，帧数不可预测；
#      `-i 1` 只拿 ack，`-i` 配 `--interval` 会挂住。统一"后台 + 定时 kill -9"，
#      且**绝不 wait**（busybox wait 会卡死）。
#   3. 解析不能按行首 { } 配对：services 元素在数组里有缩进。
#   4. 设备 uri 只认含 devices 的那行，并去掉 / \ " , 与空白
#      （每个 service 也有自己的 uri，容易误取）。
#   5. connections 每个元素带 deviceToReplace，用它计数；残留元素会占住唯一连接位。
#   6. POST 返回 201 不代表成功（无效设备也 201 后被静默丢弃），唯一判据是
#      connectionState 变成 connected。
#   7. 手动断开后车机**不会**自动重连（那两处闸门的效果）；手机端 CarLife
#      关闭时补发 connect 会 connecting→disconnected。所以必须等手机真的在发起再发。
#   8. 前置条件：已蓝牙连上车机，否则 DCM 里没有该设备（devices 无元素）。
#
# 用法：
#   ./carlife-autoconnect.sh --once --dry-run   # 只看不动
#   ./carlife-autoconnect.sh --once             # 单轮
#   ./carlife-autoconnect.sh                    # 常驻（默认 5s 一轮）
#
# 依赖：/lge/app_ro/bin/rsi-send、rsi-subscribe、tcpdump（固件自带）

set -u

# 必须固定 PATH：自启时由 su 继承来的环境里没有 /usr/sbin，
# 而 tcpdump 在 /usr/sbin/tcpdump —— 少了这句，脚本在 SSH 里能跑、开机自启就瞎。
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

RSI_SEND=${RSI_SEND:-/lge/app_ro/bin/rsi-send}
RSI_SUB=${RSI_SUB:-/lge/app_ro/bin/rsi-subscribe}
SVC=phoneconnectionmanager
SERVICE_TYPE=baiduCarlife
WANT_SERVICE=baiduCarlifeWireless
PCAP_IF=${PCAP_IF:-wlap}             # 车机 AP 网桥
PCAP_LOG=${PCAP_LOG:-/tmp/carlife-7999.log}
PCAP_PID=${PCAP_PID:-/tmp/carlife-tcpdump.pid}
OFFER_WINDOW=${OFFER_WINDOW:-10}    # 最近多少秒内有 7999 广播就算"手机在发起"
INTERVAL=${INTERVAL:-2}             # 轮询间隔（忙等只在抓包文件 mtime 上，很便宜）
COOLDOWN=${COOLDOWN:-15}            # 两次发起尝试的最小间隔
CONNECT_WAIT=${CONNECT_WAIT:-20}    # 等 connected 的上限（秒，近似）
SNAP_SECS=${SNAP_SECS:-0.8}         # 订阅快照采集时长；首帧 burst 在百毫秒内到齐
LOG=${LOG:-/data/lge/carlife-autoconnect.log}
STATE=${STATE:-/data/lge/carlife-autoconnect.state}
TMPDIR_=${TMPDIR_:-/tmp/carlife-autoconnect}

DRY_RUN=0
ONCE=0
VERBOSE=0
DEVICE_URI_OVERRIDE=""
SAVED_URI=""
FAILN=0          # 连续失败次数，用于递增冷却，避免长期空转
CAPTURE_OWNER=0  # 抓包进程是否由本实例启动；只有自己起的才有权停止

log() {
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "$ts $*"
    [ -w "$(dirname "$LOG")" ] && echo "$ts $*" >>"$LOG" 2>/dev/null
    command -v logger >/dev/null 2>&1 && logger -t carlife-autoconnect "$*" 2>/dev/null
    return 0
}
die() { log "FATAL: $*"; exit 1; }
usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --once) ONCE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        -v|--verbose) VERBOSE=1 ;;
        --device-uri) shift; DEVICE_URI_OVERRIDE=${1:-} ;;
        --reset) rm -f "$STATE" 2>/dev/null; echo "state reset"; exit 0 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（--help 看用法）" ;;
    esac
    shift
done

[ -f "$STATE" ] && SAVED_URI=$(sed -n 's/^uri=//p' "$STATE" | head -1)

save_uri() {
    [ $DRY_RUN -eq 1 ] && return 0
    [ -z "$SAVED_URI" ] && return 0
    echo "uri=$SAVED_URI" >"$STATE" 2>/dev/null
    return 0
}

# ---------- 订阅快照 ----------
snapshot() {
    res=$1; out=$2
    (
        : >"$out"
        "$RSI_SUB" --interval 500 --autoSubscribe --pretty "/$SVC/$res" >"$out" 2>&1 &
        spid=$!
        sleep "$SNAP_SECS"
        kill -9 "$spid" 2>/dev/null
        sleep 0.2
    ) 2>/dev/null
    [ -s "$out" ]
}

# ---------- 解析 ----------
carlife_state() {
    awk '
        /"connectionState"[[:space:]]*:/ {
            s = $0
            sub(/.*"connectionState"[[:space:]]*:[[:space:]]*"/, "", s)
            sub(/".*/, "", s)
        }
        /"type"[[:space:]]*:[[:space:]]*"baiduCarlifeWireless"/ { if (s != "") { print s; found = 1; exit } }
        END { if (!found) print "unknown" }
    ' "$1"
}

pick_carlife_device() {
    awk '
        /baiduCarlifeWireless/ { flag = 1 }
        flag && /"uri"[[:space:]]*:/ && /devices/ {
            line = $0
            sub(/.*devices/, "", line)
            gsub(/[\\\/",]/, "", line)
            gsub(/[[:space:]]/, "", line)
            if (line != "") { print "/phoneconnectionmanager/devices/" line; exit }
        }
    ' "$1" | head -1
}

count_connections() {
    n=$(grep -c '"deviceToReplace"' "$1" 2>/dev/null)
    [ -z "$n" ] && n=0
    echo "$n"
}

# ---------- 手机"在发起"检测 ----------
# 用 pidfile 管理抓包进程，不用 pkill 按名字匹配——否则会误杀用户自己开的 tcpdump，
# 也会把别人的抓包误判成"我们已经在跑"。
capture_alive() {
    [ -s "$PCAP_PID" ] || return 1
    cp=$(cat "$PCAP_PID" 2>/dev/null)
    [ -n "$cp" ] || return 1
    kill -0 "$cp" 2>/dev/null || return 1
    # 排除僵尸：本脚本不 wait（wait 在 busybox 上会卡死），子进程死掉会变 Z 态，
    # 而 kill -0 对僵尸照样成功——不判状态就会"以为还在抓包"，从此永远收不到广播。
    st=$(awk '/^State:/{print $2}' "/proc/$cp/status" 2>/dev/null)
    [ -n "$st" ] || return 1
    [ "$st" != "Z" ] || return 1
    return 0
}

ensure_capture() {
    # 日志轮转只在“抓包是本实例起的”时做，否则会把常驻实例正在写的日志清空
    if [ "$CAPTURE_OWNER" = "1" ]; then
        sz=$(stat -c %s "$PCAP_LOG" 2>/dev/null || echo 0)
        if [ "$sz" -gt 204800 ]; then      # 200KB 上限，防 tmpfs 撑爆
            stop_capture
        fi
    fi
    capture_alive && return 0
    : >"$PCAP_LOG" 2>/dev/null
    # -p：绝不进混杂模式。实测不带 -p 会把桥 wlap 置成 PROMISC(0x100)，
    #     而 AP 本来就收得到这个广播，没必要抓全帧。
    # 外层再包一层子 shell：tcpdump 被 reparent 到 init，本脚本不会留下僵尸。
    ( tcpdump -i "$PCAP_IF" -n -l -p "udp port 7999" >>"$PCAP_LOG" 2>/dev/null &
      echo $! >"$PCAP_PID" ) 2>/dev/null
    CAPTURE_OWNER=1
    sleep 0.3
    return 0
}

# 最近 OFFER_WINDOW 秒内有 7999 广播 => 手机此刻在发起
phone_offering() {
    [ -s "$PCAP_LOG" ] || return 1
    mt=$(stat -c %Y "$PCAP_LOG" 2>/dev/null) || return 1
    now=$(date +%s)
    [ $((now - mt)) -le "$OFFER_WINDOW" ]
}

stop_capture() {
    # 只有“本实例启动的”抓包才有权停止。
    # 否则一次 --dry-run（它压根不启动抓包）或任何短命调用，都会按共享 PID 文件
    # 把常驻实例的 tcpdump 一起杀掉，让常驻实例再也收不到广播。
    [ "$CAPTURE_OWNER" = "1" ] || return 0
    if [ -s "$PCAP_PID" ]; then
        cp=$(cat "$PCAP_PID" 2>/dev/null)
        if [ -n "$cp" ]; then
            # 校验 cmdline，防止 PID 被复用时误杀无关进程
            cmd=$(tr '\0' ' ' <"/proc/$cp/cmdline" 2>/dev/null)
            case "$cmd" in
                *tcpdump*7999*) kill -9 "$cp" 2>/dev/null ;;
                *) : ;;
            esac
        fi
        rm -f "$PCAP_PID" 2>/dev/null
    fi
    CAPTURE_OWNER=0
    return 0
}
trap 'stop_capture' EXIT
# 收到 TERM/INT：先清理，再让进程“死于该信号”。
# 只清理不退出会让主循环继续跑（stop 等到超时后 SIGKILL）；
# 而 exit 143 是普通退出码，systemd 会把这次停止记成 failed。
# 自杀于信号才能让 systemd 认作干净停止（inactive）。
trap 'stop_capture; trap - TERM; kill -TERM $$' TERM
trap 'stop_capture; trap - INT; kill -INT $$' INT

# ---------- 动作 ----------
post_connect() {
    uri=$1
    body='{"device":"'"$uri"'","type":"connect","serviceType":"'"$SERVICE_TYPE"'"}'
    if [ $DRY_RUN -eq 1 ]; then
        log "[dry-run] 将执行: $RSI_SEND post /$SVC/connections '$body'"
        return 0
    fi
    log "检测到手机发起，自动连接: $uri"
    out=$TMPDIR_/post.json
    "$RSI_SEND" post "/$SVC/connections" "$body" --pretty >"$out" 2>&1
    cat "$out" >>"$LOG" 2>/dev/null
    saw=0; i=0
    while [ "$i" -lt "$CONNECT_WAIT" ]; do
        snapshot services "$TMPDIR_/svc.json" || break
        st=$(carlife_state "$TMPDIR_/svc.json")
        [ $VERBOSE -eq 1 ] && log "  t+${i}s state=$st"
        case "$st" in
            connected) log "已 connected（t+${i}s）"; return 0 ;;
            connecting) saw=1 ;;
        esac
        i=$((i + 2))
    done
    if [ "$saw" = "1" ]; then
        log "曾 connecting 未到 connected —— 手机端可能又撤回了发起"
    else
        log "始终未进入 connecting（最后 ${st:-unknown}）"
    fi
    return 3
}

# ---------- 一轮 ----------
# 快路径：先用抓包文件 mtime 判断"手机是否在发起"（几乎零成本），
# 只有确实在发起时才去做订阅快照，把延时压到 ≈ 抓包间隔 + 一次快照 + 连接耗时。
tick() {
    [ $DRY_RUN -eq 0 ] && ensure_capture

    # 第一道闸：手机没在发起就立刻返回，不做任何快照
    if [ $DRY_RUN -eq 0 ]; then
        if ! phone_offering; then
            [ $VERBOSE -eq 1 ] && log "手机未在发起（无 7999 广播），待命"
            return 0
        fi
    else
        offer=0
        if [ -s "$PCAP_LOG" ]; then
            mt=$(stat -c %Y "$PCAP_LOG" 2>/dev/null || echo 0)
            [ $(( $(date +%s) - mt )) -le "$OFFER_WINDOW" ] && offer=1
        fi
        if [ "$offer" != "1" ]; then
            log "[dry-run] 手机当前没有在发起（无 7999 广播），真实运行也不会动作"
            return 0
        fi
    fi

    # 第二道闸：已经连上 / 正在连就不管
    if ! snapshot services "$TMPDIR_/svc0.json"; then
        log "services 快照失败，跳过"; return 0
    fi
    st0=$(carlife_state "$TMPDIR_/svc0.json")
    if [ "$st0" = "connected" ] || [ "$st0" = "connecting" ]; then
        [ $VERBOSE -eq 1 ] && log "已是 $st0，静默"
        return 0
    fi

    # 设备 uri：**每次都用最新快照**。
    # 实测教训：设备 UUID 跨重启会变（<旧设备 UUID>… -> <新设备 UUID>…），
    # 用缓存/持久化的 uri 发请求，DCM 会静默忽略（表现为始终未进入 connecting）。
    # 缓存只在快照失败时作兜底。
    uri=""
    [ -n "$DEVICE_URI_OVERRIDE" ] && uri=$DEVICE_URI_OVERRIDE
    if [ -z "$uri" ]; then
        if snapshot devices "$TMPDIR_/dev.json"; then
            uri=$(pick_carlife_device "$TMPDIR_/dev.json")
            if [ -n "$uri" ] && [ "$uri" != "$SAVED_URI" ]; then
                log "设备 uri 已更新: ${SAVED_URI:-<空>} -> $uri"
                SAVED_URI=$uri
                save_uri
            fi
        fi
        if [ -z "$uri" ] && [ -n "$SAVED_URI" ]; then
            log "devices 快照失败，退回缓存 uri=$SAVED_URI（可能已失效）"
            uri=$SAVED_URI
        fi
        if [ -z "$uri" ]; then
            log "手机在发起，但 DCM 里查不到设备（蓝牙没连？），本轮跳过"
            return 0
        fi
    fi

    now=$(date +%s)
    key=$(printf '%s' "$uri" | cksum | cut -d' ' -f1)
    stamp=$TMPDIR_/ts.$key
    # 连续失败时指数放大冷却（15 -> 30 -> 60 -> ... 上限 300s），避免长期空转
    eff_cooldown=$COOLDOWN
    if [ "$FAILN" -gt 0 ]; then
        n=$FAILN
        while [ "$n" -gt 0 ] && [ "$eff_cooldown" -lt 300 ]; do
            eff_cooldown=$((eff_cooldown * 2)); n=$((n - 1))
        done
        [ "$eff_cooldown" -gt 300 ] && eff_cooldown=300
    fi
    if [ -f "$stamp" ]; then
        last=$(cat "$stamp" 2>/dev/null || echo 0)
        if [ $((now - last)) -lt "$eff_cooldown" ]; then
            [ $VERBOSE -eq 1 ] && log "冷却中（$((now - last))s < ${eff_cooldown}s）"
            return 0
        fi
    fi

    if snapshot connections "$TMPDIR_/conn.json"; then
        n=$(count_connections "$TMPDIR_/conn.json")
        if [ "$n" -gt 0 ]; then
            [ $VERBOSE -eq 1 ] && log "有 $n 个 connection 元素，本轮跳过"
            return 0
        fi
    fi

    post_connect "$uri"
    rc=$?
    if [ $DRY_RUN -eq 0 ]; then
        echo "$now" >"$stamp"
        if [ $rc -eq 0 ]; then
            FAILN=0
        else
            FAILN=$((FAILN + 1))
            [ $VERBOSE -eq 1 ] && log "连续失败 $FAILN 次，冷却将递增"
        fi
    fi
    return 0
}

# 开机早期 spi-service 可能还没监听：先等端口，避免首轮失败把退避放大到几分钟
wait_for_service() {
    w=0
    while [ "$w" -lt 180 ]; do
        if netstat -ltn 2>/dev/null | grep -q "49531" || ss -ltn 2>/dev/null | grep -q "49531"; then
            return 0
        fi
        sleep 3; w=$((w + 3))
    done
    return 1
}

# ---------- 入口 ----------
[ -x "$RSI_SEND" ] || die "找不到可执行的 $RSI_SEND"
[ -x "$RSI_SUB" ] || die "找不到可执行的 $RSI_SUB"
mkdir -p "$TMPDIR_" 2>/dev/null || die "无法创建 $TMPDIR_"

if [ $DRY_RUN -eq 0 ]; then
    wait_for_service || log "警告：等了 180s 仍未看到 49531 监听，仍继续（脚本会自行重试）"
fi

[ $DRY_RUN -eq 1 ] && log "启动：dry-run（不抓包、不发 POST）"
log "启动：interval=${INTERVAL}s offer_window=${OFFER_WINDOW}s cooldown=${COOLDOWN}s dry_run=$DRY_RUN"

if [ $ONCE -eq 1 ]; then
    tick
    exit 0
fi

while :; do
    tick
    sleep "$INTERVAL"
done
