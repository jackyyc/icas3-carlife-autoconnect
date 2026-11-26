#!/bin/sh
# carlife-permission-probe.sh — 判定"root 客户端能否对 phoneconnectionmanager 发 POST"
#
# 【2026-11-25 实机结论】本脚本要回答的问题已经有答案了：**PASS**。
#   root 直接 POST /phoneconnectionmanager/connections 返回 201，无 403，
#   并且实测能把 baiduCarlifeWireless 从 connecting 推到 connected。
#   所以这个脚本现在只用于换机器/换固件时的复验。
#
# 【已知无效的做法】一次性 GET 读不到列表：GET /devices、/services、/connections
#   永远返回空壳（只有资源自身的 id/name/uri）。设备表必须用 rsi-subscribe 订阅快照。
#   本脚本第 1 步就是订阅快照，不是 GET。
#
# 这是方案 A 的唯一硬门槛。脚本按"信息量从大到小、副作用从小到大"的顺序取证：
#   0) 环境诊断（只读）
#   1) 订阅快照 devices        —— 证明寻址、读权限与能拿到设备
#   2) GET $accessrights       —— 该服务上通常未暴露（404）；未暴露不等于有写权限
#   3) POST connections        —— 真正的答案（需 --connect，且会真的发起连接）
#
# 判读结果为 OK / PERM / ADDR / BIZ / NOTFOUND / UNKNOWN；
# **任何未识别的响应一律 UNKNOWN，不会被当成成功**。
#
# 用法：
#   ./carlife-permission-probe.sh                  # 只跑 0-2，无副作用
#   ./carlife-permission-probe.sh --connect        # 追加上报，真正 POST
#   ./carlife-permission-probe.sh --as sint_sec_spiservice --name spi_service
#                                                  # 换 uid + 别名再测一遍（失败后的阶梯 2）
#
# 全程只读除第 3 步外无副作用；第 3 步若被允许，车机会真的进入 CarLife。

set -u

RSI_SEND=${RSI_SEND:-/lge/app_ro/bin/rsi-send}
RSI_SUB=${RSI_SUB:-/lge/app_ro/bin/rsi-subscribe}
SNAP_SECS=${SNAP_SECS:-1.5}          # 订阅快照采集时长
SVC=phoneconnectionmanager
PROBE_SERVICE=baiduCarlifeWireless   # 用来挑设备
POST_SERVICE=baiduCarlife            # connections.serviceType 的唯一合法值
TMP=/tmp/carlife-probe.$$
DO_CONNECT=0
AS_USER=""
AS_NAME=""
DEVICE_URI=""

mkdir -p "$TMP" || { echo "无法创建 $TMP"; exit 1; }
trap 'rm -rf "$TMP"' EXIT INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --connect) DO_CONNECT=1 ;;
        --as) shift; AS_USER=${1:-} ;;
        --name) shift; AS_NAME=${1:-} ;;
        --device-uri) shift; DEVICE_URI=${1:-} ;;
        -h|--help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "未知参数：$1"; exit 2 ;;
    esac
    shift
done

hdr() { printf '\n========== %s ==========\n' "$*"; }

# rsi <get|post> <path> [payload] —— 统一出口，支持切换 uid 与别名
rsi() {
    cmd=$1; path=$2; payload=${3:-}
    set -- "$RSI_SEND"
    [ -n "$AS_NAME" ] && set -- "$@" -n "$AS_NAME"
    set -- "$@" "$cmd" "$path"
    [ -n "$payload" ] && set -- "$@" "$payload"
    set -- "$@" --pretty
    if [ -n "$AS_USER" ]; then
        runuser -u "$AS_USER" -- "$@" 2>&1
    else
        "$@" 2>&1
    fi
}

