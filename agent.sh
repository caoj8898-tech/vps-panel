#!/usr/bin/env bash
# Vps Panel 采集端：在被监控的服务器上运行，只向面板上报数据，不监听任何端口。
# 唯一例外（补货代查）：面板回包里可能带 restock_probe 列表——那是管理员自己在
# 面板「补货提醒」里配置的公开库存页/下单页地址，面板自己抓取被商家站人机
# 验证拦住时，请探针代抓这几个公开网页并随下次上报回传状态码+关键片段。
# 硬限制：只抓下发列表里的地址（http/https 公网，拒绝内网/带账号密码地址，
# 跳转逐跳校验），每页超时 8 秒、最多读 512KB、每轮最多 8 个任务。
# 除此之外不接受任何指令：没有命令执行、没有任意地址抓取。
# 配置文件：/opt/vps-agent/agent.conf（PANEL_URL / TOKEN / INTERVAL / PING_TARGETS）
set -u

CONF="${VPS_AGENT_CONF:-${CORG_AGENT_CONF:-/opt/vps-agent/agent.conf}}"
[ -f "$CONF" ] && . "$CONF"
[ -f "$CONF" ] && chmod 600 "$CONF" 2>/dev/null || true
PANEL_URL="${PANEL_URL:-}"
TOKEN="${TOKEN:-}"
INTERVAL="${INTERVAL:-60}"
# 面板监控总开关暂停时，面板回包会让 Agent 长休眠；默认每 5 分钟探一次。
PAUSED_SLEEP="${PAUSED_SLEEP:-300}"
NEXT_SLEEP="$INTERVAL"
AUTO_UPDATE="${AUTO_UPDATE:-1}"
THROTTLE_STATE="$(dirname "$CONF")/throttle.state"
THROTTLE_HOLD="$(dirname "$CONF")/throttle.hold"
LOSS_STATE="$(dirname "$CONF")/loss.state"
PROBE_RESULTS="$(dirname "$CONF")/probe-results.json"
PROBE_STATE="$(dirname "$CONF")/probe.state"
TCP_RETRANS_STATE="$(dirname "$CONF")/tcp_retrans.state"
PING_TARGETS="${PING_TARGETS:-电信|202.102.134.68,联通|210.21.196.6,移动|211.136.192.6}"
SELF_PATH="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
AGENT_SHA="$(sha256sum "$SELF_PATH" 2>/dev/null | cut -d' ' -f1)"

if [ -z "$PANEL_URL" ]; then
  echo "缺少 PANEL_URL 配置" >&2
  exit 1
fi

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# 解析面板暂停指令：{"paused":true,"sleep_sec":300}。只接受 60 秒到
# 24 小时之间的整数，避免异常回包让 Agent 长时间失联或频繁请求。
paused_sleep_from_resp() {
  local resp=$1 sec
  case "$resp" in
    *'"paused"'*':'*'true'*|*'"status"'*':'*'"paused"'*) ;;
    *) printf ''; return;;
  esac
  sec=$(printf '%s' "$resp" | sed -n 's/.*"sleep_sec"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
  case "$sec" in ''|*[!0-9]*) sec="$PAUSED_SLEEP";; esac
  if [ "$sec" -lt 60 ] 2>/dev/null; then sec=60; fi
  if [ "$sec" -gt 86400 ] 2>/dev/null; then sec=86400; fi
  printf '%s' "$sec"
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

ip_family() {
  # $1 = 4 或 6：分别查公网 IPv4 / IPv6，面板据此标 IPv4 / IPv6 / 双栈。
  # 查到缓存 7 天；查不到（没有这个协议）缓存 1 小时，避免每轮上报都等超时。
  # 本机没有该协议的默认路由时直接返回空，不发任何请求。
  local fam=$1 dir cache ip now mt src pat
  dir=$(dirname "$CONF")
  cache="$dir/ip$fam.cache"
  if command -v ip >/dev/null 2>&1; then
    if ! ip "-$fam" route show default 2>/dev/null | grep -q .; then
      printf ''
      return
    fi
  fi
  if test -f "$cache"; then
    mt=$(stat -c %Y "$cache" 2>/dev/null || echo 0)
    now=$(date +%s)
    ip=$(cat "$cache" 2>/dev/null)
    if test -n "$ip" && test $((now - mt)) -lt 604800; then
      printf '%s' "$ip"
      return
    fi
    if test -z "$ip" && test $((now - mt)) -lt 3600; then
      printf ''
      return
    fi
  fi
  if test "$fam" = "4"; then
    pat='([0-9]{1,3}\.){3}[0-9]{1,3}'
  else
    pat='([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}'
  fi
  ip=""
  for src in "https://ipapi.co/ip/" "https://ifconfig.me/ip" "https://icanhazip.com" "https://ip.sb"; do
    ip=$(curl "-$fam" -s -m 4 "$src" 2>/dev/null | grep -Eo "$pat" | head -n 1)
    case "$fam:$ip" in
      4:*.*.*.*) break;;
      6:*:*) break;;
      *) ip="";;
    esac
  done
  printf '%s' "$ip" > "$cache" 2>/dev/null
  printf '%s' "$ip"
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
  local aid resp tok paused_sleep
  aid=$(agent_id)
  resp=$(curl -s -m 10 -X POST -H "Content-Type: application/json" \
    --data "{\"agent_id\":\"$aid\",\"hostname\":\"$(json_escape "$(hostname)")\"}" \
    "$PANEL_URL/api/pair" 2>/dev/null)
  paused_sleep=$(paused_sleep_from_resp "$resp")
  if [ -n "$paused_sleep" ]; then
    NEXT_SLEEP="$paused_sleep"
    echo "面板监控已暂停，${paused_sleep} 秒后再探一次有没有恢复" >&2
    return
  fi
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

