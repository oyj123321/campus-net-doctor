#!/usr/bin/env bash
# campus-net-doctor — 诊断代理连不上的真实原因（macOS / Linux）
# 与 campus-net-doctor.ps1 检查项一致。
#
# 用法:
#   ./campus-net-doctor.sh
#   ./campus-net-doctor.sh -p 7890 -t chatgpt.com
#   ./campus-net-doctor.sh -p 7890 -n hka.example.com
#   ./campus-net-doctor.sh --json
set -u

PORT=""
TARGET="api.openai.com"
NODE=""
TIMEOUT=8
JSON=0

# 先摘出长参数，剩下的交给 getopts
ARGS=()
for a in "$@"; do
  case "$a" in
    --json) JSON=1 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) ARGS+=("$a") ;;
  esac
done
if [ ${#ARGS[@]} -gt 0 ]; then set -- "${ARGS[@]}"; else set --; fi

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
DOH_FAIL=0
UDP_OK=0
BEST=""
BEST_MS=99999
VIA=""
DIRECT=""
LISTENING=0
EXIT_IP=""; EXIT_CC=""; EXIT_REG=""; EXIT_ORG=""
SYS_PROXY=""
DOH_JSON=""
UDP_JSON=""
NODE_IP=""

q() { [ "$JSON" = "1" ]; }

head() {
  q && return 0
  printf "\n${C_HEAD}--- %s ${C_DIM}%s${C_OFF}\n" "$1" "$(printf '%.0s-' $(seq 1 $((56 - ${#1}))))"
}
ok()   { q && return 0; printf "  ${C_OK}[OK]${C_OFF}   %s\n" "$1"; }
fail() { ISSUES=$((ISSUES+1)); q && return 0; printf "  ${C_BAD}[FAIL]${C_OFF} %s\n" "$1"; }
warn() { q && return 0; printf "  ${C_WARN}[WARN]${C_OFF} %s\n" "$1"; }
row()  { q && return 0; printf "  ${C_DIM}%-20s${C_OFF}%s\n" "$1" "$2"; }

# JSON 字符串转义（够用即可）
jesc() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '
}

command -v curl >/dev/null 2>&1 || { echo "缺少 curl" >&2; exit 2; }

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

if ! q; then
  echo ""
  echo "  Campus Net Doctor"
  echo "  代理连不上？先分清是哪一环断的。"
  printf "  %s\n" "$(printf '=%.0s' $(seq 1 58))"
fi

# ---- 1 系统代理
head "1/7  系统代理配置"
if [ "$(uname -s)" = "Darwin" ]; then
  SYS_PROXY=$(networksetup -getwebproxy Wi-Fi 2>/dev/null | awk '/^Enabled: Yes/{f=1} /^Server:/{s=$2} /^Port:/{p=$2} END{if(f)print s":"p}')
  [ -z "$SYS_PROXY" ] && SYS_PROXY=$(networksetup -getwebproxy Ethernet 2>/dev/null | awk '/^Enabled: Yes/{f=1} /^Server:/{s=$2} /^Port:/{p=$2} END{if(f)print s":"p}')
else
  SYS_PROXY="${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}"
fi

if [ -n "$SYS_PROXY" ]; then
  ok "系统代理已启用：$SYS_PROXY"
  [ -z "$PORT" ] && PORT=$(printf '%s' "$SYS_PROXY" | sed -E 's/.*:([0-9]+).*/\1/')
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
if [ -n "$PORT" ] && port_listening "$PORT"; then
  LISTENING=1
  ok "端口 $PORT 正在监听"
else
  fail "端口 ${PORT:-?} 没有监听 —— 客户端没真正启动"
fi

# ---- 3 经代理访问
head "3/7  经代理访问 $TARGET"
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
check_doh() {
  local name="$1" url="$2" code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 --ssl-no-revoke \
         -H 'accept: application/dns-json' "$url" 2>/dev/null)
  if [ -z "$code" ]; then code=000; fi
  DOH_JSON="${DOH_JSON}{\"name\":\"$(jesc "$name")\",\"code\":\"$code\"},"
  if [ "$code" = "200" ]; then
    ok "$(printf '%-16s' "$name") 200"
  else
    fail "$(printf '%-16s' "$name") $code  超时 / 失败"
    DOH_FAIL=$((DOH_FAIL+1))
  fi
}
check_doh "doh.pub"        "https://doh.pub/dns-query?name=example.com&type=A"
check_doh "dns.alidns.com" "https://dns.alidns.com/resolve?name=example.com&type=1"
check_doh "1.1.1.1"        "https://1.1.1.1/dns-query?name=example.com&type=A"

