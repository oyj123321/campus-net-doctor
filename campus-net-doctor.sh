#!/usr/bin/env bash
# campus-net-doctor — 诊断代理连不上的真实原因（macOS / Linux）
# 与 campus-net-doctor.ps1 检查项一致。
#
# 用法:
#   ./campus-net-doctor.sh
#   ./campus-net-doctor.sh -p 7890 -t chatgpt.com
#   ./campus-net-doctor.sh -p 7890 -n hka.example.com
set -u

PORT=""
TARGET="api.openai.com"
NODE=""
TIMEOUT=8

while getopts "p:t:n:h" opt; do
  case "$opt" in
    p) PORT="$OPTARG" ;;
    t) TARGET="$OPTARG" ;;
    n) NODE="$OPTARG" ;;
    h) sed -n '2,10p' "$0"; exit 0 ;;
    *) exit 2 ;;
  esac
done

C_OK=$'\033[32m'; C_BAD=$'\033[31m'; C_WARN=$'\033[33m'
C_DIM=$'\033[90m'; C_HEAD=$'\033[36m'; C_OFF=$'\033[0m'

ISSUES=0
NOTES=()

head()  { printf "\n${C_HEAD}--- %s ${C_DIM}%s${C_OFF}\n" "$1" "$(printf '%.0s-' $(seq 1 $((56 - ${#1}))))"; }
ok()    { printf "  ${C_OK}[OK]${C_OFF}   %s\n" "$1"; }
fail()  { printf "  ${C_BAD}[FAIL]${C_OFF} %s\n" "$1"; ISSUES=$((ISSUES+1)); }
warn()  { printf "  ${C_WARN}[WARN]${C_OFF} %s\n" "$1"; }
row()   { printf "  ${C_DIM}%-20s${C_OFF}%s\n" "$1" "$2"; }

command -v curl >/dev/null 2>&1 || { echo "缺少 curl"; exit 2; }

# 返回 HTTP 状态码；失败为 000
status() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time "$TIMEOUT" --ssl-no-revoke "$@" 2>/dev/null)
  if [ -z "$code" ]; then code=000; fi
  printf '%s' "$code"
}

port_listening() {
  local p="$1"
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1 && return 0
  fi
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | grep -q ":$p " && return 0
  fi
  netstat -an 2>/dev/null | grep -qE "[:.]$p[[:space:]].*LISTEN" && return 0
  return 1
}

echo ""
echo "  Campus Net Doctor"
echo "  代理连不上？先分清是哪一环断的。"
printf "  %s\n" "$(printf '=%.0s' $(seq 1 58))"

# ---- 1 系统代理
head "1/7  系统代理配置"
SYS_PROXY=""
if [ "$(uname -s)" = "Darwin" ]; then
  SYS_PROXY=$(networksetup -getwebproxy Wi-Fi 2>/dev/null | awk '/^Enabled: Yes/{f=1} /^Server:/{s=$2} /^Port:/{p=$2} END{if(f)print s":"p}')
  [ -z "$SYS_PROXY" ] && SYS_PROXY=$(networksetup -getwebproxy Ethernet 2>/dev/null | awk '/^Enabled: Yes/{f=1} /^Server:/{s=$2} /^Port:/{p=$2} END{if(f)print s":"p}')
else
  SYS_PROXY="${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}"
fi

if [ -n "$SYS_PROXY" ]; then
  ok "系统代理已启用：$SYS_PROXY"
  [ -z "$PORT" ] && PORT=$(echo "$SYS_PROXY" | sed -E 's/.*:([0-9]+).*/\1/')
else
  warn "未检测到系统代理 —— 走系统代理的程序会直连"
  NOTES+=("系统代理未启用：Electron 类应用会走直连")
fi

if [ -z "$PORT" ]; then
  for p in 7890 7891 1080 10808 2080 7990; do
    port_listening "$p" && { PORT="$p"; break; }
  done
fi
row "使用端口" "${PORT:-未找到}"

