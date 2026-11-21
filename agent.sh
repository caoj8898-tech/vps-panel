#!/usr/bin/env bash
# Corg Panel 采集端：在被监控的服务器上运行，只向面板上报数据，不监听任何端口，不接受任何指令。
# 配置文件：/opt/corg-agent/agent.conf（PANEL_URL / TOKEN / INTERVAL / PING_TARGETS）
set -u

CONF="${CORG_AGENT_CONF:-/opt/corg-agent/agent.conf}"
[ -f "$CONF" ] && . "$CONF"
PANEL_URL="${PANEL_URL:-}"
TOKEN="${TOKEN:-}"
INTERVAL="${INTERVAL:-60}"
PING_TARGETS="${PING_TARGETS:-电信|202.102.134.68,联通|210.21.196.6,移动|211.136.192.6}"

if [ -z "$PANEL_URL" ]; then
  echo "缺少 PANEL_URL 配置" >&2
  exit 1
fi

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

country_code() {
  local dir cache cc now mt src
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
  cc=""
  for src in "https://ipapi.co/country/" "https://ipinfo.io/country"; do
    cc=$(curl -s -m 5 "$src" 2>/dev/null | tr -d '[:space:]' | tr 'A-Z' 'a-z')
    case "$cc" in
      [a-z][a-z]) break;;
      *) cc="";;
    esac
  done
  case "$cc" in
    [a-z][a-z]) printf '%s' "$cc" > "$cache" 2>/dev/null; printf '%s' "$cc";;
    *) printf '';;
  esac
}

ip_address() {
  local dir cache ip now mt src
  dir=$(dirname "$CONF")
  cache="$dir/ip.cache"
  if test -f "$cache"; then
    mt=$(stat -c %Y "$cache" 2>/dev/null || echo 0)
    now=$(date +%s)
    if test $((now - mt)) -lt 604800; then
      cat "$cache" 2>/dev/null
      return
    fi
  fi
  ip=""
  for src in "https://ipapi.co/ip/" "https://ifconfig.me/ip" "https://icanhazip.com" "https://ip.sb"; do
    ip=$(curl -4 -s -m 5 "$src" 2>/dev/null | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1)
    case "$ip" in
      *.*.*.*) break;;
      *) ip="";;
    esac
  done
  if test -z "$ip"; then
    for src in "https://ipapi.co/ip/" "https://ifconfig.me/ip" "https://icanhazip.com" "https://ip.sb"; do
      ip=$(curl -s -m 5 "$src" 2>/dev/null | grep -Eo '([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}' | head -n 1)
      case "$ip" in
        *:*) break;;
        *) ip="";;
      esac
    done
  fi
  case "$ip" in
    *.*.*.*) printf '%s' "$ip" > "$cache" 2>/dev/null; printf '%s' "$ip";;
    *:*) printf '%s' "$ip" > "$cache" 2>/dev/null; printf '%s' "$ip";;
    *) printf '';;
  esac
}

agent_id() {
  local dir f id
  dir=$(dirname "$CONF")
  f="$dir/agent.id"
  if test -f "$f"; then
    cat "$f" 2>/dev/null
    return
  fi
  if test -f /proc/sys/kernel/random/uuid; then
    id=$(cat /proc/sys/kernel/random/uuid)
  else
    id="$(hostname)-$(date +%s)-$RANDOM$RANDOM"
  fi
  printf '%s' "$id" > "$f" 2>/dev/null
  printf '%s' "$id"
}

