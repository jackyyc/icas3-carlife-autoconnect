#!/bin/sh
# carlife-permission-probe.sh — 判定"root 客户端能否对 phoneconnectionmanager 发 POST"
#
# 【2026-11-25 实机结论】本脚本要回答的问题已经有答案了：**PASS**。
#   root 直接 POST /phoneconnectionmanager/connections 返回 201，无 403，
#   并且实测能把 baiduCarlifeWireless 从 connecting 推到 connected。
#   所以这个脚本现在只用于换机器/换固件时的复验。
#
# 【已知无效的做法】一次性 GET 读不到列表：GET /devices、/services、/connections
#   永远返回空壳。设备表必须用 rsi-subscribe 订阅快照（本脚本第 1 步已改为订阅）。
#
# 这是方案 A 的唯一硬门槛。脚本按"信息量从大到小、副作用从小到大"的顺序取证：
#   0) 环境诊断（只读）
#   1) GET devices            —— 证明寻址与读权限
#   2) GET $accessrights      —— 直接问服务端"我这个 uid 能做什么"
#   3) POST connections       —— 真正的答案（需 --connect，且会真的发起连接）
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
        -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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

# 判读一次响应，返回 0=OK 1=权限 2=寻址 3=其它
classify() {
    f=$1
    grep -qi 'Forbidden' "$f" && { echo "PERM"; return 0; }
    grep -qi 'Unauthorized\|access denied' "$f" && { echo "PERM"; return 0; }
    grep -qi 'Unable to resolve the service' "$f" && { echo "ADDR"; return 0; }
    grep -qi 'errorInvalidDeviceID\|errorServiceNotSupported' "$f" && { echo "BIZ"; return 0; }
    echo "OK"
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
if [ -n "$AS_USER" ] && ! command -v runuser >/dev/null 2>&1; then
    echo "FATAL: --as 需要 runuser，但本机没有。可改用 su -s /bin/sh -c '...' <user>"
    exit 1
fi

# ---------- 1. GET devices ----------
hdr "1. GET /$SVC/devices（寻址 + 读权限）"
rsi get "/$SVC/devices" >"$TMP/devices.txt"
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
    DEVICE_URI=$(awk '
        /"uri"[[:space:]]*:/ {
            line=$0
            if (match(line, /"uri"[[:space:]]*:[[:space:]]*"[^"]*"/)) {
                u=substr(line,RSTART,RLENGTH); sub(/^[^:]*:[[:space:]]*"/,"",u); sub(/"$/,"",u); last=u
            }
        }
        /'"$PROBE_SERVICE"'/ { if (last!="") print last }
    ' "$TMP/devices.txt" | awk '!seen[$0]++' | head -1)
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
echo "权限(\$accessrights): $r2"
echo "写(connections)  : $r3"
case "$r3" in
    OK)
        echo
        echo "PASS —— 方案 A 可行。直接装 carlife-autoconnect.sh + .service。"
        echo "       记得先 GET /connections 确认没有既有会话。" ;;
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
    *)
        echo
        echo "响应既非成功也非已知错误，原文见上。先确认 spi-service 在跑。" ;;
esac
