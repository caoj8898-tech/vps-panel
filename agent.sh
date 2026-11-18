#!/usr/bin/env bash
# Corg Panel 采集端：在被监控的服务器上运行，只向面板上报数据，不监听任何端口，不接受任何指令。
# 配置文件：/opt/corg-agent/agent.conf（PANEL_URL / TOKEN / INTERVAL / PING_TARGETS）
set -u

CONF="${CORG_AGENT_CONF:-/opt/corg-agent/agent.conf}"
[ -f "$CONF" ] && . "$CONF"
PANEL_URL="${PANEL_URL:-}"
TOKEN="${TOKEN:-}"
INTERVAL="${INTERVAL:-20}"
PING_TARGETS="${PING_TARGETS:-电信|202.102.134.68,联通|210.21.196.6,移动|211.136.192.6}"

if [ -z "$PANEL_URL" ] || [ -z "$TOKEN" ]; then
  echo "缺少 PANEL_URL 或 TOKEN 配置" >&2
  exit 1
fi

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

country_code() {
  local dir cache cc now mt
  dir=$(dirname "$CONF")
  cache="$dir/country.cache"
  if test -f "$cache"; then
    mt=$(stat -c %Y "$cache" 2>/dev/null || echo 0)
    now=$(date +%s)
    if test $((now - mt)) -lt 604800; then
      cat "$cache" 2>/dev/null
      return
    fi
  fi
  cc=$(curl -s -m 5 https://ipapi.co/country/ 2>/dev/null | tr -d ' \r\n' | tr 'A-Z' 'a-z')
  case "$cc" in
    [a-z][a-z]) printf '%s' "$cc" > "$cache" 2>/dev/null; printf '%s' "$cc";;
    *) printf '';;
  esac
}

cpu_model() {
  local m
  m=$(lscpu 2>/dev/null | awk -F: '/Model name/{sub(/^[ \t]+/, "", $2); print $2; exit}')
  if [ -z "$m" ]; then
    m=$(grep -m1 -E 'model name|^Model' /proc/cpuinfo | cut -d: -f2 | sed 's/^ *//')
  fi
  [ -z "$m" ] && m=$(uname -m)
  printf '%s' "$m"
}

cpu_pct() {
  local a b ida idb ta tb
  a=$(head -1 /proc/stat)
  sleep 1
  b=$(head -1 /proc/stat)
  ida=$(echo "$a" | awk '{print $5+$6}'); ta=$(echo "$a" | awk '{s=0; for(i=2;i<=11;i++) s+=$i; print s}')
  idb=$(echo "$b" | awk '{print $5+$6}'); tb=$(echo "$b" | awk '{s=0; for(i=2;i<=11;i++) s+=$i; print s}')
  awk -v i=$((idb - ida)) -v t=$((tb - ta)) 'BEGIN{ if(t<=0){print 0} else {printf "%.1f", (1 - i/t) * 100} }'
}

iface_name() {
  local d
  d=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
  [ -z "$d" ] && d="eth0"
  printf '%s' "$d"
}

ping_ms() {
  local out
  out=$(ping -c 3 -W 2 -q "$1" 2>/dev/null | awk -F/ '/rtt|round-trip/{print $5}')
  if [ -n "$out" ]; then printf '%.1f' "$out"; else printf 'null'; fi
}

collect_and_send() {
  local iface model cores pct mem_total mem_avail mem_used disk_used disk_total rx tx load1 tcp up pings_json cc
  iface=$(iface_name)
  model=$(json_escape "$(cpu_model)")
  cores=$(nproc 2>/dev/null || echo 1)
  pct=$(cpu_pct)
  mem_total=$(awk '/MemTotal/{print $2 * 1024}' /proc/meminfo)
  mem_avail=$(awk '/MemAvailable/{print $2 * 1024}' /proc/meminfo)
  mem_used=$((mem_total - mem_avail))
  disk_used=$(df -B1 --output=used / 2>/dev/null | tail -1 | tr -d ' ')
  disk_total=$(df -B1 --output=size / 2>/dev/null | tail -1 | tr -d ' ')
  rx=$(awk -v i="$iface" -F'[: ]+' '$2==i{print $3}' /proc/net/dev)
  tx=$(awk -v i="$iface" -F'[: ]+' '$2==i{print $11}' /proc/net/dev)
  [ -z "$rx" ] && rx=0
  [ -z "$tx" ] && tx=0
  load1=$(awk '{print $1}' /proc/loadavg)
  tcp=$(ss -s 2>/dev/null | awk '/^TCP:/{print $2}')
  if [ -z "$tcp" ]; then
    tcp=$(( $(wc -l < /proc/net/tcp) - 1 ))
  fi
  up=$(awk '{print int($1)}' /proc/uptime)

  pings_json=""
  local IFS=','
  for item in $PING_TARGETS; do
    local label="${item%%|*}" ip="${item##*|}" ms
    ms=$(ping_ms "$ip")
    [ -n "$pings_json" ] && pings_json="$pings_json,"
    pings_json="$pings_json{\"label\":\"$(json_escape "$label")\",\"ms\":$ms}"
  done
  unset IFS

  cc=$(country_code)
  local json
  json=$(printf '{"cpu_model":"%s","cores":%s,"cpu_pct":%s,"mem_used":%s,"mem_total":%s,"disk_used":%s,"disk_total":%s,"rx_total":%s,"tx_total":%s,"load1":%s,"tcp":%s,"uptime_sec":%s,"pings":[%s],"country":"%s"}' \
    "$model" "$cores" "$pct" "$mem_used" "$mem_total" "${disk_used:-0}" "${disk_total:-0}" "$rx" "$tx" "$load1" "${tcp:-0}" "$up" "$pings_json" "$cc")

  curl -s -m 10 -X POST \
    -H "X-Token: $TOKEN" \
    -H "Content-Type: application/json" \
    --data "$json" \
    "$PANEL_URL/api/report" >/dev/null 2>&1
}

if [ "${1:-}" = "--once" ]; then
  collect_and_send
  exit 0
fi

while true; do
  collect_and_send
  sleep "$INTERVAL"
done