try_pair() {
  local aid resp tok
  aid=$(agent_id)
  resp=$(curl -s -m 10 -X POST -H "Content-Type: application/json" \
    --data "{\"agent_id\":\"$aid\",\"hostname\":\"$(json_escape "$(hostname)")\"}" \
    "$PANEL_URL/api/pair" 2>/dev/null)
  case "$resp" in
    *'"bound"'*)
      tok=$(printf '%s' "$resp" | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
      if test -n "$tok"; then
        if grep -q '^TOKEN=' "$CONF" 2>/dev/null; then
          sed -i "s|^TOKEN=.*|TOKEN=\"$tok\"|" "$CONF"
        else
          printf 'TOKEN="%s"\n' "$tok" >> "$CONF"
        fi
        TOKEN="$tok"
        echo "已自动绑定并领到 Token，开始上报" >&2
      fi
      ;;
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

os_name() {
  local pretty name ver
  pretty=""
  if test -f /etc/os-release; then
    pretty=$(grep '^PRETTY_NAME=' /etc/os-release | head -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'")
    if test -z "$pretty"; then
      name=$(grep '^NAME=' /etc/os-release | head -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'")
      ver=$(grep '^VERSION_ID=' /etc/os-release | head -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'")
      pretty="$name $ver"
    fi
  fi
  pretty=$(printf '%s' "$pretty" | sed 's/^ *//; s/ *$//')
  if test -z "$pretty"; then
    pretty="$(uname -s) $(uname -r)"
  fi
  printf '%s' "$pretty"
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

vnstat_month() {
  command -v vnstat >/dev/null 2>&1 || return
  command -v python3 >/dev/null 2>&1 || return
  local out
  out=$(vnstat --json m -i "$iface" 2>/dev/null | python3 -c 'import sys,json,datetime; d=json.load(sys.stdin); t=datetime.date.today(); ms=d["interfaces"][0]["traffic"]["months"]; m=[x for x in ms if x["date"]["year"]==t.year and x["date"]["month"]==t.month]; print(str(m[0]["rx"])+" "+str(m[0]["tx"])) if m else print("")' 2>/dev/null)
  test -n "$out" && printf '%s' "$out"
}

collect_and_send() {
  local iface model cores pct mem_total mem_avail mem_used disk_used disk_total rx tx load1 tcp up pings_json cc ipaddr osname vstat vrx vtx
  iface=$(iface_name)
  model=$(json_escape "$(cpu_model)")
  cores=$(nproc 2>/dev/null || echo 1)
  pct=$(cpu_pct)
  mem_total=$(awk '/MemTotal/{print $2 * 1024}' /proc/meminfo)
  mem_avail=$(awk '/MemAvailable/{print $2 * 1024}' /proc/meminfo)
  mem_used=$((mem_total - mem_avail))
  disk_used=$(df -B1 --output=used / 2>/dev/null | tail -1 | tr -d ' ')
  disk_total=$(df -B1 --output=size / 2>/dev/null | tail -1 | tr -d ' ')
  rx=$(cat "/sys/class/net/$iface/statistics/rx_bytes" 2>/dev/null || echo 0)
  tx=$(cat "/sys/class/net/$iface/statistics/tx_bytes" 2>/dev/null || echo 0)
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
  ipaddr=$(ip_address)
  osname=$(json_escape "$(os_name)")
  vstat=$(vnstat_month)
  if test -n "$vstat"; then
    vrx=${vstat%% *}
    vtx=${vstat##* }
  else
    vrx=null
    vtx=null
  fi
  local json
  json=$(printf '{"cpu_model":"%s","cores":%s,"cpu_pct":%s,"mem_used":%s,"mem_total":%s,"disk_used":%s,"disk_total":%s,"rx_total":%s,"tx_total":%s,"load1":%s,"tcp":%s,"uptime_sec":%s,"pings":[%s],"country":"%s","ip":"%s","os":"%s","vnstat_rx":%s,"vnstat_tx":%s}' \
    "$model" "$cores" "$pct" "$mem_used" "$mem_total" "${disk_used:-0}" "${disk_total:-0}" "$rx" "$tx" "$load1" "${tcp:-0}" "$up" "$pings_json" "$cc" "$ipaddr" "$osname" "$vrx" "$vtx")

  curl -s -m 10 -X POST \
    -H "X-Token: $TOKEN" \
    -H "Content-Type: application/json" \
    --data "$json" \
    "$PANEL_URL/api/report" >/dev/null 2>&1
}

if [ "${1:-}" = "--once" ]; then
  if [ -z "$TOKEN" ]; then
    try_pair
  fi
  if [ -n "$TOKEN" ]; then
    collect_and_send
  else
    echo "还在等面板批准绑定（去面板机 setup.sh 菜单：服务器管理 → 待绑定的 Agent）" >&2
  fi
  exit 0
fi

while true; do
  if [ -z "$TOKEN" ]; then
    try_pair
  fi
  if [ -n "$TOKEN" ]; then
    collect_and_send
  fi
  sleep "$INTERVAL"
done