# ---- 2 端口监听
head "2/7  代理端口监听"
LISTENING=0
if [ -n "$PORT" ] && port_listening "$PORT"; then
  LISTENING=1
  ok "端口 $PORT 正在监听"
else
  fail "端口 ${PORT:-?} 没有监听 —— 客户端没真正启动"
fi

# ---- 3 经代理访问
head "3/7  经代理访问 $TARGET"
VIA=""
if [ "$LISTENING" = "1" ]; then
  VIA=$(status -x "http://127.0.0.1:$PORT" "https://$TARGET/v1/models")
  row "状态码" "$VIA"
  case "$VIA" in
    401) ok   "代理链路正常（401 只是没带 API key）" ;;
    403) warn "403：可能走了直连被地区封锁" ;;
    502) fail "502 Bad Gateway —— 上游节点拒绝 / 不可达" ;;
    000) fail "连不上代理端口（超时或被重置）" ;;
    *)   warn "返回 $VIA" ;;
  esac
else
  fail "跳过（端口未监听）"
fi

# ---- 4 DoH
head "4/7  DoH 端点可达性（HTTPS 上的 DNS）"
DOH_FAIL=0
check_doh() {
  local name="$1" url="$2"
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --ssl-no-revoke \
         -H 'accept: application/dns-json' "$url" 2>/dev/null)
  if [ -z "$code" ]; then code=000; fi
  if [ "$code" = "200" ]; then ok "$(printf '%-16s' "$name") 200"
  else fail "$(printf '%-16s' "$name") $code  超时 / 失败"; DOH_FAIL=$((DOH_FAIL+1)); fi
}
check_doh "doh.pub"        "https://doh.pub/dns-query?name=example.com&type=A"
check_doh "dns.alidns.com" "https://dns.alidns.com/resolve?name=example.com&type=1"
check_doh "1.1.1.1"        "https://1.1.1.1/dns-query?name=example.com&type=A"

# ---- 5 UDP DNS
head "5/7  普通 UDP DNS 对照"
UDP_OK=0; BEST=""; BEST_MS=99999
for s in 223.5.5.5 119.29.29.29 114.114.114.114; do
  if command -v dig >/dev/null 2>&1; then
    t0=$(date +%s%N 2>/dev/null || echo 0)
    out=$(dig +time=3 +tries=1 +short "@$s" example.com A 2>/dev/null)
    t1=$(date +%s%N 2>/dev/null || echo 0)
  else
    t0=$(date +%s%N 2>/dev/null || echo 0)
    out=$(nslookup example.com "$s" 2>/dev/null | grep -A1 'Name:' | grep Address | head -1)
    t1=$(date +%s%N 2>/dev/null || echo 0)
  fi
  ms=$(( (t1 - t0) / 1000000 ))
  if [ -n "$out" ]; then
    ok "$(printf '%-16s' "$s") ${ms} ms"
    UDP_OK=$((UDP_OK+1))
    [ "$ms" -lt "$BEST_MS" ] && { BEST_MS=$ms; BEST=$s; }
  else
    fail "$(printf '%-16s' "$s") 无响应"
  fi
done

# ---- 6 直连
head "6/7  直连对照（不走代理访问 $TARGET）"
DIRECT=$(status --noproxy '*' "https://$TARGET/v1/models")
row "状态码" "$DIRECT"
REGION_BLOCKED=0
case "$DIRECT" in
  401) ok   "直连可用 —— 其实不需要代理" ;;
  403) warn "直连 403（地区封锁）—— 必须走代理"; REGION_BLOCKED=1 ;;
  *)   warn "直连返回 $DIRECT" ;;
esac