# ---- 5 UDP DNS
head "5/7  普通 UDP DNS 对照"
for s in 223.5.5.5 119.29.29.29 114.114.114.114; do
  t0=$(date +%s%N 2>/dev/null || echo 0)
  if command -v dig >/dev/null 2>&1; then
    out=$(dig +time=3 +tries=1 +short "@$s" example.com A 2>/dev/null)
  else
    out=$(nslookup example.com "$s" 2>/dev/null | grep -A1 'Name:' | grep Address | head -1)
  fi
  t1=$(date +%s%N 2>/dev/null || echo 0)
  ms=$(( (t1 - t0) / 1000000 ))
  if [ -n "$out" ]; then
    UDP_JSON="${UDP_JSON}{\"server\":\"$s\",\"ok\":true,\"ms\":$ms},"
    ok "$(printf '%-16s' "$s") ${ms} ms"
    UDP_OK=$((UDP_OK+1))
    [ "$ms" -lt "$BEST_MS" ] && { BEST_MS=$ms; BEST=$s; }
  else
    UDP_JSON="${UDP_JSON}{\"server\":\"$s\",\"ok\":false,\"ms\":$ms},"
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
    EXIT_IP=$(printf '%s' "$INFO"  | sed -n 's/.*"ip": *"\([^"]*\)".*/\1/p')
    EXIT_CC=$(printf '%s' "$INFO"  | sed -n 's/.*"country": *"\([^"]*\)".*/\1/p')
    EXIT_REG=$(printf '%s' "$INFO" | sed -n 's/.*"region": *"\([^"]*\)".*/\1/p')
    EXIT_ORG=$(printf '%s' "$INFO" | sed -n 's/.*"org": *"\([^"]*\)".*/\1/p')
    row "出口 IP" "$EXIT_IP"
    row "归属"    "$EXIT_CC / $EXIT_REG / $EXIT_ORG"
    [ "$EXIT_CC" = "CN" ] && warn "出口仍在中国大陆 —— 代理没生效"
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
    NODE_IP=$(dig +short +time=3 +tries=1 "$NODE" A 2>/dev/null | head -1)
  else
    NODE_IP=$(nslookup "$NODE" 2>/dev/null | awk '/^Address: /{print $2; exit}')
  fi
  if [ -n "$NODE_IP" ]; then ok "$NODE -> $NODE_IP"
  else fail "系统 DNS 解析不出 $NODE"; fi
fi

# ---- 结论
VTITLE=""
VWHY=""
VFIX=()
VCODE="unknown"

if [ "$VIA" = "401" ]; then
  VCODE="ok"
  VTITLE="链路正常"
  VWHY="代理工作正常，目标站点可达（401 只是请求没带认证信息）。"
  VFIX=("无需处理。若某个应用仍失败，重启该应用让它重新读取系统代理。")
elif [ "$LISTENING" = "0" ]; then
  VCODE="proxy_not_running"
  VTITLE="代理客户端没有真正启动"
  VWHY="本地端口 ${PORT:-?} 没有监听，所有走系统代理的程序都会卡住或超时。"
  VFIX=("确认客户端已登录，并点了「连接」" "检查客户端是否提示服务未安装")
elif [ "$VIA" = "000" ] && [ "$LISTENING" = "1" ]; then
  VCODE="tunnel_down"
  VTITLE="端口在监听，但隧道没建立"
  VWHY="本地端口能连上，请求却发不出去。客户端通常处于「程序开着、但没连接节点」的状态。"
  VFIX=("在客户端里点「连接」按钮（光打开程序不会自动连）" "确认顶部已选中一个节点" "若点了连接仍无反应，检查客户端是否提示服务未安装")