# 判读一次响应：OK / PERM / ADDR / BIZ / UNKNOWN
# 关键：只有出现明确成功标记才算 OK；未识别的输出一律 UNKNOWN，不当成功。
classify() {
    f=$1
    [ -s "$f" ] || { echo "UNKNOWN"; return 0; }
    grep -qi 'Forbidden' "$f" && { echo "PERM"; return 0; }
    grep -qi 'Unauthorized\|access denied' "$f" && { echo "PERM"; return 0; }
    grep -qi 'Unable to resolve the service' "$f" && { echo "ADDR"; return 0; }
    grep -qi 'errorInvalidDeviceID\|errorServiceNotSupported' "$f" && { echo "BIZ"; return 0; }
    if grep -q '"status" : "ok"' "$f" || grep -qE '^status:20[01]' "$f"; then
        echo "OK"
    elif grep -q '404\|HTTP_NOT_FOUND\|Not Found' "$f"; then
        echo "NOTFOUND"
    else
        echo "UNKNOWN"
    fi
}

# 精确结束“本次启动的”订阅：只杀自己这棵进程树，绝不按命令行模式匹配。
# 常驻的自动连接脚本每 2 秒也会开同类 devices 订阅，
# 用 pkill -f 会把它（以及任何其他工具）正在进行的订阅一起打断。
kids_of() {
    for d in /proc/[0-9]*; do
        pp=$(awk '/^PPid:/{print $2}' "$d/status" 2>/dev/null)
        [ "$pp" = "$1" ] && { p=${d#/proc/}; echo "$p"; }
    done
}

stop_sub() {
    p=$1
    [ -n "$p" ] || return 0
    # 先收集子孙再杀：父进程一死，子进程会被 reparent 到 init，就找不到了
    desc=""
    for k in $(kids_of "$p"); do
        desc="$desc $k"
        for g in $(kids_of "$k"); do
            desc="$desc $g"
        done
    done
    kill -9 "$p" 2>/dev/null
    for k in $desc; do kill -9 "$k" 2>/dev/null; done
    return 0
}

# ---------- 0. 环境 ----------
hdr "0. 环境诊断"
echo "whoami : $(id 2>/dev/null)"
echo "kernel : $(uname -srm 2>/dev/null)"
echo "--- 49531 监听情况 ---"
if command -v ss >/dev/null 2>&1; then
    ss -ltnp 2>/dev/null | grep 49531 || echo "(ss 未列出 49531 —— spi-service 可能没起)"
elif command -v netstat >/dev/null 2>&1; then
    netstat -ltnp 2>/dev/null | grep 49531 || echo "(未列出 49531)"
else
    echo "(无 ss/netstat)"
fi
echo "--- /lge/app_rw 挂载（决定方案 B 是否可行）---"
mount 2>/dev/null | grep -w '/lge/app_rw' || echo "(未在 mount 输出中找到 /lge/app_rw)"
echo "--- spi-service 状态 ---"
systemctl is-active spi-service sdcm carlife 2>/dev/null || true

[ -x "$RSI_SEND" ] || { echo "FATAL: $RSI_SEND 不存在或不可执行"; exit 1; }
[ -x "$RSI_SUB" ] || { echo "FATAL: $RSI_SUB 不存在或不可执行（第 1 步需要订阅快照）"; exit 1; }
if [ -n "$AS_USER" ] && ! command -v runuser >/dev/null 2>&1; then
    echo "FATAL: --as 需要 runuser，但本机没有。可改用 su -s /bin/sh -c '...' <user>"
    exit 1
fi

# ---------- 1. 订阅快照 devices ----------
# 一次性 GET 只返回空壳，所以这里用订阅：建立订阅时服务端会推送当前元素。
hdr "1. 订阅快照 /$SVC/devices（寻址 + 读权限 + 设备）"
( : >"$TMP/devices.txt"
  if [ -n "$AS_USER" ]; then
      runuser -u "$AS_USER" -- "$RSI_SUB" --interval 500 --autoSubscribe --pretty "/$SVC/devices" >"$TMP/devices.txt" 2>&1 &
  else
      "$RSI_SUB" --interval 500 --autoSubscribe --pretty "/$SVC/devices" >"$TMP/devices.txt" 2>&1 &
  fi
  sp=$!
  sleep "$SNAP_SECS"
  stop_sub "$sp"
  sleep 0.2
) 2>/dev/null
r1=$(classify "$TMP/devices.txt")
head -40 "$TMP/devices.txt"
echo "-> 判读：$r1"

# ---------- 2. GET $accessrights ----------
hdr "2. GET /$SVC/\$accessrights（服务端认为你能做什么）"
rsi get "/$SVC/\$accessrights" >"$TMP/rights.txt"
r2=$(classify "$TMP/rights.txt")
cat "$TMP/rights.txt"
echo "-> 判读：$r2"

# ---------- 3. POST connections ----------
if [ "$DO_CONNECT" -eq 0 ]; then
    hdr "3. POST（已跳过）"
    echo "未加 --connect，不发起。若上面的 \$accessrights 显示可写，再加上 --connect 重跑。"
    exit 0
fi

hdr "3. POST /$SVC/connections（真正的判定）"
if [ -z "$DEVICE_URI" ]; then
    # 设备元素里 services 在前、uri 在后，而每个 service 自己也有一行 uri；
    # 所以看到服务名后，要等下一个含 devices 的 uri，并去掉 / \ " , 与空白。
    DEVICE_URI=$(awk '
        /'"$PROBE_SERVICE"'/ { flag = 1 }
        flag && /"uri"[[:space:]]*:/ && /devices/ {
            line = $0
            sub(/.*devices/, "", line)
            gsub(/[\\\/",]/, "", line)
            gsub(/[[:space:]]/, "", line)
            if (line != "") { print "/phoneconnectionmanager/devices/" line; exit }
        }
    ' "$TMP/devices.txt" | head -1)
fi
if [ -z "$DEVICE_URI" ]; then
    echo "没从 devices 里找到带 $PROBE_SERVICE 的设备，无法测试 POST。"
    echo "（手机未接入 / 未配对时是正常的；把手机连上热点再跑一次，或 --device-uri 手工指定）"
    exit 0
fi
BODY='{"device":"'"$DEVICE_URI"'","type":"connect","serviceType":"'"$POST_SERVICE"'"}'
echo "将发送：$BODY"
rsi post "/$SVC/connections" "$BODY" >"$TMP/post.txt"
r3=$(classify "$TMP/post.txt")
cat "$TMP/post.txt"
echo "-> 判读：$r3"

# ---------- 结论 ----------
hdr "结论"
echo "读(devices)      : $r1"
echo "权限(\$accessrights): $r2$([ "$r2" = "NOTFOUND" ] && echo '   （该服务未暴露此资源，不代表没有写权限）')"
echo "写(connections)  : $r3"
case "$r3" in
    OK)
        echo
        echo "PASS —— 方案 A 可行。装 carlife-autoconnect.sh 即可。"
        echo "       脚本会自己确认没有既有会话，不需要手工 GET /connections。" ;;
    PERM)
        echo
        echo "DENIED —— 当前 uid（$(id -u 2>/dev/null)）无写权限。按阶梯继续："
        echo "  a) 先看 \$accessrights 的输出，确认是否只有读；"
        echo "  b) ./carlife-permission-probe.sh --as sint_sec_spiservice --name spi_service --connect"
        echo "  c) 仍 DENIED 则方案 A 不通，改走方案 B（sdcm 两处 4 字节补丁）。" ;;
    ADDR)
        echo
        echo "ADDR —— 寻址/注册表问题，不是权限问题。加 -h 127.0.0.1 -p 49531 直连再试。" ;;
    BIZ)
        echo
        echo "BIZ —— 权限没问题，是设备/技术不匹配（看 errorInvalidDeviceID / errorServiceNotSupported）。" ;;
    NOTFOUND)
        echo
        echo "NOTFOUND —— spi-service 不认识该请求路径。先确认它版本/资源名与固件一致。" ;;
    *)
        echo
        echo "UNKNOWN —— 响应既不是明确成功，也不在已知错误里，**不能据此判定可用**。"
        echo "  先确认 spi-service 在跑（第 0 步）、第 1 步能拿到设备，再看上面的原始输出。" ;;
esac
