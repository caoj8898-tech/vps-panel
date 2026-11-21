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

need_panel() {
if test ! -f "$DEST_PANEL/config.json"; then
echo "⚠ 本机没有安装面板（面板的配置和数据都在面板机的 $DEST_PANEL 里），这个功能要在面板机上运行" >&2
return 1
fi
}

install_shortcut() {
# 把 setup.sh 自己装成系统命令 corg：以后输 corg 就能调出菜单
local self=""
self=$(readlink -f "$0" 2>/dev/null || echo "")
case "$self" in
*setup.sh|*/corg)
if test -f "$self"; then
if cp "$self" /usr/local/bin/corg 2>/dev/null; then
chmod +x /usr/local/bin/corg 2>/dev/null || true
echo "⌨ 快捷命令已装好：以后输 corg 就能打开这个菜单"
fi
fi
;;
esac
}

ask_secret() {
# ask_secret "提示" 变量名 —— 静默输入（给 Token 这类敏感内容用，不回显）
local prompt="$1" var="$2" val=""
if test -e /dev/tty; then
printf '%s' "$prompt" > /dev/tty
IFS= read -r -s val < /dev/tty || true
echo > /dev/tty
else
printf '%s' "$prompt"
read -r val || true
fi
printf -v "$var" '%s' "$val"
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
import hashlib
import hmac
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
    conn.execute("CREATE TABLE IF NOT EXISTS events (ts INTEGER, server_id TEXT, kind TEXT, text TEXT)")
    conn.execute("CREATE TABLE IF NOT EXISTS pairing (agent_id TEXT PRIMARY KEY, hostname TEXT, ip TEXT, first_ts INTEGER, last_ts INTEGER)")
    conn.execute("CREATE TABLE IF NOT EXISTS bindings (agent_id TEXT PRIMARY KEY, server_id TEXT)")
    return conn


def db_add_event(server_id, kind, text):
    try:
        conn = db()
        conn.execute("INSERT INTO events VALUES (?,?,?,?)", (int(time.time()), server_id, kind, text))
        conn.execute("DELETE FROM events WHERE rowid NOT IN (SELECT rowid FROM events ORDER BY ts DESC LIMIT 200)")
        conn.commit()
        conn.close()
    except Exception:
        pass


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


def monthly_used(srv, pkey, mrx, mtx):
    if str(srv.get("vnstat_period", "")) == pkey:
        mrx += int(srv.get("vnstat_rx", 0) or 0)
        mtx += int(srv.get("vnstat_tx", 0) or 0)
    mode = srv.get("net_mode", "tx")
    used = {"tx": mtx, "rx": mrx, "both": mrx + mtx, "max": max(mrx, mtx)}.get(mode, mtx)
    if str(srv.get("used_offset_period", "")) == pkey:
        used += int(srv.get("used_offset", 0) or 0)
    return used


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
            used = monthly_used(srv, pkey, mrx, mtx)
            pct = used / quota * 100
            for th in thresholds:
                key = "traffic:%s:%s:%s" % (sid, pkey, th)
                if pct >= float(th) and not alert_sent(key):
                    msg = "⚠️ 流量告警：%s 本周期已用 %.1f%%（%s / %s），达到 %s%% 阈值" % (name, pct, fmt_gb(used), fmt_gb(quota), th)
                    notify(cfg, msg)
                    mark_alert(key)
                    db_add_event(sid, "traffic", msg)
        # 离线 / 恢复
        last_ts = STATE.get(sid, {}).get("last_ts", 0)
        okey = "offline:%s" % sid
        if last_ts and now - last_ts > offline_sec:
            if not alert_sent(okey):
                msg = "🔴 离线告警：%s 已超过 %d 分钟没有上报，最后在线 %s" % (
                    name, int(offline_sec // 60), datetime.fromtimestamp(last_ts).strftime("%m-%d %H:%M"))
                notify(cfg, msg)
                mark_alert(okey)
                db_add_event(sid, "offline", msg)
        elif last_ts and alert_sent(okey):
            msg = "🟢 已恢复：%s 重新上线" % name
            notify(cfg, msg)
            clear_alert(okey)
            db_add_event(sid, "online", msg)
        # 磁盘告警：用到 90% 以上，每天最多提醒一次
        payload = STATE.get(sid, {}).get("payload", {})
        dtotal = float(payload.get("disk_total", 0) or 0)
        dused = float(payload.get("disk_used", 0) or 0)
        if dtotal > 0:
            dpct = dused / dtotal * 100
            dkey = "disk:%s:%s" % (sid, now_dt.strftime("%Y-%m-%d"))
            if dpct >= 90 and not alert_sent(dkey):
                msg = "💽 磁盘告警：%s 磁盘已用 %.1f%%（%s / %s），快满了" % (name, dpct, fmt_gb(dused), fmt_gb(dtotal))
                notify(cfg, msg)
                mark_alert(dkey)
                db_add_event(sid, "disk", msg)
        # 到期提醒：剩 7 / 3 / 1 天和已过期各提醒一次（同一到期日）
        exp = (srv.get("expire_date") or "").strip()
        if exp:
            try:
                exp_dt = datetime.strptime(exp, "%Y-%m-%d").date()
                days_left = (exp_dt - now_dt.date()).days
                if days_left < 0:
                    ekey = "expiry:%s:%s:past" % (sid, exp)
                    if not alert_sent(ekey):
                        msg = "⏰ 已过期：%s 已于 %s 到期（过期 %d 天），请尽快续费" % (name, exp, -days_left)
                        notify(cfg, msg)
                        mark_alert(ekey)
                        db_add_event(sid, "expiry", msg)
                else:
                    for th in (7, 3, 1, 0):
                        ekey = "expiry:%s:%s:%s" % (sid, exp, th)
                        if days_left <= th and not alert_sent(ekey):
                            if days_left == 0:
                                msg = "⏰ 今天到期：%s 今天（%s）到期，请尽快续费" % (name, exp)
                            else:
                                msg = "⏰ 即将到期：%s 将于 %s 到期，只剩 %d 天" % (name, exp, days_left)
                            notify(cfg, msg)
                            mark_alert(ekey)
                            db_add_event(sid, "expiry", msg)
                            break
            except ValueError:
                pass


def alert_loop(cfg):
    interval = float(cfg.get("alerts", {}).get("check_seconds", 60))
    while True:
        try:
            check_alerts(cfg)
        except Exception as e:
            print("告警检查出错:", e, file=sys.stderr)
        time.sleep(interval)


# ---------- 登录失败计数 ----------
LOGIN_FAILS = {}  # ip -> [ts, ...]（带错误密码的登录尝试）
LOGIN_ALERTED = {}  # ip -> 上次提醒 ts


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
def handle_report(srv, payload, cfg=None):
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
    vrx = payload.get("vnstat_rx")
    vtx = payload.get("vnstat_tx")
    if vrx is not None and vtx is not None and cfg is not None:
        try:
            if int(srv.get("reset_day", 1) or 1) == 1:
                pkey_v = period_start(datetime.fromtimestamp(now), 1).strftime("%Y-%m-%d")
                crx, ctx2 = db_get_monthly(srv["id"], pkey_v)
                off_rx = max(0, int(vrx) - crx)
                off_tx = max(0, int(vtx) - ctx2)
                if (str(srv.get("vnstat_period", "")) != pkey_v
                        or abs(int(srv.get("vnstat_rx", 0) or 0) - off_rx) > 1048576
                        or abs(int(srv.get("vnstat_tx", 0) or 0) - off_tx) > 1048576):
                    srv["vnstat_rx"] = off_rx
                    srv["vnstat_tx"] = off_tx
                    srv["vnstat_period"] = pkey_v
                    save_config(cfg)
        except Exception:
            pass
    os_name = str(payload.get("os") or "").strip()
    if os_name and cfg is not None and os_name != (srv.get("os") or ""):
        srv["os"] = os_name
        try:
            save_config(cfg)
        except Exception:
            pass
    ip = str(payload.get("ip") or "").strip()
    if ip and cfg is not None:
        old_ip = srv.get("last_ip") or ""
        if old_ip != ip:
            srv["last_ip"] = ip
            try:
                save_config(cfg)
            except Exception:
                pass
            if old_ip:
                msg = "🌐 IP 变更：%s 的出口 IP 从 %s 变成了 %s" % (srv.get("name", srv["id"]), old_ip, ip)
                if cfg.get("alerts", {}).get("enabled", True):
                    notify(cfg, msg)
                db_add_event(srv["id"], "ip", msg)
    db_insert_report(srv["id"], now, rx, tx)


def server_view(srv, now):
    st = STATE.get(srv["id"], {})
    p = st.get("payload", {})
    last_ts = st.get("last_ts", 0)
    online = bool(last_ts and now - last_ts <= 150)
    now_dt = datetime.fromtimestamp(now)
    ps = period_start(now_dt, srv.get("reset_day", 1))
    nr = next_reset(now_dt, srv.get("reset_day", 1))
    mrx, mtx = db_get_monthly(srv["id"], ps.strftime("%Y-%m-%d"))
    mode = srv.get("net_mode", "tx")
    used = monthly_used(srv, ps.strftime("%Y-%m-%d"), mrx, mtx)
    quota = float(srv.get("quota_gb", 0)) * (1024 ** 3)
    sla_pct, sla_blocks = db_sla(srv["id"], now) if last_ts else (0.0, [None] * 48)
    exp = (srv.get("expire_date") or "").strip()
    exp_days = None
    if exp:
        try:
            exp_days = (datetime.strptime(exp, "%Y-%m-%d").date() - now_dt.date()).days
        except ValueError:
            exp_days = None
    return {
        "id": srv["id"],
        "name": srv.get("name", srv["id"]),
        "flag": srv.get("flag", ""),
        "country": srv.get("country", ""),
        "tags": srv.get("tags", []),
        "online": online,
        "last_ts": last_ts,
        "cpu_model": p.get("cpu_model", ""),
        "os": p.get("os", "") or srv.get("os", ""),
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
        "ip": p.get("ip", "") or srv.get("last_ip", ""),
        "expire_date": exp,
        "expire_days": exp_days,
    }


# ---------- HTTP ----------
DASHBOARD_HTML = r"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="default">
<meta name="apple-mobile-web-app-title" content="__SITE_TITLE__">
<meta name="theme-color" content="__BG_COLOR__">
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
<title>__SITE_TITLE__</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { background: __BG_COLOR__; font-family: -apple-system, "PingFang SC", "Microsoft YaHei", sans-serif; color: #2b3440; padding: 18px; }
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
  .osline { font-size: 12px; color: #54687c; margin-top: 3px; }
  .sla { display: flex; align-items: center; gap: 8px; margin-top: 11px; }
  .sla .lab { font-size: 12px; color: #54687c; white-space: nowrap; }
  .blocks { display: flex; gap: 2px; flex: 1; }
  .blocks i { flex: 1; height: 14px; border-radius: 2px; background: #2fbf71; }
  .blocks i.down { background: #e8a09a; }
  .blocks i.na { background: #edf1f4; }
  .sla .pct { font-size: 12px; font-weight: 700; color: #1d9e5f; background: #e7f7ee; border-radius: 5px; padding: 1px 6px; white-space: nowrap; }
  .off-note { color: #a33; font-size: 12px; margin-top: 8px; }
  .summary { display: flex; gap: 8px; flex-wrap: wrap; margin: 0 2px 14px; }
  .summary span { font-size: 12.5px; color: #54687c; background: #fff; border: 1px solid #dde4ea; border-radius: 999px; padding: 4px 12px; }
  .summary b { color: #2b3440; }
  .pairbar { display: none; background: #fff7e6; border: 1px solid #f0d9a8; color: #8a6414; border-radius: 10px; padding: 9px 13px; font-size: 13px; margin: 0 2px 12px; }
  .events { margin-top: 18px; background: #fff; border: 1px solid #dde4ea; border-radius: 14px; padding: 12px 16px; }
  .events h2 { font-size: 13.5px; color: #3a4656; margin-bottom: 6px; }
  .events .ev { font-size: 12.5px; color: #54687c; padding: 3px 0; border-top: 1px dashed #edf1f4; }
  .events .et { color: #93a3b1; margin-right: 8px; }
  .tag.warn { color: #b35c12; background: #fdeeda; border-color: #f3d3ac; }
  .tag.bad { color: #b3352a; background: #fdeceb; border-color: #f3c1bb; }
</style>
</head>
<body>
<h1>__SITE_TITLE__<small id="clock"></small></h1>
<div class="pairbar" id="pairbar"></div>
<div class="summary" id="summary"></div>
<div class="grid" id="grid"></div>
<div class="events"><h2>最近事件</h2><div id="events"><div class="ev">暂无事件</div></div></div>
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
  const onlineN = servers.filter(s => s.online).length;
  let totalUsed = 0; servers.forEach(s => { totalUsed += s.monthly.used || 0; });
  let near = null; servers.forEach(s => { if (s.expire_days !== null && s.expire_days !== undefined && (near === null || s.expire_days < near.expire_days)) near = s; });
  document.getElementById("summary").innerHTML =
    "<span>在线 <b>" + onlineN + " / " + servers.length + "</b></span>" +
    "<span>本月总流量 <b>" + fmtBytes(totalUsed) + "</b></span>" +
    (near ? "<span>最近到期 <b>" + near.name + "</b>（" + (near.expire_days < 0 ? "已过期 " + (-near.expire_days) + " 天" : "剩 " + near.expire_days + " 天") + "）</span>" : "");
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
    let expTag = "";
    if (s.expire_days !== null && s.expire_days !== undefined) {
      if (s.expire_days < 0) expTag = '<span class="tag bad">已过期 ' + (-s.expire_days) + ' 天</span>';
      else if (s.expire_days <= 7) expTag = '<span class="tag warn">剩 ' + s.expire_days + ' 天到期</span>';
      else expTag = '<span class="tag">剩 ' + s.expire_days + ' 天到期</span>';
    }
    const flagHtml = s.flag ? s.flag : (s.country && /^[a-z]{2}$/.test(s.country) ? "<img class=flagimg src=https://flagcdn.com/w80/" + s.country + ".png alt=" + s.country.toUpperCase() + ">" : "🖥️");
    return '<div class="card">' +
      '<div class="head"><span class="flag">' + flagHtml + '</span><span class="dot' + (s.online ? "" : " off") + '"></span>' +
      '<span class="name">' + s.name + '</span><span class="uptime">⏱ ' + fmtUptime(s.uptime_sec) + '</span></div>' +
      (s.os ? '<div class="osline"><svg width=\"16\" height=\"16\" viewBox=\"0 0 24 24\" style=\"vertical-align:-2px;margin-right:4px\"><rect x=\"5\" y=\"4\" width=\"14\" height=\"11\" rx=\"1.5\" fill=\"#333e4d\"/><rect x=\"6.8\" y=\"5.8\" width=\"10.4\" height=\"7.4\" fill=\"#a8c8e8\"/><rect x=\"3\" y=\"16.5\" width=\"18\" height=\"2.6\" rx=\"1.3\" fill=\"#7a8794\"/><rect x=\"10.4\" y=\"17.1\" width=\"3.2\" height=\"1.4\" rx=\"0.7\" fill=\"#5b6672\"/></svg>' + s.os + '</div>' : "") +
      ((tags || expTag) ? '<div class="tags">' + tags + expTag + '</div>' : "") +
      '<div class="row"><div class="lab"><span><svg width=\"16\" height=\"16\" viewBox=\"0 0 24 24\" style=\"vertical-align:-2px;margin-right:4px\"><g fill=\"#cea83c\"><rect x=\"5.9\" y=\"0\" width=\"2.6\" height=\"3.8\"/><rect x=\"10.7\" y=\"0\" width=\"2.6\" height=\"3.8\"/><rect x=\"15.5\" y=\"0\" width=\"2.6\" height=\"3.8\"/><rect x=\"5.9\" y=\"20.2\" width=\"2.6\" height=\"3.8\"/><rect x=\"10.7\" y=\"20.2\" width=\"2.6\" height=\"3.8\"/><rect x=\"15.5\" y=\"20.2\" width=\"2.6\" height=\"3.8\"/><rect x=\"0\" y=\"5.9\" width=\"3.8\" height=\"2.6\"/><rect x=\"0\" y=\"10.7\" width=\"3.8\" height=\"2.6\"/><rect x=\"0\" y=\"15.5\" width=\"3.8\" height=\"2.6\"/><rect x=\"20.2\" y=\"5.9\" width=\"3.8\" height=\"2.6\"/><rect x=\"20.2\" y=\"10.7\" width=\"3.8\" height=\"2.6\"/><rect x=\"20.2\" y=\"15.5\" width=\"3.8\" height=\"2.6\"/></g><rect x=\"3.8\" y=\"3.8\" width=\"16.4\" height=\"16.4\" rx=\"2\" fill=\"#333e4d\"/><rect x=\"5.4\" y=\"5.4\" width=\"13.2\" height=\"1.8\" fill=\"#606f84\"/><rect x=\"7.8\" y=\"7.8\" width=\"8.4\" height=\"8.4\" fill=\"#70829a\"/><rect x=\"10\" y=\"10\" width=\"4\" height=\"4\" fill=\"#26313f\"/></svg>CPU (' + s.cores + 'C) ' + (s.cpu_model || "") + '</span><b>' + Number(s.cpu_pct).toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(s.cpu_pct) + '" style="width:' + Math.min(100, s.cpu_pct) + '%"></i></div></div>' +
      '<div class="row"><div class="lab"><span><svg width=\"16\" height=\"16\" viewBox=\"0 0 24 15\" style=\"vertical-align:-2px;margin-right:4px\"><rect x=\"0\" y=\"0\" width=\"24\" height=\"11\" rx=\"1.5\" fill=\"#228b4c\"/><rect x=\"1.5\" y=\"1.5\" width=\"21\" height=\"1.6\" fill=\"#40aa64\"/><g fill=\"#212b37\"><rect x=\"2.2\" y=\"3.4\" width=\"5.4\" height=\"5.4\"/><rect x=\"9.3\" y=\"3.4\" width=\"5.4\" height=\"5.4\"/><rect x=\"16.4\" y=\"3.4\" width=\"5.4\" height=\"5.4\"/></g><g fill=\"#4a5868\"><rect x=\"2.2\" y=\"3.4\" width=\"5.4\" height=\"1.4\"/><rect x=\"9.3\" y=\"3.4\" width=\"5.4\" height=\"1.4\"/><rect x=\"16.4\" y=\"3.4\" width=\"5.4\" height=\"1.4\"/></g><g fill=\"#e3b341\"><rect x=\"2.1\" y=\"11\" width=\"2.2\" height=\"3.6\"/><rect x=\"6.7\" y=\"11\" width=\"2.2\" height=\"3.6\"/><rect x=\"15.9\" y=\"11\" width=\"2.2\" height=\"3.6\"/><rect x=\"20.4\" y=\"11\" width=\"2.2\" height=\"3.6\"/></g></svg>内存 ' + fmtBytes(s.mem_used) + '/' + fmtBytes(s.mem_total) + '</span><b>' + memPct.toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(memPct) + '" style="width:' + memPct + '%"></i></div></div>' +
      '<div class="row"><div class="lab"><span>💽 磁盘 ' + fmtBytes(s.disk_used) + '/' + fmtBytes(s.disk_total) + '</span><b>' + diskPct.toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(diskPct) + '" style="width:' + diskPct + '%"></i></div></div>' +
      '<div class="spark">' + sparkSVG(s.spark) + '</div>' +
      '<div class="net"><span>↓ <b>' + fmtSpeed(s.rx_speed) + '</b></span><span>↑ <b>' + fmtSpeed(s.tx_speed) + '</b></span>' +
      (s.ip ? '<span>IP <b>' + s.ip + '</b></span>' : "") +
      '<span style="margin-left:auto">Load <b>' + Number(s.load1).toFixed(2) + '</b> · TCP <b>' + s.tcp + '</b></span></div>' +
      '<div class="month"><span>月流量（' + modeName + '）</span><span><b>' + fmtBytes(s.monthly.used) + ' / ' + fmtBytes(s.monthly.quota) + ' (' + s.monthly.pct.toFixed(1) + '%)</b> · ' + s.monthly.days_left + ' 天后重置</span></div>' +
      (pills ? '<div class="pings">' + pills + '</div>' : "") +
      '<div class="sla"><span class="lab">SLA (24h)</span><div class="blocks">' + blocks + '</div><span class="pct">' + s.sla_pct.toFixed(2) + '%</span></div>' +
      (s.online ? "" : '<div class="off-note">⚠ 已离线或尚未上报</div>') +
      '</div>';
  }).join("");
}
function renderEvents(list) {
  const box = document.getElementById("events");
  if (!list || !list.length) { box.innerHTML = '<div class="ev">暂无事件</div>'; return; }
  box.innerHTML = list.map(function (e) {
    const t = new Date(e.ts * 1000).toLocaleString("zh-CN", { hour12: false });
    return '<div class="ev"><span class="et">' + t + '</span>' + e.text + '</div>';
  }).join("");
}
function renderPairing(list) {
  const bar = document.getElementById("pairbar");
  if (!list || !list.length) { bar.style.display = "none"; bar.innerHTML = ""; return; }
  bar.style.display = "block";
  bar.innerHTML = "⏳ 有 <b>" + list.length + "</b> 台 Agent 在等绑定：" + list.map(x => x.hostname + "（" + x.ip + "）").join("、") + " —— 去面板机运行 setup.sh，在「服务器管理 → 待绑定的 Agent」里批准";
}
function tick() {
  fetch("/api/state").then(r => r.json()).then(render).catch(function () {});
  fetch("/api/events").then(r => r.json()).then(renderEvents).catch(function () {});
  fetch("/api/pairing").then(r => r.json()).then(renderPairing).catch(function () {});
}
tick();
setInterval(tick, 5000);
</script>
</body>
</html>
"""


ICON_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAALQAAAC0CAIAAACyr5FlAAAGQUlEQVR4nO3dTXMURRzH8dmtfT0m8SFU6cUkYJUIhiB48R3Ig1Vg4IIXCVglAiY+XHwHAsEqMHARLxosFYJW+XrWw1hxKrv/3XnomX//er+f6hPsdrr/80v3zOwk6X3w3T8ZMM5gOBx6jwGR6nsPAPEiHDARDpgIB0wDzkdhYeWAiXDANMgy9hWMx8oB04B1A5YBuwosbCswEQ6YCAdMhAMmrlZgGmR8uAID2wpMhAMmwgETJ6QwsXLAxGcrMLFywMTDPjCxcsDE1QpMnJDCxLYCE+GAaeA9gMC+//Cl0X98/9u/Y+hNTu/UN395jyGMO+MOZNHpKgc1bG+iEtlWph7Lkq9pozddvVNfv/AeQ1N3zsyVf/HpaStl2N6kya8clY7l1NeH7U2ddjjqHRvrXWF7S0B/mGWirclRuXNmrtXe0mjaKwdapRqOu40X82IPYXtLxmx/thJ27slVUnXlQAf63ic9ddrds2HW8Ltn54L3llKb9ec5wk4/sWKyrcBEOGDyv1q5d25+9B/f++pFR1++w33FeabVeT7PMbZYxf+KuXCViM7U7fb5hHrtu3dufux7AwreW9iZ+jafc47tEvWq+so4Sc/UIRxVqxBh1UpSn2k/Gw67bPXmv31uvtjJya29IJM/ubUXvLewM/Vtna4c2+cXXN7bvTRmyn0OmLq7Wmn+DbF9fmG/t7XGe8Ha1l5LvYWd6cxdrUCCcDiafLuPvjdsb2nod7NC3Q90knX//EKx27XNOkdlbXNv7CCD9NbSTF2a8MqRq3pEJ78+bG/q+t1cMgcc8WjnJzafl3zvic3nU4fasLe60xrD/UaH/MqRK3NEKx31gL3pSuen7POj9cNHL1v/5dibqHTCkQt75GYnB2P5P+xTmdyAa/OeaSLnHGiD3tPncgOuzX2mHa0cq1+G2bxD9dOelGbKtgKT3K+31hptE/4z7eizlWyYrd5+1nCsq7efuX/cMFMzVTohFRpqQ5HMtNNzjncbfEs1eW/30php1yek9WYeT73KS2CmDlcrVecfVb0qUZ+pz6Vs+SrEVq+qpGfaO3bzT6+v/eDCK5NfcPxWdPWqR3SmvWM3//AdwYMLr47+4/FbbpFtj9xM/cOBaHH7HCbCAZPgwz7oitLtc3SMbQWm1B4wruThxTHXlqMcbwX5mq1wlEzD5HfNTlbkHvap7OHF10J3+H9W0r5L1Dt643fvMbTlx48Dx8LyzhdpRiTNbaWzWBS/XHoRSS0cHcdi9EunFJF0wuEYi6KUIpLIfY5IkrEvtvHUI79yRHsYElhCem9/Lny1srMeaTKKjt5QzYfkn/HKm0Qysv8S7F+uGk31nGNnfdF7CBVojXafZDgUa604Zr1wKFY5Jzdysb9lL1ffA3bWF91rWL7xJFjndAqutK08uqS9bOSEZiETDqGaTqUyF5lwoHsaN8FUvtXKe3Rp0b2qU9tgqHN+lJj4Ky+wrTy+fMh7CK2If14C4YAXwgET4YAp9tvn8W/MTTy+fMi9whMat8+9RVz/9H+oKXrx1p9zDpgIB0z8fg5nMdeflQMmrla8RVx/Vg6YYg/HW5/95j2EFkU+u9jDAUeDsH9+HZVEXnxWDpi6+xtvtduR60+9q9SKI9efutd2cmPlgEkjHOktHhIz4va5D4mya6wcWZYdVvhWK0llLjLhyHRqOpnQLAYCPz6RGJ2CK60cWZYdvrbrPYRGtMYvFo5Mrb5FciOP/enzsW1FrcpZlq1c23WvW9Wmt3LktPKhNdp9ArfPrbayoVHxlY1d91rVa6orRy7+fMQ/wgnkf711Xv2frrzuPZCDpGORkzwhHW3LkR2J5Q2908/R1lu6+ot3JUN6cuUN3wEsb/zqO4CA5LeVA/Jj4xKRlGKR6y19mtTKUfTkk44isnw1tVjkUls5ivJj1mpEUo1FLuVw5IrHL0hQ0g5EUe/NdLeVqX4ul5WlmUnDAemvHBPM7FEvSfsOKVrFwz4wsXLAxNPnMLFywEQ4YCIcMPFrn2DihBQmthWY+PXWMLFywMQJKUysHDBxtQITKwdMhAMmwgETD/vAxAkpTGwrMBEOmAgHTIQDJj5bgYmrFZjYVmDiYR+YWDlgIhwwDfhoBRZWDpgIB0yEAybCARPhgOlfqs2Fb3hnjNsAAAAASUVORK5CYII="
)


LOGIN_HTML = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>登录 · Corg Panel</title>
<style>
body{font-family:-apple-system,system-ui,sans-serif;background:#eef1f4;margin:0;display:flex;align-items:center;justify-content:center;min-height:100vh}
.card{background:#fff;border-radius:14px;padding:28px 24px;width:min(320px,86vw);box-shadow:0 4px 24px rgba(0,0,0,.08)}
h1{font-size:19px;margin:0 0 14px;text-align:center}
label{display:block;font-size:13px;color:#666;margin:12px 0 6px}
input{width:100%;box-sizing:border-box;padding:11px;border:1px solid #d5dae0;border-radius:9px;font-size:16px}
button{width:100%;margin-top:20px;padding:12px;border:0;border-radius:9px;background:#2563eb;color:#fff;font-size:16px}
.err{color:#d33;font-size:13px;min-height:18px;text-align:center}
.tip{color:#999;font-size:12px;text-align:center;margin-top:14px}
</style>
</head>
<body>
<form class="card" method="post" action="/login">
<h1>Corg Panel 登录</h1>
<div class="err">__LOGIN_ERROR__</div>
<label>用户名</label>
<input name="username" autocomplete="username" autocapitalize="off" required>
<label>密码</label>
<input name="password" type="password" autocomplete="current-password" required>
<button type="submit">登录</button>
<div class="tip">登录一次，90 天内免输</div>
</form>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    cfg = None

    def log_message(self, *args):
        pass

    def _session_token(self, user, expiry):
        key = hashlib.sha256(("corg-session:" + str(self.cfg.get("dashboard_password", ""))).encode("utf-8")).digest()
        sig = hmac.new(key, ("%s:%d" % (user, expiry)).encode("utf-8"), hashlib.sha256).hexdigest()
        return "%d.%s" % (expiry, sig)

    def _session_ok(self):
        raw = self.headers.get("Cookie", "")
        token = ""
        for part in raw.split(";"):
            part = part.strip()
            if part.startswith("corg_session="):
                token = part[len("corg_session="):]
                break
        if not token or "." not in token:
            return False
        try:
            expiry = int(token.split(".", 1)[0])
        except Exception:
            return False
        if expiry <= int(time.time()):
            return False
        user = self.cfg.get("dashboard_user", "admin")
        return secrets.compare_digest(token, self._session_token(user, expiry))

    def _login_page(self, error=""):
        body = LOGIN_HTML.replace("__LOGIN_ERROR__", error).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _handle_login(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            form = urllib.parse.parse_qs(self.rfile.read(length).decode("utf-8"))
        except Exception:
            form = {}
        user = (form.get("username") or [""])[0]
        pwd = (form.get("password") or [""])[0]
        ok = user == self.cfg.get("dashboard_user", "admin") and secrets.compare_digest(pwd, self.cfg.get("dashboard_password", ""))
        if not ok:
            self._note_login_fail()
            return self._login_page("用户名或密码不对，请重试")
        expiry = int(time.time()) + 90 * 24 * 3600
        token = self._session_token(user, expiry)
        self.send_response(302)
        self.send_header("Location", "/")
        self.send_header("Set-Cookie", "corg_session=%s; Max-Age=%d; Path=/; HttpOnly; Secure; SameSite=Lax" % (token, 90 * 24 * 3600))
        self.end_headers()

    def _auth_ok(self):
        if self._session_ok():
            return True
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("Basic "):
            return False
        try:
            user, _, pwd = base64.b64decode(auth[6:]).decode("utf-8").partition(":")
        except Exception:
            return False
        ok = user == self.cfg.get("dashboard_user", "admin") and secrets.compare_digest(pwd, self.cfg.get("dashboard_password", ""))
        if not ok:
            self._note_login_fail()
        return ok

    def _note_login_fail(self):
        try:
            ip = self.client_address[0] if self.client_address else "?"
            now = int(time.time())
            fails = [t for t in LOGIN_FAILS.get(ip, []) if now - t < 600]
            fails.append(now)
            LOGIN_FAILS[ip] = fails
            if len(fails) >= 5 and now - LOGIN_ALERTED.get(ip, 0) > 3600:
                LOGIN_ALERTED[ip] = now
                msg = "🔐 登录告警：有人从 %s 连续 %d 次输错面板密码（10 分钟内），请留意" % (ip, len(fails))
                if self.cfg.get("alerts", {}).get("enabled", True):
                    notify(self.cfg, msg)
                db_add_event("", "login", msg)
        except Exception:
            pass

    def _need_auth(self):
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="Corg Panel"')
        self.end_headers()

    def do_GET(self):
        path = self.path.split("?")[0]
        maybe_reload_config(self.cfg)
        if path == "/login":
            return self._login_page()
        if path == "/apple-touch-icon.png":
            body = ICON_PNG
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path == "/api/state":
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
        elif path == "/api/events":
            if not self._auth_ok():
                return self._need_auth()
            conn = db()
            rows = conn.execute("SELECT ts, server_id, kind, text FROM events ORDER BY ts DESC LIMIT 30").fetchall()
            conn.close()
            data = [{"ts": r[0], "server_id": r[1], "kind": r[2], "text": r[3]} for r in rows]
            body = json.dumps(data, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path == "/api/pairing":
            if not self._auth_ok():
                return self._need_auth()
            conn = db()
            rows = conn.execute("SELECT agent_id, hostname, ip, last_ts FROM pairing ORDER BY first_ts").fetchall()
            conn.close()
            data = [{"agent_id": r[0], "hostname": r[1], "ip": r[2], "last_ts": r[3]} for r in rows]
            body = json.dumps(data, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path == "/":
            if not self._auth_ok():
                self.send_response(302)
                self.send_header("Location", "/login")
                self.end_headers()
                return
            title = str(self.cfg.get("site_title") or "Boss j的服务器")
            title = title.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")
            bg = str(self.cfg.get("bg_color") or "")
            if not valid_color(bg):
                bg = "#eef1f4"
            page = DASHBOARD_HTML.replace("__SITE_TITLE__", title).replace("__BG_COLOR__", bg)
            body = page.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.end_headers()

    def _send_json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _handle_pair(self):
        try:
            length = int(self.headers.get("Content-Length", 0))
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
        except Exception:
            return self._send_json({"status": "error"}, 400)
        agent_id = str(payload.get("agent_id") or "").strip()
        hostname = str(payload.get("hostname") or "").strip()[:64]
        valid = 8 <= len(agent_id) <= 64 and all(c.isalnum() or c in "-_" for c in agent_id)
        if not valid:
            return self._send_json({"status": "error"}, 400)
        now = int(time.time())
        ip = self.client_address[0] if self.client_address else ""
        conn = db()
        row = conn.execute("SELECT server_id FROM bindings WHERE agent_id=?", (agent_id,)).fetchone()
        if row:
            srv = None
            for s in self.cfg.get("servers", []):
                if s.get("id") == row[0]:
                    srv = s
                    break
            if srv is not None:
                conn.close()
                return self._send_json({"status": "bound", "server_id": srv["id"], "token": srv.get("token", "")})
            conn.execute("DELETE FROM bindings WHERE agent_id=?", (agent_id,))
            conn.commit()
        cnt = conn.execute("SELECT COUNT(*) FROM pairing").fetchone()[0]
        old = conn.execute("SELECT first_ts FROM pairing WHERE agent_id=?", (agent_id,)).fetchone()
        if old is None and cnt >= 50:
            conn.execute("DELETE FROM pairing WHERE agent_id IN (SELECT agent_id FROM pairing ORDER BY last_ts LIMIT 1)")
        conn.execute(
            "INSERT INTO pairing VALUES (?,?,?,?,?) ON CONFLICT(agent_id) DO UPDATE SET hostname=excluded.hostname, ip=excluded.ip, last_ts=excluded.last_ts",
            (agent_id, hostname, ip, now, now))
        conn.commit()
        conn.close()
        return self._send_json({"status": "pending"})

    def do_POST(self):
        path = self.path.split("?")[0]
        maybe_reload_config(self.cfg)
        if path == "/login":
            return self._handle_login()
        if path == "/api/pair":
            return self._handle_pair()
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
        handle_report(srv, payload, self.cfg)
        body = b'{"ok":true}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def add_server(server_id, name, country="", quota_gb="0", net_mode="tx", reset_day="1", expire_date=""):
    if (not server_id) or any(not (ch.isascii() and ch.isalnum()) and ch not in "-_" for ch in server_id):
        print("服务器 ID 只能用英文字母、数字、- 和 _（不能有空格或中文），如 oracle、dedirock-la")
        return
    cc = (country or "").strip().lower()
    if not (len(cc) == 2 and cc.isalpha()):
        cc = ""
    exp = (expire_date or "").strip()
    if exp:
        try:
            datetime.strptime(exp, "%Y-%m-%d")
        except ValueError:
            exp = ""
    try:
        q = float(quota_gb)
        if q == int(q):
            q = int(q)
    except (TypeError, ValueError):
        q = 0
    mode = (net_mode or "tx").strip().lower()
    if mode not in ("tx", "rx", "both", "max"):
        mode = "tx"
    try:
        rd = int(reset_day)
    except (TypeError, ValueError):
        rd = 1
    if rd < 1 or rd > 28:
        rd = 1
    cfg = load_config() if os.path.exists(CONFIG_PATH) else {
        "port": 25800,
        "dashboard_user": "admin",
        "dashboard_password": secrets.token_urlsafe(12),
        "servers": [],
    }
    token = secrets.token_urlsafe(24)
    cfg.setdefault("servers", []).append({
        "id": server_id, "name": name, "token": token,
        "flag": "", "country": cc, "tags": [], "quota_gb": q, "reset_day": rd, "net_mode": mode,
        "expire_date": exp, "last_ip": "",
    })
    save_config(cfg)
    mode_cn = {"tx": "仅出站", "both": "双向", "rx": "仅入站", "max": "双向取大"}.get(mode, mode)
    print("已添加服务器:", server_id, name)
    print("该服务器的 Agent Token:", token)
    print("流量设置: 上限 %s GB | 计费 %s | 每月 %s 号重置%s" % (q, mode_cn, rd, (" | 到期 " + exp) if exp else ""))
    print("面板登录: 用户", cfg.get("dashboard_user", "admin"), "密码", cfg.get("dashboard_password"))


def list_servers():
    cfg = load_config()
    servers = cfg.get("servers", [])
    if not servers:
        print("还没有任何服务器。")
        return
    for s in servers:
        extra = ""
        if (s.get("expire_date") or "").strip():
            extra += " | 到期 " + s["expire_date"]
        print("%s | %s | 上限 %s GB | 计费 %s | 每月%s号重置%s" % (
            s.get("id"), s.get("name"), s.get("quota_gb", 0),
            s.get("net_mode", "tx"), s.get("reset_day", 1), extra))


def set_quota(server_id, gb, mode):
    mode = (mode or "").strip().lower()
    if mode not in ("tx", "rx", "both", "max"):
        print("计费方式不对：只能是 tx（仅出站）/ both（双向）/ rx（仅入站）/ max（双向取大）")
        return
    try:
        gb_val = float(gb)
    except (TypeError, ValueError):
        print("流量数值不对：", gb)
        return
    if gb_val == int(gb_val):
        gb_val = int(gb_val)
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["quota_gb"] = gb_val
            s["net_mode"] = mode
            save_config(cfg)
            print("已设置：%s 上限 %s GB，计费 %s（只改了这一台，其他服务器不受影响）" % (server_id, gb_val, mode))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_reset(server_id, day):
    try:
        day_val = int(day)
    except (TypeError, ValueError):
        print("重置日不对，要填 1 到 28 的数字：", day)
        return
    if day_val < 1 or day_val > 28:
        print("重置日要在 1 到 28 之间（避开月底大小月问题）")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["reset_day"] = day_val
            save_config(cfg)
            print("已设置：%s 每月 %s 号重置流量（只改了这一台）" % (server_id, day_val))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def valid_color(v):
    if not v or not str(v).startswith("#"):
        return False
    h = str(v)[1:]
    if len(h) not in (3, 6):
        return False
    return all(ch in "0123456789abcdefABCDEF" for ch in h)


def appearance():
    cfg = load_config()
    print("左上角名称：%s" % (cfg.get("site_title") or "Boss j的服务器"))
    print("背景颜色：%s" % (cfg.get("bg_color") or "#eef1f4（默认）"))


def set_title(name):
    name = (name or "").strip()
    if not name:
        print("名称不能为空")
        return
    if len(name) > 40:
        print("名称太长了（最多 40 个字）")
        return
    cfg = load_config()
    cfg["site_title"] = name
    save_config(cfg)
    print("已改名：左上角名称现在是「%s」，刷新浏览器就能看到" % name)


def set_bg(color):
    color = (color or "").strip().lower()
    if not valid_color(color):
        print("颜色格式不对，要用十六进制，如 #eef1f4")
        return
    cfg = load_config()
    cfg["bg_color"] = color
    save_config(cfg)
    print("已设置背景颜色：%s，刷新浏览器就能看到" % color)


def login_info():
    cfg = load_config()
    print("当前登录名：%s" % (cfg.get("dashboard_user") or "admin"))
    print("当前密码：%s" % _mask(cfg.get("dashboard_password")))


def set_login(user, pwd):
    cfg = load_config()
    user = (user or "").strip()
    if user == "-":
        user = cfg.get("dashboard_user") or "admin"
    if not user or " " in user or len(user) > 32:
        print("登录名不对：不能为空、不能带空格、最多 32 个字符")
        return
    if not pwd or len(pwd) < 6:
        print("密码太短：至少 6 位")
        return
    if len(pwd) > 64:
        print("密码太长：最多 64 位")
        return
    cfg["dashboard_user"] = user
    cfg["dashboard_password"] = pwd
    save_config(cfg)
    print("已修改面板登录：登录名「%s」，密码已更新（%s）。不用重启面板，浏览器会要求用新登录名和密码重新登录" % (user, _mask(pwd)))


def _mask(v):
    v = str(v or "")
    if not v:
        return "(未设置)"
    if len(v) <= 6:
        return "****"
    return v[:3] + "****" + v[-3:]


def alerts_status():
    cfg = load_config()
    a = cfg.get("alerts", {})
    tg = a.get("telegram") or {}
    print("提醒总开关：%s" % ("开" if a.get("enabled", True) else "关"))
    print("Telegram: bot_token %s | chat_id %s" % (_mask(tg.get("bot_token")), tg.get("chat_id") or "(未设置)"))
    print("微信（ServerChan）: SendKey %s" % _mask(a.get("serverchan_sendkey")))
    print("Webhook: %s" % (a.get("webhook_url") or "(未设置)"))
    print("触发条件：流量用到 %s 时各提醒一次；离线超过 %s 分钟提醒" % (
        "/".join(str(x) + "%" for x in a.get("traffic_thresholds", [80, 90, 100])),
        a.get("offline_minutes", 5)))


def set_alert(args):
    cfg = load_config()
    a = cfg.setdefault("alerts", {})
    kind = args[0] if args else ""
    if kind == "telegram" and len(args) >= 3:
        a["telegram"] = {"bot_token": args[1], "chat_id": args[2]}
        a["enabled"] = True
        save_config(cfg)
        print("已设置 Telegram 推送，总开关已打开。可以发一条测试提醒验证。")
    elif kind == "serverchan" and len(args) >= 2:
        a["serverchan_sendkey"] = args[1]
        a["enabled"] = True
        save_config(cfg)
        print("已设置微信（ServerChan）推送，总开关已打开。可以发一条测试提醒验证。")
    elif kind == "webhook" and len(args) >= 2:
        a["webhook_url"] = args[1]
        a["enabled"] = True
        save_config(cfg)
        print("已设置 Webhook 推送，总开关已打开。")
    elif kind == "off":
        a["enabled"] = False
        save_config(cfg)
        print("提醒总开关已关闭（通道设置保留，随时可以再打开）。")
    elif kind == "on":
        a["enabled"] = True
        save_config(cfg)
        print("提醒总开关已打开。")
    else:
        print("用法: set-alert telegram <bot_token> <chat_id> | set-alert serverchan <SendKey> | set-alert webhook <URL> | set-alert off | set-alert on")


def set_expire(server_id, date_str):
    date_str = (date_str or "").strip()
    if date_str and date_str != "clear":
        try:
            datetime.strptime(date_str, "%Y-%m-%d")
        except ValueError:
            print("日期格式不对，要像 2027-11-18 这样（年-月-日），或用 clear 清除")
            return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["expire_date"] = "" if date_str == "clear" else date_str
            save_config(cfg)
            print("已设置：%s 的到期日为 %s（只改了这一台）" % (server_id, s["expire_date"] or "（已清除）"))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_country(server_id, cc):
    cc = (cc or "").strip().lower()
    if cc == "clear":
        cc = ""
    elif not (len(cc) == 2 and cc.isalpha()):
        print("国家代码不对，要两个英文字母（如 us、cn、jp），或用 clear 清除")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["country"] = cc
            save_config(cfg)
            print("已设置：%s 的国家代码为 %s（只改了这一台）" % (server_id, cc or "（已清除，恢复自动识别）"))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_offset(server_id, gb_str):
    try:
        gb = float(gb_str)
    except (TypeError, ValueError):
        print("数字不对，填服务商控制台显示的本月已用 GB 数（如 85.84），填 0 清除")
        return
    if gb < 0:
        print("不能填负数")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            ps = period_start(datetime.fromtimestamp(time.time()), s.get("reset_day", 1))
            s["used_offset"] = int(round(gb * (1024 ** 3)))
            s["used_offset_period"] = ps.strftime("%Y-%m-%d")
            save_config(cfg)
            print("已设置：%s 本周期已用流量起点为 %s（只对当前周期有效，下个周期自动清零）" % (server_id, fmt_gb(s["used_offset"])))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_reset(server_id, day_str):
    try:
        day = int(day_str)
    except (TypeError, ValueError):
        print("数字不对，填服务商每个月重置流量的日子（1-28）")
        return
    if day < 1 or day > 28:
        print("只能填 1-28（2 月最短，避免月底对不上）")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["reset_day"] = day
            save_config(cfg)
            print("已设置：%s 的流量每月 %d 号重置（和服务商周期对齐后，再用菜单 7 把已用流量补成控制台的数）" % (server_id, day))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def pair_list():
    conn = db()
    rows = conn.execute("SELECT agent_id, hostname, ip, last_ts FROM pairing ORDER BY first_ts").fetchall()
    conn.close()
    if not rows:
        print("（没有等待绑定的 Agent）")
        return
    for r in rows:
        print("%s | %s | %s" % (r[0], r[1] or "?", r[2] or "?"))


def pair_approve(agent_id, server_id):
    cfg = load_config()
    srv = None
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            srv = s
            break
    if srv is None:
        print("找不到 id 为 %s 的服务器，先建档再绑定" % server_id)
        return
    conn = db()
    row = conn.execute("SELECT hostname FROM pairing WHERE agent_id=?", (agent_id,)).fetchone()
    if row is None:
        conn.close()
        print("没有这个待绑定 Agent（它可能还没连上面板，或已被处理）")
        return
    conn.execute("INSERT OR REPLACE INTO bindings VALUES (?,?)", (agent_id, server_id))
    conn.execute("DELETE FROM pairing WHERE agent_id=?", (agent_id,))
    conn.commit()
    conn.close()
    db_add_event(server_id, "pair", "✅ 已绑定 Agent：%s（主机名 %s）绑定到 %s" % (agent_id[:8], row[0] or "?", srv.get("name", server_id)))
    print("已批准：Agent %s 绑定到 %s，它下一次联系面板（60 秒内）会自动领到 Token 开始上报" % (agent_id[:8], server_id))


def pair_reject(agent_id):
    conn = db()
    conn.execute("DELETE FROM pairing WHERE agent_id=?", (agent_id,))
    conn.commit()
    conn.close()
    print("已删除这条待绑定记录：%s" % agent_id[:12])


def remove_server(server_id):
    cfg = load_config()
    servers = cfg.get("servers", [])
    kept = [s for s in servers if s.get("id") != server_id]
    if len(kept) == len(servers):
        print("找不到 id 为 %s 的服务器，现在有：" % server_id)
        list_servers()
        return
    cfg["servers"] = kept
    save_config(cfg)
    try:
        conn = db()
        conn.execute("DELETE FROM reports WHERE server_id=?", (server_id,))
        conn.execute("DELETE FROM monthly WHERE server_id=?", (server_id,))
        conn.execute("DELETE FROM sent_alerts WHERE key LIKE ?", ("traffic:" + server_id + ":%",))
        conn.execute("DELETE FROM sent_alerts WHERE key=?", ("offline:" + server_id,))
        conn.execute("DELETE FROM bindings WHERE server_id=?", (server_id,))
        conn.commit()
        conn.close()
    except Exception:
        pass
    print("已删除服务器：%s（配置和它的历史流量记录都清掉了，其他服务器不受影响）" % server_id)


def main():
    if len(sys.argv) >= 4 and sys.argv[1] == "add-server":
        add_server(
            sys.argv[2], sys.argv[3],
            sys.argv[4] if len(sys.argv) >= 5 else "",
            sys.argv[5] if len(sys.argv) >= 6 else "0",
            sys.argv[6] if len(sys.argv) >= 7 else "tx",
            sys.argv[7] if len(sys.argv) >= 8 else "1",
            sys.argv[8] if len(sys.argv) >= 9 else "",
        )
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "test-alert":
        cfg = load_config()
        notify(cfg, "✅ Corg Panel 告警测试：能收到这条，说明推送通道配好了。")
        print("测试告警已发出（发到哪个通道取决于 config.json 里 alerts 的配置）")
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "list":
        list_servers()
        return
    if len(sys.argv) >= 5 and sys.argv[1] == "set-quota":
        set_quota(sys.argv[2], sys.argv[3], sys.argv[4])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-reset":
        set_reset(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "remove-server":
        remove_server(sys.argv[2])
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "alerts":
        alerts_status()
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "set-alert":
        set_alert(sys.argv[2:])
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "appearance":
        appearance()
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "set-title":
        set_title(" ".join(sys.argv[2:]))
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "set-bg":
        set_bg(sys.argv[2])
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "login-info":
        login_info()
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-login":
        set_login(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-expire":
        set_expire(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-country":
        set_country(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-offset":
        set_offset(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-reset":
        set_reset(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "pair-list":
        pair_list()
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "pair-approve":
        pair_approve(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "pair-reject":
        pair_reject(sys.argv[2])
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
CORG_AGENT_SH_EOF
chmod +x "$1/agent.sh"
}

do_panel() {
need_root
write_panel_py "$DEST_PANEL"
if test ! -f "$DEST_PANEL/config.json"; then
local lu="" lp="" lp2=""
ask "设置面板登录名（回车 = admin）：" lu
ask_secret "设置面板登录密码（至少 6 位；回车 = 系统自动生成）：" lp
if test -n "$lp"; then
ask_secret "再输一遍密码确认：" lp2
if test "$lp" != "$lp2" || test "${#lp}" -lt 6; then
echo "两次密码不一致或不足 6 位，改用系统自动生成"
lp=""
fi
fi
CORG_NEW_USER="${lu:-admin}" CORG_NEW_PASS="$lp" python3 -c "import json,secrets,os; u=os.environ.get('CORG_NEW_USER') or 'admin'; p=os.environ.get('CORG_NEW_PASS') or secrets.token_urlsafe(12); cfg={'port':25800,'dashboard_user':u,'dashboard_password':p,'servers':[],'alerts':{'enabled':True,'traffic_thresholds':[80,90,100],'offline_minutes':5,'telegram':{'bot_token':'','chat_id':''},'serverchan_sendkey':'','webhook_url':''}}; open('/opt/corg-panel/config.json','w',encoding='utf-8').write(json.dumps(cfg,ensure_ascii=False,indent=2)); print('面板登录已设置：用户',u,'| 密码',(p if not os.environ.get('CORG_NEW_PASS') else '你刚设置的那一个'))"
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
systemctl enable corg-panel
systemctl restart corg-panel
local ip
ip=$(curl -s -m 5 ifconfig.me || echo "本机IP")
echo ""
echo "✅ 面板已启动：http://$ip:25800 （登录名和密码见上方或 config.json）"
echo "⚠ 记得在云厂商防火墙/安全组放行 25800 端口"
echo "下一步在本机给每台被监控服务器建档：bash setup.sh add oracle-ram 甲骨文-RAM"
install_shortcut
}

do_agent() {
need_root
local url="${1:-}" token="${2:-}"
if test -z "$url" && test -f "$DEST_PANEL/config.json"; then
local yn=""
ask "检测到本机装有面板，要给本机面板里的一台服务器装 Agent 吗？选 y 自动带入 Token（推荐）；选 N 要自己填面板地址和 Token（或走自动绑定）。(y/N)：" yn
case "$yn" in
y|Y)
local sid=""
sid=$(pick_server)
if test -n "$sid"; then
url="http://127.0.0.1:25800"
token=$(python3 -c "import json,sys; c=json.load(open('$DEST_PANEL/config.json')); print([s.get('token','') for s in c.get('servers',[]) if s.get('id')==sys.argv[1]][0])" "$sid" 2>/dev/null)
test -n "$token" && echo "已自动带入 $sid 的 Token，不用复制粘贴"
fi
;;
esac
fi
test -z "$url" && ask "面板地址（如 https://mypanel.corg.cc.cd 或 http://1.2.3.4:25800）：" url
if test -z "$url"; then
echo "面板地址不能为空" >&2
exit 1
fi
if test -z "$token"; then
ask "这台机的 Token（回车 = 自动绑定模式，不用粘贴，去面板批准即可）：" token
fi
if command -v apt-get >/dev/null 2>&1; then
apt-get update -qq >/dev/null 2>&1 || true
apt-get install -y -qq curl iputils-ping iproute2 vnstat >/dev/null 2>&1 || true
systemctl enable --now vnstat >/dev/null 2>&1 || true
fi
write_agent_sh "$DEST_AGENT"
cat > "$DEST_AGENT/agent.conf" <<CONFEOF
PANEL_URL=$url
TOKEN=$token
INTERVAL=60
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
systemctl enable corg-agent
systemctl restart corg-agent
if test -n "$token"; then
echo "✅ Agent 已启动，60 秒内刷新面板应该能看到这台机上线（systemctl status corg-agent 可查状态）"
else
echo "✅ Agent 已启动（自动绑定模式）：去面板机运行 setup.sh，在「服务器管理 → 待绑定的 Agent」里批准这台机，它会自动领到 Token 开始上报，全程不用粘贴"
fi
install_shortcut
}

do_add() {
need_root
need_panel || return
local id="${1:-}" name="${2:-}" cc="${3:-}" gb="${4:-}" mode="${5:-}" rd="${6:-}" exp="${7:-}"
test -z "$id" && ask "服务器 ID（英文，如 oracle-ram）：" id
test -z "$name" && ask "显示名称（如 甲骨文-RAM）：" name
test -z "$cc" && ask "国家代码（两位，如 US/JP/CN，留空则由 Agent 自动识别）：" cc
test -z "$gb" && ask "流量上限（GB，如 2048 是 2T，10240 是 10T；回车=0 不设上限）：" gb
test -z "$gb" && gb="0"
if test -z "$mode"; then
echo "计费方式：1) 仅出站（甲骨文这种）  2) 双向（入+出合计）"
ask "输入数字（回车=1）：" mode
fi
case "$mode" in
2|both) mode="both";;
*) mode="tx";;
esac
test -z "$rd" && ask "每月几号重置流量？（1-28，回车=1号）：" rd
test -z "$rd" && rd="1"
test -z "$exp" && ask "到期日（格式 2027-11-18，到期前会自动提醒；回车跳过）：" exp
cd "$DEST_PANEL" && python3 panel.py add-server "$id" "$name" "$cc" "$gb" "$mode" "$rd" "$exp"
}

do_quota() {
need_root
cd "$DEST_PANEL" || return
if test -n "${1:-}"; then
python3 panel.py set-quota "$1" "$2" "$3"
return
fi
while true; do
echo "当前服务器（数字选机）："
python3 panel.py list | awk -F'|' '{gsub(/^ +| +$/, "", $1); gsub(/^ +| +$/, "", $2); printf "  %d) %s (%s)\n", NR, $1, $2}'
local n="" sid=""
ask "输入序号（直接回车结束）：" n
test -z "$n" && break
sid=$(python3 panel.py list | awk -F'|' -v n="$n" 'NR==n {gsub(/^ +| +$/, "", $1); print $1}')
if test -z "$sid"; then
echo "没有这个序号，重新选"
continue
fi
local gb=""
ask "$sid 的流量上限（GB，如 2048 是 2T，10240 是 10T）：" gb
test -z "$gb" && continue
local mc="" mode="tx"
echo "计费方式：1) 仅出站（甲骨文这种）  2) 双向（入+出合计）"
ask "输入数字（回车=1）：" mc
test "$mc" = "2" && mode="both"
python3 panel.py set-quota "$sid" "$gb" "$mode"
local rd=""
ask "每月几号重置流量？（1-28，回车跳过不改）：" rd
test -n "$rd" && python3 panel.py set-reset "$sid" "$rd"
echo "现在的状态："
python3 panel.py list
done
}

do_del() {
need_root
local id="${1:-}"
cd "$DEST_PANEL" || return
if test -n "$id"; then
local yn=""
ask "确认删除 $id？它的历史流量记录也会清掉（y/N）：" yn
case "$yn" in
y|Y) python3 panel.py remove-server "$id";;
*) echo "已取消";;
esac
return
fi
while true; do
echo "当前服务器（数字选机）："
python3 panel.py list | awk -F'|' '{gsub(/^ +| +$/, "", $1); gsub(/^ +| +$/, "", $2); printf "  %d) %s (%s)\n", NR, $1, $2}'
local n="" sid=""
ask "输入要删除的序号（直接回车结束）：" n
test -z "$n" && break
sid=$(python3 panel.py list | awk -F'|' -v n="$n" 'NR==n {gsub(/^ +| +$/, "", $1); print $1}')
if test -z "$sid"; then
echo "没有这个序号，重新选"
continue
fi
local yn=""
ask "确认删除 $sid？它的历史流量记录也会清掉（y/N）：" yn
case "$yn" in
y|Y) python3 panel.py remove-server "$sid"; echo "提醒：记得去那台机上用菜单 4 把 Agent 也卸载掉";;
*) echo "已取消";;
esac
done
}

do_alerts() {
need_root
need_panel || return
cd "$DEST_PANEL" || return
while true; do
echo "提醒推送设置（流量快用完、服务器离线时通知你）："
python3 panel.py alerts
echo "  1) 设置 Telegram"
echo "  2) 设置微信（ServerChan）"
echo "  3) 设置 Webhook"
echo "  4) 发送一条测试提醒"
echo "  5) 打开 / 关闭提醒总开关"
echo "  0) 返回主菜单"
local c=""
ask "输入数字：" c
case "$c" in
1)
local tk="" cid=""
ask "Telegram Bot Token（找 @BotFather 建机器人拿到）：" tk
ask "Chat ID（你和机器人的聊天 ID）：" cid
if test -n "$tk" && test -n "$cid"; then
python3 panel.py set-alert telegram "$tk" "$cid"
else
echo "没填完整，未设置"
fi
;;
2)
local sk=""
ask "ServerChan SendKey（在 sct.ftqq.com 登录后获取，推送到微信）：" sk
if test -n "$sk"; then
python3 panel.py set-alert serverchan "$sk"
else
echo "没填，未设置"
fi
;;
3)
local url=""
ask "Webhook URL：" url
if test -n "$url"; then
python3 panel.py set-alert webhook "$url"
else
echo "没填，未设置"
fi
;;
4) python3 panel.py test-alert;;
5)
local sw=""
ask "输入 on 打开 / off 关闭：" sw
case "$sw" in
on) python3 panel.py set-alert on;;
off) python3 panel.py set-alert off;;
*) echo "没改";;
esac
;;
*) break;;
esac
done
}

do_list() {
need_root
cd "$DEST_PANEL" || return
python3 panel.py list
local x=""
ask "按回车返回主菜单：" x
}

do_login() {
need_root
need_panel || return
cd "$DEST_PANEL" || return
python3 panel.py login-info
local nu="" p1="" p2=""
ask "输入新的登录名（回车 = 不改登录名，只改密码）：" nu
ask_secret "输入新密码（不显示，至少 6 位；直接回车取消）：" p1
if test -z "$p1"; then
echo "已取消，登录名和密码都没改"
return
fi
ask_secret "再输一遍新密码确认：" p2
if test "$p1" != "$p2"; then
echo "两次输入的密码不一致，没改"
return
fi
if test -z "$nu"; then
nu="-"
fi
python3 panel.py set-login "$nu" "$p1"
}

do_title() {
need_root
cd "$DEST_PANEL" || return
python3 panel.py appearance
local nm=""
ask "输入新的左上角名称（回车取消）：" nm
test -n "$nm" && python3 panel.py set-title "$nm"
}

do_bg() {
need_root
cd "$DEST_PANEL" || return
python3 panel.py appearance
echo "选背景颜色（面板是浅色界面，深色背景会看不清字）："
echo "  1) 默认浅灰蓝 #eef1f4"
echo "  2) 纯白 #ffffff"
echo "  3) 米白 #f7f3ea"
echo "  4) 浅蓝 #e3ecf7"
echo "  5) 浅绿 #e6f2e8"
echo "  6) 浅紫 #ece7f5"
echo "  7) 自定义（自己输十六进制颜色）"
echo "  0) 返回"
local c="" col=""
ask "输入数字：" c
case "$c" in
1) col="#eef1f4";;
2) col="#ffffff";;
3) col="#f7f3ea";;
4) col="#e3ecf7";;
5) col="#e6f2e8";;
6) col="#ece7f5";;
7) ask "输入颜色值（#开头，如 #ffd9d9）：" col;;
*) return;;
esac
test -n "$col" && python3 panel.py set-bg "$col"
}

pick_server() {
cd "$DEST_PANEL" || return
python3 panel.py list | awk -F'|' '{printf "  %d) %s（%s）\n", NR, $1, $2}' > /dev/tty
local n=""
ask "输入序号：" n
case "$n" in
*[!0-9]*|"") return;;
esac
python3 panel.py list | sed -n "${n}p" | cut -d'|' -f1 | sed 's/^ *//; s/ *$//'
}

do_expire() {
need_root
cd "$DEST_PANEL" || return
echo "现在面板里的服务器："
local sid=""
sid=$(pick_server)
test -z "$sid" && return
local d=""
ask "到期日（格式 2027-11-18，回车跳过，输 clear 清除）：" d
test -z "$d" && return
python3 panel.py set-expire "$sid" "$d"
}

do_country() {
need_root
cd "$DEST_PANEL" || return
echo "现在面板里的服务器："
local sid=""
sid=$(pick_server)
test -z "$sid" && return
local cc=""
ask "国家代码（两个英文字母，如 us、cn、jp；输 clear 清除，恢复自动识别）：" cc
test -z "$cc" && return
python3 panel.py set-country "$sid" "$cc"
}

do_offset() {
need_root
cd "$DEST_PANEL" || return
echo "现在面板里的服务器："
local sid=""
sid=$(pick_server)
test -z "$sid" && return
local gb=""
ask "服务商控制台显示的本月已用流量（GB，如 85.84；填 0 清除）：" gb
test -z "$gb" && return
python3 panel.py set-offset "$sid" "$gb"
}

do_reset() {
need_root
cd "$DEST_PANEL" || return
echo "现在面板里的服务器："
local sid=""
sid=$(pick_server)
test -z "$sid" && return
local day=""
ask "服务商每月几号重置流量（1-28，如周期每月 25 号重置就填 25）：" day
test -z "$day" && return
python3 panel.py set-reset "$sid" "$day"
}

do_pair() {
need_root
cd "$DEST_PANEL" || return
while true; do
local lst=""
lst=$(python3 panel.py pair-list)
case "$lst" in
*没有等待绑定*) echo "$lst"; return;;
esac
echo "等待绑定的 Agent："
printf '%s\n' "$lst" | awk '{printf "  %d) %s\n", NR, $0}'
local n=""
ask "输入要处理的序号（回车返回）：" n
test -z "$n" && return
local aid=""
aid=$(printf '%s\n' "$lst" | sed -n "${n}p" | cut -d'|' -f1 | tr -d ' ')
test -z "$aid" && return
local how=""
ask "1) 新建服务器档案并绑定  2) 绑到已有服务器  3) 拒绝（删掉这条）  回车取消：" how
case "$how" in
1)
echo "提醒：如果这台机已用菜单 2 建过档案，在下面 ID 处直接回车返回，改选 2) 绑到已有服务器，否则会出现两条一样的记录"
local nid="" nm="" gb="" m="" rd="" mode="tx"
ask "新服务器 ID（英文小写，如 oracle）：" nid
test -z "$nid" && continue
ask "显示名称（如 甲骨文）：" nm
ask "流量上限 GB（回车=0 不设上限）：" gb
ask "计费方式 1=仅出站 2=双向（回车=1）：" m
test "$m" = "2" && mode="both"
ask "每月几号重置（回车=1）：" rd
python3 panel.py add-server "$nid" "${nm:-$nid}" "" "${gb:-0}" "$mode" "${rd:-1}"
python3 panel.py pair-approve "$aid" "$nid"
;;
2)
local sid=""
sid=$(pick_server)
test -n "$sid" && python3 panel.py pair-approve "$aid" "$sid"
;;
3) python3 panel.py pair-reject "$aid";;
*) ;;
esac
done
}

do_servers() {
need_panel || return
while true; do
echo "服务器管理："
echo "  1) 查看所有服务器"
echo "  2) 设置流量上限"
echo "  3) 设置到期日"
echo "  4) 待绑定的 Agent（自动绑定批准）"
echo "  5) 删除一台服务器"
echo "  6) 设置国家代码（国旗）"
echo "  7) 设置本月已用流量（和服务商控制台对齐）"
echo "  8) 设置流量重置日（对齐服务商周期）"
echo "  0) 返回主菜单"
local c=""
ask "输入数字：" c
case "$c" in
1) do_list;;
2) do_quota;;
3) do_expire;;
4) do_pair;;
5) do_del;;
6) do_country;;
7) do_offset;;
8) do_reset;;
*) return;;
esac
done
}

do_looks() {
need_panel || return
while true; do
echo "面板外观设置："
echo "  1) 修改左上角名称"
echo "  2) 修改背景颜色"
echo "  0) 返回主菜单"
local c=""
ask "输入数字：" c
case "$c" in
1) do_title;;
2) do_bg;;
*) return;;
esac
done
}

do_export() {
need_root
local f="/opt/corg-panel-backup-$(date +%Y-%m-%d_%H%M%S).tar.gz"
if tar -czf "$f" -C /opt corg-panel 2>/dev/null; then
echo "✅ 备份已导出：$f"
echo "导出日期：$(date +%Y-%m-%d)，大小：$(du -h "$f" | cut -f1)"
echo "里面是面板的全部配置和历史数据。把这个文件再存一份到别的地方（网盘、自己电脑），才算真备份。"
else
echo "导出失败，请确认 /opt/corg-panel 存在" >&2
fi
local x=""
ask "按回车返回：" x
}

do_restore() {
need_root
local files=()
local f=""
for f in /opt/corg-panel-backup-*.tar.gz; do
test -f "$f" && files+=("$f")
done
if test ${#files[@]} -eq 0; then
echo "在 /opt/ 下没找到备份文件（文件名像 corg-panel-backup-2026-11-18_154743.tar.gz）"
echo "先把备份文件传到这台机的 /opt/ 目录下，再来恢复。"
local x=""
ask "按回车返回：" x
return
fi
echo "找到这些备份文件："
local i=1
for f in "${files[@]}"; do
echo "  $i) $f（大小 $(du -h "$f" | cut -f1)）"
i=$((i+1))
done
local n=""
ask "输入要恢复的序号（回车取消）：" n
case "$n" in
*[!0-9]*|"") return;;
esac
local target="${files[$((n-1))]}"
test -z "$target" && return
if ! tar -tzf "$target" 2>/dev/null | grep -q "corg-panel/config.json"; then
echo "这个文件不像面板备份（里面没有 corg-panel/config.json），已取消" >&2
return
fi
echo "⚠️ 恢复会把面板现在的数据（服务器档案、历史流量、提醒设置）全部换成这个备份里的状态：$target"
local yn=""
ask "确定恢复吗？(y/N)：" yn
case "$yn" in
y|Y) ;;
*) echo "已取消"; return;;
esac
echo "先自动备份一份当前数据（恢复错了还能退回来）…"
tar -czf "/opt/corg-panel-backup-$(date +%Y-%m-%d_%H%M%S)-before-restore.tar.gz" -C /opt corg-panel 2>/dev/null
systemctl stop corg-panel 2>/dev/null
tar -xzf "$target" -C /opt
systemctl start corg-panel 2>/dev/null
sleep 1
if systemctl is-active --quiet corg-panel 2>/dev/null; then
echo "✅ 恢复完成，面板已重新启动，刷新网页看看数据对不对"
else
echo "⚠️ 文件已恢复，但面板服务没起来：运行 systemctl status corg-panel 看一下；实在不行就把刚才自动备份的 before-restore 文件再恢复回来" >&2
fi
local x=""
ask "按回车返回：" x
}

do_backup_menu() {
need_panel || return
while true; do
echo "数据备份与恢复："
echo "  1) 导出备份（把面板数据打包成一个文件，文件名带日期）"
echo "  2) 从备份文件恢复"
echo "  0) 返回主菜单"
local c=""
ask "输入数字：" c
case "$c" in
1) do_export;;
2) do_restore;;
*) return;;
esac
done
}

do_tunnel() {
need_root
need_panel || return
echo "把面板绑定到一个 Cloudflare 隧道域名：绑完用 https://域名 就能打开面板，不用记 IP，也不用暴露端口。"
echo "前提：先在 Cloudflare Zero Trust 后台建好隧道，并给这个域名加好路由（公共主机名 → 服务 http://localhost:25800），拿到隧道 Token 再回来填。"
local domain="${1:-}" token=""
test -z "$domain" && ask "隧道域名（如 mypanel.corg.cc.cd）：" domain
test -z "$domain" && return
ask_secret "粘贴隧道 Token（输入不显示，粘完按回车）：" token
if test -z "$token"; then
echo "Token 不能为空" >&2
return
fi
if ! command -v cloudflared >/dev/null 2>&1; then
echo "正在安装 cloudflared…"
local arch="amd64"
case "$(uname -m)" in
aarch64|arm64) arch="arm64";;
esac
if ! curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$arch.deb" -o /tmp/cloudflared.deb; then
echo "下载 cloudflared 失败，检查这台机的网络" >&2
return
fi
dpkg -i /tmp/cloudflared.deb >/dev/null 2>&1 || apt-get install -f -y >/dev/null 2>&1
rm -f /tmp/cloudflared.deb
fi
if ! command -v cloudflared >/dev/null 2>&1; then
echo "cloudflared 安装失败" >&2
return
fi
systemctl stop corg-tunnel 2>/dev/null || true
local cfbin=""
cfbin=$(command -v cloudflared)
cat > /etc/systemd/system/corg-tunnel.service <<SVCEOF
[Unit]
Description=Corg Panel Cloudflare Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$cfbin --no-autoupdate tunnel run --token $token
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SVCEOF
token=""
systemctl daemon-reload || true
systemctl enable corg-tunnel >/dev/null 2>&1 || true
systemctl restart corg-tunnel || true
sleep 3
if ! systemctl is-active --quiet corg-tunnel; then
echo "⚠️ 隧道服务没启动起来，运行 systemctl status corg-tunnel 看一下" >&2
return
fi
echo "✅ 隧道服务已启动，正在验证域名能不能打开面板…"
local code=""
code=$(curl -s -o /dev/null -w "%{http_code}" -m 15 "https://$domain/" 2>/dev/null)
case "$code" in
401|200|301|302|307|308)
echo "✅ 绑定并激活成功！现在打开 https://$domain 就是你的面板（如果先弹登录框，那是面板密码，正常）"
;;
000)
echo "⚠️ 隧道服务在跑，但域名暂时访问不到：多半是 Cloudflare 后台还没给这个域名加路由（公共主机名 → http://localhost:25800），加上后等一分钟再刷新" >&2
;;
*)
echo "⚠️ 隧道已连上，但域名返回状态 $code：检查 Cloudflare 后台路由是否指向 http://localhost:25800、以及面板服务是否在运行" >&2
;;
esac
local x=""
ask "按回车返回主菜单：" x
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

uninstall_all() {
local purge="${1:-keep}"
uninstall_agent
uninstall_panel "$purge"
echo "✔ 已全部卸载：本机的 Agent 和面板都移除了（其他机器上的 Agent 不受影响，要在各自机器上卸）"
}

do_uninstall() {
echo "卸载本机的 Corg Panel 组件："
echo "  1) 卸载 Agent（采集端）"
echo "  2) 卸载面板（保留数据，重装可恢复）"
echo "  3) 卸载面板（连数据一起删，彻底清除）"
echo "  4) 全部卸载：Agent + 面板（保留面板数据）"
echo "  5) 全部卸载：Agent + 面板（连数据一起删，彻底清除）"
echo "  0) 取消"
local c=""
ask "输入数字：" c
case "$c" in
1) uninstall_agent;;
2) uninstall_panel keep;;
3) uninstall_panel purge;;
4) uninstall_all keep;;
5) uninstall_all purge;;
*) echo "已取消";;
esac
}

menu() {
echo "Corg Panel 一键安装（版本 20261118.17）"
echo "  1) 在本机安装面板（主控）"
echo "  2) 给面板添加一台服务器（在面板机上运行）"
echo " 3) 在本机安装采集端（Agent）"
echo "  4) 服务器管理（子菜单：在面板机上运行）"
echo "  5) 提醒推送设置（子菜单：在面板机上运行）"
echo "  6) 面板外观设置（子菜单：在面板机上运行）"
echo "  7) 数据备份与恢复（子菜单：在面板机上运行）"
echo "  8) 卸载（Agent / 面板）"
echo "  9) 绑定域名隧道（Cloudflare：在面板机上运行）"
echo "  10) 修改面板登录名和密码（在面板机上运行）"
echo " 0) 退出"
local choice=""
ask "输入数字：" choice
case "$choice" in
1) do_panel; return 1;;
2) do_add; return 0;;
3) do_agent; return 1;;
4) do_servers; return 0;;
5) do_alerts; return 0;;
6) do_looks; return 0;;
7) do_backup_menu; return 0;;
8) do_uninstall; return 1;;
9) do_tunnel; return 0;;
10) do_login; return 0;;
*) echo "已退出"; return 1;;
esac
}

if test -f "$0"; then
  if test "$0" != "/usr/local/bin/corg"; then
    cp "$0" /usr/local/bin/corg 2>/dev/null || true
    chmod +x /usr/local/bin/corg 2>/dev/null || true
  fi
fi

case "${1:-menu}" in
panel) do_panel;;
agent) do_agent "${2:-}" "${3:-}";;
add) do_add "${2:-}" "${3:-}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" "${8:-}";;
list) cd "$DEST_PANEL" && python3 panel.py list;;
quota) do_quota "${2:-}" "${3:-}" "${4:-}";;
del) do_del "${2:-}";;
alerts) do_alerts;;
title) do_title;;
bg) do_bg;;
login) do_login;;
servers) do_servers;;
looks) do_looks;;
backup) do_backup_menu;;
export) do_export;;
restore) do_restore;;
tunnel) do_tunnel "${2:-}";;
expire) do_expire;;
pair) do_pair;;
uninstall) do_uninstall;;
uninstall-agent) uninstall_agent;;
uninstall-panel) uninstall_panel keep;;
uninstall-panel-purge) uninstall_panel purge;;
uninstall-all) uninstall_all keep;;
uninstall-all-purge) uninstall_all purge;;
extract) do_extract "${2:-}";;
*) while true; do menu || break; echo "—— 返回主菜单 ——"; done;;
esac