arch_name() {
  # CPU 架构：uname -m 归一化（aarch64 显示 arm64），识别不了原样小写，失败留空
  local m
  m=$(uname -m 2>/dev/null | tr 'A-Z' 'a-z' | tr -d '[:space:]')
  case "$m" in
    aarch64) printf 'arm64';;
    x86_64|amd64) printf 'x86_64';;
    armv7l|armv7) printf 'armv7';;
    armv6l|armv6) printf 'armv6';;
    i386|i486|i586|i686) printf 'x86';;
    *) printf '%s' "$m" | tr -cd 'a-z0-9_.-' | cut -c1-32;;
  esac
}

virt_name() {
  # 虚拟化类型：systemd-detect-virt 为主；识别不了留空（面板不显示），绝不瞎猜
  local v dmi
  v=""
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    v=$(systemd-detect-virt 2>/dev/null | tr 'A-Z' 'a-z' | tr -d '[:space:]')
  fi
  case "$v" in
    none) printf '独立服务器'; return;;
    kvm|qemu|openvz|lxc|lxc-libvirt|docker|podman|vmware|microsoft|hyperv|xen|bochs|uml|parallels|bhyve|zvm|acrn|powervm|oracle|qnx|kubevirt|systemd-nspawn|container-other|vm-other)
      printf '%s' "$v"; return;;
  esac
  # 兜底：容器标记
  if test -f /.dockerenv; then printf 'docker'; return; fi
  if test -f /run/.containerenv; then printf 'podman'; return; fi
  case "${container:-}" in
    lxc|docker|podman|systemd-nspawn) printf '%s' "$container"; return;;
  esac
  if test -d /proc/vz && ! test -d /proc/bc; then printf 'openvz'; return; fi
  # 兜底：DMI 厂商证据，有确凿证据才报
  dmi=$(cat /sys/devices/virtual/dmi/id/sys_vendor /sys/devices/virtual/dmi/id/product_name 2>/dev/null | tr 'A-Z' 'a-z')
  case "$dmi" in
    *qemu*)
      if grep -qm1 hypervisor /proc/cpuinfo 2>/dev/null; then printf 'kvm'; return; fi
      printf 'qemu'; return;;
    *vmware*) printf 'vmware'; return;;
    *virtualbox*) printf 'virtualbox'; return;;
    *xen*) printf 'xen'; return;;
    *"microsoft corporation"*)
      case "$dmi" in *"virtual machine"*) printf 'hyperv'; return;; esac;;
  esac
  printf ''
}

