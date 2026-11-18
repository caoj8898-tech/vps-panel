#!/usr/bin/env bash
# Corg Panel 一键安装脚本（面板端 / 采集端 / 添加服务器，一个文件全包）
# 用法：
# bash setup.sh 交互菜单
# bash setup.sh panel 在本机安装面板
# bash setup.sh agent <面板地址> <Token> 在本机安装采集端
# bash setup.sh add <id> <名称> 在面板机上添加一台被监控服务器
# bash setup.sh extract <目录> 只把内嵌的 panel.py / agent.sh 解出来（高级用法）
set -e

DEST_PANEL="/opt/corg-panel"
DEST_AGENT="/opt/corg-agent"

need_root() {
if test "$(id -u)" != "0"; then
echo "请用 root 运行" >&2
exit 1
fi
}

ask() {
# ask "提示" 变量名 —— curl 管道运行时从 /dev/tty 读
local prompt="$1" var="$2" val=""
if test -e /dev/tty; then
printf '%s' "$prompt" > /dev/tty
read -r val < /dev/tty || true
else
printf '%s' "$prompt"
read -r val || true
fi
eval "$var=\"\$val\""
}

write_panel_py() {
mkdir -p "$1"
cat > "$1/panel.py" <<'CORG_PANEL_PY_EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Corg Panel —— 轻量服务器监控面板（服务端）
设计原则：只有 Agent 主动上报，面板不向服务器下发任何命令，没有远程执行通道。
仅使用 Python 标准库，无需 pip 安装任何东西。
"""
import base64
import calendar
import json
import os
import secrets
import sqlite3
import sys
import threading
import time
import urllib.parse
import urllib.request
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.environ.get("CORG_PANEL_CONFIG", os.path.join(BASE, "config.json"))
DB_PATH = os.environ.get("CORG_PANEL_DB", os.path.join(BASE, "panel.db"))

LOCK = threading.Lock()
STATE = {}  # server_id -> 运行时状态（最近一次上报、速率、速率历史）


def load_config():
    with open(CONFIG_PATH, "r", encoding="utf-8") as f:
        return json.load(f)


def save_config(cfg):
    with open(CONFIG_PATH, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)


_CFG_MTIME = {"t": None}
_CFG_LOCK = threading.Lock()


def maybe_reload_config(cfg):
    """config.json 被改过（比如刚用 add-server 建了档）就自动重新加载，不用重启面板。"""
    try:
        mt = os.path.getmtime(CONFIG_PATH)
    except OSError:
        return
    if _CFG_MTIME["t"] is None:
        _CFG_MTIME["t"] = mt
        return
    if mt != _CFG_MTIME["t"]:
        with _CFG_LOCK:
            if mt != _CFG_MTIME["t"]:
                try:
                    new = load_config()
                except Exception:
                    return
                cfg.clear()
                cfg.update(new)
                _CFG_MTIME["t"] = mt


# ---------- 数据库 ----------
def db():
    conn = sqlite3.connect(DB_PATH)
    conn.execute("CREATE TABLE IF NOT EXISTS reports (server_id TEXT, ts INTEGER, rx_total INTEGER, tx_total INTEGER)")
    conn.execute("CREATE INDEX IF NOT EXISTS idx_reports ON reports(server_id, ts)")
    conn.execute("CREATE TABLE IF NOT EXISTS monthly (server_id TEXT, period TEXT, rx_bytes INTEGER DEFAULT 0, tx_bytes INTEGER DEFAULT 0, PRIMARY KEY(server_id, period))")
    conn.execute("CREATE TABLE IF NOT EXISTS sent_alerts (key TEXT PRIMARY KEY, ts INTEGER)")
    return conn


def db_insert_report(server_id, ts, rx_total, tx_total):
    conn = db()
    conn.execute("INSERT INTO reports VALUES (?,?,?,?)", (server_id, ts, rx_total, tx_total))
    # 只保留 48 小时原始记录，SLA 计算足够用
    conn.execute("DELETE FROM reports WHERE ts < ?", (ts - 48 * 3600,))
    conn.commit()
    conn.close()


def db_add_monthly(server_id, period, drx, dtx):
    conn = db()
    conn.execute(
        "INSERT INTO monthly(server_id, period, rx_bytes, tx_bytes) VALUES (?,?,?,?) "
        "ON CONFLICT(server_id, period) DO UPDATE SET rx_bytes = rx_bytes + excluded.rx_bytes, tx_bytes = tx_bytes + excluded.tx_bytes",
        (server_id, period, drx, dtx),
    )
    conn.commit()
    conn.close()


def db_get_monthly(server_id, period):
    conn = db()
    row = conn.execute("SELECT rx_bytes, tx_bytes FROM monthly WHERE server_id=? AND period=?", (server_id, period)).fetchone()
    conn.close()
    return (row[0], row[1]) if row else (0, 0)


def db_sla(server_id, now_ts):
    """最近 24 小时在线率：48 个半小时格子，有上报即算在线。"""
    conn = db()
    rows = conn.execute("SELECT ts FROM reports WHERE server_id=? AND ts>=?", (server_id, now_ts - 24 * 3600)).fetchall()
    first = conn.execute("SELECT MIN(ts) FROM reports WHERE server_id=?", (server_id,)).fetchone()[0]
    conn.close()
    start = now_ts - 24 * 3600
    if first and first > start:
        start = first
    total_slots = max(1, int((now_ts - start) // 1800) + 1)
    ok = set()
    for (ts,) in rows:
        slot = int((ts - (now_ts - 24 * 3600)) // 1800)
        if 0 <= slot < 48:
            ok.add(slot)
    blocks = []
    base_slot = int((start - (now_ts - 24 * 3600)) // 1800)
    for i in range(48):
        if i < base_slot:
            blocks.append(None)  # 还没开始监控的时段，不计入
        else:
            blocks.append(1 if i in ok else 0)
    valid = [b for b in blocks if b is not None]
    pct = (sum(valid) / len(valid) * 100) if valid else 0.0
    return pct, blocks


# ---------- 告警推送 ----------
def fmt_gb(n):
    n = float(n)
    if n < 10 * 1024 * 1024:
        return "%.1f MiB" % (n / (1024 ** 2))
    return "%.2f GiB" % (n / (1024 ** 3))


def alert_sent(key):
    conn = db()
    row = conn.execute("SELECT 1 FROM sent_alerts WHERE key=?", (key,)).fetchone()
    conn.close()
    return row is not None


def mark_alert(key):
    conn = db()
    conn.execute("INSERT OR IGNORE INTO sent_alerts VALUES (?,?)", (key, int(time.time())))
    conn.commit()
    conn.close()


def clear_alert(key):
    conn = db()
    conn.execute("DELETE FROM sent_alerts WHERE key=?", (key,))
    conn.commit()
    conn.close()


def notify(cfg, text):
    """把一条告警发到配置好的通道（Telegram / Server酱 / 通用 Webhook），哪个配了发哪个。"""
    alerts = cfg.get("alerts", {})
    tg = alerts.get("telegram") or {}
    if tg.get("bot_token") and tg.get("chat_id"):
        try:
            data = urllib.parse.urlencode({"chat_id": tg["chat_id"], "text": text}).encode()
            req = urllib.request.Request("https://api.telegram.org/bot%s/sendMessage" % tg["bot_token"], data=data)
            urllib.request.urlopen(req, timeout=10).read()
        except Exception as e:
            print("Telegram 推送失败:", e, file=sys.stderr)
    sckey = alerts.get("serverchan_sendkey")
    if sckey:
        try:
            first, _, rest = text.partition("\n")
            data = urllib.parse.urlencode({"title": first, "desp": rest or first}).encode()
            req = urllib.request.Request("https://sctapi.ftqq.com/%s.send" % sckey, data=data)
            urllib.request.urlopen(req, timeout=10).read()
        except Exception as e:
            print("Server酱推送失败:", e, file=sys.stderr)
    hook = alerts.get("webhook_url")
    if hook:
        try:
            body = json.dumps({"text": text}, ensure_ascii=False).encode("utf-8")
            req = urllib.request.Request(hook, data=body, headers={"Content-Type": "application/json"})
            urllib.request.urlopen(req, timeout=10).read()
        except Exception as e:
            print("Webhook 推送失败:", e, file=sys.stderr)


def check_alerts(cfg):
    alerts = cfg.get("alerts", {})
    if not alerts.get("enabled", True):
        return
    now = int(time.time())
    now_dt = datetime.fromtimestamp(now)
    thresholds = alerts.get("traffic_thresholds", [80, 90, 100])
    offline_sec = float(alerts.get("offline_minutes", 5)) * 60
    for srv in cfg.get("servers", []):
        sid = srv["id"]
        name = srv.get("name", sid)
        # 流量阈值：每个阈值每个周期只发一次
        quota = float(srv.get("quota_gb", 0)) * (1024 ** 3)
        if quota > 0:
            ps = period_start(now_dt, srv.get("reset_day", 1))
            pkey = ps.strftime("%Y-%m-%d")
            mrx, mtx = db_get_monthly(sid, pkey)
            mode = srv.get("net_mode", "tx")
            used = {"tx": mtx, "rx": mrx, "both": mrx + mtx, "max": max(mrx, mtx)}.get(mode, mtx)
            pct = used / quota * 100
            for th in thresholds:
                key = "traffic:%s:%s:%s" % (sid, pkey, th)
                if pct >= float(th) and not alert_sent(key):
                    notify(cfg, "⚠️ 流量告警：%s 本周期已用 %.1f%%（%s / %s），达到 %s%% 阈值" % (name, pct, fmt_gb(used), fmt_gb(quota), th))
                    mark_alert(key)
        # 离线 / 恢复
        last_ts = STATE.get(sid, {}).get("last_ts", 0)
        okey = "offline:%s" % sid
        if last_ts and now - last_ts > offline_sec:
            if not alert_sent(okey):
                notify(cfg, "🔴 离线告警：%s 已超过 %d 分钟没有上报，最后在线 %s" % (
                    name, int(offline_sec // 60), datetime.fromtimestamp(last_ts).strftime("%m-%d %H:%M")))
                mark_alert(okey)
        elif last_ts and alert_sent(okey):
            notify(cfg, "🟢 已恢复：%s 重新上线" % name)
            clear_alert(okey)


def alert_loop(cfg):
    interval = float(cfg.get("alerts", {}).get("check_seconds", 60))
    while True:
        try:
            check_alerts(cfg)
        except Exception as e:
            print("告警检查出错:", e, file=sys.stderr)
        time.sleep(interval)


# ---------- 流量周期（按重置日） ----------
def period_start(dt, reset_day):
    reset_day = max(1, min(28, int(reset_day or 1)))
    if dt.day >= reset_day:
        return dt.replace(day=reset_day, hour=0, minute=0, second=0, microsecond=0)
    first = dt.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
    prev_last = first - timedelta(days=1)
    return prev_last.replace(day=reset_day, hour=0, minute=0, second=0, microsecond=0)


def next_reset(dt, reset_day):
    ps = period_start(dt, reset_day)
    year, month = ps.year, ps.month + 1
    if month > 12:
        year, month = year + 1, 1
    day = min(max(1, min(28, int(reset_day or 1))), calendar.monthrange(year, month)[1])
    return ps.replace(year=year, month=month, day=day)


# ---------- 上报处理 ----------
def handle_report(srv, payload):
    now = int(time.time())
    rx = int(payload.get("rx_total", 0))
    tx = int(payload.get("tx_total", 0))
    with LOCK:
        st = STATE.setdefault(srv["id"], {"speed_hist": []})
        rx_speed = tx_speed = 0.0
        if "last_ts" in st:
            dt = max(1, now - st["last_ts"])
            drx = rx - st["last_rx"]
            dtx = tx - st["last_tx"]
            if drx < 0:
                drx = rx  # 计数器回绕/重启后从当前值重新累计
            if dtx < 0:
                dtx = tx
            rx_speed = drx / dt
            tx_speed = dtx / dt
            pkey = period_start(datetime.fromtimestamp(now), srv.get("reset_day", 1)).strftime("%Y-%m-%d")
            db_add_monthly(srv["id"], pkey, drx, dtx)
        st["last_ts"] = now
        st["last_rx"] = rx
        st["last_tx"] = tx
        st["rx_speed"] = rx_speed
        st["tx_speed"] = tx_speed
        st["payload"] = payload
        st["speed_hist"].append(round(rx_speed + tx_speed, 1))
        st["speed_hist"] = st["speed_hist"][-60:]
    db_insert_report(srv["id"], now, rx, tx)


def server_view(srv, now):
    st = STATE.get(srv["id"], {})
    p = st.get("payload", {})
    last_ts = st.get("last_ts", 0)
    online = bool(last_ts and now - last_ts <= 90)
    now_dt = datetime.fromtimestamp(now)
    ps = period_start(now_dt, srv.get("reset_day", 1))
    nr = next_reset(now_dt, srv.get("reset_day", 1))
    mrx, mtx = db_get_monthly(srv["id"], ps.strftime("%Y-%m-%d"))
    mode = srv.get("net_mode", "tx")
    used = {"tx": mtx, "rx": mrx, "both": mrx + mtx, "max": max(mrx, mtx)}.get(mode, mtx)
    quota = float(srv.get("quota_gb", 0)) * (1024 ** 3)
    sla_pct, sla_blocks = db_sla(srv["id"], now) if last_ts else (0.0, [None] * 48)
    return {
        "id": srv["id"],
        "name": srv.get("name", srv["id"]),
        "flag": srv.get("flag", ""),
        "country": srv.get("country", ""),
        "tags": srv.get("tags", []),
        "online": online,
        "last_ts": last_ts,
        "cpu_model": p.get("cpu_model", ""),
        "cores": p.get("cores", 0),
        "cpu_pct": p.get("cpu_pct", 0),
        "mem_used": p.get("mem_used", 0),
        "mem_total": p.get("mem_total", 0),
        "disk_used": p.get("disk_used", 0),
        "disk_total": p.get("disk_total", 0),
        "rx_speed": st.get("rx_speed", 0.0),
        "tx_speed": st.get("tx_speed", 0.0),
        "load1": p.get("load1", 0),
        "tcp": p.get("tcp", 0),
        "uptime_sec": p.get("uptime_sec", 0),
        "pings": p.get("pings", []),
        "spark": st.get("speed_hist", []),
        "monthly": {
            "used": used,
            "quota": quota,
            "pct": (used / quota * 100) if quota > 0 else 0.0,
            "mode": mode,
            "reset_day": srv.get("reset_day", 1),
            "days_left": max(0, (nr - now_dt).days),
        },
        "sla_pct": round(sla_pct, 2),
        "sla_blocks": sla_blocks,
    }


# ---------- HTTP ----------
DASHBOARD_HTML = r"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>服务器面板</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { background: #eef1f4; font-family: -apple-system, "PingFang SC", "Microsoft YaHei", sans-serif; color: #2b3440; padding: 18px; }
  h1 { font-size: 17px; font-weight: 600; margin: 2px 2px 14px; color: #3a4656; }
  h1 small { color: #8a97a5; font-weight: 400; font-size: 12px; margin-left: 8px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(330px, 1fr)); gap: 14px; }
  .card { background: #fff; border: 1px solid #dde4ea; border-radius: 14px; padding: 14px 16px 12px; box-shadow: 0 1px 3px rgba(30,50,80,.05); }
  .head { display: flex; align-items: center; gap: 7px; }
  .flag { font-size: 17px; }
  .flagimg { width: 23px; height: auto; border-radius: 3px; display: block; }
  .dot { width: 9px; height: 9px; border-radius: 50%; background: #2fbf71; flex: none; }
  .dot.off { background: #c3ccd4; }
  .name { font-size: 16px; font-weight: 700; color: #1f2937; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .uptime { margin-left: auto; font-size: 12px; color: #66788c; background: #f2f5f8; border-radius: 6px; padding: 2px 7px; white-space: nowrap; }
  .tags { display: flex; gap: 6px; margin: 9px 0 4px; flex-wrap: wrap; align-items: center; }
  .tag { font-size: 11px; color: #5b7186; background: #eef3f7; border: 1px solid #dfe7ee; border-radius: 5px; padding: 1px 6px; }
  .tag.green { color: #1d9e5f; background: #e7f7ee; border-color: #cdeeda; margin-left: auto; }
  .row { margin-top: 9px; }
  .row .lab { display: flex; justify-content: space-between; font-size: 12.5px; color: #54687c; }
  .row .lab b { color: #2b3440; font-weight: 600; }
  .bar { height: 6px; background: #e7edf2; border-radius: 3px; margin-top: 4px; overflow: hidden; }
  .bar i { display: block; height: 100%; background: linear-gradient(90deg, #5b9bd5, #3a7cc0); border-radius: 3px; }
  .bar i.warn { background: linear-gradient(90deg, #e0a23e, #d98a1f); }
  .bar i.bad { background: linear-gradient(90deg, #dd5f4e, #c93a2a); }
  .spark { margin-top: 10px; border-top: 1px dashed #e3eaf0; border-bottom: 1px dashed #e3eaf0; padding: 4px 0 0; }
  .net { display: flex; gap: 14px; font-size: 12.5px; color: #54687c; margin-top: 8px; flex-wrap: wrap; }
  .net b { color: #2b3440; font-weight: 600; }
  .month { display: flex; justify-content: space-between; font-size: 12.5px; color: #54687c; margin-top: 7px; }
  .month b { color: #2b3440; font-weight: 600; }
  .pings { display: flex; gap: 6px; margin-top: 10px; flex-wrap: wrap; }
  .pill { font-size: 11.5px; border-radius: 5px; padding: 2px 8px; }
  .pill.good { background: #fdf3e3; color: #9a6a14; }
  .pill.mid { background: #fdeeda; color: #b35c12; }
  .pill.bad { background: #fdeceb; color: #b3352a; }
  .pill.none { background: #eef1f4; color: #8a97a5; }
  .sla { display: flex; align-items: center; gap: 8px; margin-top: 11px; }
  .sla .lab { font-size: 12px; color: #54687c; white-space: nowrap; }
  .blocks { display: flex; gap: 2px; flex: 1; }
  .blocks i { flex: 1; height: 14px; border-radius: 2px; background: #2fbf71; }
  .blocks i.down { background: #e8a09a; }
  .blocks i.na { background: #edf1f4; }
  .sla .pct { font-size: 12px; font-weight: 700; color: #1d9e5f; background: #e7f7ee; border-radius: 5px; padding: 1px 6px; white-space: nowrap; }
  .off-note { color: #a33; font-size: 12px; margin-top: 8px; }
</style>
</head>
<body>
<h1>我的服务器<small id="clock"></small></h1>
<div class="grid" id="grid"></div>
<script>
function fmtBytes(n, dec) {
  if (n === null || n === undefined) return "-";
  const u = ["B", "KiB", "MiB", "GiB", "TiB"];
  let i = 0; n = Number(n);
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return n.toFixed(dec === undefined ? (i === 0 ? 0 : 2) : dec) + " " + u[i];
}
function fmtSpeed(n) {
  const u = ["B/s", "KiB/s", "MiB/s", "GiB/s"];
  let i = 0; n = Number(n || 0);
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return (i === 0 ? Math.round(n) : n.toFixed(1)) + " " + u[i];
}
function fmtUptime(s) {
  if (!s) return "-";
  const d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  return d > 0 ? d + "d " + h + "h" : (h > 0 ? h + "h " + m + "m" : m + "m");
}
function barClass(p) { return p >= 90 ? "bad" : (p >= 70 ? "warn" : ""); }
function sparkSVG(data) {
  if (!data || data.length < 2) return '<svg width="100%" height="34"></svg>';
  const w = 300, h = 34, max = Math.max.apply(null, data) * 1.15 || 1;
  const pts = data.map((v, i) => (i / (data.length - 1) * w).toFixed(1) + "," + (h - 3 - v / max * (h - 8)).toFixed(1)).join(" ");
  return '<svg width="100%" height="34" viewBox="0 0 ' + w + ' ' + h + '" preserveAspectRatio="none">' +
    '<polyline points="' + pts + '" fill="none" stroke="#8fb8dd" stroke-width="1.5"/></svg>';
}
function render(servers) {
  document.getElementById("clock").textContent = "更新于 " + new Date().toLocaleTimeString("zh-CN");
  document.getElementById("grid").innerHTML = servers.map(function (s) {
    const memPct = s.mem_total ? s.mem_used / s.mem_total * 100 : 0;
    const diskPct = s.disk_total ? s.disk_used / s.disk_total * 100 : 0;
    const modeName = { tx: "仅出站 (Tx)", rx: "仅入站 (Rx)", both: "双向", max: "双向取大" }[s.monthly.mode] || s.monthly.mode;
    const tags = s.tags.map(t => '<span class="tag">' + t + '</span>').join("");
    const pills = (s.pings || []).map(function (p) {
      if (p.ms === null || p.ms === undefined) return '<span class="pill none">' + p.label + ' 超时</span>';
      const cls = p.ms < 150 ? "good" : (p.ms < 280 ? "mid" : "bad");
      return '<span class="pill ' + cls + '">' + p.label + ' ' + Math.round(p.ms) + 'ms</span>';
    }).join("");
    const blocks = (s.sla_blocks || []).map(b => '<i class="' + (b === null ? "na" : (b ? "" : "down")) + '"></i>').join("");
    const flagHtml = s.flag ? s.flag : (s.country && /^[a-z]{2}$/.test(s.country) ? \"<img class=flagimg src=https://flagcdn.com/w80/\" + s.country + \".png alt=\" + s.country.toUpperCase() + \">\" : "🖥️");
    return '<div class="card">' +
      '<div class="head"><span class="flag">' + flagHtml + '</span><span class="dot' + (s.online ? "" : " off") + '"></span>' +
      '<span class="name">' + s.name + '</span><span class="uptime">⏱ ' + fmtUptime(s.uptime_sec) + '</span></div>' +
      (tags ? '<div class="tags">' + tags + '</div>' : "") +
      '<div class="row"><div class="lab"><span>🖥 CPU (' + s.cores + 'C) ' + (s.cpu_model || "") + '</span><b>' + Number(s.cpu_pct).toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(s.cpu_pct) + '" style="width:' + Math.min(100, s.cpu_pct) + '%"></i></div></div>' +
      '<div class="row"><div class="lab"><span>🧠 内存 ' + fmtBytes(s.mem_used) + '/' + fmtBytes(s.mem_total) + '</span><b>' + memPct.toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(memPct) + '" style="width:' + memPct + '%"></i></div></div>' +
      '<div class="row"><div class="lab"><span>💽 磁盘 ' + fmtBytes(s.disk_used) + '/' + fmtBytes(s.disk_total) + '</span><b>' + diskPct.toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(diskPct) + '" style="width:' + diskPct + '%"></i></div></div>' +
      '<div class="spark">' + sparkSVG(s.spark) + '</div>' +
      '<div class="net"><span>↓ <b>' + fmtSpeed(s.rx_speed) + '</b></span><span>↑ <b>' + fmtSpeed(s.tx_speed) + '</b></span>' +
      '<span style="margin-left:auto">Load <b>' + Number(s.load1).toFixed(2) + '</b> · TCP <b>' + s.tcp + '</b></span></div>' +
      '<div class="month"><span>月流量（' + modeName + '）</span><span><b>' + fmtBytes(s.monthly.used) + ' / ' + fmtBytes(s.monthly.quota) + ' (' + s.monthly.pct.toFixed(1) + '%)</b> · ' + s.monthly.days_left + ' 天后重置</span></div>' +
      (pills ? '<div class="pings">' + pills + '</div>' : "") +
      '<div class="sla"><span class="lab">SLA (24h)</span><div class="blocks">' + blocks + '</div><span class="pct">' + s.sla_pct.toFixed(2) + '%</span></div>' +
      (s.online ? "" : '<div class="off-note">⚠ 已离线或尚未上报</div>') +
      '</div>';
  }).join("");
}
function tick() {
  fetch("/api/state").then(r => r.json()).then(render).catch(function () {});
}
tick();
setInterval(tick, 5000);
</script>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    cfg = None

    def log_message(self, *args):
        pass

    def _auth_ok(self):
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Basic "):
            return False
        try:
            user, _, pwd = base64.b64decode(auth[6:]).decode("utf-8").partition(":")
        except Exception:
            return False
        return user == self.cfg.get("dashboard_user", "admin") and secrets.compare_digest(pwd, self.cfg.get("dashboard_password", ""))

    def _need_auth(self):
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="Corg Panel"')
        self.end_headers()

    def do_GET(self):
        path = self.path.split("?")[0]
        maybe_reload_config(self.cfg)
        if path == "/api/state":
            if not self._auth_ok():
                return self._need_auth()
            now = int(time.time())
            data = [server_view(s, now) for s in self.cfg.get("servers", [])]
            body = json.dumps(data, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path == "/":
            if not self._auth_ok():
                return self._need_auth()
            body = DASHBOARD_HTML.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.end_headers()

    def do_POST(self):
        path = self.path.split("?")[0]
        maybe_reload_config(self.cfg)
        if path != "/api/report":
            self.send_response(404)
            self.end_headers()
            return
        token = self.headers.get("X-Token", "")
        srv = None
        for s in self.cfg.get("servers", []):
            if secrets.compare_digest(str(s.get("token", "")), token):
                srv = s
                break
        if srv is None:
            self.send_response(403)
            self.end_headers()
            return
        try:
            length = int(self.headers.get("Content-Length", 0))
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except Exception:
            self.send_response(400)
            self.end_headers()
            return
        cc = str(payload.get("country") or "").strip().lower()
        if len(cc) == 2 and cc.isalpha() and not srv.get("country"):
            srv["country"] = cc
            try:
                save_config(self.cfg)
            except Exception:
                pass
        handle_report(srv, payload)
        body = b'{"ok":true}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def add_server(server_id, name, country=""):
    cc = (country or "").strip().lower()
    if not (len(cc) == 2 and cc.isalpha()):
        cc = ""
    cfg = load_config() if os.path.exists(CONFIG_PATH) else {
        "port": 25800,
        "dashboard_user": "admin",
        "dashboard_password": secrets.token_urlsafe(12),
        "servers": [],
    }
    token = secrets.token_urlsafe(24)
    cfg.setdefault("servers", []).append({
        "id": server_id, "name": name, "token": token,
        "flag": "", "country": cc, "tags": [], "quota_gb": 0, "reset_day": 1, "net_mode": "tx",
    })
    save_config(cfg)
    print("已添加服务器:", server_id, name)
    print("该服务器的 Agent Token:", token)
    print("面板登录: 用户", cfg.get("dashboard_user", "admin"), "密码", cfg.get("dashboard_password"))


def main():
    if len(sys.argv) >= 4 and sys.argv[1] == "add-server":
        add_server(sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) >= 5 else "")
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "test-alert":
        cfg = load_config()
        notify(cfg, "✅ Corg Panel 告警测试：能收到这条，说明推送通道配好了。")
        print("测试告警已发出（发到哪个通道取决于 config.json 里 alerts 的配置）")
        return
    cfg = load_config()
    Handler.cfg = cfg
    try:
        _CFG_MTIME["t"] = os.path.getmtime(CONFIG_PATH)
    except OSError:
        pass
    port = int(cfg.get("port", 25800))
    threading.Thread(target=alert_loop, args=(cfg,), daemon=True).start()
    httpd = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    print("Corg Panel 已启动: http://0.0.0.0:%d  (服务器 %d 台)" % (port, len(cfg.get("servers", []))))
    httpd.serve_forever()


if __name__ == "__main__":
    main()
CORG_PANEL_PY_EOF
}

write_agent_sh() {
mkdir -p "$1"
cat > "$1/agent.sh" <<'CORG_AGENT_SH_EOF'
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
CORG_AGENT_SH_EOF
chmod +x "$1/agent.sh"
}

do_panel() {
need_root
write_panel_py "$DEST_PANEL"
if test ! -f "$DEST_PANEL/config.json"; then
python3 -c "import json,secrets; cfg={'port':25800,'dashboard_user':'admin','dashboard_password':secrets.token_urlsafe(12),'servers':[],'alerts':{'enabled':True,'traffic_thresholds':[80,90,100],'offline_minutes':5,'telegram':{'bot_token':'','chat_id':''},'serverchan_sendkey':'','webhook_url':''}}; open('/opt/corg-panel/config.json','w',encoding='utf-8').write(json.dumps(cfg,ensure_ascii=False,indent=2)); print('面板登录密码已生成:',cfg['dashboard_password'])"
else
echo "已有 config.json，保留原配置（密码在文件里）"
fi
cat > /etc/systemd/system/corg-panel.service <<'SVCEOF'
[Unit]
Description=Corg Panel (server monitor dashboard)
After=network.target

[Service]
Type=simple
WorkingDirectory=/opt/corg-panel
ExecStart=/usr/bin/python3 /opt/corg-panel/panel.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
systemctl enable --now corg-panel
local ip
ip=$(curl -s -m 5 ifconfig.me || echo "本机IP")
echo ""
echo "✅ 面板已启动：http://$ip:25800 （用户 admin，密码见上方或 config.json）"
echo "⚠ 记得在云厂商防火墙/安全组放行 25800 端口"
echo "下一步在本机给每台被监控服务器建档：bash setup.sh add dedirock-la 洛杉矶-DediRock"
}

do_agent() {
need_root
local url="${1:-}" token="${2:-}"
test -z "$url" && ask "面板地址（如 http://1.2.3.4:25800）：" url
test -z "$token" && ask "这台机的 Token（面板机上 add 时给的）：" token
if test -z "$url" || test -z "$token"; then
echo "面板地址和 Token 都不能为空" >&2
exit 1
fi
if command -v apt-get >/dev/null 2>&1; then
apt-get update -qq >/dev/null 2>&1 || true
apt-get install -y -qq curl iputils-ping iproute2 >/dev/null 2>&1 || true
fi
write_agent_sh "$DEST_AGENT"
cat > "$DEST_AGENT/agent.conf" <<CONFEOF
PANEL_URL=$url
TOKEN=$token
INTERVAL=20
PING_TARGETS="电信|202.102.134.68,联通|210.21.196.6,移动|211.136.192.6"
CONFEOF
cat > /etc/systemd/system/corg-agent.service <<'SVCEOF'
[Unit]
Description=Corg Panel Agent (metrics reporter, outbound only)
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/env bash /opt/corg-agent/agent.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
systemctl enable --now corg-agent
echo "✅ Agent 已启动，20 秒内刷新面板应该能看到这台机上线（systemctl status corg-agent 可查状态）"
}

do_add() {
need_root
local id="${1:-}" name="${2:-}" cc="${3:-}"
test -z "$id" && ask "服务器 ID（英文，如 dedirock-la）：" id
test -z "$name" && ask "显示名称（如 洛杉矶-DediRock）：" name
test -z "$cc" && ask "国家代码（两位，如 US/JP/CN，留空则由 Agent 自动识别）：" cc
cd "$DEST_PANEL" && python3 panel.py add-server "$id" "$name" "$cc"
}

do_extract() {
local dir="${1:-./corg-panel-src}"
write_panel_py "$dir"
write_agent_sh "$dir"
echo "已解出到 $dir（panel.py / agent.sh）"
}

uninstall_agent() {
need_root
systemctl stop corg-agent 2>/dev/null || true
systemctl disable corg-agent 2>/dev/null || true
rm -f /etc/systemd/system/corg-agent.service
systemctl daemon-reload 2>/dev/null || true
rm -rf "$DEST_AGENT"
echo "✔ Agent 已卸载：服务已停用并删除，$DEST_AGENT 已清空"
}

uninstall_panel() {
need_root
local purge="${1:-keep}"
systemctl stop corg-panel 2>/dev/null || true
systemctl disable corg-panel 2>/dev/null || true
rm -f /etc/systemd/system/corg-panel.service
systemctl daemon-reload 2>/dev/null || true
if test "$purge" = "purge"; then
rm -rf "$DEST_PANEL"
echo "✔ 面板已卸载：服务已删除，$DEST_PANEL（配置和历史数据）已一并删除"
else
echo "✔ 面板已卸载：服务已停用并删除；程序和数据保留在 $DEST_PANEL，重装面板即可恢复"
fi
}

do_uninstall() {
echo "卸载本机的 Corg Panel 组件："
echo "  1) 卸载 Agent（采集端）"
echo "  2) 卸载面板（保留数据，重装可恢复）"
echo "  3) 卸载面板（连数据一起删，彻底清除）"
echo "  0) 取消"
local c=""
ask "输入数字：" c
case "$c" in
1) uninstall_agent;;
2) uninstall_panel keep;;
3) uninstall_panel purge;;
*) echo "已取消";;
esac
}

menu() {
echo "Corg Panel 一键安装"
echo "  1) 在本机安装面板（主控）"
echo "  2) 在本机安装采集端（Agent）"
echo " 3) 给面板添加一台服务器（在面板机上运行）"
echo "  4) 卸载（Agent / 面板）"
echo " 0) 退出"
local choice=""
ask "输入数字：" choice
case "$choice" in
1) do_panel;;
2) do_agent;;
3) do_add;;
4) do_uninstall;;
*) echo "已退出";;
esac
}

case "${1:-menu}" in
panel) do_panel;;
agent) do_agent "${2:-}" "${3:-}";;
add) do_add "${2:-}" "${3:-}" "${4:-}";;
uninstall) do_uninstall;;
uninstall-agent) uninstall_agent;;
uninstall-panel) uninstall_panel keep;;
uninstall-panel-purge) uninstall_panel purge;;
extract) do_extract "${2:-}";;
*) menu;;
esac
