#!/bin/sh
# carlife-stability-test.sh — 有界、可中断、不常驻的 CarLife 无线连接稳定性测试
#
# 用途：反复 disconnect -> settle -> connect，统计成功率与时延。
#       只在本进程生命周期内动作；退出后不残留服务/定时器，不装 systemd 单元，不改固件。
#
# 用法：
#   ./carlife-stability-test.sh --cycles 3 --settle 45              # 约 5-9 分钟
#   ./carlife-stability-test.sh --cycles 5 --settle 60 --attempts 3
#   ./carlife-stability-test.sh --cycles 1 --dry-run                # 只看计划
#
# 收尾：默认保持"已连接"；加 --end-disconnected 则最后断开。
#
# 【实机踩过的坑，改这些函数前先读】
#   1. 一次性 GET 读不到 elements（GET /devices /services /connections 永远空壳），
#      必须用 rsi-subscribe 订阅快照。
#   2. `rsi-subscribe -i N` 不能用来定长读取：devices 是"每设备一帧"、
#      services 是"整表一帧"、connections 又是数组一帧，帧数不可预测；
#      `-i 1` 只拿到 ack，`-i` 配 `--interval` 会挂住。
#      所以统一用"后台 + 定时 kill -9"，且**绝不 wait**（busybox wait 会卡死）。
#   3. 解析不能按行首 { } 配对：services 的元素在数组里有缩进。
#   4. connections 每个元素都带 deviceToReplace 字段，用它计数最稳。
#   5. 断开后立刻重连会 connecting→disconnected（手机端未就绪），必须退避重试。

set -u

RSI_SEND=${RSI_SEND:-/lge/app_ro/bin/rsi-send}
RSI_SUB=${RSI_SUB:-/lge/app_ro/bin/rsi-subscribe}
SVC=phoneconnectionmanager
WANT=baiduCarlifeWireless
SERVICE_TYPE=baiduCarlife
LOG=${LOG:-/data/lge/carlife-stability.log}
TMP=${TMP:-/tmp/carlife-stab}

CYCLES=3
SETTLE=45
CONNECT_WAIT=40
DISCONNECT_WAIT=25
ATTEMPTS=${ATTEMPTS:-3}
BACKOFF=${BACKOFF:-"20 40 60"}
SNAP_SECS=${SNAP_SECS:-2}
VERBOSE=0
DRY_RUN=0
END_DISCONNECTED=0
DEVICE_URI=""

log() {
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "$ts $*"
    [ -w "$(dirname "$LOG")" ] && echo "$ts $*" >>"$LOG" 2>/dev/null
    return 0
}

die() { log "FATAL: $*"; exit 1; }
usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --cycles) shift; CYCLES=${1:-3} ;;
        --settle) shift; SETTLE=${1:-45} ;;
        --connect-wait) shift; CONNECT_WAIT=${1:-40} ;;
        --attempts) shift; ATTEMPTS=${1:-3} ;;
        --device-uri) shift; DEVICE_URI=${1:-} ;;
        --end-disconnected) END_DISCONNECTED=1 ;;
        -v|--verbose) VERBOSE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1" ;;
    esac
    shift
done

[ -x "$RSI_SEND" ] || die "找不到 $RSI_SEND"
[ -x "$RSI_SUB" ] || die "找不到 $RSI_SUB"
mkdir -p "$TMP" 2>/dev/null || die "无法创建 $TMP"