created_date() {
  # 开通日期自动识别：cloud-init 首次开机生成的 SSH 主机密钥、实例目录、
  # machine-id 的时间≈实例创建；根文件系统创建时间可能是镜像制作日，只作
  # 最后兜底。日期不合理（未来/2010 年前）或识别不了就留空，面板不显示，
  # 绝不瞎猜；识别不准可在面板设置里手动填开通日期覆盖。
  local root now cand m d
  root="${VPS_AGENT_ROOT:-}"
  now=$(date +%s 2>/dev/null) || return
  for cand in "$root/etc/ssh/ssh_host_ed25519_key" "$root/etc/ssh/ssh_host_rsa_key" \
              "$root"/var/lib/cloud/instances/* "$root/etc/machine-id"; do
    [ -e "$cand" ] || continue
    m=$(stat -c %Y "$cand" 2>/dev/null) || continue
    case "$m" in ''|*[!0-9]*) continue;; esac
    if [ "$m" -ge 1262304000 ] && [ "$m" -le "$now" ]; then
      d=$(date -u -d "@$m" +%Y-%m-%d 2>/dev/null) || d=$(date -u -r "$m" +%Y-%m-%d 2>/dev/null)
      if [ -n "$d" ]; then printf '%s' "$d"; return; fi
    fi
  done
  d=$(stat -c %w "$root/" 2>/dev/null | cut -d' ' -f1)
  case "$d" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
      m=$(date -u -d "$d" +%s 2>/dev/null) || return
      if [ "$m" -ge 1262304000 ] && [ "$m" -le "$now" ]; then printf '%s' "$d"; fi;;
  esac
}

disk_device_bytes() {
  # 根分区所在整块磁盘的大小（开机选的卷大小，如甲骨文 100G 卷整盘就是
  # 100 GiB；df 只能看到文件系统 95.82 GiB）。从根分区往上找父设备到
  # 整盘，blockdev/lsblk/sysfs 三路读，读不到返回 0（面板按 df 显示）。
  local src dev parent size name sectors i
  src=$(df --output=source / 2>/dev/null | tail -1 | tr -d ' ')
  case "$src" in /dev/*) ;; *) printf '0'; return;; esac
  dev=$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")
  for i in 1 2 3 4 5; do
    parent=$(lsblk -no PKNAME "$dev" 2>/dev/null | head -1 | tr -d ' ')
    [ -n "$parent" ] || break
    dev="/dev/$parent"
  done
  size=$(blockdev --getsize64 "$dev" 2>/dev/null | tr -d ' ')
  case "$size" in ''|*[!0-9]*) size="";; esac
  if [ -z "$size" ]; then
    size=$(lsblk -bno SIZE "$dev" 2>/dev/null | head -1 | tr -d ' ')
    case "$size" in ''|*[!0-9]*) size="";; esac
  fi
  if [ -z "$size" ]; then
    name=$(basename "$dev")
    sectors=$(cat "/sys/class/block/$name/size" 2>/dev/null | tr -d ' ')
    case "$sectors" in ''|*[!0-9]*) ;; *) size=$((sectors * 512));; esac
  fi
  printf '%s' "${size:-0}"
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

ping_probe() {
  # $1 = IP；输出：<平均延迟 ms 或 null> <发出包数> <丢失包数>
  # 丢包不单独多发包：直接用这次延迟探测的 3 个包，攒到 loss.state 里按 10 分钟滚动算。
  local out
  out=$(ping -c 3 -W 2 -q "$1" 2>/dev/null)
  printf '%s' "$out" | awk '
    /packets transmitted/ { sent=$1; recv=$4 }
    /rtt|round-trip/ { split($4, a, "/"); ms=sprintf("%.1f", a[2]) }
    END {
      if (sent == "") sent=0
      if (recv == "") recv=0
      lost = sent - recv
      if (lost < 0) lost=0
      if (ms == "") ms="null"
      printf "%s %d %d\n", ms, sent, lost
    }'
}

loss_record() {
  # $1=运营商 $2=发出 $3=丢失：记到 loss.state，只保留最近 10 分钟的记录
  local now cutoff tmp
  now=$(date +%s)
  cutoff=$((now - 600))
  tmp="$LOSS_STATE.tmp"
  if test -f "$LOSS_STATE"; then
    awk -v c="$cutoff" '$1 > c' "$LOSS_STATE" > "$tmp" 2>/dev/null || : > "$tmp"
  else
    : > "$tmp"
  fi
  printf '%s %s %s %s\n' "$now" "$1" "$2" "$3" >> "$tmp"
  mv "$tmp" "$LOSS_STATE"
}

loss_pct() {
  # $1=运营商：最近 10 分钟的总丢包率（1 位小数），没数据返回空
  local vals sent lost
  test -f "$LOSS_STATE" || return
  vals=$(awk -v l="$1" '$2 == l { s += $3; d += $4 } END { printf "%d %d", s+0, d+0 }' "$LOSS_STATE")
  sent=${vals%% *}; lost=${vals##* }
  if [ "$sent" -gt 0 ]; then
    awk -v s="$sent" -v d="$lost" 'BEGIN{ printf "%.1f", d/s*100 }'
  fi
}

tcp_retrans_rate() {
  # /proc/net/snmp 的 Tcp 计数器：最近 10 分钟的真实流量重传率（1 位小数），没数据返回空
  # 原理：OutSegs=发出段数，RetransSegs=重传段数；滚动窗口内（最早→最新采样）差值算重传率
  # 只读本机内核计数器，不发任何包，零网络负担、零封号风险
  local cur cur_out cur_re now first last f_out f_re l_out l_re out_d re_d
  test -r /proc/net/snmp || return
  cur=$(awk '/^Tcp:/{ if (!h) { for (i=2;i<=NF;i++) { if ($i=="OutSegs") oi=i; if ($i=="RetransSegs") ri=i } h=1 } else { print $oi" "$ri; exit } }' /proc/net/snmp)
  [ -n "$cur" ] || return
  cur_out=${cur%% *}; cur_re=${cur##* }
  now=$(date +%s)
  printf '%s %s %s\n' "$now" "$cur_out" "$cur_re" >> "$TCP_RETRANS_STATE" 2>/dev/null
  awk -v now="$now" '$1 > now - 600' "$TCP_RETRANS_STATE" > "$TCP_RETRANS_STATE.tmp" 2>/dev/null && mv "$TCP_RETRANS_STATE.tmp" "$TCP_RETRANS_STATE" 2>/dev/null
  first=$(head -1 "$TCP_RETRANS_STATE" 2>/dev/null)
  last=$(tail -1 "$TCP_RETRANS_STATE" 2>/dev/null)
  [ -n "$first" ] && [ -n "$last" ] && [ "$first" != "$last" ] || return
  f_out=$(echo "$first" | awk '{print $2}'); f_re=$(echo "$first" | awk '{print $3}')
  l_out=$(echo "$last" | awk '{print $2}'); l_re=$(echo "$last" | awk '{print $3}')
  out_d=$((l_out - f_out)); re_d=$((l_re - f_re))
  [ "$out_d" -gt 0 ] || return
  [ "$re_d" -ge 0 ] || return
  awk -v r="$re_d" -v o="$out_d" 'BEGIN{ printf "%.1f", r/o*100 }'
}

vnstat_month() {
  command -v vnstat >/dev/null 2>&1 || return
  command -v python3 >/dev/null 2>&1 || return
  local out
  out=$(vnstat --json m -i "$iface" 2>/dev/null | python3 -c 'import sys,json,datetime; d=json.load(sys.stdin); t=datetime.date.today(); tr=d["interfaces"][0]["traffic"]; ms=tr.get("month") or tr.get("months") or []; m=[x for x in ms if x["date"]["year"]==t.year and x["date"]["month"]==t.month]; print(str(m[0]["rx"])+" "+str(m[0]["tx"])) if m else print("")' 2>/dev/null)
  test -n "$out" && printf '%s' "$out"
}

period_key() {
  # $1 = 重置日 -> 本周期开始日期 YYYY-MM-DD（面板同一个算法）
  local rd y m d
  rd=$((10#$1))
  y=$(date +%Y); m=$(date +%m); d=$(date +%d)
  d=$((10#$d))
  if [ "$d" -ge "$rd" ]; then
    printf '%s-%s-%02d' "$y" "$m" "$rd"
  else
    if [ "$m" = "01" ]; then y=$((y - 1)); m=12; else m=$((10#$m - 1)); fi
    printf '%s-%02d-%02d' "$y" "$m" "$rd"
  fi
}

throttle_state_get() {
  local key=$1
  test -f "$THROTTLE_STATE" || return
  grep "^$key=" "$THROTTLE_STATE" 2>/dev/null | tail -1 | cut -d= -f2-
}

throttle_state_set() {
  local key=$1 val=$2 tmp
  tmp="$THROTTLE_STATE.tmp"
  if test -f "$THROTTLE_STATE"; then grep -v "^$key=" "$THROTTLE_STATE" > "$tmp" 2>/dev/null; else : > "$tmp"; fi
  printf '%s=%s\n' "$key" "$val" >> "$tmp"
  mv "$tmp" "$THROTTLE_STATE"
}

panel_host() {
  printf '%s' "$PANEL_URL" | sed -e 's#^[a-zA-Z]*://##' -e 's#/.*##' -e 's#:.*##'
}

panel_port() {
  # 面板地址里的端口：没写端口时 https 默认 443、http 默认 80
  local rest port
  rest=${PANEL_URL#*://}
  rest=${rest%%/*}
  case "$rest" in
    *:*)
      port=${rest##*:}
      ;;
    *)
      case "$PANEL_URL" in
        https://*) port=443 ;;
        *) port=80 ;;
      esac
      ;;
  esac
  printf '%s' "$port"
}

panel_ips() {
  local host ips
  host=$(panel_host)
  case "$host" in
    ""|"localhost"|"127.0.0.1"|"::1") return;;
  esac
  ips=$(getent hosts "$host" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')
  printf '%s' "$ips"
}

clear_throttle() {
  local iface=$1
  if command -v tc >/dev/null 2>&1; then
    tc qdisc del dev "$iface" root 2>/dev/null
  fi
  if command -v iptables >/dev/null 2>&1; then
    iptables -D OUTPUT -j VPS_CUTOFF 2>/dev/null
    iptables -F VPS_CUTOFF 2>/dev/null
    iptables -X VPS_CUTOFF 2>/dev/null
  fi
  # 兼容旧版：改名前的链叫 CORG_CUTOFF，迁移时顺手清掉，免得旧链残留断流
  if command -v iptables >/dev/null 2>&1; then
    iptables -D OUTPUT -j CORG_CUTOFF 2>/dev/null
    iptables -F CORG_CUTOFF 2>/dev/null
    iptables -X CORG_CUTOFF 2>/dev/null
  fi
  throttle_state_set mode none
  throttle_state_set mbps 0
}

apply_limit() {
  # $1=网卡 $2=Mbps：tc TBF 限出站
  local iface=$1 mbps=$2
  command -v tc >/dev/null 2>&1 || { echo "限速需要 tc，未安装，跳过限速（上报不受影响）" >&2; return 1; }
  tc qdisc del dev "$iface" root 2>/dev/null
  if tc qdisc add dev "$iface" root tbf rate "${mbps}mbit" burst 32kbit latency 400ms 2>/dev/null; then
    throttle_state_set mode limit
    throttle_state_set mbps "$mbps"
    return 0
  fi
  echo "tc 限速应用失败" >&2
  return 1
}

apply_cutoff() {
  # $1=网卡：iptables 保底断流，只放行 SSH、DNS、回面板的流量和本机回环
  local iface=$1 ips ip
  command -v iptables >/dev/null 2>&1 || { echo "断流需要 iptables，未安装，跳过断流（上报不受影响）" >&2; return 1; }
  command -v tc >/dev/null 2>&1 && tc qdisc del dev "$iface" root 2>/dev/null
  iptables -N VPS_CUTOFF 2>/dev/null || iptables -F VPS_CUTOFF 2>/dev/null
  iptables -A VPS_CUTOFF -o lo -j ACCEPT
  iptables -A VPS_CUTOFF -p tcp --sport 22 -j ACCEPT
  iptables -A VPS_CUTOFF -p tcp --dport 22 -j ACCEPT
  iptables -A VPS_CUTOFF -p udp --dport 53 -j ACCEPT
  iptables -A VPS_CUTOFF -p tcp --dport 53 -j ACCEPT
  ips=$(panel_ips)
  for ip in $ips; do
    iptables -A VPS_CUTOFF -d "$ip" -p tcp --dport "$(panel_port)" -j ACCEPT
  done
  iptables -A VPS_CUTOFF -j DROP
  iptables -C OUTPUT -j VPS_CUTOFF 2>/dev/null || iptables -I OUTPUT 1 -j VPS_CUTOFF
  throttle_state_set mode cutoff
  throttle_state_set mbps 0
  throttle_state_set panel_ips "$ips"
  return 0
}

reconcile_throttle() {
  # $1=上报响应体（可能为空） $2=curl 退出码：按面板指令执行/解除限速
  local resp=$1 ok=$2 iface now last_ok cur_mode cur_mbps want_mode want_mbps reset_day period hold_period cur_period ips stored
  iface=$(iface_name)
  now=$(date +%s)
  if [ "$ok" = "0" ] && [ -n "$resp" ]; then
    throttle_state_set last_ok "$now"
  fi
  last_ok=$(throttle_state_get last_ok)
  if [ -n "$last_ok" ] && [ $((now - last_ok)) -gt 300 ]; then
    cur_mode=$(throttle_state_get mode)
    if [ "$cur_mode" != "none" ] && [ -n "$cur_mode" ]; then
      echo "超过 5 分钟没收到面板响应，自动解除限速/断流（保底）" >&2
      clear_throttle "$iface"
    fi
    return
  fi
  # 这轮没拿到可用指令 -> 保持现状，等下轮（只有 5 分钟保底会清）
  if [ "$ok" != "0" ] || [ -z "$resp" ]; then
    return
  fi
  want_mode=$(printf '%s' "$resp" | sed -n 's/.*"mode"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1)
  want_mbps=$(printf '%s' "$resp" | sed -n 's/.*"limit_mbps"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -n 1)
  reset_day=$(printf '%s' "$resp" | sed -n 's/.*"reset_day"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -n 1)
  period=$(printf '%s' "$resp" | sed -n 's/.*"period"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  [ -z "$want_mode" ] && want_mode="none"
  [ -z "$want_mbps" ] && want_mbps=0
  [ -z "$reset_day" ] && reset_day=1
  throttle_state_set want "$want_mode"
  throttle_state_set reset_day "$reset_day"
  # 本机手动解除（hold）只对当前周期有效
  if test -f "$THROTTLE_HOLD" && [ -n "$period" ]; then
    hold_period=$(cat "$THROTTLE_HOLD" 2>/dev/null)
    if [ "$hold_period" = "$period" ]; then
      want_mode="none"
    fi
  fi
  # 周期滚动（到了重置日）-> 清掉旧状态，等新指令
  if [ -n "$period" ]; then
    cur_period=$(period_key "$reset_day")
    if [ "$cur_period" != "$period" ]; then
      cur_mode=$(throttle_state_get mode)
      if [ "$cur_mode" != "none" ] && [ -n "$cur_mode" ]; then
        clear_throttle "$iface"
      fi
      return
    fi
    throttle_state_set period "$period"
  fi
  # 只在状态变化时才动手，避免每 20/60 秒重复刷规则
  cur_mode=$(throttle_state_get mode)
  cur_mbps=$(throttle_state_get mbps)
  [ -z "$cur_mode" ] && cur_mode="none"
  [ -z "$cur_mbps" ] && cur_mbps=0
  if [ "$want_mode" = "$cur_mode" ] && { [ "$want_mode" != "limit" ] || [ "$want_mbps" = "$cur_mbps" ]; }; then
    if [ "$want_mode" = "cutoff" ]; then
      ips=$(panel_ips)
      stored=$(throttle_state_get panel_ips)
      if [ "$ips" != "$stored" ]; then apply_cutoff "$iface"; fi
    fi
    return
  fi
  case "$want_mode" in
    limit) apply_limit "$iface" "$want_mbps" || clear_throttle "$iface";;
    cutoff) apply_cutoff "$iface" || clear_throttle "$iface";;
    *) clear_throttle "$iface";;
  esac
}

collect_and_send() {
  local iface model cores pct mem_total mem_avail mem_used disk_used disk_total rx tx load1 tcp up pings_json cc ipaddr ip4addr ip6addr osname vstat vrx vtx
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
    local label="${item%%|*}" ip="${item##*|}" probe ms sent lost lp
    probe=$(ping_probe "$ip")
    ms=${probe%% *}; probe=${probe#* }
    sent=${probe%% *}; lost=${probe##* }
    loss_record "$label" "$sent" "$lost"
    lp=$(loss_pct "$label")
    [ -n "$pings_json" ] && pings_json="$pings_json,"
    pings_json="$pings_json{\"label\":\"$(json_escape "$label")\",\"ms\":$ms"
    if [ -n "$lp" ]; then
      pings_json="$pings_json,\"loss\":$lp"
    fi
    pings_json="$pings_json}"
  done
  unset IFS

  # TCP 重传率：最近 10 分钟真实流量的重传率（读内核计数器，不发包）
  local tretrans tretrans_json
  tretrans=$(tcp_retrans_rate)
  if [ -n "$tretrans" ]; then tretrans_json="$tretrans"; else tretrans_json="null"; fi

  cc=$(country_code)
  ip4addr=$(ip_family 4)
  ip6addr=$(ip_family 6)
  ipaddr=${ip4addr:-$ip6addr}
  osname=$(json_escape "$(os_name)")
  vstat=$(vnstat_month)
  if test -n "$vstat"; then
    vrx=${vstat%% *}
    vtx=${vstat##* }
  else
    vrx=null
    vtx=null
  fi
  local tstate twant
  tstate=$(throttle_state_get mode); [ -z "$tstate" ] && tstate="none"
  twant=$(throttle_state_get want)
  if [ "$tstate" = "none" ] && { [ "$twant" = "limit" ] || [ "$twant" = "cutoff" ]; } && test -f "$THROTTLE_HOLD"; then tstate="held"; fi
  local probe_json="[]"
  if [ -f "$PROBE_RESULTS" ]; then
    probe_json=$(cat "$PROBE_RESULTS" 2>/dev/null)
    case "$probe_json" in '['*']') ;; *) probe_json="[]";; esac
  fi
  local json
  json=$(printf '{"cpu_model":"%s","cores":%s,"cpu_pct":%s,"mem_used":%s,"mem_total":%s,"disk_used":%s,"disk_total":%s,"disk_device_total":%s,"rx_total":%s,"tx_total":%s,"load1":%s,"tcp":%s,"uptime_sec":%s,"pings":[%s],"tcp_retrans":%s,"country":"%s","ip":"%s","ip4":"%s","ip6":"%s","os":"%s","arch":"%s","virt":"%s","created":"%s","vnstat_rx":%s,"vnstat_tx":%s,"throttle_state":"%s","agent_sha":"%s","restock_probe_results":%s}' \
    "$model" "$cores" "$pct" "$mem_used" "$mem_total" "${disk_used:-0}" "${disk_total:-0}" "${DISK_DEVICE_BYTES:-0}" "$rx" "$tx" "$load1" "${tcp:-0}" "$up" "$pings_json" "$tretrans_json" "$cc" "$ipaddr" "$ip4addr" "$ip6addr" "$osname" "$(json_escape "$ARCH_NAME")" "$(json_escape "$VIRT_NAME")" "$(json_escape "$CREATED_DATE")" "$vrx" "$vtx" "$tstate" "$AGENT_SHA" "$probe_json")

  local resp rc
  local hdrf
  hdrf=$(mktemp)
  chmod 600 "$hdrf" 2>/dev/null || true
  printf 'header = "X-Token: %s"\n' "$TOKEN" > "$hdrf"
  resp=$(curl -s -m 10 -X POST -K "$hdrf" \
    -H "Content-Type: application/json" \
    --data "$json" \
    "$PANEL_URL/api/report" 2>/dev/null)
  rc=$?
  rm -f "$hdrf"
  local paused_sleep
  paused_sleep=$(paused_sleep_from_resp "$resp")
  if [ -n "$paused_sleep" ]; then
    NEXT_SLEEP="$paused_sleep"
    echo "面板监控已暂停，${paused_sleep} 秒后再探一次有没有恢复" >&2
    # 暂停期间不改本机已有限速/断流状态；仍处理 Agent 自动更新，
    # 这样旧版 Agent 第一次收到暂停指令后也能先升级到支持长休眠的版本。
    check_update "$resp"
    return
  fi
  reconcile_throttle "$resp" "$rc"
  if [ "$rc" = "0" ] && [ "$probe_json" != "[]" ]; then
    rm -f "$PROBE_RESULTS"
  fi
  run_restock_probe "$resp"
  check_update "$resp"
}

# 补货代查：只抓面板回包 restock_probe 里列出的公开库存页（管理员自己
# 配置的地址），回传状态码+关键片段。见文件头边界说明。
run_restock_probe() {
  local resp=$1
  case "$resp" in *'"restock_probe"'*) ;; *) return;; esac
  command -v python3 >/dev/null 2>&1 || return
  PROBE_RESP="$resp" PROBE_OUT="$PROBE_RESULTS" PROBE_STATE_FILE="$PROBE_STATE" python3 - <<'PYEOF2' 2>/dev/null
import json, os, re, socket, ipaddress, urllib.request, urllib.error, urllib.parse, time
try:
    tasks = json.loads(os.environ.get("PROBE_RESP", "{}")).get("restock_probe") or []
except Exception:
    tasks = []
if not isinstance(tasks, list) or not tasks:
    raise SystemExit
state_file = os.environ.get("PROBE_STATE_FILE", "")
seen = set()
try:
    seen = set(open(state_file).read().split())
except Exception:
    pass
def public_url(u):
    try:
        p = urllib.parse.urlparse(u)
    except Exception:
        return False
    if p.scheme not in ("http", "https") or p.username or p.password or not p.hostname:
        return False
    host = p.hostname.lower()
    if host == "localhost" or host.endswith(".local") or host.endswith(".internal"):
        return False
    try:
        infos = socket.getaddrinfo(host, None)
    except Exception:
        return False
    for info in infos:
        try:
            ip = ipaddress.ip_address(info[4][0])
        except Exception:
            return False
        # Explicit internal ranges only: is_private also flags the
        # 198.18/15 fake-IP range some proxy DNS setups return for
        # every public name, which would disable probing entirely.
        nets = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8",
                "169.254.0.0/16", "100.64.0.0/10", "0.0.0.0/8", "224.0.0.0/4",
                "::1/128", "fe80::/10", "fc00::/7"]
        if any(ip in ipaddress.ip_network(n) for n in nets):
            return False
    return True
class GuardedRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not public_url(newurl):
            raise urllib.error.URLError("redirect to non-public url refused")
        return super().redirect_request(req, fp, code, msg, headers, newurl)
opener = urllib.request.build_opener(GuardedRedirect)
KEYS = ["out of stock", "sold out", "available", "availability", "in stock",
        "add to cart", "order now", "configure", "root password", "coupon",
        "promo", "last checked", "stock confirmed", "recorded as",
        "售罄", "缺货", "有货", "无货", "已售完", "暂时无货", "个可用",
        "立即购买", "立即订购", "现在购买", "登录部署", "立即部署", "部署服务器",
        "优惠码", "just a moment",
        "one moment, please", "attention required", "verify you are human"]
def snippet(text, name=""):
    low = text.lower()
    parts, used = [], []
    # Plan-name window first: category/list pages carry many plans and
    # the verdict is the marker nearest this plan's name; keyword-only
    # snippets lost the name and mixed other plans' markers in.
    words = [w for w in re.split(r"[\s·]+", str(name or "")) if w]
    cands = []
    for n in range(len(words), 1, -1):
        cands.append(" ".join(words[len(words)-n:]))
    if len(words) > 2:
        cands.append(" ".join(words[1:]))
    for w in words:
        if len(w) >= 3 and any(c.isalpha() for c in w) and any(c.isdigit() for c in w):
            cands.append(w)
    for tok in sorted(set(cands), key=len, reverse=True):
        i = low.find(tok.lower())
        if i >= 0:
            a, b = max(0, i - 200), min(len(text), i + 900)
            parts.append(text[a:b]); used.append((a, b))
            break
    for k in KEYS:
        start = 0
        for _ in range(3):
            i = low.find(k, start)
            if i < 0:
                break
            a, b = max(0, i - 300), min(len(text), i + 500)
            if not any(a < ub and b > ua for ua, ub in used):
                parts.append(text[a:b])
                used.append((a, b))
            start = i + len(k)
            if sum(len(x) for x in parts) > 11000:
                break
    if not parts and text:
        parts.append(text[:1500])
    return "\n".join(parts)[:60000]
results = []
for t in tasks[:8]:
    if not isinstance(t, dict):
        continue
    nonce = str(t.get("nonce", ""))[:64]
    if not nonce or nonce in seen:
        continue
    seen.add(nonce)
    pages = []
    for u in (t.get("urls") or [])[:4]:
        u = str(u)[:600]
        if not public_url(u):
            pages.append({"url": u, "status": 0, "text": ""})
            continue
        status, text = 0, ""
        try:
            req = urllib.request.Request(u, headers={
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
                "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"})
            with opener.open(req, timeout=8) as r:
                status = int(r.status or 0)
                text = r.read(512 * 1024).decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            status = int(e.code or 0)
            try:
                text = e.read(512 * 1024).decode("utf-8", "replace")
            except Exception:
                text = ""
        except Exception:
            status, text = 0, ""
        pages.append({"url": u, "status": status, "text": text[:60000] if t.get("kind") == "fetch" else snippet(text, t.get("name", ""))})
    results.append({"nonce": nonce, "plan_id": str(t.get("plan_id", ""))[:64], "pages": pages})
try:
    with open(state_file, "w") as f:
        f.write(" ".join(sorted(seen)[-64:]))
except Exception:
    pass
if results:
    out = os.environ.get("PROBE_OUT", "")
    tmp = out + ".tmp"
    with open(tmp, "w") as f:
        json.dump(results, f)
    os.replace(tmp, out)
PYEOF2
}

check_update() {
  # $1 = 面板回包。如果面板说有新版 agent 且和本机不同，就自己去面板拉新文件：
  # 校验 SHA-256 + 语法检查都通过才替换，替换完重启服务。面板只是在回包里告诉你有新版，
  # 是你自己去拉的，不是面板给你下命令。
  local resp=$1 want_sha url tmp new_sha
  [ "${AUTO_UPDATE:-1}" = "1" ] || return
  want_sha=$(printf '%s' "$resp" | sed -n 's/.*"agent_sha"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p' | head -n 1)
  [ -n "$want_sha" ] || return
  [ -n "$AGENT_SHA" ] || return
  [ "$want_sha" != "$AGENT_SHA" ] || return
  url=$(printf '%s' "$resp" | sed -n 's/.*"agent_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  [ -n "$url" ] || return
  case "$url" in
    /*) url="$PANEL_URL$url";;
  esac
  case "$url" in
    https://*|http://127.0.0.1*|http://localhost*|http://\[::1\]*) ;;
    *) echo "自动更新：面板地址不是 HTTPS（且不是本机），拒绝更新（请把 PANEL_URL 改成 https 隧道地址）" >&2; return;;
  esac
  tmp="$(dirname "$CONF")/agent.new"
  local hdrf
  hdrf=$(mktemp)
  chmod 600 "$hdrf" 2>/dev/null || true
  printf 'header = "X-Agent-Token: %s"\n' "$TOKEN" > "$hdrf"
if ! curl -fsSL -m 30 -K "$hdrf" -o "$tmp" "$url" 2>/dev/null; then
    echo "自动更新：下载失败，跳过" >&2
    rm -f "$tmp" "$hdrf"
    return
  fi
  rm -f "$hdrf"
  new_sha=$(sha256sum "$tmp" 2>/dev/null | cut -d' ' -f1)
  if [ "$new_sha" != "$want_sha" ]; then
    echo "自动更新：校验和不符，跳过（不要这个文件）" >&2
    rm -f "$tmp"
    return
  fi
  if ! bash -n "$tmp" 2>/dev/null; then
    echo "自动更新：语法检查失败，跳过" >&2
    rm -f "$tmp"
    return
  fi
  cp -f "$SELF_PATH" "$(dirname "$CONF")/agent.sh.bak-$(date +%Y%m%d%H%M)" 2>/dev/null
  cp -f "$tmp" "$SELF_PATH" && chmod +x "$SELF_PATH" && rm -f "$tmp"
  echo "自动更新：已换成新版 agent，重启服务…" >&2
  systemctl restart vps-agent 2>/dev/null || exec bash "$SELF_PATH"
}

ARCH_NAME=$(arch_name)
DISK_DEVICE_BYTES=$(disk_device_bytes)
VIRT_NAME=$(virt_name)
CREATED_DATE=$(created_date)

if [ "${1:-}" = "version" ]; then
  echo "agent SHA-256：${AGENT_SHA:-（算不出来）}"
  echo "自动更新：${AUTO_UPDATE:-1}（1=开，0=关）"
  exit 0
fi
if [ "${1:-}" = "unthrottle" ]; then
  iface=$(iface_name)
  clear_throttle "$iface"
  rd=$(throttle_state_get reset_day); [ -z "$rd" ] && rd=1
  printf '%s' "$(period_key "$rd")" > "$THROTTLE_HOLD" 2>/dev/null
  echo "已在本地解除限速/断流，本周期内不再执行（面板上的解除按钮同样有效）" >&2
  exit 0
fi
if [ "${1:-}" = "throttle-status" ]; then
  echo "当前执行：$(throttle_state_get mode)（限速值 $(throttle_state_get mbps) Mbps），周期：$(throttle_state_get period)，上次收到面板响应：$(throttle_state_get last_ok)"
  exit 0
fi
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
  NEXT_SLEEP="$INTERVAL"
  if [ -z "$TOKEN" ]; then
    try_pair
  fi
  if [ -n "$TOKEN" ]; then
    collect_and_send
  fi
  sleep "$NEXT_SLEEP"
done