elif [ "$DOH_FAIL" = "3" ] && [ "$UDP_OK" -ge 1 ]; then
  VCODE="doh_blocked"
  VTITLE="DoH 被阻断 —— 这就是根因"
  VWHY="三个 DoH 端点全部不可达，但普通 UDP DNS（$BEST）正常。客户端的 proxy-server-nameserver 若用 DoH，会连节点域名都解析不出来。"
  VFIX=("把 proxy-server-nameserver 从 DoH 改成 UDP：$BEST" "nameserver 一并换成 $BEST" "fallback 里若写了 tls://8.8.4.4，一并删掉")
elif [ "$VIA" = "502" ]; then
  VCODE="upstream_502"
  VTITLE="上游节点拒绝（502）"
  VWHY="本地代理在跑，但连不上节点。多半是订阅到期 / 流量用完 / 节点失效。"
  VFIX=("登录机场面板确认订阅状态" "做一次延迟测试，全部超时说明节点不可用")
elif [ "$REGION_BLOCKED" = "1" ]; then
  VCODE="region_blocked"
  VTITLE="只是地区封锁"
  VWHY="直连返回 403，代理链路也不通。需要一条能出国的通道。"
  VFIX=("先按上面的检查项修好代理，再回来复测")
else
  VTITLE="未匹配到已知问题"
  VWHY="请把完整输出贴到 issue 里，附上系统版本与客户端名称。"
  VFIX=("附上系统版本、客户端名称与版本、以及完整输出")
fi

if [ "$JSON" = "1" ]; then
  NOTES_JSON=""
  for n in ${NOTES[@]+"${NOTES[@]}"}; do NOTES_JSON="${NOTES_JSON}\"$(jesc "$n")\","; done
  FIX_JSON=""
  for f in "${VFIX[@]}"; do FIX_JSON="${FIX_JSON}\"$(jesc "$f")\","; done
  printf '{\n'
  printf '  "tool": "campus-net-doctor",\n'
  printf '  "version": "1.0.0",\n'
  printf '  "target": "%s",\n' "$(jesc "$TARGET")"
  printf '  "systemProxy": "%s",\n' "$(jesc "$SYS_PROXY")"
  printf '  "proxyPort": %s,\n' "${PORT:-0}"
  printf '  "listening": %s,\n' "$([ "$LISTENING" = "1" ] && echo true || echo false)"
  printf '  "viaProxy": {"code": "%s"},\n' "$VIA"
  printf '  "doh": [%s],\n' "${DOH_JSON%,}"
  printf '  "udpDns": [%s],\n' "${UDP_JSON%,}"
  printf '  "direct": {"code": "%s"},\n' "$DIRECT"
  printf '  "exitIp": {"ip": "%s", "country": "%s", "region": "%s", "org": "%s"},\n' \
         "$(jesc "$EXIT_IP")" "$(jesc "$EXIT_CC")" "$(jesc "$EXIT_REG")" "$(jesc "$EXIT_ORG")"
  printf '  "nodeDomain": {"domain": "%s", "ip": "%s"},\n' "$(jesc "$NODE")" "$(jesc "$NODE_IP")"
  printf '  "notes": [%s],\n' "${NOTES_JSON%,}"
  printf '  "issues": [],\n'
  printf '  "verdict": {"code": "%s", "title": "%s", "why": "%s", "fix": [%s]}\n' \
         "$VCODE" "$(jesc "$VTITLE")" "$(jesc "$VWHY")" "${FIX_JSON%,}"
  printf '}\n'
  [ "$VCODE" = "ok" ] && exit 0
  exit 1
fi

printf "\n  %s\n" "$(printf '=%.0s' $(seq 1 58))"
echo "  结论"
echo ""
printf "  ${C_WARN}>> %s${C_OFF}\n\n" "$VTITLE"
echo "  $VWHY"
echo ""
echo "  建议："
i=1
for f in "${VFIX[@]}"; do echo "    $i. $f"; i=$((i+1)); done

if [ ${#NOTES[@]} -gt 0 ]; then
  echo ""
  echo "  其他观察："
  for n in "${NOTES[@]}"; do echo "    - $n"; done
fi

echo ""
if [ "$VCODE" = "ok" ]; then
  echo "  结果：正常"
  exit 0
fi
echo "  结果：发现 $ISSUES 个问题"
exit 1