# ---- 7 出口 IP
head "7/7  代理出口 IP"
if [ "$LISTENING" = "1" ]; then
  INFO=$(curl -s --max-time "$TIMEOUT" --ssl-no-revoke -x "http://127.0.0.1:$PORT" https://ipinfo.io/json 2>/dev/null)
  if [ -n "$INFO" ]; then
    IP=$(echo "$INFO"   | sed -n 's/.*"ip": *"\([^"]*\)".*/\1/p')
    CC=$(echo "$INFO"   | sed -n 's/.*"country": *"\([^"]*\)".*/\1/p')
    REG=$(echo "$INFO"  | sed -n 's/.*"region": *"\([^"]*\)".*/\1/p')
    ORG=$(echo "$INFO"  | sed -n 's/.*"org": *"\([^"]*\)".*/\1/p')
    row "出口 IP" "$IP"
    row "归属"    "$CC / $REG / $ORG"
    [ "$CC" = "CN" ] && warn "出口仍在中国大陆 —— 代理没生效"
  else
    fail "取不到出口 IP"
  fi
else
  fail "跳过（端口未监听）"
fi

# ---- 节点域名
if [ -n "$NODE" ]; then
  head "附加  节点域名解析"
  if command -v dig >/dev/null 2>&1; then
    RIP=$(dig +short +time=3 +tries=1 "$NODE" A 2>/dev/null | head -1)
  else
    RIP=$(nslookup "$NODE" 2>/dev/null | awk '/^Address: /{print $2; exit}')
  fi
  if [ -n "$RIP" ]; then ok "$NODE -> $RIP"
  else fail "系统 DNS 解析不出 $NODE"; fi
fi

# ---- 结论
printf "\n  %s\n" "$(printf '=%.0s' $(seq 1 58))"
echo "  结论"
echo ""

if [ "$VIA" = "401" ]; then
  printf "  ${C_WARN}>> 链路正常${C_OFF}\n\n"
  echo "  代理工作正常，目标站点可达（401 只是没带认证信息）。"
  echo ""
  echo "  建议："
  echo "    1. 无需处理。若某个应用仍失败，重启该应用让它重新读取系统代理。"
  [ "$DOH_FAIL" = "3" ] && echo "" && echo "  注意：DoH 仍被阻断，客户端若回退到 DoH 解析会再次失败。"
  echo ""
  echo "  结果：正常"
  exit 0
fi

if [ "$LISTENING" = "0" ]; then
  printf "  ${C_WARN}>> 代理客户端没有真正启动${C_OFF}\n\n"
  echo "  本地端口 ${PORT:-?} 没有监听，所有走系统代理的程序都会卡住或超时。"
  echo ""
  echo "  建议："
  echo "    1. 确认客户端已登录，并点了「连接」"
  echo "    2. 检查客户端是否提示服务未安装"
elif [ "$DOH_FAIL" = "3" ] && [ "$UDP_OK" -ge 1 ]; then
  printf "  ${C_WARN}>> DoH 被阻断 —— 这就是根因${C_OFF}\n\n"
  echo "  三个 DoH 端点全部不可达，但普通 UDP DNS（$BEST）正常。"
  echo "  客户端的 proxy-server-nameserver 若用 DoH，会连节点域名都解析不出来。"
  echo "  典型表现：节点能 ping 通、TLS 能握手，但请求卡满超时后返回 502。"
  echo ""
  echo "  建议："
  echo "    1. 把 proxy-server-nameserver 从 DoH 改成 UDP：$BEST"
  echo "    2. nameserver 一并换成 $BEST"
  echo "    3. fallback 里若写了 tls://8.8.4.4，一并删掉"
elif [ "$VIA" = "502" ]; then
  printf "  ${C_WARN}>> 上游节点拒绝（502）${C_OFF}\n\n"
  echo "  本地代理在跑，但连不上节点。多半是订阅到期 / 流量用完 / 节点失效。"
  echo ""
  echo "  建议："
  echo "    1. 登录机场面板确认订阅状态"
  echo "    2. 做一次延迟测试，全部超时说明节点不可用"
elif [ "$REGION_BLOCKED" = "1" ]; then
  printf "  ${C_WARN}>> 只是地区封锁${C_OFF}\n\n"
  echo "  直连返回 403，代理链路也不通。需要一条能出国的通道。"
else
  printf "  ${C_WARN}>> 未匹配到已知问题${C_OFF}\n\n"
  echo "  请把完整输出贴到 issue 里，附上系统版本与客户端名称。"
fi

echo ""
echo "  结果：发现 $ISSUES 个问题"
exit 1