# ---------- 订阅快照 ----------
snapshot() {
    res=$1; out=$3
    # 放进子 shell 并吞掉 stderr：kill -9 时 sh 会打一行 "Killed" 噪音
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
# baiduCarlifeWireless 的 connectionState：同一元素内 connectionState 在 type 之前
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

# connections 元素个数：每个元素都带 deviceToReplace
count_conn() {
    n=$(grep -c '"deviceToReplace"' "$1" 2>/dev/null)
    [ -z "$n" ] && n=0
    echo "$n"
}

# 支持 CarLife 无线的设备 uri。
# 坑：设备元素里 services 在前、uri 在后，而每个 service 自己也有一行 "uri"，
#     所以要跳过 /services/ 的 uri，只认含 sessions 之外、带 devices 的那行。
pick_device() {
    awk '
        /baiduCarlifeWireless/ { flag = 1 }
        flag && /"uri"[[:space:]]*:/ && /devices/ {
            line = $0
            sub(/.*devices/, "", line)
            gsub(/[\\\/",]/, "", line)
            gsub(/[[:space:]]/, "", line)
            if (line != "") { print "/phoneconnectionmanager/devices/" line; flag = 0 }
        }
    ' "$1" | awk '!seen[$0]++' | head -1
}

get_state() {
    snapshot services "$SNAP_SECS" "$TMP/s.json" || { echo "unknown"; return; }
    carlife_state "$TMP/s.json"
}

# 等到目标状态；成功 0，超时 1，最后状态在 $LAST_STATE
wait_state() {
    want=$1; limit=$2
    i=0
    LAST_STATE=unknown
    while [ "$i" -lt "$limit" ]; do
        LAST_STATE=$(get_state)
        [ $VERBOSE -eq 1 ] && log "    t+${i}s state=$LAST_STATE"
        [ "$LAST_STATE" = "$want" ] && return 0
        sleep 2; i=$((i + 2))
    done
    return 1
}

post_json() {
    path=$1; body=$2
    "$RSI_SEND" post "$path" "$body" --pretty 2>&1
}

# ---------- 前置检查 ----------
log "== CarLife 稳定性测试开始 =="
log "参数: cycles=$CYCLES settle=${SETTLE}s connect_wait=${CONNECT_WAIT}s attempts=$ATTEMPTS snap=${SNAP_SECS}s dry_run=$DRY_RUN"

snapshot devices "$SNAP_SECS" "$TMP/d.json" || die "devices 订阅快照失败"
[ -n "$DEVICE_URI" ] || DEVICE_URI=$(pick_device "$TMP/d.json")
[ -n "$DEVICE_URI" ] || die "没找到支持 $WANT 的设备（手机蓝牙未连 / CarLife 未打开）"
log "设备: $DEVICE_URI"

ST0=$(get_state)
log "初始状态: $ST0"

if [ $DRY_RUN -eq 1 ]; then
    log "[dry-run] 将执行 $CYCLES 轮: disconnect → 等 ${SETTLE}s → connect（每次最多 3 次尝试）"
    exit 0
fi

# ---------- 主循环 ----------
PASS=0; FAIL=0; TIMES=""; FAILED_CYCLES=""; C=0

while [ "$C" -lt "$CYCLES" ]; do
    C=$((C + 1))
    log "---- 第 $C/$CYCLES 轮 ----"

    st=$(get_state)
    log "  当前: $st"
    if [ "$st" = "connected" ] || [ "$st" = "connecting" ]; then
        log "  disconnect"
        post_json "/$SVC/connections" '{"device":"'"$DEVICE_URI"'","type":"disconnect","serviceType":"'"$SERVICE_TYPE"'"}' >"$TMP/dis.json" 2>&1
        if wait_state disconnected "$DISCONNECT_WAIT"; then
            log "  已断开"
        else
            log "  !! 未在 ${DISCONNECT_WAIT}s 内断开，最后状态=$LAST_STATE"
        fi
    fi

    log "  settle ${SETTLE}s"
    sleep "$SETTLE"

    # 清理残留 connection 元素（会占住唯一的连接位）
    if snapshot connections "$SNAP_SECS" "$TMP/c.json"; then
        n=$(count_conn "$TMP/c.json")
        if [ "$n" -gt 0 ]; then
            log "  发现 $n 个残留 connection 元素，abort 清理"
            grep -o '"uri"[[:space:]]*:[[:space:]]*"[^"]*connections[^"]*"' "$TMP/c.json" \
              | sed 's/.*connections//; s/\\//g; s/"$//' | awk 'NF' | sort -u | while read -r el; do
                post_json "/$SVC/connections$el" '{"type":"abort"}' >/dev/null 2>&1
            done
            sleep 2
        fi
    fi

    # connect：最多 ATTEMPTS 次，失败按 BACKOFF 退避
    OK=0; D=0; A=0
    for bo in $BACKOFF; do
        A=$((A + 1))
        T0=$(date +%s)
        log "  connect（第 $A 次）"
        post_json "/$SVC/connections" '{"device":"'"$DEVICE_URI"'","type":"connect","serviceType":"'"$SERVICE_TYPE"'"}' >"$TMP/con.json" 2>&1
        [ $VERBOSE -eq 1 ] && cat "$TMP/con.json"

        if wait_state connected "$CONNECT_WAIT"; then
            T1=$(date +%s); D=$((T1 - T0)); OK=1; break
        fi
        log "    第 $A 次未成功（最后状态 $LAST_STATE）"
        [ "$A" -ge "$ATTEMPTS" ] && break
        log "    ${bo}s 后重试"
        sleep "$bo"
    done

    if [ "$OK" -eq 1 ]; then
        PASS=$((PASS + 1)); TIMES="$TIMES $D"
        log "  PASS  到 connected 用时 ${D}s（第 $A 次尝试）"
    else
        FAIL=$((FAIL + 1)); FAILED_CYCLES="$FAILED_CYCLES $C"
        log "  FAIL  $A 次尝试均未到 connected，最后状态=$LAST_STATE"
    fi
done

if [ "$END_DISCONNECTED" -eq 1 ]; then
    log "收尾：断开"
    post_json "/$SVC/connections" '{"device":"'"$DEVICE_URI"'","type":"disconnect","serviceType":"'"$SERVICE_TYPE"'"}' >/dev/null 2>&1
fi

log "== 汇总 =="
log "轮次: $CYCLES  PASS: $PASS  FAIL: $FAIL"
if [ -n "$TIMES" ]; then
    MN=999999; MX=0; SUM=0; N=0
    for t in $TIMES; do
        N=$((N + 1)); SUM=$((SUM + t))
        [ "$t" -lt "$MN" ] && MN=$t
        [ "$t" -gt "$MX" ] && MX=$t
    done
    log "连接耗时: min=${MN}s avg=$((SUM / N))s max=${MX}s (样本 $N)"
fi
[ -n "$FAILED_CYCLES" ] && log "失败轮次:$FAILED_CYCLES"
[ "$FAIL" -eq 0 ] && log "结论: 全部通过" || log "结论: 存在失败"
log "日志: $LOG"
