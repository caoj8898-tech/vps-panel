#!/usr/bin/env bash
# Vps Panel 一键安装脚本（面板端 / 采集端 / 添加服务器，一个文件全包）
# 用法：
# bash setup.sh 交互菜单
# bash setup.sh panel 在本机安装面板
# bash setup.sh agent <面板地址> <Token> 在本机安装采集端
# bash setup.sh add <id> <名称> 在面板机上添加一台被监控服务器
# bash setup.sh extract <目录> 只把内嵌的 panel.py / agent.sh 解出来（高级用法）
set -e

DEST_PANEL="/opt/vps-panel"
DEST_AGENT="/opt/vps-agent"

# 菜单颜色：黄字加粗
C_MENU=$'\033[1;33m'
C_RST=$'\033[0m'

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
# 把 setup.sh 自己装成系统命令 vps：以后输 vps 就能调出菜单
local self=""
self=$(readlink -f "$0" 2>/dev/null || echo "")
case "$self" in
*setup.sh|*/vps)
if test -f "$self"; then
if cp "$self" /usr/local/bin/vps 2>/dev/null; then
chmod +x /usr/local/bin/vps 2>/dev/null || true
rm -f /usr/local/bin/corg 2>/dev/null || true
echo "⌨ 快捷命令已装好：以后输 vps 就能打开这个菜单"
fi
fi
;;
esac
}

ask_secret() {
# ask_secret "提示" 变量名 —— 静默输入（给 Token 这类敏感内容用，不回显）
local prompt="$1" var="$2" val=""
if test -e /dev/tty && (exec </dev/tty) 2>/dev/null; then
printf '%s' "$prompt" > /dev/tty
IFS= read -r -s val < /dev/tty || true
echo > /dev/tty
else
printf '%s' "$prompt"
IFS= read -r val || true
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
printf -v "$var" '%s' "$val"
}

write_panel_py() {
mkdir -p "$1"
cat > "$1/panel.py" <<'VPS_PANEL_PY_EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Vps Panel —— 轻量服务器监控面板（服务端）
设计原则：只有 Agent 主动上报，面板不向服务器下发任何命令，没有远程执行通道。
仅使用 Python 标准库，无需 pip 安装任何东西。
"""
import base64
import calendar
import copy
import hashlib
import hmac
import ipaddress
import json
import os
import re
import secrets
import socket
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.environ.get("VPS_PANEL_CONFIG", os.environ.get("CORG_PANEL_CONFIG", os.path.join(BASE, "config.json")))
DB_PATH = os.environ.get("VPS_PANEL_DB", os.environ.get("CORG_PANEL_DB", os.path.join(BASE, "panel.db")))
LATEST_PATH = os.path.join(BASE, "latest.json")
AGENT_DL_PATH = os.path.join(BASE, "agent.sh")
UPDATER_PATH = os.path.join(BASE, "updater.sh")
UPDATE_STATUS_PATH = os.path.join(BASE, "update-status.json")

# 版本号单一出处（定版号待父级统一通知后改这一处 + README/setup 菜单）
PANEL_VERSION = "v20270101.5"

LOCK = threading.Lock()
STATE = {}  # server_id -> 运行时状态（最近一次上报、速率、速率历史）

# 流量按 GiB（1024 进制）和商家口径一致统计，显示仍写 GB/TB。
# 2026-12-29 前建档的配额是十进制 TB 口径（1000/2000/4000/10000 指
# 1/2/4/10 TB），首次读到时一次性换成 1024/2048/4096/10240 并打
# quota_unit="gib" 标记；之后有意填的 2000 就保持 2000 GiB，不再换。
GIB = 1024 ** 3


def migrate_legacy_quota(srv):
    if not isinstance(srv, dict):
        return srv
    if srv.get("quota_unit") != "gib":
        try:
            q = float(srv.get("quota_gb", 0) or 0)
        except (TypeError, ValueError):
            q = 0
        if q > 0 and q % 1000 == 0:
            q = q / 1000 * 1024
            srv["quota_gb"] = int(q) if q == int(q) else q
        srv["quota_unit"] = "gib"
    return srv


def quota_bytes(srv):
    srv = migrate_legacy_quota(dict(srv or {}))
    try:
        return float(srv.get("quota_gb", 0) or 0) * GIB
    except (TypeError, ValueError):
        return 0


def auto_mem_spec_gb(measured):
    """整机内存规格取整：MemTotal 略小于开机规格（12G 甲骨文 ARM 实测
    约 12.50 十进制 GB），接近整数 GB 规格就按规格显示，否则不猜。"""
    try:
        est = float(measured or 0) / 1000 ** 3 / 1.0417
    except (TypeError, ValueError):
        return 0
    snap = round(est)
    return snap if 1 <= snap <= 1024 and abs(snap - est) <= 0.25 else 0


def spec_total_bytes(srv, kind, measured, device_total=0):
    """规格总量：手动填的规格优先；没填时磁盘按 Agent 读到的整块磁盘
    大小显示（100G 卷整盘 100.00 GB，不是 df 的 95.82），内存按整机
    规格取整（12G 显示 12.00 GB）；都读不到按实测。已用按实际。"""
    try:
        spec = float((srv or {}).get("spec_mem_gb" if kind == "mem" else "spec_disk_gb", 0) or 0)
    except (TypeError, ValueError):
        spec = 0
    try:
        measured = float(measured or 0)
    except (TypeError, ValueError):
        measured = 0
    if spec > 0:
        return spec * (1000 ** 3 if kind == "mem" else GIB)
    if kind == "disk":
        try:
            dev = float(device_total or 0)
        except (TypeError, ValueError):
            dev = 0
        if dev > 0 and dev >= measured * 0.9:
            return dev
        return measured
    snap = auto_mem_spec_gb(measured)
    return snap * 1000 ** 3 if snap else measured

# Same account, several machines: typed ID is the ACCOUNT id, identical for
# every machine (e.g. Oracle x N), told apart by name; internal key differs
# (hidden). Monthly quota shared per account (pool = largest quota set).
def account_id_of(srv):
    return str((srv or {}).get("account_id") or (srv or {}).get("id") or "")


def unique_internal_id(base, servers):
    taken = {str(x.get("id", "")).lower() for x in servers}
    if base.lower() not in taken:
        return base
    n = 2
    while ("%s-%d" % (base, n)).lower() in taken:
        n += 1
    return "%s-%d" % (base, n)


def unique_machine_name(name, servers):
    taken = {str(x.get("name") or "").strip() for x in servers if str(x.get("name") or "").strip()}
    nm = str(name or "").strip()
    if not nm or nm not in taken:
        return nm
    m = re.match(r"^(.*?)(\d+)$", nm)
    if m:
        n = int(m.group(2))
        while True:
            n += 1
            cand = m.group(1) + str(n).zfill(len(m.group(2)))
            if cand not in taken:
                return cand
    n = 2
    while nm + str(n).zfill(2) in taken:
        n += 1
    return nm + str(n).zfill(2)


# 首页「按种类」分组（同步 CF 版 v20261229.9-.12）：分组名可改（空 = 默认），
# 自定义分组 + 每组组内顺序存 config.json 顶层 group_labels / home_groups，
# 电脑手机一致。一台只进一个自定义组（先到先得）；没进自定义组的按自动
# 种类（甲骨文按类型、AWS 按服务商/名称、其余普通组）归组。组内顺序和
# 手动顺序（servers 数组顺序）互不影响，新机器排所属组最后。
DEFAULT_GROUP_LABELS = {"oracle": "甲骨文 Oracle", "aws": "AWS", "vps": "普通 VPS"}


def group_labels_of(cfg):
    raw = (cfg or {}).get("group_labels")
    if not isinstance(raw, dict):
        raw = {}
    out = {}
    for k, default in DEFAULT_GROUP_LABELS.items():
        v = re.sub(r"\s+", " ", str(raw.get(k) or "")).strip()[:32]
        out[k] = v or default
    return out


def normalize_home_groups(raw, valid_ids=None):
    obj = raw
    if isinstance(obj, str):
        try:
            obj = json.loads(obj or "{}")
        except Exception:
            obj = {}
    if not isinstance(obj, dict):
        obj = {}

    def id_ok(v):
        return bool(re.fullmatch(r"[A-Za-z0-9_-]{1,48}", str(v or "")))

    def clean_ids(arr):
        out, seen = [], set()
        for v in arr if isinstance(arr, list) else []:
            i = str(v or "")
            if not id_ok(i) or i in seen:
                continue
            if valid_ids is not None and i not in valid_ids:
                continue
            seen.add(i)
            out.append(i)
            if len(out) >= 200:
                break
        return out

    custom, used_members, used_group_ids = [], set(), set()
    for g in obj.get("custom") if isinstance(obj.get("custom"), list) else []:
        if not isinstance(g, dict):
            continue
        gid = str(g.get("id") or "")
        if not id_ok(gid) or gid in DEFAULT_GROUP_LABELS or gid in used_group_ids:
            continue
        name = re.sub(r"\s+", " ", str(g.get("name") or "")).strip()[:32]
        if not name:
            continue
        used_group_ids.add(gid)
        members = [i for i in clean_ids(g.get("members")) if i not in used_members]
        used_members.update(members)
        custom.append({"id": gid, "name": name, "members": members})
        if len(custom) >= 20:
            break
    orders = {}
    raw_orders = obj.get("orders") if isinstance(obj.get("orders"), dict) else {}
    for k, v in raw_orders.items():
        if not id_ok(k):
            continue
        if k not in DEFAULT_GROUP_LABELS and k not in used_group_ids:
            continue
        lst = clean_ids(v)
        if lst:
            orders[k] = lst
    return {"custom": custom, "orders": orders}


def home_groups_of(cfg):
    return normalize_home_groups((cfg or {}).get("home_groups") or {})


def load_config():
    with open(CONFIG_PATH, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    for srv in cfg.get("servers", []) or []:
        migrate_legacy_quota(srv)
    return cfg


def save_config(cfg):
    for srv in cfg.get("servers", []) or []:
        migrate_legacy_quota(srv)
    with open(CONFIG_PATH, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    _harden_config_file()


def _harden_config_file():
    """config.json 只允许属主读写（600）：里面有面板密码、全部 Agent token、推送 token。"""
    try:
        os.chmod(CONFIG_PATH, 0o600)
    except OSError:
        pass
    try:
        os.chown(CONFIG_PATH, 0, 0)
    except OSError:
        pass


def _hash_password(pwd):
    """scrypt 哈希，格式 scrypt$<salt b64>$<hash b64>。只用标准库。"""
    salt = os.urandom(16)
    dk = hashlib.scrypt(str(pwd).encode("utf-8"), salt=salt, n=16384, r=8, p=1, dklen=32)
    return "scrypt$%s$%s" % (base64.b64encode(salt).decode("ascii"), base64.b64encode(dk).decode("ascii"))


def _verify_password(pwd, stored):
    """验密码：scrypt 哈希和旧明文都认。返回 (ok, is_legacy)。"""
    stored = str(stored or "")
    if stored.startswith("scrypt$"):
        try:
            _, salt_b64, hash_b64 = stored.split("$")
            dk = hashlib.scrypt(str(pwd).encode("utf-8"), salt=base64.b64decode(salt_b64),
                                n=16384, r=8, p=1, dklen=32)
            return secrets.compare_digest(base64.b64encode(dk).decode("ascii"), hash_b64), False
        except Exception:
            return False, False
    return secrets.compare_digest(str(pwd), stored), True


def _migrate_password(cfg):
    """旧明文密码改存 scrypt 哈希（只在还是明文时写一次）。"""
    stored = str(cfg.get("dashboard_password", "") or "")
    if stored and not stored.startswith("scrypt$"):
        cfg["dashboard_password"] = _hash_password(stored)
        try:
            save_config(cfg)
        except Exception:
            pass


def _is_oracle_server(srv):
    """识别 Oracle 服务器：id 或名称含 oracle / 甲骨文。"""
    text = ("%s %s" % (srv.get("id", ""), srv.get("name", ""))).lower()
    return "oracle" in text or "甲骨文" in text


def _migrate_period_tz(cfg):
    """一次性迁移（20261215.1，2027-01-01 改向）：Oracle 的流量重置周期
    按北京时间（UTC+8）计算，对齐甲骨文后台调成北京时间的统计窗口；
    其他服务器保持面板主机本地时间不变。
    识别顺序：id/名称含 oracle 或甲骨文；找不到时退而用唯一一台
    reset_day=1 且配额 10000/10240GB 的服务器（旧十进制口径和新 GiB 口径都认）。
    已显式设置 period_tz 的不覆盖。
    幂等：迁移标记写入 config 后不再重复执行；不清理流量历史/累计。"""
    if cfg.get("period_tz_migrated_20261215"):
        return
    servers = cfg.get("servers", []) or []
    matched = [srv for srv in servers if _is_oracle_server(srv)]
    if len(matched) > 1:
        strong = [srv for srv in matched
                  if int(srv.get("reset_day", 1) or 1) == 1
                  and float(srv.get("quota_gb", 0) or 0) >= 10000]
        if strong:
            matched = strong
    if not matched:
        fallback = [srv for srv in servers
                    if int(srv.get("reset_day", 1) or 1) == 1
                    and float(srv.get("quota_gb", 0) or 0) in (10000, 10240)]
        if len(fallback) == 1:
            matched = fallback
    for srv in matched:
        if not srv.get("period_tz"):
            srv["period_tz"] = "local"
    cfg["period_tz_migrated_20261215"] = True
    try:
        save_config(cfg)
    except Exception:
        pass


def _migrate_show_alive(cfg):
    """一次性迁移（20261216）：存活天数只给甲骨文服务器显示——流量重置周期为
    UTC 的那台（即 Oracle）自动打开 show_alive，其他服务器保持关闭；
    并按用户确认的存活天数预填开通日期 2026-10-02（2026-12-16 存活 76 天），
    只在 created_manual 为空时填，之后用户在设置里改/清空都以用户的为准。
    已显式设置过 show_alive 的不覆盖；标记写入 config 后不再重复执行，
    用户之后在设置里关掉也不会被重新打开。"""
    if cfg.get("show_alive_migrated_20261216"):
        return
    for srv in cfg.get("servers", []) or []:
        if is_oracle_type(srv):
            if "show_alive" not in srv:
                srv["show_alive"] = True
            if not (srv.get("created_manual") or "").strip():
                srv["created_manual"] = "2026-10-02"
    cfg["show_alive_migrated_20261216"] = True
    try:
        save_config(cfg)
    except Exception:
        pass


_CFG_MTIME = {"t": None}
_CFG_LOCK = threading.Lock()


def maybe_reload_config(cfg):
    """config.json 被改过（比如刚用 add-server 建了档）就自动重新加载，不用重启面板。"""
    try:
        mt = os.path.getmtime(CONFIG_PATH)
    except OSError:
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


def latest_versions():
    """读 updater 写下的最新版本（agent/panel 的 SHA-256 + 提交号）。没有就返回空 dict。"""
    try:
        with open(LATEST_PATH, "r", encoding="utf-8") as f:
            d = json.load(f)
        if isinstance(d, dict):
            return d
    except Exception:
        pass
    return {}


def update_status():
    """读 updater 写下的最近一次同步状态。没有就返回空 dict。"""
    try:
        with open(UPDATE_STATUS_PATH, "r", encoding="utf-8") as f:
            d = json.load(f)
        if isinstance(d, dict):
            return d
    except Exception:
        pass
    return {}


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
    conn.execute("CREATE TABLE IF NOT EXISTS history (server_id TEXT, ts INTEGER, cpu_pct REAL, mem_pct REAL, disk_pct REAL, rx_speed REAL, tx_speed REAL, ping1 REAL, ping2 REAL, ping3 REAL, loss1 REAL, loss2 REAL, loss3 REAL)")
    conn.execute("CREATE INDEX IF NOT EXISTS idx_history ON history(server_id, ts)")
    conn.execute("CREATE TABLE IF NOT EXISTS online_time (server_id TEXT, period TEXT, sec INTEGER DEFAULT 0, PRIMARY KEY(server_id, period))")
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


def db_online_add(server_id, period, sec):
    if sec <= 0: return
    conn = db()
    conn.execute("INSERT INTO online_time(server_id, period, sec) VALUES (?,?,?) ON CONFLICT(server_id, period) DO UPDATE SET sec = sec + excluded.sec", (server_id, period, int(sec)))
    conn.commit(); conn.close()

def db_online_get(server_id, period):
    conn = db()
    row = conn.execute("SELECT sec FROM online_time WHERE server_id=? AND period=?", (server_id, period)).fetchone()
    conn.close()
    return int(row[0]) if row else 0

def db_online_set(server_id, period, sec):
    conn = db()
    conn.execute("INSERT INTO online_time(server_id, period, sec) VALUES (?,?,?) ON CONFLICT(server_id, period) DO UPDATE SET sec = excluded.sec", (server_id, period, int(sec)))
    conn.commit(); conn.close()

# ---------- 历史采样（单机详情 / 全部对比） ----------
# 服务器固定配色：按配置顺序分配，前三台是蓝/橙/绿，任何视图、刷新后都不变
SERVER_COLORS = ["#3a7cc0", "#e67e22", "#1d9e5f", "#9b59b6", "#d94f4f", "#16a085", "#b8860b", "#5d6d7e"]
# 时间范围 -> (总秒数, 分桶秒数)：24h 按 1 分钟、7d 按 10 分钟、30d 按 1 小时聚合
HIST_RANGES = {"24h": (24 * 3600, 60), "7d": (7 * 24 * 3600, 600), "30d": (30 * 24 * 3600, 3600)}
HIST_COLS = ["cpu_pct", "mem_pct", "disk_pct", "rx_speed", "tx_speed",
             "ping1", "ping2", "ping3", "loss1", "loss2", "loss3"]
_CARRIER_IDX = {"电信": 0, "联通": 1, "移动": 2}
_HIST_PRUNE = {"t": 0}


def server_color(idx):
    return SERVER_COLORS[idx % len(SERVER_COLORS)]


def _num_or_none(v):
    try:
        if v is None:
            return None
        return float(v)
    except (TypeError, ValueError):
        return None


def _round2(v):
    return None if v is None else round(float(v), 2)


def history_prune():
    """删掉 35 天前的历史采样。"""
    try:
        conn = db()
        conn.execute("DELETE FROM history WHERE ts < ?", (int(time.time()) - 35 * 24 * 3600,))
        conn.commit()
        conn.close()
    except Exception:
        pass
    _HIST_PRUNE["t"] = int(time.time())


def history_maybe_prune():
    """上报时顺手清理，每天至多跑一次。"""
    if int(time.time()) - _HIST_PRUNE["t"] >= 24 * 3600:
        history_prune()


def history_store(srv, payload, now, rx_speed, tx_speed):
    """存一条历史采样：每台服务器每分钟至多一条，20s/60s 两种上报间隔存出来一致。
    延迟超时存 NULL（图表上是断点），绝不存 0 冒充。"""
    minute = now // 60
    with LOCK:
        st = STATE.setdefault(srv["id"], {"speed_hist": []})
        if st.get("hist_min") == minute:
            return
        st["hist_min"] = minute
    cpu = _num_or_none(payload.get("cpu_pct"))
    mem_total = _num_or_none(payload.get("mem_total"))
    mem_used = _num_or_none(payload.get("mem_used"))
    disk_total = _num_or_none(payload.get("disk_total"))
    disk_used = _num_or_none(payload.get("disk_used"))
    mem_pct = (mem_used / mem_total * 100) if (mem_total and mem_used is not None) else None
    disk_pct = (disk_used / disk_total * 100) if (disk_total and disk_used is not None) else None
    pings = [None, None, None]
    losses = [None, None, None]
    for i, p in enumerate(payload.get("pings") or []):
        if not isinstance(p, dict):
            continue
        idx = _CARRIER_IDX.get(str(p.get("label") or ""), i if i < 3 else None)
        if idx is None or idx > 2:
            continue
        pings[idx] = _num_or_none(p.get("ms"))
        losses[idx] = _num_or_none(p.get("loss"))
    try:
        conn = db()
        conn.execute(
            "INSERT INTO history VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (srv["id"], now, cpu, mem_pct, disk_pct, rx_speed, tx_speed,
             pings[0], pings[1], pings[2], losses[0], losses[1], losses[2]),
        )
        conn.commit()
        conn.close()
    except Exception:
        pass


def history_buckets(server_id, from_ts, bucket):
    """按时间桶聚合：每桶每指标返回 (avg, max)，峰值不被平均掉。"""
    sel = ", ".join("AVG(%s), MAX(%s)" % (c, c) for c in HIST_COLS)
    conn = db()
    rows = conn.execute(
        "SELECT (ts/%d)*%d AS b, %s FROM history WHERE server_id=? AND ts>=? GROUP BY b ORDER BY b"
        % (bucket, bucket, sel),
        (server_id, from_ts),
    ).fetchall()
    conn.close()
    out = []
    for r in rows:
        d = {"ts": r[0]}
        for i, c in enumerate(HIST_COLS):
            d[c] = (r[1 + i * 2], r[2 + i * 2])
        out.append(d)
    return out


def _series(buckets, col):
    return [[b["ts"], _round2(b[col][0]), _round2(b[col][1])] for b in buckets]


def _loss_value(l1, l2, l3):
    """一条采样的平均丢包：三网里有数据的取平均，全无数据返回 None。"""
    vals = [v for v in (l1, l2, l3) if v is not None]
    return sum(vals) / len(vals) if vals else None


def _loss_buckets(server_id, from_ts, bucket):
    """平均丢包按桶聚合（avg + max），口径和 _loss_stats 一致。"""
    conn = db()
    rows = conn.execute(
        "SELECT ts, loss1, loss2, loss3 FROM history WHERE server_id=? AND ts>=? ORDER BY ts",
        (server_id, from_ts)).fetchall()
    conn.close()
    agg = {}
    for ts, l1, l2, l3 in rows:
        v = _loss_value(l1, l2, l3)
        if v is None:
            continue
        b = (ts // bucket) * bucket
        a = agg.setdefault(b, [0.0, 0, None])
        a[0] += v
        a[1] += 1
        a[2] = v if a[2] is None or v > a[2] else a[2]
    return [[b, _round2(agg[b][0] / agg[b][1]), _round2(agg[b][2])] for b in sorted(agg)]


def _metric_stats(server_id, col, from_ts):
    """返回 (晚高峰平均, 白天平均, 全天平均, 峰值)。晚高峰 = 北京时间
    20:00–23:00，白天 = 北京时间 08:00–18:00，显式 UTC+8 换算。"""
    conn = db()
    row = conn.execute(
        "SELECT AVG(%s), MAX(%s), "
        "AVG(CASE WHEN ((ts+28800)/3600)%%24 >= 20 AND ((ts+28800)/3600)%%24 < 23 THEN %s END), "
        "AVG(CASE WHEN ((ts+28800)/3600)%%24 >= 8 AND ((ts+28800)/3600)%%24 < 18 THEN %s END) "
        "FROM history WHERE server_id=? AND ts>=?" % (col, col, col, col),
        (server_id, from_ts)).fetchone()
    conn.close()
    return row[2], row[3], row[0], row[1]


def _loss_stats(server_id, from_ts):
    """平均丢包的 (晚高峰平均, 白天平均, 全天平均, 峰值)，时段按北京时间。"""
    conn = db()
    rows = conn.execute(
        "SELECT ts, loss1, loss2, loss3 FROM history WHERE server_id=? AND ts>=?",
        (server_id, from_ts)).fetchall()
    conn.close()
    all_vals, evening_vals, daytime_vals, peak = [], [], [], None
    for ts, l1, l2, l3 in rows:
        v = _loss_value(l1, l2, l3)
        if v is None:
            continue
        all_vals.append(v)
        if peak is None or v > peak:
            peak = v
        if 20 <= ((ts + 28800) // 3600) % 24 < 23:
            evening_vals.append(v)
        if 8 <= ((ts + 28800) // 3600) % 24 < 18:
            daytime_vals.append(v)
    day_avg = sum(all_vals) / len(all_vals) if all_vals else None
    evening = sum(evening_vals) / len(evening_vals) if evening_vals else None
    daytime = sum(daytime_vals) / len(daytime_vals) if daytime_vals else None
    return evening, daytime, day_avg, peak


def history_api(cfg, server_id, range_key):
    """单机详情数据：分桶序列（avg+max）+ 概览统计。找不到服务器返回 None。"""
    if range_key not in HIST_RANGES:
        range_key = "24h"
    span, bucket = HIST_RANGES[range_key]
    now = int(time.time())
    from_ts = now - span
    srv, color = None, SERVER_COLORS[0]
    for i, s in enumerate(cfg.get("servers", [])):
        if s.get("id") == server_id:
            srv, color = s, server_color(i)
            break
    if srv is None:
        return None
    buckets = history_buckets(server_id, from_ts, bucket)
    series = {
        "cpu": _series(buckets, "cpu_pct"),
        "mem": _series(buckets, "mem_pct"),
        "rx": _series(buckets, "rx_speed"),
        "tx": _series(buckets, "tx_speed"),
        "ping1": _series(buckets, "ping1"),
        "ping2": _series(buckets, "ping2"),
        "ping3": _series(buckets, "ping3"),
        "loss": _loss_buckets(server_id, from_ts, bucket),
    }
    conn = db()
    row = conn.execute(
        "SELECT COUNT(*), MIN(ts), AVG(cpu_pct), MAX(cpu_pct), MAX(tx_speed), AVG(ping1), AVG(ping3) "
        "FROM history WHERE server_id=? AND ts>=?", (server_id, from_ts)).fetchone()
    conn.close()
    cnt, first_ts = row[0], row[1]
    online_pct = None
    if cnt and first_ts:
        # 在线率按“有数据以来的时长”算：刚升级时 30 天图不会因为没历史显得全是离线
        span_min = max(1.0, (now - max(from_ts, first_ts)) / 60.0)
        online_pct = min(100.0, cnt / span_min * 100)
    loss_avg = _loss_stats(server_id, from_ts)[2]
    resources = {}
    for _k, _col in (("cpu", "cpu_pct"), ("mem", "mem_pct"), ("disk", "disk_pct")):
        _e, _d, _day, _peak = _metric_stats(server_id, _col, from_ts)
        resources[_k] = {"evening": _round2(_e), "daytime": _round2(_d),
                         "day": _round2(_day), "peak": _round2(_peak)}
    _cur = STATE.get(server_id, {}).get("payload", {})
    resources["mem"].update(used=_cur.get("mem_used", 0), total=spec_total_bytes(srv, "mem", _cur.get("mem_total", 0)))
    resources["disk"].update(used=_cur.get("disk_used", 0), total=spec_total_bytes(srv, "disk", _cur.get("disk_total", 0), _cur.get("disk_device_total", 0)))
    stats = {
        "online_pct": _round2(online_pct),
        "cpu_avg": _round2(row[2]),
        "cpu_peak": _round2(row[3]),
        "tx_peak": _round2(row[4]),
        "ping1_avg": _round2(row[5]),
        "ping3_avg": _round2(row[6]),
        "loss_avg": _round2(loss_avg),
        "samples": cnt,
    }
    return {"id": server_id, "name": server_display_name(srv), "color": color,
            "os": srv.get("os", ""), "arch": srv.get("arch", ""), "virt": srv.get("virt", ""),
            "range": range_key, "bucket": bucket, "from": from_ts, "to": now,
            "series": series, "stats": stats, "resources": resources}


COMPARE_METRICS = {"ping1": "ping1", "ping2": "ping2", "ping3": "ping3",
                   "cpu": "cpu_pct", "tx_speed": "tx_speed",
                   "rx_speed": "rx_speed"}  # loss 单独算（三网平均）


def compare_api(cfg, metric, range_key):
    """全部对比数据：每台一条分桶序列 + 晚高峰/白天/全天平均/峰值 + 两个时段各自排名。"""
    if metric != "loss" and metric not in COMPARE_METRICS:
        metric = "ping1"
    if range_key not in HIST_RANGES:
        range_key = "24h"
    span, bucket = HIST_RANGES[range_key]
    now = int(time.time())
    from_ts = now - span
    col = COMPARE_METRICS.get(metric)
    servers = []
    for i, srv in enumerate(cfg.get("servers", [])):
        if metric == "loss":
            series = _loss_buckets(srv["id"], from_ts, bucket)
            evening, daytime, day_avg, peak = _loss_stats(srv["id"], from_ts)
        else:
            series = _series(history_buckets(srv["id"], from_ts, bucket), col)
            evening, daytime, day_avg, peak = _metric_stats(srv["id"], col, from_ts)
        resources = {}
        for _k, _col in (("cpu", "cpu_pct"), ("mem", "mem_pct"), ("disk", "disk_pct")):
            _e, _d, _day, _peak = _metric_stats(srv["id"], _col, from_ts)
            resources[_k] = {"evening": _round2(_e), "daytime": _round2(_d),
                             "day": _round2(_day), "peak": _round2(_peak)}
        _cur = STATE.get(srv["id"], {}).get("payload", {})
        resources["mem"].update(used=_cur.get("mem_used", 0), total=spec_total_bytes(srv, "mem", _cur.get("mem_total", 0)))
        resources["disk"].update(used=_cur.get("disk_used", 0), total=spec_total_bytes(srv, "disk", _cur.get("disk_total", 0), _cur.get("disk_device_total", 0)))
        _geo = geo_view(srv)
        servers.append({
            "resources": resources,
            "id": srv["id"], "name": server_display_name(srv),
            "region_zh": _geo["region_zh"], "region_en": _geo["region_en"],
            "color": server_color(i), "series": series,
            "evening_avg": _round2(evening), "daytime_avg": _round2(daytime),
            "day_avg": _round2(day_avg),
            "peak": _round2(peak),
        })
    ranking = [s["id"] for s in sorted(
        servers,
        key=lambda s: (s["evening_avg"] is None,
                       s["evening_avg"] if s["evening_avg"] is not None else 0))]
    daytime_ranking = [s["id"] for s in sorted(
        servers,
        key=lambda s: (s["daytime_avg"] is None,
                       s["daytime_avg"] if s["daytime_avg"] is not None else 0))]
    return {"metric": metric, "range": range_key, "bucket": bucket,
            "from": from_ts, "to": now, "servers": servers, "ranking": ranking,
            "daytime_ranking": daytime_ranking}


# ---------- 告警推送 ----------
def fmt_gb(n):
    # 磁盘已用/总量：GiB（1024 进制）显示，标签仍写 GB，申请 100G
    # 不再显示 102.89 GB（文件系统实际约 95.82 GB）。
    n = float(n)
    if n < 10 * 1024 * 1024:
        return "%.1f MB" % (n / (1024 ** 2))
    if n >= 1024 ** 4:
        return "%.2f TB" % (n / (1024 ** 4))
    return "%.2f GB" % (n / (1024 ** 3))


def fmt_traffic_gb(n):
    """流量专用格式化：后台 GiB 统计，标签仍写 GB/TB（和商家页面一致）。
    内存仍用前端 fmtBytes 原样不动；磁盘告警用 fmt_gb、前端用 fmtTraffic，都是 1024 进制。"""
    n = float(n)
    if n < 10 * 1024 * 1024:
        return "%.1f MB" % (n / (1024 ** 2))
    if n >= 1024 ** 4:
        return "%.2f TB" % (n / (1024 ** 4))
    return "%.2f GB" % (n / GIB)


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


def official_calibration_offset(srv, pkey, mrx, mtx, official_gb):
    """官方已用校准：只存和面板自身累计（含 vnStat 基线）的差值，
    保存当下月流量对齐商家数字，之后继续累计；再校准替换差值不叠加，
    下个周期 used_offset_period 对不上自动失效。"""
    base_srv = dict(srv)
    base_srv["used_offset"] = 0
    base_srv["used_offset_period"] = ""
    base = monthly_used(base_srv, pkey, mrx, mtx)
    return int(round(float(official_gb) * GIB)) - base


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
        name = server_display_name(srv)
        # 流量阈值：同账号多台合并算共用额度，只在第一台上判定发一次
        siblings = [x for x in cfg.get("servers", []) if account_id_of(x).lower() == account_id_of(srv).lower()]
        quota = max([quota_bytes(x) for x in siblings] or [0])
        if quota > 0 and siblings and siblings[0]["id"] == sid:
            pkey = period_key(srv, now)
            used = 0
            for x in siblings:
                mrx, mtx = db_get_monthly(x["id"], period_key(x, now))
                used += monthly_used(x, period_key(x, now), mrx, mtx)
            pct = used / quota * 100
            for th in thresholds:
                key = ("traffic:account:%s:%s:%s" % (account_id_of(srv).lower(), pkey, th)) if len(siblings) > 1 else ("traffic:%s:%s:%s" % (sid, pkey, th))
                if pct >= float(th) and not alert_sent(key):
                    msg = ("⚠️ 流量告警：账号 %s（%d 台共用）本周期已用 %.1f%%（%s / %s），达到 %s%% 阈值" % (account_id_of(srv), len(siblings), pct, fmt_traffic_gb(used), fmt_traffic_gb(quota), th)) if len(siblings) > 1 else ("⚠️ 流量告警：%s 本周期已用 %.1f%%（%s / %s），达到 %s%% 阈值" % (name, pct, fmt_traffic_gb(used), fmt_traffic_gb(quota), th))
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
        if exp and not is_oracle_type(srv):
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



# ---------- 域名到期提醒（同步 CF 版 v20261221.3） ----------
# 独立于服务器监控：没有挂任何 VPS 也照样提醒。Telegram + 方糖同时发
# （不走普通告警先后顺序），每阶段每通道连发 3 个成功天数；方糖当天
# 免费额度（5 条）用完顺延第二天，失败不计数。北京时间上午 9-12 点发。
DOMAIN_SEND_HOUR = 9
SERVERCHAN_DAILY_LIMIT = 5
DEFAULT_DOMAINS = [
    {"id": "seed-1", "domain": "corg.cc.cd", "start": "2026-08-25", "expiry": "2027-08-25"},
    {"id": "seed-2", "domain": "corg.de5.net", "start": "2026-09-08", "expiry": "2027-09-08"},
    {"id": "seed-3", "domain": "corg.ccwu.cc", "start": "2026-09-25", "expiry": "2036-09-25"},
]


def _ymd(s):
    try:
        dt = datetime.strptime(str(s or "").strip(), "%Y-%m-%d").date()
    except ValueError:
        return None
    return dt if dt.strftime("%Y-%m-%d") == str(s).strip() else None


def _add_months(d, months):
    total = d.year * 12 + (d.month - 1) + months
    y, m = divmod(total, 12)
    m += 1
    return d.replace(year=y, month=m, day=min(d.day, calendar.monthrange(y, m)[1]))


def _validity_years(start, expiry):
    for n in range(1, 51):
        if _add_months(start, n * 12) == expiry:
            return n
    return None


def _validity_label(start, expiry):
    n = _validity_years(start, expiry)
    if n:
        return "%d 年" % n
    days = (expiry - start).days
    return "%d 天" % days if days > 0 else "-"


def _next_cycle(start, expiry):
    n = _validity_years(start, expiry)
    if n:
        return expiry, _add_months(expiry, n * 12)
    return expiry, expiry + timedelta(days=max(1, (expiry - start).days))


def _reminder_stages(expiry, lead_months):
    lead = max(1, min(12, int(lead_months or 2)))
    raw = [("lead", "到期前 %d 个月" % lead, _add_months(expiry, -lead)),
           ("m1", "到期前 1 个月", _add_months(expiry, -1)),
           ("d7", "到期前 7 天", expiry - timedelta(days=7)),
           ("d0", "到期当天", expiry)]
    seen, out = set(), []
    for key, label, dt in raw:
        if dt in seen:
            continue
        seen.add(dt)
        out.append((key, label, dt))
    return sorted(out, key=lambda x: x[2])


def _beijing_now(now_ts=None):
    return datetime.fromtimestamp(now_ts or time.time(), timezone(timedelta(hours=8)))


def normalize_domain_reminders(raw):
    v = raw if isinstance(raw, dict) else {}
    domains = []
    for d in (v.get("domains") or [])[:20]:
        if not isinstance(d, dict):
            continue
        start, expiry = _ymd(d.get("start")), _ymd(d.get("expiry"))
        if not d.get("id") or not d.get("domain") or not start or not expiry or not start < expiry:
            continue
        prev = d.get("prev") if isinstance(d.get("prev"), dict) else None
        if prev and not (_ymd(prev.get("start")) and _ymd(prev.get("expiry"))):
            prev = None
        domains.append({
            "id": str(d["id"])[:64],
            "domain": str(d["domain"]).strip().lower()[:253],
            "start": start.strftime("%Y-%m-%d"), "expiry": expiry.strftime("%Y-%m-%d"),
            "last_activated_at": max(0, int(d.get("last_activated_at") or 0)),
            "prev": prev,
            "rounds": d.get("rounds") if isinstance(d.get("rounds"), dict) else {},
        })
    seeded = v.get("seeded") is True or bool(domains)
    if not seeded:
        domains = [dict(d, last_activated_at=0, prev=None, rounds={}) for d in DEFAULT_DOMAINS]
    try:
        lead = int(v.get("lead_months"))
    except (TypeError, ValueError):
        lead = 2
    return {"enabled": v.get("enabled") is not False,
            "lead_months": lead if 1 <= lead <= 12 else 2,
            "seeded": True, "domains": domains}


def domain_cfg(cfg, persist=False):
    """取域名提醒配置（空时预填默认三个域名）；有变化时写回 config。"""
    before = json.dumps(cfg.get("domain_reminders"), sort_keys=True, ensure_ascii=False)
    out = normalize_domain_reminders(cfg.get("domain_reminders"))
    cfg["domain_reminders"] = out
    if persist and json.dumps(out, sort_keys=True, ensure_ascii=False) != before:
        try:
            save_config(cfg)
        except Exception:
            pass
    return out


def domain_view(cfg, now_ts=None):
    dc = domain_cfg(cfg)
    today = _beijing_now(now_ts).date()
    rows = []
    for d in dc["domains"]:
        start, expiry = _ymd(d["start"]), _ymd(d["expiry"])
        stages = _reminder_stages(expiry, dc["lead_months"])
        first = stages[0]
        can = today >= first[2]
        nxt = next((s for s in stages if s[2] > today), None)
        ns, ne = _next_cycle(start, expiry)
        rows.append({
            "id": d["id"], "domain": d["domain"], "start": d["start"], "expiry": d["expiry"],
            "validity": _validity_label(start, expiry),
            "next_cycle": {"start": ns.strftime("%Y-%m-%d"), "expiry": ne.strftime("%Y-%m-%d")},
            "can_activate": can, "activate_from": first[2].strftime("%Y-%m-%d"),
            "next_reminder": (("%s（%s）" % (nxt[2], nxt[1])) if nxt else "正在提醒中") if can
                             else "%s 上午（%s）" % (first[2], first[1]),
            "last_activated_at": d["last_activated_at"],
            "last_activated_text": _beijing_now(d["last_activated_at"]).strftime("%Y-%m-%d %H:%M") if d["last_activated_at"] else "",
            "can_undo": bool(d.get("prev")),
            "prev_range": "%s ～ %s" % (d["prev"]["start"], d["prev"]["expiry"]) if d.get("prev") else "",
        })
    return {"enabled": dc["enabled"], "lead_months": dc["lead_months"], "domains": rows}


def _send_telegram(cfg, text):
    tg = (cfg.get("alerts") or {}).get("telegram") or {}
    if not (tg.get("bot_token") and tg.get("chat_id")):
        return False
    try:
        data = urllib.parse.urlencode({"chat_id": tg["chat_id"], "text": text}).encode()
        req = urllib.request.Request("https://api.telegram.org/bot%s/sendMessage" % tg["bot_token"], data=data)
        urllib.request.urlopen(req, timeout=10).read()
        return True
    except Exception as e:
        print("Telegram 推送失败:", e, file=sys.stderr)
        return False


def _send_serverchan(cfg, text):
    sckey = (cfg.get("alerts") or {}).get("serverchan_sendkey")
    if not sckey:
        return False
    try:
        first, _, rest = text.partition("\n")
        data = urllib.parse.urlencode({"title": first, "desp": rest or first}).encode()
        req = urllib.request.Request("https://sctapi.ftqq.com/%s.send" % sckey, data=data)
        urllib.request.urlopen(req, timeout=10).read()
        return True
    except Exception as e:
        print("Server酱推送失败:", e, file=sys.stderr)
        return False


def check_domain_reminders(cfg, now_ts=None, senders=None):
    """域名到期提醒一轮检查；返回已发列表。senders 可注入便于测试。"""
    now_ts = now_ts or int(time.time())
    bj = _beijing_now(now_ts)
    dc = domain_cfg(cfg, persist=True)
    if not dc["enabled"] or not dc["domains"]:
        return []
    if not (DOMAIN_SEND_HOUR <= bj.hour < DOMAIN_SEND_HOUR + 3):
        return []
    today = bj.date()
    today_s = today.strftime("%Y-%m-%d")
    title = str(cfg.get("site_title") or "Boss j的服务器")
    daily = cfg.get("serverchan_daily") if isinstance(cfg.get("serverchan_daily"), dict) else {}
    if daily.get("date") != today_s:
        daily = {"date": today_s, "count": 0}
    cfg["serverchan_daily"] = daily
    reserved = [0]
    lock = threading.Lock()

    def sc_send(text):
        with lock:
            if daily["count"] + reserved[0] >= SERVERCHAN_DAILY_LIMIT:
                return None  # 额度用完，顺延明天，不计数
            reserved[0] += 1
        ok = (senders or {}).get("serverchan", lambda t: _send_serverchan(cfg, t))(text)
        with lock:
            reserved[0] -= 1
            if ok:
                daily["count"] += 1
        return bool(ok)

    send_map = {"telegram": (senders or {}).get("telegram", lambda t: _send_telegram(cfg, "[%s] %s" % (title, t))),
                "serverchan": lambda t: sc_send("[%s] %s" % (title, t))}
    sent, changed = [], False
    for d in dc["domains"]:
        expiry = _ymd(d["expiry"])
        stages = _reminder_stages(expiry, dc["lead_months"])
        jobs = []
        for ch in ("telegram", "serverchan"):
            def state(key):
                c = ((d["rounds"].get(key) or {}).get(ch) or {})
                return {"count": max(0, min(3, int(c.get("count") or 0))),
                        "last_attempt": c.get("last_attempt") or "",
                        "last_success": c.get("last_success") or ""}
            if any(state(s[0])["last_attempt"] == today_s for s in stages):
                continue
            stage = next((s for s in stages if s[2] <= today and state(s[0])["count"] < 3), None)
            if not stage:
                continue
            st = state(stage[0])
            days_left = (expiry - today).days
            when = "还有 %d 天到期" % days_left if days_left > 0 else "今天到期" if days_left == 0 else "已过期 %d 天" % -days_left
            text = ("⏰ 域名到期提醒：%s\n有效期 %s ～ %s（%s），%s。\n"
                    "这是「%s」提醒的第 %d/3 天（%s）。请去域名网站激活下一个周期，"
                    "激活成功后到面板最下面「域名到期提醒」点「今年已激活」。") % (
                d["domain"], d["start"], d["expiry"], _validity_label(_ymd(d["start"]), expiry), when,
                stage[1], st["count"] + 1, "Telegram" if ch == "telegram" else "方糖")
            jobs.append((ch, stage, st, text))
        if not jobs:
            continue
        results = {}
        threads = [threading.Thread(target=lambda j=j: results.__setitem__(j[0], _safe_send(send_map[j[0]], j[3])))
                   for j in jobs]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        for ch, stage, st, _text in jobs:
            ok = results.get(ch) is True
            d["rounds"].setdefault(stage[0], {})[ch] = {
                "count": st["count"] + 1 if ok else st["count"],
                "last_attempt": today_s,
                "last_success": today_s if ok else st["last_success"]}
            changed = True
            if ok:
                sent.append({"domain": d["domain"], "stage": stage[0], "channel": ch, "count": st["count"] + 1})
                db_add_event("", "domain", "⏰ 域名到期提醒已发（%s 第 %d/3 天）：%s" % (
                    "Telegram" if ch == "telegram" else "方糖", st["count"] + 1, d["domain"]))
    if changed:
        try:
            save_config(cfg)
        except Exception:
            pass
    return sent


def _safe_send(fn, text):
    try:
        return fn(text)
    except Exception:
        return False


# ---------- 补货提醒（同步 CF 版，磁盘识别含修复版逻辑） ----------
# 只在售罄 -> 有货跳变时通知；优惠码只在添加自动获取和上架时搜，
# 平时轮次只判库存。判定兜底链：面板直抓（被拦换指纹重试）-> 下单页
# -> 备用分类页（按套餐名窗口）-> 聚合站 alt_url（3 天时效门）-> 探针
# 代查（最多 3 台轮换）。抓取上限：8 秒 / 512KB / 跳转逐跳校验拒内网。
RESTOCK_MAX_PLANS = 20
RESTOCK_MIN_INTERVAL = 5
RESTOCK_MAX_INTERVAL = 120
RESTOCK_DEFAULT_INTERVAL = 20
RESTOCK_MANUAL_MIN_GAP_SEC = 60
RESTOCK_FETCH_TIMEOUT_SEC = 8
RESTOCK_MAX_BYTES = 512 * 1024
RESTOCK_MAX_REDIRECTS = 3
FETCH_ROTATE_SEC = 140
FETCH_TASK_TTL_SEC = 900
ALT_MAX_AGE_DAYS = 3
_RESTOCK_LOCK = threading.Lock()

DEFAULT_RESTOCK_PLANS = [
    {"id": "seed-gc-la", "name": "绿云 BudgetKVMLA-2", "note": "洛杉矶 · 2核4G · 35G SSD · 4TB/月", "price": 25,
     "stock_url": "https://stock.pickmyvps.com/store/greencloud/budgetkvmla-2-dyt43ywoot",
     "order_url": "https://greencloudvps.com/billing/cart.php?a=add&pid=1587",
     "fallback_url": "https://greencloudvps.com/billing/store/budget-kvm-sale",
     "alt_url": "https://vpscost.com/en/plan/greencloudvps-budgetkvmla-2"},
    {"id": "seed-gc-sjc", "name": "绿云 BudgetKVMSJC-2", "note": "圣何塞 · 2核4G · 35G SSD · 4TB/月", "price": 25,
     "stock_url": "https://stock.pickmyvps.com/store/greencloud/budgetkvmsjc-2-p24b8l6n4u",
     "order_url": "https://greencloudvps.com/billing/cart.php?a=add&pid=837",
     "fallback_url": "https://greencloudvps.com/billing/store/budget-kvm-sale",
     "alt_url": "https://vpscost.com/en/plan/greencloudvps-budgetkvmsjc-2"},
    {"id": "seed-gc-az", "name": "绿云 BudgetKVMAZ-2", "note": "凤凰城 · 2核4G · 35G SSD · 4TB/月", "price": 25,
     "stock_url": "https://stock.pickmyvps.com/store/greencloud/budgetkvmaz-2-wo17t2h5c7",
     "order_url": "https://greencloudvps.com/billing/store/budget-kvm-sale",
     "fallback_url": "https://greencloudvps.com/billing/store/budget-kvm-sale",
     "alt_url": "https://vpscost.com/en/plan/greencloudvps-budgetkvmaz-2"},
    {"id": "seed-ssw-west", "name": "SoftShellWeb USA-West-S2", "note": "圣何塞 · 2核2G · 40G SSD · 3TB/月", "price": 21.95,
     "stock_url": "https://softshellweb.com/client/store/summer-mega-sale-2025",
     "order_url": "https://softshellweb.com/client/store/summer-mega-sale-2025"},
    {"id": "seed-ssw-china", "name": "SoftShellWeb USA-China-S2", "note": "圣何塞中国优化 · 2核2G · 40G SSD · 2TB/月", "price": 23.95,
     "stock_url": "https://softshellweb.com/client/store/summer-mega-sale-2025",
     "order_url": "https://softshellweb.com/client/store/summer-mega-sale-2025"},
    {"id": "seed-rn-bf", "name": "RackNerd 黑五 1GB", "note": "多机房 · 1核1G · 20G SSD · 3TB/月", "price": 15.98,
     "stock_url": "https://my.racknerd.com/cart.php?a=add&pid=968",
     "order_url": "https://my.racknerd.com/cart.php?a=add&pid=968",
     "alt_url": "https://vpscost.com/en/plan/racknerd-1-gb-kvm-vps-black-friday-2026"},
    {"id": "seed-tna", "name": "TNAHosting SSD KVM 1GB", "note": "芝加哥 · 2核1G · 30G SSD · 15TB/月", "price": 16,
     "stock_url": "https://tnahosting.net/billing/index.php/store/kvm-ssd/ssd-kvm-1gb",
     "order_url": "https://tnahosting.net/billing/index.php/store/kvm-ssd/ssd-kvm-1gb",
     "fallback_url": "https://tnahosting.net/billing/index.php/store/kvm-ssd",
     "alt_url": "https://crowsnest.network/plan/tnahosting/ssd-kvm-1gb/"},
]


def _clean_text(v, maxlen):
    return str(v if v is not None else "").strip()[:maxlen]


def _clean_price(v):
    try:
        n = float(v)
    except (TypeError, ValueError):
        return None
    if n != n or n in (float("inf"), float("-inf")) or not (0 < n <= 100000):
        return None
    return round(n * 100) / 100


def _clean_int(v):
    try:
        return max(0, int(float(v or 0)))
    except (TypeError, ValueError):
        return 0


def known_alt_plan(name, stock_url):
    # Dedirock promo LA: merchant pages 403 Worker AND probes, probe
    # chain can never return a verdict (2027-01-01). KiX aggregator
    # rechecks this exact plan every 30 minutes.
    name, stock_url = str(name or ""), str(stock_url or "")
    if (re.search(r"dedirock\.com", stock_url, re.I) and re.search(r"promo", stock_url, re.I)
            and re.search(r"los-angeles|\bla\b", stock_url, re.I)) or \
       (re.search(r"促销|promo", name, re.I) and re.search(r"2\s*gb", name, re.I)
            and re.search(r"洛杉矶|los angeles", name, re.I)):
        return {"alt_url": "https://cloud.kixtools.com/en/provider/dedirock",
                "alt_name": "Promo 2 GB KVM VPS LA"}
    return {}


def normalize_restock_plan(p):
    if not isinstance(p, dict):
        return None
    pid = _clean_text(p.get("id"), 64)
    name = _clean_text(p.get("name"), 120)
    stock_url = _clean_text(p.get("stock_url"), 600)
    if not pid or not name or not stock_url:
        return None
    seed = next((d for d in DEFAULT_RESTOCK_PLANS if d["id"] == pid), {})
    status = p.get("status") if p.get("status") in ("in", "out", "unknown") else "unknown"
    acked = p.get("acked") is True
    return {
        "id": pid, "name": name,
        "note": _clean_text(p.get("note"), 200),
        "price": _clean_price(p.get("price")),
        "stock_url": stock_url,
        "order_url": _clean_text(p.get("order_url"), 600),
        "fallback_url": _clean_text(p.get("fallback_url"), 600) or seed.get("fallback_url", ""),
        "alt_url": _clean_text(p.get("alt_url"), 600) or seed.get("alt_url", "")
            or known_alt_plan(name, stock_url).get("alt_url", ""),
        "alt_name": _clean_text(p.get("alt_name"), 120)
            or known_alt_plan(name, stock_url).get("alt_name", ""),
        "enabled": p.get("enabled") is not False,
        "status": status,
        "last_result": p.get("last_result") if p.get("last_result") in ("in", "out", "unknown", "") else "",
        "last_checked_at": _clean_int(p.get("last_checked_at")),
        # last_fix_at: 只记修复按钮点击（诊断用，修复无限流）
        # （自动轮会打），否则自动查完首次点修复被误拦几秒后再点。
        "last_fix_at": _clean_int(p.get("last_fix_at")),
        "coupon": _clean_text(p.get("coupon"), 64),
        "coupon_note": _clean_text(p.get("coupon_note"), 200),
        "coupon_at": _clean_int(p.get("coupon_at")),
        "acked": acked,
        # unseen 服务端存：首页按钮变绿保持，逐行点新货标记确认才恢复；
        # 旧数据已在有货且没确认过的补 unseen 一次。
        "unseen": p.get("unseen") is True or (status == "in" and not acked),
        "last_error": _clean_text(p.get("last_error"), 300),
        "last_diag": _clean_text(p.get("last_diag"), 300),
    }


def normalize_restock(raw):
    v = raw
    if isinstance(v, str):
        try:
            v = json.loads(v or "{}")
        except Exception:
            v = {}
    if not isinstance(v, dict):
        v = {}
    plans, seen = [], set()
    for p in v.get("plans") if isinstance(v.get("plans"), list) else []:
        np = normalize_restock_plan(p)
        if np and np["id"] not in seen:
            seen.add(np["id"])
            plans.append(np)
    plans = plans[:RESTOCK_MAX_PLANS]
    seeded = v.get("seeded") is True or bool(plans)
    if not seeded:
        # 首次使用预置 7 档（删掉不复活，seeded 标记保证）；初始售罄，
        # 第一次见到有货就是补货跳变并通知。
        plans = [normalize_restock_plan(dict(d, enabled=True, status="out", last_result="",
                                             last_checked_at=0, coupon="", coupon_note="", coupon_at=0))
                 for d in DEFAULT_RESTOCK_PLANS]
    try:
        interval = int(v.get("interval_min"))
    except (TypeError, ValueError):
        interval = RESTOCK_DEFAULT_INTERVAL
    probe_tasks = []
    for t in v.get("probe_tasks") if isinstance(v.get("probe_tasks"), list) else []:
        if not isinstance(t, dict):
            continue
        urls = [_clean_text(u, 600) for u in (t.get("urls") or []) if validate_public_url(u)["ok"]][:4]
        if not _clean_text(t.get("plan_id"), 64) or not urls or not _clean_text(t.get("nonce"), 64):
            continue
        probe_tasks.append({
            "plan_id": _clean_text(t.get("plan_id"), 64), "name": _clean_text(t.get("name"), 120),
            "urls": urls, "nonce": _clean_text(t.get("nonce"), 64),
            "queued_at": _clean_int(t.get("queued_at")),
            "assigned_to": _clean_text(t.get("assigned_to"), 64),
            "assigned_at": _clean_int(t.get("assigned_at")),
            "tried": [_clean_text(x, 64) for x in (t.get("tried") or []) if _clean_text(x, 64)][:8],
        })
    fetch_tasks = []
    for t in v.get("fetch_tasks") if isinstance(v.get("fetch_tasks"), list) else []:
        if not isinstance(t, dict):
            continue
        url = _clean_text(t.get("url"), 600)
        if not _clean_text(t.get("nonce"), 64) or not validate_public_url(url)["ok"]:
            continue
        fetch_tasks.append({
            "url": url, "nonce": _clean_text(t.get("nonce"), 64),
            "queued_at": _clean_int(t.get("queued_at")),
            "assigned_to": _clean_text(t.get("assigned_to"), 64),
            "assigned_at": _clean_int(t.get("assigned_at")),
            "tried": [_clean_text(x, 64) for x in (t.get("tried") or []) if _clean_text(x, 64)][:8],
            "rotations": _clean_int(t.get("rotations")),
            "result": t.get("result") if isinstance(t.get("result"), dict) else None,
        })
    return {
        "enabled": v.get("enabled") is not False,
        "interval_min": min(RESTOCK_MAX_INTERVAL, max(RESTOCK_MIN_INTERVAL, interval)),
        "seeded": True,
        "last_check_at": _clean_int(v.get("last_check_at")),
        "last_manual_check_at": _clean_int(v.get("last_manual_check_at")),
        "probe_tasks": probe_tasks[:RESTOCK_MAX_PLANS],
        "fetch_tasks": fetch_tasks[:4],
        "plans": plans,
    }


def restock_cfg(cfg, persist=False):
    before = json.dumps(cfg.get("restock"), sort_keys=True, ensure_ascii=False)
    out = normalize_restock(cfg.get("restock"))
    cfg["restock"] = out
    if persist and json.dumps(out, sort_keys=True, ensure_ascii=False) != before:
        try:
            save_config(cfg)
        except Exception:
            pass
    return out


def restock_view(rcfg, now_sec):
    nxt = rcfg["last_check_at"] + rcfg["interval_min"] * 60 if (rcfg["enabled"] and rcfg["last_check_at"]) \
        else (now_sec if rcfg["enabled"] else 0)
    out = dict(rcfg)
    out["next_check_at"] = nxt
    out["max_plans"] = RESTOCK_MAX_PLANS
    out["unseen_count"] = sum(1 for p in rcfg["plans"] if p["unseen"])
    return out


def beijing_stamp(now_sec):
    return _beijing_now(now_sec).strftime("%Y-%m-%d %H:%M")


def monitor_paused(cfg):
    # 旧版没有 CF 版监控总开关；只认导入/配置里已有的暂停标记显示
    # 「已暂停」，不新增暂停开关（差异清单注明）。
    v = cfg.get("monitor_paused")
    if v is True or v == 1 or v == "1":
        return True
    m = cfg.get("monitor")
    return isinstance(m, dict) and m.get("paused") is True


# ---- SSRF 防护：只抓公网 http/https，拒内网/带账号密码，跳转逐跳校验 ----
def validate_public_url(raw):
    try:
        u = urllib.parse.urlparse(str(raw or "").strip())
        host = (u.hostname or "").lower()
        _port = u.port  # 格式不对的端口在这里抛错
    except Exception:
        return {"ok": False, "error": "地址格式不对"}
    if u.scheme not in ("http", "https"):
        return {"ok": False, "error": "只支持 http/https 地址"}
    if u.username or u.password:
        return {"ok": False, "error": "地址里不能带账号密码"}
    if not host or host == "localhost" or host.endswith(".local") or host.endswith(".internal") \
            or ("." not in host and ":" not in host):
        return {"ok": False, "error": "这个地址不像是公网地址"}
    m = re.fullmatch(r"(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})", host)
    if m:
        a, b = int(m.group(1)), int(m.group(2))
        priv = a == 0 or a == 10 or a == 127 or a >= 224 or (a == 169 and b == 254) \
            or (a == 172 and 16 <= b <= 31) or (a == 192 and b == 168) \
            or (a == 100 and 64 <= b <= 127) or (a == 198 and b in (18, 19)) or (a == 192 and b == 0)
        if priv:
            return {"ok": False, "error": "内网地址不能抓"}
    if ":" in host:
        h = host
        if h in ("::1", "::") or h.startswith(("fe8", "fe9", "fea", "feb", "fc", "fd")) \
                or h.startswith(("::ffff:127.", "::ffff:10.", "::ffff:192.168.")):
            return {"ok": False, "error": "内网地址不能抓"}
    return {"ok": True, "url": urllib.parse.urlunparse(u)}


_PRIVATE_NETS = [ipaddress.ip_network(n) for n in (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "169.254.0.0/16",
    "100.64.0.0/10", "0.0.0.0/8", "224.0.0.0/4", "::1/128", "fe80::/10", "fc00::/7")]


def _host_resolves_public(host):
    """域名解析到内网就拒（防 DNS 指向内网）。198.18/15 是部分代理
    DNS 的 fake-IP 段，不在此列，免得整类环境探针/直抓全失效。"""
    try:
        infos = socket.getaddrinfo(host, None)
    except Exception:
        return False
    if not infos:
        return False
    for info in infos:
        try:
            ip = ipaddress.ip_address(info[4][0])
        except Exception:
            return False
        if any(ip in net for net in _PRIVATE_NETS):
            return False
    return True


def is_challenge_page(text):
    t = str(text or "")[:20000].lower()
    return any(k in t for k in ("just a moment", "one moment, please", "one moment please",
                                "请稍候", "attention required", "cf-challenge", "challenge-platform",
                                "verify you are human", "checking your browser",
                                "enable javascript and cookies"))


_UA_MOBILE = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
_UA_DESKTOP = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _real_fetch(url, ua, accept_lang):
    """真实抓取一跳：不自动跟跳转（上层逐跳校验）。返回 dict。"""
    req = urllib.request.Request(url, headers={
        "User-Agent": ua, "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
        "Accept-Language": accept_lang})
    opener = urllib.request.build_opener(_NoRedirect)
    try:
        with opener.open(req, timeout=RESTOCK_FETCH_TIMEOUT_SEC) as r:
            body = r.read(RESTOCK_MAX_BYTES + 1)[:RESTOCK_MAX_BYTES]
            return {"status": int(r.status or 0), "headers": r.headers,
                    "text": body.decode("utf-8", "replace")}
    except urllib.error.HTTPError as e:
        try:
            body = e.read(RESTOCK_MAX_BYTES + 1)[:RESTOCK_MAX_BYTES]
            text = body.decode("utf-8", "replace")
        except Exception:
            text = ""
        return {"status": int(e.code or 0), "headers": e.headers, "text": text}


def fetch_stock_page(raw_url, fetch_fn=None):
    """抓一页：被拦（401/403/429/503 或人机验证页）换桌面指纹重试一次。
    fetch_fn(url, ua, lang) 可注入便于测试，返回 {status, headers, text}。"""
    first = _fetch_stock_once(raw_url, _UA_MOBILE, "zh-CN,zh;q=0.9,en;q=0.8", fetch_fn)
    if first["ok"] or not first.get("blocked"):
        return first
    second = _fetch_stock_once(raw_url, _UA_DESKTOP, "en-US,en;q=0.9", fetch_fn)
    return second if second["ok"] else first


def _fetch_stock_once(raw_url, ua, accept_lang, fetch_fn):
    cur = validate_public_url(raw_url)
    if not cur["ok"]:
        return {"ok": False, "error": cur["error"], "text": "", "final_url": ""}
    url = cur["url"]
    for hop in range(RESTOCK_MAX_REDIRECTS + 1):
        if fetch_fn is None:
            host = (urllib.parse.urlparse(url).hostname or "").lower()
            if not _host_resolves_public(host):
                return {"ok": False, "error": "这个地址解析到内网或解析不了，已拒绝",
                        "text": "", "final_url": url}
        try:
            r = (fetch_fn or _real_fetch)(url, ua, accept_lang)
        except Exception as e:
            return {"ok": False, "error": "抓取失败：" + str(e)[:80], "text": "", "final_url": url}
        status = int(r.get("status") or 0)
        if 300 <= status < 400:
            headers = r.get("headers") or {}
            loc = headers.get("Location") or headers.get("location") or ""
            if not loc or hop == RESTOCK_MAX_REDIRECTS:
                return {"ok": False, "error": "跳转太多或没有跳转地址", "text": "", "final_url": url}
            nxt = urllib.parse.urljoin(url, loc)
            v = validate_public_url(nxt)
            if not v["ok"]:
                return {"ok": False, "error": "跳转到了内网地址，已拒绝", "text": "", "final_url": url}
            url = v["url"]
            continue
        if status < 200 or status >= 300:
            blocked = status in (401, 403, 429, 503)
            return {"ok": False, "status": status, "blocked": blocked,
                    "error": "页面被拦截（%d）" % status if blocked else "页面返回 %s" % (status or "未知状态"),
                    "text": "", "final_url": url}
        text = str(r.get("text") or "")[:RESTOCK_MAX_BYTES]
        if is_challenge_page(text):
            return {"ok": False, "status": status, "blocked": True,
                    "error": "页面被拦截（人机验证）", "text": "", "final_url": url}
        return {"ok": True, "status": status, "text": text, "final_url": url}
    return {"ok": False, "error": "跳转太多", "text": "", "final_url": url}


_HTML_ENTITIES = {
    "nbsp": " ", "mdash": "—", "ndash": "–", "hellip": "…", "middot": "·",
    "bull": "•", "laquo": "«", "raquo": "»", "lsquo": "‘", "rsquo": "’",
    "ldquo": "“", "rdquo": "”", "copy": "©", "reg": "®", "trade": "™",
    "deg": "°", "lt": "<", "gt": ">", "quot": '"', "apos": "'",
}


def decode_html_entities(s):
    s = str(s or "")
    s = re.sub(r"&#x([0-9a-f]+);", lambda m: chr(int(m.group(1), 16))
               if 0 < int(m.group(1), 16) < 0x110000 else " ", s, flags=re.I)
    s = re.sub(r"&#(\d+);", lambda m: chr(int(m.group(1)))
               if 0 < int(m.group(1)) < 0x110000 else " ", s)
    s = re.sub(r"&([a-z]+);", lambda m: _HTML_ENTITIES.get(m.group(1).lower(), m.group(0)), s, flags=re.I)
    return re.sub(r"&amp;", "&", s, flags=re.I)


def html_to_text(html_text):
    s = re.sub(r"<script[\s\S]*?</script>", " ", str(html_text or ""), flags=re.I)
    s = re.sub(r"<style[\s\S]*?</style>", " ", s, flags=re.I)
    s = re.sub(r"<[^>]+>", " ", s)
    return re.sub(r"\s+", " ", decode_html_entities(s)).strip()


def page_scan_text(raw):
    """通用完整扫描（同步 CF .33/.34）：可见文字 + input 数值配对最近
    前置标题/标签和紧跟单位（CloudCone IPv4 卡 h6+input#ip+IPs）+
    name/id 与 value、data-*/title/alt/aria-label/placeholder 属性 +
    script JS/JSON 数据。配置字段扫全页，名称/价格/库存仍只看可见。"""
    src = str(raw or "")
    parts = [html_to_text(src)]
    labels = []
    for m in re.finditer(r"<(?:h[1-6]|label|legend|th|dt)[^>]*>([\s\S]*?)</(?:h[1-6]|label|legend|th|dt)>", src, re.I):
        if re.search(r"<(?:input|div|select|textarea)\b", m.group(1), re.I):
            continue
        t = html_to_text(m.group(1))
        if t and len(t) <= 40:
            labels.append((m.start(), t))
    for m in re.finditer(r"<input\b[^>]*>", src, re.I):
        vm = re.search(r"\bvalue\s*=\s*[\"']([^\"']+)[\"']", m.group(0), re.I)
        if not vm or not vm.group(1).strip():
            continue
        label = ""
        for at, t in labels:
            if at < m.start() and m.start() - at <= 1200:
                label = t
            elif at >= m.start():
                break
        if not label:
            continue
        unit = (html_to_text(src[m.end():m.end() + 200]).split(" ") or [""])[0]
        parts.append(("%s %s %s" % (label, vm.group(1).strip(),
                     unit if re.fullmatch(r"[A-Za-z]{1,8}", unit) else "")).strip())
    for tag in re.findall(r"<[^>]+>", src):
        nm = re.search(r"(?:name|id)\s*=\s*[\"']([^\"']+)[\"']", tag, re.I)
        vm = re.search(r"\bvalue\s*=\s*[\"']([^\"']*)[\"']", tag, re.I)
        if nm and vm:
            parts.append(nm.group(1) + " " + vm.group(1))
        for a in re.finditer(r"(data-[\w-]+|title|alt|aria-label|placeholder)\s*=\s*[\"']([^\"']*)[\"']", tag, re.I):
            parts.append(a.group(1) + " " + a.group(2))
    for sc in re.finditer(r"<script[^>]*>([\s\S]*?)</script>", src, re.I):
        parts.append(re.sub(r'[<>{}"]', " ", decode_html_entities(sc.group(1))))
    return re.sub(r"\s+", " ", " \n ".join(parts)).strip()


def is_generic_title(cand):
    s = decode_html_entities(cand).strip()
    return bool(
        re.match(r"(?:create|deploy|order|configure|checkout|buy|创建|新建|部署|订购|购买|配置|开通)\s*(?:a\s+|the\s+|your\s+|new\s+)?(?:vps|server|instance|cloud\s*server|服务器|实例|主机|云服务器)\b", s, re.I)
        or re.match(r"(?:创建|新建)?\s*(?:VPS|服务器|实例|云服务器)$", s, re.I)
        or re.match(r"create\s+(?:a\s+)?(?:vps|server|instance)$", s, re.I))


_OUT_MARKERS = ["out of stock", "sold out", "0 available", "0 个可用", "0个可用",
                "售罄", "缺货", "已售完", "无货", "暂时无货"]
_IN_MARKERS = ["add to cart", "order now", "in stock", "有货", "立即购买", "立即订购", "现在购买",
               "configure your server", "choose billing cycle", "root password",
               "登录部署", "立即部署", "deploy now", "create vps", "创建 vps"]
_DEPLOY_BTN_RE = re.compile(r"登录部署|立即部署|部署服务器|deploy\s*now|create\s+(?:vps|server|instance)|创建\s*(?:vps|服务器|实例)", re.I)
_TOTAL_PRICE_RE = re.compile(r"(?:总计|总价|合计|total)[^0-9$]{0,20}(?:\$\s*)?\d|\d+(?:\.\d+)?\s*(?:美元|usd)\s*(?:/|每)?\s*年", re.I)


def _deploy_page_verdict(t):
    if not _DEPLOY_BTN_RE.search(t) or not _TOTAL_PRICE_RE.search(t):
        return ""
    return "out" if any(m in t for m in _OUT_MARKERS) else "in"


def _marker_verdict(text):
    t = text.lower()
    deploy = _deploy_page_verdict(t)
    if deploy:
        return deploy
    avail = re.search(r"\b([1-9]\d*)\s*available\b", t) or re.search(r"([1-9]\d*)\s*个可用", t)
    has_out = any(m in t for m in _OUT_MARKERS)
    has_in = bool(avail) or any(m in t for m in _IN_MARKERS)
    if has_out and not has_in:
        return "out"
    if has_in and not has_out:
        return "in"
    return "unknown"


def parse_stock(html_text, plan_name="", alt_name=""):
    raw = str(html_text or "")
    avail_m = re.search(r'"availability"\s*:\s*"[^"]*?(OutOfStock|SoldOut|InStock|PreOrder)"', raw, re.I) \
        or re.search(r"availability[^<]{0,40}?(OutOfStock|SoldOut|InStock)", raw, re.I)
    if avail_m:
        return "in" if re.search(r"instock|preorder", avail_m.group(1), re.I) else "out"
    text = html_to_text(raw)
    text = re.sub(r"有货\s*(比例|时段|率)", " ", text)
    text = re.sub(r"有货\s*\d+(\.\d+)?\s*%", " ", text)
    text = re.sub(r"(上次|最近|补货)(补货|历史|记录|时段)", " ", text)
    if not text:
        return "unknown"
    deploy = _deploy_page_verdict(text.lower())
    if deploy:
        return deploy
    cand_set = []
    for nm in (plan_name, alt_name):
        words = [w for w in re.split(r"[\s·]+", str(nm or "")) if w]
        for n in range(len(words), 1, -1):
            cand_set.append(" ".join(words[len(words) - n:]))
        if len(words) > 2:
            cand_set.append(" ".join(words[1:]))
        for w in words:
            if re.search(r"[A-Za-z]", w) and re.search(r"\d", w) and len(w) >= 3:
                cand_set.append(w)
    tokens = sorted({w for w in cand_set if len(w) >= 3}, key=len, reverse=True)
    lower = text.lower()
    for tok in tokens:
        i = lower.find(tok.lower())
        if i < 0:
            continue
        win_start = max(0, i - 120)
        win = text[win_start:i + 700]
        wl, at = win.lower(), i - win_start

        def dists(markers):
            after, before = [], []
            for mk in markers:
                j = wl.find(mk)
                while j >= 0:
                    (after if j >= at else before).append(abs(j - at))
                    j = wl.find(mk, j + 1)
            return after, before

        in_after, in_before = dists(_IN_MARKERS)
        out_after, out_before = dists(_OUT_MARKERS)
        for mm in re.finditer(r"\b[1-9]\d*\s*available\b|[1-9]\d*\s*个可用", wl):
            (in_after if mm.start() >= at else in_before).append(abs(mm.start() - at))
        # Card-header badge (KiX): exact in/out-of-stock badge ending
        # within a brand word before the name counts; a previous
        # plan's Order Now / N Available before the name must not leak.
        def badge_dist(markers):
            best = float("inf")
            for mk in markers:
                j = wl.find(mk)
                while j >= 0:
                    gap = at - (j + len(mk))
                    if 0 <= gap <= 24:
                        best = min(best, at - j)
                    j = wl.find(mk, j + 1)
            return best
        use_after = bool(in_after or out_after)
        in_dist = min(min(in_after if use_after else in_before, default=float("inf")),
                      badge_dist(["in stock", "有货"]))
        out_dist = min(min(out_after if use_after else out_before, default=float("inf")),
                       badge_dist(["out of stock", "sold out", "售罄"]))
        if in_dist == float("inf") and out_dist == float("inf"):
            verdict = "unknown"
        else:
            verdict = "in" if in_dist < out_dist else "out"
        if verdict != "unknown":
            return verdict
        if lower.find(tok.lower(), i + 1) < 0 and len(text) < 6000:
            break
        return "unknown"
    # 同系列型号在页、这一档不在（绿云分类页下架圣何塞档）：别人的
    # 标记不能判这一档，无标记交给下一环聚合站。
    model_tok = next((m.group(0) for t in tokens
                      for m in [re.search(r"[A-Za-z]{4,}[A-Za-z0-9]*-\d+", t)] if m), "")
    if model_tok:
        prefix = model_tok[:6].lower()
        siblings = re.findall(r"[A-Za-z]{4,}[A-Za-z0-9]*-\d+", text)
        if any(t.lower().startswith(prefix) and t.lower() != model_tok.lower()
               for t in siblings):
            return "unknown"
    return _marker_verdict(text)


def stock_hit(html_text, plan_name=""):
    raw = str(html_text or "")
    avail_m = re.search(r'"availability"\s*:\s*"[^"]*?(OutOfStock|SoldOut|InStock|PreOrder)"', raw, re.I)
    if avail_m:
        return "命中" + avail_m.group(1)
    text = html_to_text(raw).lower()
    words = [w for w in re.split(r"[\s·]+", str(plan_name or "")) if w]
    cand = " ".join(words[1:]).lower() if len(words) > 1 else ""
    name_seen = bool(cand and cand in text)
    for mk in _OUT_MARKERS + _IN_MARKERS:
        if mk in text:
            return ("名称+标记" if name_seen else "标记") + mk
    return "名称在·无标记" if name_seen else "名称未出现·无标记"


_MONTHS = {m: i for i, m in enumerate(
    ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"])}


def alt_freshness(html_text, now_sec):
    text = html_to_text(html_text)
    iso = re.search(r"(?:stock confirmed|last check(?:ed| attempt)?)\s*:?\s*(\d{4})-(\d{1,2})-(\d{1,2})",
                    text, re.I)
    if iso:
        y, mo, d = int(iso.group(1)), int(iso.group(2)) - 1, int(iso.group(3))
        t = datetime(y, mo + 1, d, tzinfo=timezone.utc).timestamp()
        return {"ageDays": max(0, int((now_sec - t) // 86400)),
                "label": "%d-%d" % (mo + 1, d)}
    m = re.search(r"last checked\s+([A-Za-z]{3})[a-z]*\s+(\d{1,2}),?\s+(\d{4})", text, re.I)
    if m and m.group(1).lower() in _MONTHS:
        mo, d, y = _MONTHS[m.group(1).lower()], int(m.group(2)), int(m.group(3))
    else:
        m = re.search(r"last checked\s+(\d{1,2})\s+([A-Za-z]{3})[a-z]*(?:,?\s+(\d{4}))?", text, re.I)
        if not m or m.group(2).lower() not in _MONTHS:
            return None
        d, mo = int(m.group(1)), _MONTHS[m.group(2).lower()]
        y = int(m.group(3)) if m.group(3) else datetime.fromtimestamp(now_sec, timezone.utc).year
    t = datetime(y, mo + 1, d, tzinfo=timezone.utc).timestamp()
    age = max(0, int((now_sec - t) // 86400))
    return {"ageDays": age, "label": "%d-%d" % (mo + 1, d)}


_COUPON_STOP = {"CODE", "COUPON", "PROMO", "DISCOUNT", "CHECKOUT", "APPLY", "ENTER", "USING",
                "WITH", "YOUR", "THIS", "THAT", "FROM", "PAGE", "HTML", "HTTP", "HTTPS",
                "TRUE", "FALSE", "NULL", "NONE", "USD", "YEAR", "ANNUAL"}


def parse_coupon(html_text):
    text = html_to_text(html_text)
    if not text:
        return {"code": "", "note": ""}
    patterns = [
        r"(?:coupon|promo(?:tion)?\s*code|discount\s*code|优惠码|折扣码|优惠代码)\s*(?:code)?\s*[:：]?\s*[\"'「]?\s*([A-Za-z0-9][A-Za-z0-9_-]{3,31})",
        r"(?:use|using|enter|apply)\s+(?:the\s+)?code\s+[\"'「]?\s*([A-Za-z0-9][A-Za-z0-9_-]{3,31})",
        r"code\s*[:：]\s*[\"'「]?\s*([A-Z0-9][A-Z0-9_-]{3,31})",
    ]
    for pat in patterns:
        m = re.search(pat, text, re.I)
        if not m:
            continue
        code = re.sub(r"[-_]+$", "", m.group(1))
        if code.upper() in _COUPON_STOP or not re.search(r"[A-Za-z]", code):
            continue
        at = text.find(m.group(0))
        note = text[max(0, at - 40):at + len(m.group(0)) + 60].strip()[:160]
        return {"code": code, "note": note}
    return {"code": "", "note": ""}


_LOCATIONS = [
    ("洛杉矶", re.compile(r"los angeles|洛杉矶", re.I)), ("圣何塞", re.compile(r"san jose|圣何塞", re.I)),
    ("凤凰城", re.compile(r"phoenix|凤凰城", re.I)), ("芝加哥", re.compile(r"chicago|芝加哥", re.I)),
    ("西雅图", re.compile(r"seattle|西雅图", re.I)), ("达拉斯", re.compile(r"dallas|达拉斯", re.I)),
    ("纽约", re.compile(r"new york|纽约", re.I)), ("新加坡", re.compile(r"singapore|新加坡", re.I)),
    ("东京", re.compile(r"tokyo|东京", re.I)), ("香港", re.compile(r"hong kong|香港", re.I)),
]

_CONFIG_LABEL = (r"(?:cores?|cpu|vcpu|vcore|ram|memory|storage|disk|ssd|nvme|bandwidth|transfer|"
                 r"traffic|port|ipv4|ipv6|location|datacenter|data\s*center|region|os|"
                 r"operating\s*system|billing(?:\s*cycle)?|hostname|password|内存|硬盘|存储|带宽|"
                 r"流量|端口|机房|数据中心|位置|操作系统|计费周期)")
_CONFIG_LABEL_LINE = re.compile(
    r"^(?:%s\s*[:：]?\s*(?:\d+(?:\.\d+)?\s*(?:GB|TB|MB|G|T)?)?|"
    r"\d+(?:\.\d+)?\s*(?:GB|TB|MB|G|T)?\s*%s)$" % (_CONFIG_LABEL, _CONFIG_LABEL), re.I)


def is_config_label_line(line):
    return bool(_CONFIG_LABEL_LINE.match(str(line or "").strip()))


_MERCHANT_NAMES = [
    (re.compile(r"cloudcone", re.I), "CloudCone"), (re.compile(r"dedirock", re.I), "DediRock"),
    (re.compile(r"greencloud", re.I), "GreenCloud"), (re.compile(r"racknerd", re.I), "RackNerd"),
    (re.compile(r"tnahosting", re.I), "TNAHosting"), (re.compile(r"softshellweb", re.I), "SoftShellWeb"),
]


def fallback_plan_name(page_url, note):
    merchant, slug_name = "", ""
    try:
        u = urllib.parse.urlparse(page_url or "")
        host = re.sub(r"^(?:www|app|my|billing|client|panel)\.", "", u.hostname or "", flags=re.I)
        for rx, n in _MERCHANT_NAMES:
            if rx.search(host):
                merchant = n
                break
        if not merchant:
            label = re.sub(r"[-_]+", " ", host.split(".")[0]).strip()
            if re.search(r"[a-z]", label, re.I):
                merchant = re.sub(r"\b\w", lambda m: m.group(0).upper(), label)
        generic = re.compile(r"^(?:vps|kvm|create|store|cart|billing|index|product|plan|order|checkout|client|app|server|instance|deploy)$", re.I)
        segs = []
        for s in (u.path or "").split("/"):
            if not s:
                continue
            try:
                s = urllib.parse.unquote(s)
            except Exception:
                pass
            if re.search(r"[a-z]", s, re.I) and not re.fullmatch(r"\d+", s) and not generic.match(s):
                segs.append(s)
        seg = segs[-1] if segs else ""
        if seg and re.search(r"[-_]", seg):
            slug_name = " ".join(
                w.upper() if re.fullmatch(r"(?:vps|kvm|ssd|nvme)", w, re.I)
                else w[:1].upper() + w[1:]
                for w in re.split(r"[-_]+", re.sub(r"\.(php|html?)$", "", seg, flags=re.I)) if w)
    except Exception:
        pass
    bits = [b for b in str(note or "").split(" · ") if b]
    loc = next((b for b in bits if any(zh == b for zh, _ in _LOCATIONS)), "")
    # 组装名 = 商家 + 机房，配置不进名字。
    if merchant and loc:
        return ("%s %s" % (merchant, loc))[:120]
    if merchant and slug_name:
        return ("%s %s" % (merchant, slug_name))[:120]
    if merchant:
        return merchant + " VPS"
    if loc:
        return loc + " VPS"
    return slug_name


_IP_WORD_NUM = {"one": 1, "two": 2, "three": 3, "four": 4, "five": 5}


def parse_ip_info(text):
    """IP 信息进配置（同步 CF .29/.32）：IPv4 个数 + IPv6 有无/子网，
    页面写了才填、没写不猜；认 IPV4 ADDRESS 分行写法。"""
    t = str(text or "")
    bits = []
    v6_only = bool(re.search(r"ipv6[\s-]*only|纯\s*ipv6|仅\s*ipv6", t, re.I))
    no_v4 = v6_only or bool(re.search(
        r"(?:no|without|not\s+include[ds]?)\s+(?:dedicated\s+)?ipv4|ipv4\s*(?:not\s+(?:available|included|supported)|unavailable)|(?:无|没有|不支持|不含)\s*ipv4", t, re.I))
    no_v6 = bool(re.search(
        r"(?:no|without|not\s+include[ds]?)\s+ipv6|ipv6\s*(?:not\s+(?:available|included|supported)|unavailable)|(?:无|没有|不支持|不含)\s*ipv6", t, re.I))
    v4m = (re.search(r"(?<![A-Za-z0-9/])(\d+)\s*(?:x|×)?\s*(?:个)?\s*(?:dedicated\s+)?ipv4\b", t, re.I)
           or re.search(r"\b(one|two|three|four|five)\s+(?:dedicated\s+)?ipv4\b", t, re.I)
           or re.search(r"ipv4\s*(?:address|addresses|地址)\s*[:：]?\s*(\d+)\s*(?:ips?|个)?\b", t, re.I)
           or re.search(r"ipv4\s*(?:地址|addresses?|ips?)?\s*[:：x×]\s*(\d+)\s*(?:个)?", t, re.I)
           or re.search(r"ipv4\s*(?:地址)?\s*(\d+)\s*个", t, re.I)
           or re.search(r"ipv4\s*[:= ]\s*(\d+)\b(?!\s*(?:gb|mb|tb))", t, re.I))
    v4 = None
    if v4m:
        v4 = _IP_WORD_NUM.get(v4m.group(1).lower()) or int(v4m.group(1))
    if no_v4:
        bits.append("无IPv4")
    elif v4:
        bits.append("%d个IPv4" % v4)
    elif re.search(r"\bnat\s*(?:ipv4|ip)\b|ipv4\s*nat|共享\s*ipv4", t, re.I):
        bits.append("NAT IPv4")
    elif re.search(r"(?:dedicated|static|public)\s+ipv4|ipv4\s*(?:address\s+)?(?:included|available)|ipv4\s*[:：]\s*(?:yes|有|支持)|(?:含|包含|提供|有)\s*(?:\d+\s*个\s*)?ipv4|ipv4\s*地址|ipv4\s*(?:\+|&|/)\s*ipv6", t, re.I):
        bits.append("含IPv4")
    subnet = (re.search(r"ipv6[^0-9]{0,16}/\s*(48|56|64|80|96|112|120|128)\b", t, re.I)
              or re.search(r"/\s*(48|56|64|80|96|112|120|128)\s*(?:ipv6|子网|subnet)", t, re.I))
    v6count = None if subnet else (
        re.search(r"(?<![A-Za-z0-9/])(\d+)\s*(?:x|×)?\s*(?:个)?\s*ipv6\s*(?:地址|addresses?)?\b", t, re.I)
        or re.search(r"ipv6\s*(?:地址|addresses?)?\s*[:：x×]\s*(\d+)\s*(?:个)?", t, re.I))
    if no_v6 and not subnet and not v6count:
        bits.append("无IPv6")
    elif subnet:
        bits.append("IPv6 /%s子网" % subnet.group(1))
    elif v6count:
        bits.append("%s个IPv6" % v6count.group(1))
    elif v6_only or re.search(
            r"ipv6\s*(?:supported|support|included|available|ready|enabled|地址)|ipv6\s*[:：]\s*(?:yes|有|支持|available)|(?:支持|有|含|包含|提供)\s*ipv6|ipv4\s*(?:\+|&|and|和|与|/)\s*ipv6|ipv6\s*(?:\+|&|and|和|与|/)\s*ipv4|双栈", t, re.I):
        bits.append("有IPv6")
    return bits


def config_missing_from_note(note):
    """配置必填项（同步 CF .30）：CPU/内存/磁盘/带宽/月流量。"""
    t = str(note or "")
    miss = []
    if not re.search(r"\d+\s*(?:核|(?:vCPU|vCore|CPU|cores?)\b)", t, re.I) and not re.search(r"\d+C\d+G", t, re.I):
        miss.append("CPU")
    if (not re.search(r"核\s*\d+(?:\.\d+)?\s*G", t, re.I) and not re.search(r"\d+C\d+G", t, re.I)
            and not re.search(r"\d+(?:\.\d+)?\s*G(?:B)?\s*(?:内存|RAM|Memory)", t, re.I)
            and not re.search(r"(?:内存|RAM|Memory)\s*[:：]?\s*\d", t, re.I)):
        miss.append("内存")
    if (not re.search(r"\d+\s*G(?:B)?[^·]{0,10}(?:SSD|NVMe|固态硬盘|硬盘|磁盘|Disk|Storage)", t, re.I)
            and not re.search(r"(?:SSD|NVMe|固态硬盘|硬盘|磁盘|Disk|Storage)[^·]{0,10}\d", t, re.I)):
        miss.append("磁盘")
    if not re.search(r"Gbps|Mbps|Gb/s|Mb/s|带宽|端口", t, re.I):
        miss.append("带宽")
    if (not re.search(r"\d+(?:\.\d+)?\s*(?:TB|GB)\s*(?:/\s*月|月|流量|Bandwidth|Transfer)", t, re.I)
            and not re.search(r"月流量|流量\s*[:：]?\s*\d", t, re.I)):
        miss.append("月流量")
    return miss


def parse_plan_info(html_text, page_url=""):
    raw = str(html_text or "")
    text = html_to_text(raw)
    scan = page_scan_text(raw)
    missing = []
    name = ""
    title_m = re.search(r"<title[^>]*>([\s\S]*?)</title>", raw, re.I)
    h1_m = re.search(r"<h1[^>]*>([\s\S]*?)</h1>", raw, re.I)
    for cand_raw in (h1_m.group(1) if h1_m else "", title_m.group(1) if title_m else ""):
        cand = re.split(r"\s+[|–—-]\s+|\s*\|\s*", html_to_text(cand_raw))[0].strip()[:120]
        if cand and not is_config_label_line(cand) and not is_generic_title(cand) \
                and not is_generic_title(html_to_text(cand_raw)):
            name = cand
            break
    annual = re.search(r"\$\s*(\d+(?:\.\d{1,2})?)\s*(?:USD)?\s*(?:/|per\s+)?\s*(?:year|yr|annually|annual|年)", text, re.I) \
        or re.search(r"(?:year|annually|annual|年付)[^$]{0,30}\$\s*(\d+(?:\.\d{1,2})?)", text, re.I) \
        or re.search(r"(?:每年|年付|每年起价|起价)[^0-9]{0,12}(\d+(?:\.\d{1,2})?)\s*(?:美元|USD)", text) \
        or re.search(r"(\d+(?:\.\d{1,2})?)\s*美元\s*(?:/|每)?\s*年", text)
    any_price = re.search(r"\$\s*(\d+(?:\.\d{1,2})?)", text) \
        or re.search(r"(\d+(?:\.\d{1,2})?)\s*美元", text)
    price = _clean_price(annual.group(1)) if annual else (_clean_price(any_price.group(1)) if any_price else None)
    if price is None:
        missing.append("价格")
    bits = []
    for zh, rx in _LOCATIONS:
        if rx.search(scan):
            bits.append(zh)
            break
    cpu = re.search(r"(\d+)\s*个?\s*(?:CPU\s*cores?|cores?|vCPU|vCore|核)", scan, re.I) \
        or re.search(r"\bcores?\s*[:：]?\s*(\d+)\b", scan, re.I) \
        or re.search(r"\bcpu\s*[:：=]?\s*(\d+)\s*(?:cores?)?\b", scan, re.I)
    ram_mb = re.search(r"(\d+)\s*MB\s*(?:RAM|内存|Memory)\b", scan, re.I) \
        or re.search(r"\b(?:RAM|内存|Memory)\s*[:：=]?\s*(\d+)\s*MB\b", scan, re.I) \
        or re.search(r"\b(?:ram|memory)(?:_mb)?\s*[:= ]\s*(\d{3,})\b", scan, re.I)
    ram = re.search(r"(\d+(?:\.\d+)?)\s*(?:GB|G)\s*(?:Dedicated\s+)?(?:RAM|内存|Memory)\b", scan, re.I) \
        or re.search(r"\b(?:RAM|内存|Memory)\s*[:：=]?\s*(\d+(?:\.\d+)?)\s*(?:GB|G)\b", scan, re.I)
    ram_val = ram.group(1) if ram else None
    if ram_val is None and ram_mb:
        ram_val = ("%g" % (round(int(ram_mb.group(1)) / 102.4) / 10))
    if ram_val is None:
        rm = re.search(r"(\d+(?:\.\d+)?)\s*(?:GB|G)\b(?!\s*(?:of\s+)?(?:Pure\s+|RAID-?10\s+|SSD|NVMe|Disk|Storage|固态硬盘|硬盘|存储|Bandwidth|Transfer|带宽|流量))", scan, re.I)
        ram_val = rm.group(1) if rm else None
    # 磁盘间隔词写法（同步 CF .28）：30 GB Pure SSD Disk / 27 GB of
    # Pure SSD Disk / 55 GB of SSD-Cached Disk / 20 GB RAID-10 SSD；
    # 标签在前优先防把内存数读成磁盘；滑杆/JS 数据键也认。
    disk = re.search(r"(?:STORAGE|SSD|NVMe|Disk|固态硬盘|硬盘|存储)\s*[:：]?\s*(\d+(?:\.\d+)?)\s*(?:GBs?|G)\b", scan, re.I) \
        or re.search(r"(\d+(?:\.\d+)?)\s*(?:GB|G)s?\s+(?:of\s+)?(?:Pure\s+|RAID-?10\s+|SSD-?Cached\s+|Cached\s+)*(?:SSD|NVMe)\s*(?:Disk|Storage)?\b", scan, re.I) \
        or re.search(r"(\d+(?:\.\d+)?)\s*(?:GB|G)s?\s+(?:of\s+)?(?:Pure\s+|RAID-?10\s+)*(?:Disk|Storage|固态硬盘|硬盘|存储)", scan, re.I) \
        or re.search(r"\b(?:disk|storage|ssd)(?:_gb|Gb|GB)?\s*[:= ]\s*(\d+(?:\.\d+)?)\b", scan, re.I)
    bw = re.search(r"(\d+(?:\.\d+)?)\s*(TB)\s*(?:Bandwidth|Transfer|流量|/\s*(?:月|mo|month)|monthly|per month)?", scan, re.I) \
        or re.search(r"(\d+(?:\.\d+)?)\s*(GB)\s*(?:Bandwidth|Transfer|流量|/\s*(?:月|mo|month)|monthly|per month)", scan, re.I) \
        or re.search(r"(?:Bandwidth|Transfer|月流量|流量)\s*[:：=]?\s*(\d+(?:\.\d+)?)\s*(TB|GB)\b", scan, re.I)
    if cpu and ram_val:
        bits.append("%s核%sG" % (cpu.group(1), ram_val))
    elif cpu:
        bits.append("%s核" % cpu.group(1))
    elif ram_val:
        bits.append("%sG内存" % ram_val)
    if disk:
        bits.append("%sG SSD" % disk.group(1))
    if bw:
        bits.append("%s%s/月" % (bw.group(1), bw.group(2).upper()))
    # 带宽认 Gb/s 写法（同步 CF .32）；IP 排端口前（.35，手机框头可见）。
    port = re.search(r"(\d+(?:\.\d+)?)\s*(Gbps|Mbps|Gb/s|Mb/s|Gbit/s|Mbit/s)\b", scan, re.I)
    bits.extend(parse_ip_info(scan))
    if port:
        unit = "Gbps" if port.group(2).lower().startswith("g") else "Mbps"
        bits.append("%s%s端口" % (port.group(1), unit))
    note = " · ".join(bits)[:200]
    if not note:
        missing.append("机房/配置说明")
    name_note = ""
    if not name or is_config_label_line(name) or is_generic_title(name):
        fb = fallback_plan_name(page_url, note)
        if fb:
            name, name_note = fb, "套餐名是按商家+机房组装的，可改"
        else:
            name = ""
    if not name:
        missing.append("套餐名")
    status = parse_stock(raw, name)
    if status == "unknown":
        missing.append("当前库存")
    coupon = parse_coupon(raw)
    missing_config = [x for x, ok in (("CPU", cpu), ("内存", ram_val), ("磁盘", disk),
                                       ("带宽", port), ("月流量", bw)) if not ok]
    return {"name": name, "name_note": name_note, "note": note, "price": price,
            "status": status, "missing_config": missing_config,
            "coupon": coupon["code"], "coupon_note": coupon["note"],
            "order_url": page_url or "", "missing": missing}


_CONFIG_FEATURES = [
    re.compile(r"内存|\bRAM\b|Memory", re.I), re.compile(r"vCore|vCPU|\bCPU\b|\bcores?\b|核(?!心)", re.I),
    re.compile(r"固态硬盘|硬盘|\bSSD\b|\bNVMe\b|Disk|Storage|存储", re.I),
    re.compile(r"带宽|Bandwidth|Transfer|流量", re.I), re.compile(r"Gbps|Mbps|Gb/s|Mb/s|端口|Port\b", re.I),
    re.compile(r"IPv4|IPv6|IP\s*地址", re.I), re.compile(r"\bTB\b.*(?:月|monthly)|月带宽", re.I),
    re.compile(r"数据中心|Datacenter|机房|操作系统|Operating System", re.I),
]
_NAME_FEATURES = [
    (re.compile(r"(?:^|\s)(?:VPS|KVM)(?:\s|$)", re.I), 4),
    (re.compile(r"促销|promo|黑五|Black Friday|套餐|plan", re.I), 3),
    (re.compile(r"[A-Za-z]{3,}[A-Za-z0-9]*[-_][A-Za-z0-9]+"), 3),
    (re.compile(r"\d+(?:\.\d+)?\s*(?:GB|G)\b", re.I), 1),
    (re.compile(r"洛杉矶|圣何塞|凤凰城|芝加哥|Los Angeles|San Jose|Phoenix|Chicago", re.I), 1),
]


def classify_paste_line(raw_line):
    """粘贴文字逐行语义分类：套餐名/配置/价格/库存/优惠码/其他，
    按特征打分；纯配置量词行永不作套餐名。"""
    line = str(raw_line or "").strip()
    scores = {"name": 0, "config": 0, "price": 0, "stock": 0, "coupon": 0}
    if not line:
        return {"line": line, "kind": "other", "scores": scores}
    if is_config_label_line(line):
        scores["config"] += 6
        return {"line": line, "kind": "config", "scores": scores}
    if re.search(r"(?:优惠码|coupon|promo\s*code|折扣码)", line, re.I):
        scores["coupon"] += 5
    if re.search(r"(?:\d+\s*个可用|售罄|有货|缺货|无货|out of stock|in stock|sold out|available)", line, re.I):
        scores["stock"] += 5
    if _DEPLOY_BTN_RE.search(line):
        scores["stock"] += 5
    if re.search(r"(?:每年|年付|起价|per year|/year|/yr|annually)", line, re.I):
        scores["price"] += 3
    if re.search(r"(?:\$\s*\d|\d+(?:\.\d+)?\s*(?:美元|USD|元/年))", line, re.I):
        scores["price"] += 4
    for rx in _CONFIG_FEATURES:
        if rx.search(line):
            scores["config"] += 2
    for rx, w in _NAME_FEATURES:
        if rx.search(line):
            scores["name"] += w
    if re.search(r"[,，]$", line):
        scores["config"] += 2
    if len(line) > 90:
        scores["name"] -= 3
    if scores["coupon"] >= 5:
        kind = "coupon"
    elif scores["price"] >= 4 and scores["name"] < 4:
        kind = "price"
    elif scores["stock"] >= 5 and scores["name"] < 4:
        kind = "stock"
    elif scores["name"] >= 4 and scores["name"] > scores["config"]:
        kind = "name"
    elif scores["config"] >= 2 and scores["config"] >= scores["name"]:
        kind = "config"
    elif scores["name"] >= 2:
        kind = "name"
    elif scores["price"] >= 3:
        kind = "price"
    elif scores["stock"] >= 5:
        kind = "stock"
    else:
        kind = "other"
    return {"line": line, "kind": kind, "scores": scores}


def parse_pasted_text(raw_text, page_url=""):
    raw = str(raw_text or "")[:65536]
    info = parse_plan_info(raw, page_url)
    classified = [classify_paste_line(l) for l in raw.splitlines() if l.strip()]

    def by_kind(k):
        return [c for c in classified if c["kind"] == k]

    name_cands = sorted(by_kind("name"), key=lambda c: -c["scores"]["name"])
    if name_cands:
        nm = re.sub(r"[\t ]*\d+\s*个可用.*$", "", name_cands[0]["line"])
        nm = re.sub(r"[\t ]*(?:每年\s*)?起价.*$", "", nm)
        info["name"] = nm.strip()[:120]
    price_text = "\n".join(c["line"] for c in by_kind("price"))
    if price_text:
        p = parse_plan_info(price_text)["price"]
        if p is not None:
            info["price"] = p
    stock_text = "\n".join(c["line"] for c in by_kind("stock") + by_kind("name"))
    st = parse_stock(stock_text or raw, info["name"])
    if st == "unknown":
        st = parse_stock(raw, info["name"])
    if st != "unknown":
        info["status"] = st
    coupon_text = "\n".join(c["line"] for c in by_kind("coupon"))
    if coupon_text:
        c = parse_coupon(coupon_text)
        if c["code"]:
            info["coupon"], info["coupon_note"] = c["code"], c["note"]
    cfg_text = "\n".join(c["line"] for c in classified
                         if c["kind"] in ("name", "config", "other", "price"))
    if cfg_text:
        n = parse_plan_info(cfg_text)["note"]
        if n:
            info["note"] = n
    if not info["name"] or is_config_label_line(info["name"]) or is_generic_title(info["name"]):
        fb = fallback_plan_name(page_url, info["note"])
        if fb:
            info["name"] = fb
            info["name_note"] = "套餐名是按商家+机房组装的，可改"
        else:
            info["name"] = ""
    info["missing_config"] = config_missing_from_note(info["note"])
    info["missing"] = []
    if not info["name"]:
        info["missing"].append("套餐名")
    if not info["note"]:
        info["missing"].append("机房/配置说明")
    if info["price"] is None:
        info["missing"].append("价格")
    if info["status"] == "unknown":
        info["missing"].append("当前库存")
    return info


def plan_info_from_url(raw_url):
    """页面被拦时按地址 slug 兜底填名/机房，价格库存留空不猜。"""
    try:
        parts = [p for p in urllib.parse.urlparse(raw_url).path.split("/") if p]
        slug = urllib.parse.unquote(parts[-1]) if parts else ""
    except Exception:
        return {"name": "", "note": ""}
    if not re.search(r"[a-z]", slug, re.I) or re.fullmatch(r"(index|store|cart|billing|plan|product)", slug, re.I):
        return {"name": "", "note": ""}
    words = [w for w in re.split(r"[-_]+", re.sub(r"\.(php|html?)$", "", slug, flags=re.I)) if w]
    name = " ".join(w.upper() if re.fullmatch(r"(?:vps|kvm|ssd|nvme|la|sjc|az)", w, re.I)
                    else w[:1].upper() + w[1:] for w in words)[:120]
    note = ""
    for zh, rx in _LOCATIONS:
        if rx.search(slug.replace("-", " ")):
            note = zh
            break
    return {"name": name, "note": note}


def restock_message(plan, now_sec):
    lines = ["🔔 VPS到货：%s" % plan["name"]]
    if plan.get("note"):
        lines.append("机房/配置：%s" % plan["note"])
    if plan.get("price") is not None:
        lines.append("价格：$%s/年" % plan["price"])
    if plan.get("coupon"):
        lines.append("优惠码：%s%s" % (plan["coupon"],
                                      "（%s）" % plan["coupon_note"] if plan.get("coupon_note") else ""))
    link = plan.get("order_url") or plan.get("stock_url")
    if link:
        lines.append("下单链接：%s" % link)
    lines.append("时间：%s（北京时间）" % beijing_stamp(now_sec))
    return "\n".join(lines)


def _serverchan_daily(cfg, now_sec):
    today = _beijing_now(now_sec).strftime("%Y-%m-%d")
    daily = cfg.get("serverchan_daily") if isinstance(cfg.get("serverchan_daily"), dict) else {}
    used = int(daily.get("count") or 0) if daily.get("date") == today else 0
    return today, max(0, used)


def notify_restock(cfg, text, now_sec=None, senders=None):
    """补货通知顺序（同 CF）：方糖优先，免费 5 条/天（与域名提醒共用
    serverchan_daily 计数）用完改 Telegram；方糖失败回退 Telegram；
    webhook 常发（旧版通道保留）。senders 可注入便于测试：
    {serverchan: fn(text)->bool, telegram: fn, webhook: fn}。"""
    now_sec = now_sec or int(time.time())
    alerts = cfg.get("alerts") or {}
    tg = alerts.get("telegram") or {}
    has_tg = bool(tg.get("bot_token") and tg.get("chat_id"))
    has_sc = bool(alerts.get("serverchan_sendkey"))
    today, used = _serverchan_daily(cfg, now_sec)
    senders = senders or {}
    sc_send = senders.get("serverchan") or (lambda t: _send_serverchan(cfg, t))
    tg_send = senders.get("telegram") or (lambda t: _send_telegram(cfg, t))

    def hook_send(t):
        hook = alerts.get("webhook_url")
        if not hook:
            return False
        try:
            body = json.dumps({"text": t}, ensure_ascii=False).encode("utf-8")
            req = urllib.request.Request(hook, data=body, headers={"Content-Type": "application/json"})
            urllib.request.urlopen(req, timeout=10).read()
            return True
        except Exception as e:
            print("Webhook 推送失败:", e, file=sys.stderr)
            return False

    ok, failed = [], []
    use_sc = has_sc and (not has_tg or used < SERVERCHAN_DAILY_LIMIT)
    use_tg = has_tg and (not has_sc or used >= SERVERCHAN_DAILY_LIMIT)
    if use_sc:
        if _safe_send(sc_send, text):
            ok.append("Server酱")
            cfg["serverchan_daily"] = {"date": today, "count": used + 1}
        else:
            failed.append("Server酱")
            if has_tg and not use_tg:
                use_tg = True
    if use_tg:
        if _safe_send(tg_send, text):
            ok.append("Telegram")
        else:
            failed.append("Telegram")
    if alerts.get("webhook_url"):
        if _safe_send(senders.get("webhook") or hook_send, text):
            ok.append("Webhook")
        else:
            failed.append("Webhook")
    return {"ok": ok, "failed": failed}


def apply_restock_verdict(cfg, rcfg, plan, verdict, page_text, now_sec,
                          notify_fn=None, persist_fn=None, extra_text=""):
    plan["last_checked_at"] = now_sec
    plan["last_result"] = verdict
    if verdict == "unknown":
        if not plan.get("last_error"):
            plan["last_error"] = "页面无库存标记"
        return False
    plan["last_error"] = ""
    if verdict == "out":
        plan["status"] = "out"
        plan["acked"] = False
        return False
    if plan["status"] == "in":
        return False  # 持续有货不重复通知，unseen 保持
    plan["unseen"] = True
    plan["acked"] = False
    if persist_fn:
        try:
            persist_fn()
        except Exception:
            pass
    coupon = parse_coupon(page_text or "")
    if not coupon["code"] and extra_text:
        coupon = parse_coupon(extra_text)
    plan["coupon"] = coupon["code"]
    plan["coupon_note"] = coupon["note"]
    plan["coupon_at"] = now_sec
    res = notify_fn(restock_message(plan, now_sec), plan) if notify_fn else None
    delivered = (res is None) or bool(res.get("ok")) or not res.get("failed")
    if delivered:
        plan["status"] = "in"
    return delivered


def queue_probe_task(rcfg, plan, now_sec):
    urls = []
    for u in (plan["stock_url"], plan["order_url"], plan["fallback_url"], plan["alt_url"]):
        if u and u not in urls and validate_public_url(u)["ok"]:
            urls.append(u)
    urls = urls[:4]
    if not urls:
        return None
    existing = next((t for t in rcfg["probe_tasks"] if t["plan_id"] == plan["id"]), None)
    # 探针可能已领取、下次上报回传；换 nonce 会丢弃在途回传并清 tried，
    # 轮换永不走完、一直探针代查中（Dedirock 促销档）。新鲜任务保留。
    if existing and existing["urls"] == urls and now_sec - existing["queued_at"] < 600:
        return existing
    rcfg["probe_tasks"] = [t for t in rcfg["probe_tasks"] if t["plan_id"] != plan["id"]]
    task = {"plan_id": plan["id"],
            "name": plan["name"] + " " + plan["alt_name"] if plan.get("alt_name") else plan["name"],
            "urls": urls,
            "nonce": "%s-%d-%s" % (plan["id"], now_sec, secrets.token_hex(3)),
            "queued_at": now_sec, "assigned_to": "", "assigned_at": 0,
            "tried": list(existing["tried"]) if existing and existing["urls"] == urls else []}
    rcfg["probe_tasks"].append(task)
    return task


def queue_fetch_task(rcfg, url, now_sec):
    rcfg["fetch_tasks"] = [t for t in rcfg["fetch_tasks"]
                           if now_sec - t["queued_at"] <= FETCH_TASK_TTL_SEC and t["url"] != url]
    task = {"url": url, "nonce": "fetch-%d-%s" % (now_sec, secrets.token_hex(4)),
            "queued_at": now_sec, "assigned_to": "", "assigned_at": 0,
            "tried": [], "rotations": 0, "result": None}
    rcfg["fetch_tasks"].append(task)
    rcfg["fetch_tasks"] = rcfg["fetch_tasks"][-4:]
    return task


def fetch_task_stage(task, now_sec):
    if not task:
        return {"stage": "gone", "stage_text": "探针代抓任务已过期，重新点自动获取"}
    if task.get("result"):
        return {"stage": "done", "stage_text": "探针已回传"}
    waited = max(0, now_sec - (task["queued_at"] or now_sec))
    tried_note = "（已有%d台探针读不到）" % len(task["tried"]) if task["tried"] else ""
    if not task["assigned_to"]:
        return {"stage": "queued", "waited_sec": waited,
                "stage_text": "已下发，等待探针领取…%s" % tried_note}
    if now_sec - (task["assigned_at"] or now_sec) > FETCH_ROTATE_SEC:
        return {"stage": "rotating", "waited_sec": waited,
                "stage_text": "探针领取后超时未回传，已自动换探针重试…%s" % tried_note}
    return {"stage": "claimed", "waited_sec": waited,
            "stage_text": "探针已领取，抓取回传中…%s" % tried_note}


def take_probe_tasks(rcfg, server_id, now_sec):
    """上报的 Agent 可领取的任务：未分配/分给自己/分配过期。计划任务
    静默 180 秒轮换，自动获取任务 140 秒轮换；同机重领不刷新时间。"""
    out = []
    for t in rcfg["probe_tasks"]:
        if now_sec - t["queued_at"] > 3600:
            continue
        if server_id in t["tried"]:
            continue
        if t["assigned_to"] and t["assigned_to"] != server_id and now_sec - t["assigned_at"] < 180:
            continue
        if t["assigned_to"] and t["assigned_to"] != server_id:
            if t["assigned_to"] not in t["tried"]:
                t["tried"].append(t["assigned_to"])
            if server_id in t["tried"]:
                continue
        if t["assigned_to"] != server_id:
            t["assigned_to"] = server_id
            t["assigned_at"] = now_sec
        out.append({"plan_id": t["plan_id"], "name": t["name"], "urls": t["urls"], "nonce": t["nonce"]})
    rcfg["probe_tasks"] = [t for t in rcfg["probe_tasks"] if now_sec - t["queued_at"] <= 3600]
    for t in rcfg["fetch_tasks"]:
        if t["result"] or now_sec - t["queued_at"] > FETCH_TASK_TTL_SEC:
            continue
        if server_id in t["tried"]:
            continue
        if t["assigned_to"] and t["assigned_to"] != server_id \
                and now_sec - t["assigned_at"] < FETCH_ROTATE_SEC:
            continue
        if t["assigned_to"] != server_id:
            if t["assigned_to"]:
                t["rotations"] = t.get("rotations", 0) + 1
            t["assigned_to"] = server_id
            t["assigned_at"] = now_sec
        out.append({"plan_id": "fetch", "kind": "fetch", "name": "", "urls": [t["url"]], "nonce": t["nonce"]})
    rcfg["fetch_tasks"] = [t for t in rcfg["fetch_tasks"] if now_sec - t["queued_at"] <= FETCH_TASK_TTL_SEC]
    return out[:8]


def apply_probe_results(cfg, rcfg, results, now_sec, server_id="", probe_count=3,
                        notify_fn=None, persist_fn=None):
    notified, applied = [], 0
    for r in (results[:RESTOCK_MAX_PLANS] if isinstance(results, list) else []):
        if not isinstance(r, dict):
            continue
        fetch_task = next((t for t in rcfg["fetch_tasks"] if t["nonce"] == str(r.get("nonce") or "")), None)
        if fetch_task:
            pg = next((x for x in (r.get("pages") or [])
                       if isinstance(x, dict) and str(x.get("url") or "") == fetch_task["url"]), None)
            applied += 1
            text = str(pg.get("text") or "")[:65536] if pg else ""
            status = int(pg.get("status") or 0) if pg else 0
            if pg and 200 <= status < 300 and text and not is_challenge_page(text):
                fetch_task["result"] = {"ok": True, "info": parse_plan_info(text, fetch_task["url"])}
            else:
                fetch_task["tried"] = sorted(set(fetch_task["tried"] + ([server_id] if server_id else [])))
                fetch_task["assigned_to"] = ""
                fetch_task["assigned_at"] = 0
                if len(fetch_task["tried"]) >= min(3, max(1, probe_count)):
                    fetch_task["result"] = {"ok": False, "error":
                        "探针也读不到这个页面（%s%s），手动填写下面几项" % (
                            "返回%d" % status if status else "抓取失败",
                            "，人机验证" if is_challenge_page(text) else "")}
            continue
        task = next((t for t in rcfg["probe_tasks"] if t["nonce"] == str(r.get("nonce") or "")), None)
        if not task:
            continue
        plan = next((p for p in rcfg["plans"] if p["id"] == task["plan_id"]), None)
        if not plan or not plan["enabled"] or not rcfg["enabled"]:
            rcfg["probe_tasks"] = [t for t in rcfg["probe_tasks"] if t is not task]
            continue
        pages = []
        for pg in (r.get("pages") or [])[:4]:
            if isinstance(pg, dict) and str(pg.get("url") or "") in task["urls"]:
                pages.append({"url": str(pg["url"]), "status": int(pg.get("status") or 0),
                              "text": str(pg.get("text") or "")[:65536]})
        applied += 1

        def label_of(url):
            return "库存页" if url == plan["stock_url"] else \
                "下单页" if url == plan["order_url"] else \
                "备用页" if url == plan["fallback_url"] else "聚合站"

        verdict, verdict_text, extra_text = "unknown", "", ""
        diag_parts = []
        for pg in pages:
            label = label_of(pg["url"])
            if not (200 <= pg["status"] < 300 and pg["text"] and not is_challenge_page(pg["text"])):
                diag_parts.append("%s%s%s" % (label, pg["status"] or "失败",
                                              "人机验证" if is_challenge_page(pg["text"]) else ""))
                continue
            v = parse_stock(pg["text"], plan["name"],
                            plan.get("alt_name", "") if label == "聚合站" else "")
            note = stock_hit(pg["text"], plan["name"])
            if label == "聚合站":
                fresh = alt_freshness(pg["text"], now_sec)
                if fresh and fresh["ageDays"] > ALT_MAX_AGE_DAYS:
                    v, note = "unknown", "数据%s已过期%d天" % (fresh["label"], fresh["ageDays"])
                elif fresh:
                    note += "·数据" + fresh["label"]
            diag_parts.append("%s%d%s" % (label, pg["status"], note))
            if v != "unknown" and verdict == "unknown":
                verdict, verdict_text = v, pg["text"]
            elif not extra_text:
                extra_text = pg["text"]
        plan["last_diag"] = "探针 " + "·".join(diag_parts)
        if verdict == "unknown":
            blocked = any(pg["status"] in (401, 403, 429, 503) or is_challenge_page(pg["text"])
                          for pg in pages)

            def stage_of(pg):
                why = "被拦截%d" % pg["status"] if pg["status"] in (401, 403, 429, 503) else \
                    "人机验证" if is_challenge_page(pg["text"]) else \
                    "无标记" if 200 <= pg["status"] < 300 else "返回%s" % (pg["status"] or "失败")
                return label_of(pg["url"]) + why

            stages = "·".join(stage_of(pg) for pg in pages)
            task["tried"] = sorted(set(task["tried"] + ([server_id] if server_id else [])))
            plan["last_result"] = "unknown"
            plan["last_checked_at"] = now_sec
            if len(task["tried"]) < min(3, max(1, probe_count)):
                task["assigned_to"] = ""
                task["assigned_at"] = 0
                plan["last_error"] = (stages or ("页面被拦截" if blocked else "页面无库存标记")) \
                    + "，探针%d读不到，换探针代查中" % len(task["tried"])
            else:
                rcfg["probe_tasks"] = [t for t in rcfg["probe_tasks"] if t is not task]
                plan["last_error"] = (stages + "，" if stages else "") + \
                    ("直抓和探针都读不到，等下一轮" if blocked else "直抓和探针都无标记，等下一轮")
            continue
        rcfg["probe_tasks"] = [t for t in rcfg["probe_tasks"] if t is not task]
        plan["last_error"] = ""
        if apply_restock_verdict(cfg, rcfg, plan, verdict, verdict_text, now_sec,
                                 notify_fn=notify_fn, persist_fn=persist_fn, extra_text=extra_text):
            notified.append(plan["id"])
    return {"applied": applied, "notified": notified}


def run_restock_tick(cfg, rcfg, now_sec, fetch_fn=None, notify_fn=None,
                     persist_fn=None, probe_available=False, force=False, only_plan_id=""):
    if not rcfg["enabled"]:
        return {"ran": False, "checked": 0, "notified": []}
    if not force and not only_plan_id and rcfg["last_check_at"] and now_sec - rcfg["last_check_at"] < rcfg["interval_min"] * 60:
        return {"ran": False, "checked": 0, "notified": []}
    if not only_plan_id:
        rcfg["last_check_at"] = now_sec
    notified, checked = [], 0
    # 同商家共用页面（绿云分类页 x3）一轮只抓一次，逐档按名判定，
    # 连环同秒命中正是 403 的来源。
    page_cache = {}

    def cached_fetch(url):
        if url not in page_cache:
            page_cache[url] = fetch_stock_page(url, fetch_fn)
        return page_cache[url]

    for plan in rcfg["plans"][:RESTOCK_MAX_PLANS]:
        if not plan["enabled"]:
            continue
        if only_plan_id and plan["id"] != only_plan_id:
            continue
        checked += 1
        page = cached_fetch(plan["stock_url"])
        verdict = parse_stock(page["text"], plan["name"]) if page["ok"] else "unknown"
        order_text = ""
        blocked = bool(page.get("blocked"))

        def stage_why(pg, v):
            if pg["ok"]:
                return "无标记" if v == "unknown" else v
            if pg.get("blocked"):
                return "被拦截%d" % pg["status"] if pg.get("status") and pg["status"] != 200 else "人机验证"
            return re.sub(r"^页面", "", pg.get("error") or "抓取失败")

        stages = ["库存页" + stage_why(page, verdict)]
        diag = ["库存页%s%s" % (page.get("status") or "失败",
                                stock_hit(page["text"], plan["name"]) if page["ok"] else "")]
        verdict_src = "库存页" if verdict != "unknown" else ""
        tried_urls = {plan["stock_url"]}
        for label, url in (("下单页", plan["order_url"]), ("备用页", plan["fallback_url"]),
                           ("聚合站", plan["alt_url"])):
            if verdict != "unknown" or not url or url in tried_urls:
                continue
            tried_urls.add(url)
            alt = cached_fetch(url)
            av = parse_stock(alt["text"], plan["name"],
                             plan.get("alt_name", "") if label == "聚合站" else "") if alt["ok"] else "unknown"
            note = stock_hit(alt["text"], plan["name"]) if alt["ok"] else ""
            if label == "聚合站" and alt["ok"]:
                fresh = alt_freshness(alt["text"], now_sec)
                if fresh and fresh["ageDays"] > ALT_MAX_AGE_DAYS:
                    av = "unknown"
                    note = "数据%s已过期%d天" % (fresh["label"], fresh["ageDays"])
                    stages.append("聚合站数据过期（%s）" % fresh["label"])
                else:
                    if fresh:
                        note += "·数据" + fresh["label"]
                    stages.append("聚合站" + stage_why(alt, av))
            else:
                stages.append(label + stage_why(alt, av))
            diag.append("%s%s%s" % (label, alt.get("status") or "失败", note))
            if alt["ok"] and not order_text:
                order_text = alt["text"]
            if av != "unknown":
                page, verdict, verdict_src = alt, av, label
            elif alt.get("blocked"):
                blocked = True
        plan["last_diag"] = "直抓 " + "·".join(diag) + \
            ("（聚合站判定，官网被墙时参考）" if verdict_src == "聚合站" else "")
        if verdict == "unknown":
            plan["last_checked_at"] = now_sec
            plan["last_result"] = "unknown"
            queued = queue_probe_task(rcfg, plan, now_sec) if probe_available else None
            plan["last_error"] = "·".join(stages) + ("，探针代查中" if queued
                                                     else "" if probe_available else "，无在线探针")
            continue
        if verdict == "in" and plan["status"] != "in" and not order_text \
                and plan["order_url"] and plan["order_url"] != plan["stock_url"] \
                and not parse_coupon(page["text"])["code"]:
            order_page = cached_fetch(plan["order_url"])
            if order_page["ok"]:
                order_text = order_page["text"]
        rcfg["probe_tasks"] = [t for t in rcfg["probe_tasks"] if t["plan_id"] != plan["id"]]
        plan["last_error"] = ""
        if apply_restock_verdict(cfg, rcfg, plan, verdict, page["text"], now_sec,
                                 notify_fn=notify_fn, persist_fn=persist_fn, extra_text=order_text):
            notified.append(plan["id"])
    return {"ran": True, "checked": checked, "notified": notified}


def _probe_online_count(now_sec):
    return sum(1 for st in STATE.values() if now_sec - int(st.get("last_ts") or 0) < 180)


def check_restock(cfg, now_sec=None, force=False, fetch_fn=None, senders=None, only_plan_id=""):
    """一轮补货检查（alert_loop 每分钟调用，内部按间隔判到期）。
    总开关关/监控暂停标记时不查、不推进 last_check_at。"""
    now_sec = now_sec or int(time.time())
    rcfg = restock_cfg(cfg)
    if not rcfg["enabled"] or monitor_paused(cfg):
        return {"ran": False, "checked": 0, "notified": []}
    if not _RESTOCK_LOCK.acquire(blocking=False):
        return {"ran": False, "checked": 0, "notified": [], "busy": True}
    try:
        before = json.dumps(rcfg, sort_keys=True, ensure_ascii=False)

        def persist():
            cfg["restock"] = rcfg
            save_config(cfg)

        def notify_fn(text, plan):
            res = notify_restock(cfg, text, now_sec, senders=senders)
            if res["ok"]:
                db_add_event("", "restock", text.split("\n")[0])
            return res

        res = run_restock_tick(cfg, rcfg, now_sec, fetch_fn=fetch_fn, notify_fn=notify_fn,
                               persist_fn=persist, probe_available=_probe_online_count(now_sec) > 0,
                               force=force, only_plan_id=only_plan_id)
        cfg["restock"] = rcfg
        if json.dumps(rcfg, sort_keys=True, ensure_ascii=False) != before:
            try:
                save_config(cfg)
            except Exception:
                pass
        return res
    finally:
        _RESTOCK_LOCK.release()


# ---------- 备份导出 / 导入（全部设置，同步 CF 版密钥策略） ----------
# 备份带通知密钥、Agent token、密码哈希（别发给别人）；不带 session、
# 不带明文密码。导入时现有登录可用就绝不覆盖用户名/密码哈希；
# 只有面板没有可用登录时才采用备份里的登录（哈希格式认不出仍需
# 菜单改密码）。旧版无网页设置页，备份卡在首页最下面。
BROWSER_PREF_KEYS = ["home_view_mode", "events_visible", "cmp_excluded_servers"]
_BACKUP_TABLES = {
    "monthly": ["server_id", "period", "rx_bytes", "tx_bytes"],
    "bindings": ["agent_id", "server_id"],
    "pairing": ["agent_id", "hostname", "ip", "first_ts", "last_ts"],
    "events": ["ts", "server_id", "kind", "text"],
    "sent_alerts": ["key", "ts"],
    "history": ["server_id", "ts", "cpu_pct", "mem_pct", "disk_pct", "rx_speed", "tx_speed",
                "ping1", "ping2", "ping3", "loss1", "loss2", "loss3"],
    "reports": ["server_id", "ts", "rx_total", "tx_total"],
    "online_time": ["server_id", "period", "sec"],
}
_BACKUP_SETTING_KEYS = ["site_title", "bg_color", "group_labels", "home_groups", "alerts",
                        "domain_reminders", "restock", "serverchan_daily", "browser_prefs",
                        "monitor_paused", "github_repo", "github_branch", "github_token",
                        "webhook_secret", "port"]


def normalize_browser_prefs(raw):
    v = raw
    if isinstance(v, str):
        try:
            v = json.loads(v or "{}")
        except Exception:
            v = {}
    if not isinstance(v, dict):
        return {}
    return {k: v[k] for k in BROWSER_PREF_KEYS
            if isinstance(v.get(k), str) and len(v[k]) <= 4096}


def export_backup(cfg, now_sec=None):
    now_sec = now_sec or int(time.time())
    pwd = str(cfg.get("dashboard_password") or "")
    settings = {
        "dashboard_user": cfg.get("dashboard_user") or "admin",
        # 只带哈希；旧明文密码不进备份（导入后登录保持现有，不受影响）
        "dashboard_password": pwd if pwd.startswith("scrypt$") else "",
        "site_title": cfg.get("site_title") or "",
        "bg_color": cfg.get("bg_color") or "",
        "group_labels": group_labels_of(cfg),
        "home_groups": home_groups_of(cfg),
        "alerts": copy.deepcopy(cfg.get("alerts") or {}),
        "domain_reminders": domain_cfg(cfg),
        "restock": restock_cfg(cfg),
        "serverchan_daily": copy.deepcopy(cfg.get("serverchan_daily") or {}),
        "browser_prefs": normalize_browser_prefs(cfg.get("browser_prefs")),
        "monitor_paused": "1" if monitor_paused(cfg) else "0",
        "github_repo": cfg.get("github_repo") or "",
        "github_branch": cfg.get("github_branch") or "",
        "github_token": cfg.get("github_token") or "",
        "webhook_secret": cfg.get("webhook_secret") or "",
        "port": cfg.get("port", 25800),
    }
    # 其余顶层设置原样带走（迁移标记等），保证恢复后一模一样；
    # servers 单独走，session/明文类键不带。
    handled = set(_BACKUP_SETTING_KEYS) | {"servers", "dashboard_user", "dashboard_password"}
    extra = {}
    for k, v in cfg.items():
        if k in handled or "session" in str(k).lower():
            continue
        try:
            json.dumps(v)
            extra[k] = copy.deepcopy(v)
        except Exception:
            continue
    settings["cfg_extra"] = extra
    out = {"format": "vps-panel", "version": 2, "panel_version": PANEL_VERSION,
           "exported_at": _beijing_now(now_sec).strftime("%Y-%m-%dT%H:%M:%S+08:00"),
           "settings": settings,
           "servers": copy.deepcopy(cfg.get("servers") or [])}
    conn = db()
    try:
        for table, cols in _BACKUP_TABLES.items():
            rows = conn.execute("SELECT %s FROM %s" % (", ".join(cols), table)).fetchall()
            out[table] = [dict(zip(cols, r)) for r in rows]
    finally:
        conn.close()
    return out


def _backup_id_ok(v):
    return bool(re.fullmatch(r"[A-Za-z0-9\-_]+", str(v or "")))


def import_backup(cfg, data, now_sec=None):
    """校验全部通过才写：config 一次保存 + DB 一个事务。
    返回 dict 或 {error, status}。接受本版备份、CF 版备份、
    {config: 旧 config.json}、裸 config.json。"""
    now_sec = now_sec or int(time.time())
    if not isinstance(data, dict):
        return {"error": "导入内容不是 JSON 对象", "status": 400}
    is_backup = data.get("format") in ("vps-panel", "vps-panel-cf")
    raw_cfg = None if is_backup else (data.get("config") if isinstance(data.get("config"), dict) else data)
    settings_in = (data.get("settings") or {}) if is_backup else raw_cfg
    if not isinstance(settings_in, dict):
        return {"error": "导入字段 settings 格式不对", "status": 400}
    servers_in = data.get("servers") if is_backup else raw_cfg.get("servers")
    for k in _BACKUP_TABLES:
        if data.get(k) is not None and not isinstance(data.get(k), list):
            return {"error": "导入字段 %s 格式不对（应为数组）" % k, "status": 400}
    if servers_in is not None and not isinstance(servers_in, list):
        return {"error": "导入字段 servers 格式不对（应为数组）", "status": 400}

    new_cfg = copy.deepcopy(cfg)
    server_count = None
    if isinstance(servers_in, list):
        seen, normalized = set(), []
        for raw in servers_in:
            if not isinstance(raw, dict) or not _backup_id_ok(raw.get("id")):
                continue
            sid = str(raw["id"])
            if sid in seen:
                return {"error": "导入内容里服务器 ID「%s」重复，已取消导入（原数据未动）" % sid, "status": 400}
            seen.add(sid)
            srv = copy.deepcopy(raw)
            srv["id"] = sid
            if not srv.get("token"):
                srv["token"] = secrets.token_hex(24)
            migrate_legacy_quota(srv)
            normalized.append(srv)
        new_cfg["servers"] = normalized
        server_count = len(normalized)

    # 设置：逐项校验/规范化，坏格式整单取消
    def bad_field(k):
        return {"error": "导入字段 %s 格式不对，已取消导入（原数据未动）" % k, "status": 400}

    for k in ("site_title", "bg_color", "github_repo", "github_branch",
              "github_token", "webhook_secret"):
        if settings_in.get(k) is not None:
            if not isinstance(settings_in[k], str):
                return bad_field(k)
            if settings_in[k] == "" and k in ("site_title", "bg_color"):
                continue  # 空标题/背景不覆盖（同 CF）
            new_cfg[k] = settings_in[k][:4096]
    if settings_in.get("port") is not None:
        try:
            port = int(settings_in["port"])
        except (TypeError, ValueError):
            return bad_field("port")
        if not 1 <= port <= 65535:
            return bad_field("port")
        new_cfg["port"] = port
    if settings_in.get("group_labels") is not None:
        if not isinstance(settings_in["group_labels"], dict):
            return bad_field("group_labels")
        new_cfg["group_labels"] = group_labels_of({"group_labels": settings_in["group_labels"]})
    if settings_in.get("home_groups") is not None:
        if not isinstance(settings_in["home_groups"], dict):
            return bad_field("home_groups")
        new_cfg["home_groups"] = normalize_home_groups(settings_in["home_groups"])
    if settings_in.get("alerts") is not None:
        if not isinstance(settings_in["alerts"], dict):
            return bad_field("alerts")
        new_cfg["alerts"] = copy.deepcopy(settings_in["alerts"])
    if settings_in.get("domain_reminders") is not None:
        if not isinstance(settings_in["domain_reminders"], dict):
            return bad_field("domain_reminders")
        new_cfg["domain_reminders"] = normalize_domain_reminders(settings_in["domain_reminders"])
    if settings_in.get("restock") is not None:
        if not isinstance(settings_in["restock"], dict):
            return bad_field("restock")
        new_cfg["restock"] = normalize_restock(settings_in["restock"])
    if settings_in.get("serverchan_daily") is not None:
        scd = settings_in["serverchan_daily"]
        if isinstance(scd, str):
            try:
                scd = json.loads(scd or "{}")
            except Exception:
                scd = {}
        if not isinstance(scd, dict):
            return bad_field("serverchan_daily")
        new_cfg["serverchan_daily"] = scd
    if settings_in.get("browser_prefs") is not None:
        if not isinstance(settings_in["browser_prefs"], dict):
            return bad_field("browser_prefs")
        new_cfg["browser_prefs"] = normalize_browser_prefs(settings_in["browser_prefs"])
    if settings_in.get("monitor_paused") is not None:
        v = settings_in["monitor_paused"]
        if v is True or v == 1 or v == "1":
            new_cfg["monitor_paused"] = "1"
        else:
            new_cfg.pop("monitor_paused", None)
    if isinstance(settings_in.get("cfg_extra"), dict):
        for k, v in settings_in["cfg_extra"].items():
            if k in ("servers", "dashboard_user", "dashboard_password") or "session" in str(k).lower():
                continue
            new_cfg[k] = copy.deepcopy(v)
    if not is_backup:
        # 裸 config.json：其余顶层键原样恢复（登录除外，见下）
        for k, v in raw_cfg.items():
            if k in ("servers", "dashboard_user", "dashboard_password") or k in _BACKUP_SETTING_KEYS:
                continue
            if "session" in str(k).lower():
                continue
            new_cfg[k] = copy.deepcopy(v)

    # 登录：现有可用登录绝不被备份覆盖；没有可用登录才采用备份的
    current_pwd = str(cfg.get("dashboard_password") or "")
    has_usable_login = bool(current_pwd)
    login_preserved = False
    if has_usable_login:
        login_preserved = True
        new_cfg["dashboard_user"] = cfg.get("dashboard_user") or "admin"
        new_cfg["dashboard_password"] = current_pwd
    else:
        if settings_in.get("dashboard_user"):
            new_cfg["dashboard_user"] = str(settings_in["dashboard_user"])[:64]
        pwd_in = str(settings_in.get("dashboard_password") or "")
        if pwd_in.startswith("scrypt$"):
            new_cfg["dashboard_password"] = pwd_in
        elif pwd_in:
            # 明文不落盘：转哈希存
            new_cfg["dashboard_password"] = _hash_password(pwd_in)

    # DB 表：校验行格式后整表替换（备份里有的表才动）
    table_rows = {}
    for table, cols in _BACKUP_TABLES.items():
        rows_in = data.get(table)
        if rows_in is None:
            continue
        rows = []
        for r in rows_in:
            if not isinstance(r, dict):
                return {"error": "导入字段 %s 有一行格式不对，已取消导入（原数据未动）" % table, "status": 400}
            if table in ("monthly", "history", "reports", "online_time") and not _backup_id_ok(r.get("server_id")):
                return {"error": "导入字段 %s 有一行格式不对，已取消导入（原数据未动）" % table, "status": 400}
            if table == "bindings" and not (re.fullmatch(r"[A-Za-z0-9\-_]{8,64}", str(r.get("agent_id") or ""))
                                            and _backup_id_ok(r.get("server_id"))):
                return {"error": "导入字段 bindings 有一行格式不对，已取消导入（原数据未动）" % table, "status": 400}
            rows.append(tuple(r.get(c) for c in cols))
        table_rows[table] = rows

    conn = db()
    try:
        conn.execute("BEGIN")
        for table, rows in table_rows.items():
            cols = _BACKUP_TABLES[table]
            conn.execute("DELETE FROM %s" % table)
            conn.executemany("INSERT OR IGNORE INTO %s (%s) VALUES (%s)"
                             % (table, ", ".join(cols), ", ".join("?" * len(cols))), rows)
        conn.commit()
    except Exception as e:
        conn.rollback()
        conn.close()
        return {"error": "导入写入失败，原数据未动：%s" % str(e)[:120], "status": 500}
    conn.close()
    cfg.clear()
    cfg.update(new_cfg)
    try:
        save_config(cfg)
    except Exception as e:
        return {"error": "导入后保存配置失败：%s" % str(e)[:120], "status": 500}
    return {"ok": True,
            "servers": server_count if server_count is not None else len(cfg.get("servers") or []),
            "login_preserved": login_preserved,
            "browser_prefs": normalize_browser_prefs(cfg.get("browser_prefs"))}


def alert_loop(cfg):
    interval = float(cfg.get("alerts", {}).get("check_seconds", 60))
    while True:
        try:
            check_alerts(cfg)
            check_domain_reminders(cfg)
            check_restock(cfg)
        except Exception as e:
            print("告警检查出错:", e, file=sys.stderr)
        time.sleep(interval)


# ---------- 登录失败计数 ----------
LOGIN_FAILS = {}  # ip -> [ts, ...]（带错误密码的登录尝试）
LOGIN_ALERTED = {}  # ip -> 上次提醒 ts
LOGIN_LOCKED = {}  # ip -> 锁定到期的 ts（15 分钟内输错 5 次）
PAIR_HITS = {}  # ip -> [ts, ...]（/api/pair 请求计数，1 分钟最多 10 次）


def _login_locked_out(ip):
    """同一 IP 15 分钟内输错 5 次就锁定登录（只拦登录，不改密码长度和会话时长）。"""
    return int(time.time()) < LOGIN_LOCKED.get(ip, 0)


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


def period_tz(srv):
    """服务器流量重置周期时区：甲骨文官方流量周期是 UTC 自然月，
    甲骨文一律 UTC，不管以前存的什么；utc=按 UTC 零点重置
    （其他商家可选），其他/未设置=面板主机本地时间。"""
    if is_oracle_type(srv or {}):
        return "utc"
    return "utc" if str((srv or {}).get("period_tz", "")).strip().lower() == "utc" else "local"


def period_now(srv, ts=None):
    """当前时刻在该服务器重置时区下的墙钟时间（naive datetime，
    供 period_start/next_reset 做日期边界判断）。"""
    if ts is None:
        ts = time.time()
    if period_tz(srv) == "utc":
        return datetime.fromtimestamp(ts, timezone.utc).replace(tzinfo=None)
    if period_tz(srv) == "beijing":
        return datetime.fromtimestamp(ts, timezone(timedelta(hours=8))).replace(tzinfo=None)
    return datetime.fromtimestamp(ts)


def period_key(srv, ts=None):
    return period_start(period_now(srv, ts), srv.get("reset_day", 1)).strftime("%Y-%m-%d")


def next_reset_ts(srv, ts=None):
    """下次重置的 Unix 时间戳（UTC 服务器按 UTC 零点换算，避免本地时区误读）。"""
    nr = next_reset(period_now(srv, ts), srv.get("reset_day", 1))
    if period_tz(srv) == "utc":
        return int(nr.replace(tzinfo=timezone.utc).timestamp())
    if period_tz(srv) == "beijing":
        return int(nr.replace(tzinfo=timezone(timedelta(hours=8))).timestamp())
    return int(nr.timestamp())


def beijing_today():
    """北京时间（UTC+8）今天的日期，存活天数按北京时间的日历日算。"""
    return datetime.now(timezone(timedelta(hours=8))).date()


def clean_created(v):
    """开通日期清洗：只放行严格的 YYYY-MM-DD 且在合理范围内
    （2010-01-01 到北京时间今天），防伪造上报/手填错日期。"""
    s = str(v or "").strip()
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", s):
        return ""
    try:
        d = datetime.strptime(s, "%Y-%m-%d").date()
    except ValueError:
        return ""
    if d.year < 2010 or d > beijing_today():
        return ""
    return s


def server_type(srv):
    """auto: id/名称含 oracle/甲骨文 -> oracle，其余 vps；可手动覆盖。"""
    t = str((srv or {}).get("server_type") or "auto").lower()
    if t in ("oracle", "vps"):
        return t
    return "oracle" if _is_oracle_server(srv or {}) else "vps"

def is_oracle_type(srv):
    return server_type(srv) == "oracle"

def show_days(srv):
    """未显式拨过开关默认显示；显式关过才隐藏（每台独立）。"""
    return bool(srv.get("show_alive")) if (srv or {}).get("show_alive_set") else True

def alive_days(srv, at_ts=None):
    """甲骨文存活天数：开通日算第 1 天；离线冻结在最后上报日。"""
    if not show_days(srv) or not is_oracle_type(srv):
        return None
    s = clean_created(srv.get("created_manual")) or clean_created(srv.get("created"))
    if not s:
        return None
    d = datetime.strptime(s, "%Y-%m-%d").date()
    today = (datetime.fromtimestamp(at_ts, timezone(timedelta(hours=8))).date()
             if at_ts else beijing_today())
    if today < d:
        return None
    return max(1, (today - d).days + 1)

def online_seconds(srv, now):
    if is_oracle_type(srv) or not show_days(srv):
        return None
    return db_online_get(srv["id"], period_key(srv, now))


def clean_sysinfo(v):
    """架构/虚拟化字符串清洗：只放行短小的白名单字符集，防伪造上报注入页面。"""
    s = str(v or "").strip()[:32]
    if s == "独立服务器":
        return s
    s = s.lower()
    return s if re.fullmatch(r"[a-z0-9][a-z0-9_.\-]{0,23}", s) else ""


# ---------- 上报处理 ----------
def handle_report(srv, payload, cfg=None):
    now = int(time.time())
    rx = int(payload.get("rx_total", 0))
    tx = int(payload.get("tx_total", 0))
    with LOCK:
        st = STATE.setdefault(srv["id"], {"speed_hist": []})
        rx_speed = tx_speed = 0.0
        had_last = "last_ts" in st
        if had_last:
            dt = max(1, now - st["last_ts"])
            drx = rx - st["last_rx"]
            dtx = tx - st["last_tx"]
            if drx < 0:
                drx = rx  # 计数器回绕/重启后从当前值重新累计
            if dtx < 0:
                dtx = tx
            rx_speed = drx / dt
            tx_speed = dtx / dt
            pkey = period_key(srv, now)
            db_add_monthly(srv["id"], pkey, drx, dtx)
            # 在线累计（面板记录）：连续上报加间隔，离线长间隔只加一个上报周期，
            # 回来接着累计；重启/重装绑回同一档案不归零，重置周期清零。
            gap = now - st["last_ts"]
            db_online_add(srv["id"], pkey, gap if 0 < gap <= 180 else 60)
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
                pkey_v = period_start(period_now(srv, now), 1).strftime("%Y-%m-%d")
                crx, ctx2 = db_get_monthly(srv["id"], pkey_v)
                off_rx = max(0, int(vrx) - crx)
                off_tx = max(0, int(vtx) - ctx2)
                if (str(srv.get("vnstat_period", "")) != pkey_v
                        or abs(int(srv.get("vnstat_rx", 0) or 0) - off_rx) > 1048576
                        or abs(int(srv.get("vnstat_tx", 0) or 0) - off_tx) > 1048576):
                    # 本周期已校准官方已用时，vnStat 基线变化吸收进校准差值，
                    # 总量保持对齐官方，不把漏记流量重复算一遍。
                    if str(srv.get("used_offset_period", "")) == pkey_v:
                        before = monthly_used(srv, pkey_v, crx, ctx2)
                        after_srv = dict(srv)
                        after_srv["vnstat_rx"] = off_rx
                        after_srv["vnstat_tx"] = off_tx
                        after_srv["vnstat_period"] = pkey_v
                        after = monthly_used(after_srv, pkey_v, crx, ctx2)
                        srv["used_offset"] = int(srv.get("used_offset", 0) or 0) - (after - before)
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
    sysinfo_changed = False
    for key in ("arch", "virt"):
        val = clean_sysinfo(payload.get(key))
        if val and cfg is not None and val != (srv.get(key) or ""):
            srv[key] = val
            sysinfo_changed = True
    created_val = clean_created(payload.get("created"))
    if created_val and cfg is not None and created_val != (srv.get("created") or ""):
        srv["created"] = created_val
        sysinfo_changed = True
    if sysinfo_changed:
        try:
            save_config(cfg)
        except Exception:
            pass
    if cfg is not None:
        ip_changed = False
        for field, key in (("ip4", "last_ip4"), ("ip6", "last_ip6")):
            if field not in payload:
                continue  # 旧 Agent 不报这两个字段，已知的不冲掉
            v = clean_ip(payload.get(field))
            if field == "ip4" and ":" in v:
                v = ""
            if field == "ip6" and v and ":" not in v:
                v = ""
            if v != (srv.get(key) or ""):
                srv[key] = v
                ip_changed = True
        if ip_changed:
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
                msg = "🌐 IP 变更：%s 的出口 IP 从 %s 变成了 %s" % (server_display_name(srv), old_ip, ip)
                if cfg.get("alerts", {}).get("enabled", True):
                    notify(cfg, msg)
                db_add_event(srv["id"], "ip", msg)
    if had_last:
        # 速率是真算出来的才存历史采样（面板刚重启的第一条速率是假 0，不存）
        history_store(srv, payload, now, rx_speed, tx_speed)
        history_maybe_prune()
    db_insert_report(srv["id"], now, rx, tx)


def throttle_instruction(srv, now):
    """算出当前该给 agent 下发的限速指令。只读配置和月度用量，不改任何东西。"""
    rd = int(srv.get("reset_day", 1) or 1)
    pkey = period_key(srv, now)
    mrx, mtx = db_get_monthly(srv["id"], pkey)
    used = monthly_used(srv, pkey, mrx, mtx)
    quota = quota_bytes(srv)
    pct = (used / quota * 100) if quota > 0 else 0.0
    th = srv.get("throttle") or {}
    co = srv.get("cutoff") or {}
    cleared_until = int(srv.get("throttle_cleared_until", 0) or 0)
    mode = "none"
    limit_mbps = 0
    if quota > 0 and cleared_until <= now:
        if co.get("enabled") and pct >= float(co.get("pct", 95) or 95):
            mode = "cutoff"
        elif th.get("enabled") and pct >= float(th.get("pct", 80) or 80):
            mode = "limit"
            limit_mbps = int(th.get("mbps", 5) or 5)
    return {
        "mode": mode, "limit_mbps": limit_mbps,
        "pct": round(pct, 1),
        "limit_pct": float(th.get("pct", 80) or 80),
        "cutoff_pct": float(co.get("pct", 95) or 95),
        "limit_enabled": bool(th.get("enabled")),
        "cutoff_enabled": bool(co.get("enabled")),
        "reset_day": rd, "period": pkey, "period_tz": period_tz(srv),
    }


# ---------- 服务商 / 地区自动识别（同步 CF 版 v20261221.10） ----------
# 按服务器出口 IP 自动查服务商 + 地区（中英双显，叠两行药丸），结果缓存进
# 档案 ip_geo：IP 首次出现/变化时查一次，成功月刷新，失败 60 秒后下次打开
# 面板强制重查（不被失败缓存挡住），部分结果每小时重试。手动填的优先，
# 清空恢复自动。查不到不显示、不猜；裸 AS 号永不显示。
_CITY_ZH = {
    "san jose": "圣何塞", "phoenix": "凤凰城", "los angeles": "洛杉矶",
    "san francisco": "旧金山", "seattle": "西雅图", "dallas": "达拉斯",
    "chicago": "芝加哥", "new york": "纽约", "ashburn": "阿什本",
    "atlanta": "亚特兰大", "denver": "丹佛", "houston": "休斯敦",
    "las vegas": "拉斯维加斯", "miami": "迈阿密", "portland": "波特兰",
    "salt lake city": "盐湖城", "kansas city": "堪萨斯城", "fremont": "弗里蒙特",
    "santa clara": "圣克拉拉", "sunnyvale": "森尼韦尔", "mountain view": "山景城",
    "palo alto": "帕洛阿尔托", "oakland": "奥克兰", "sacramento": "萨克拉门托",
    "san diego": "圣迭戈", "irvine": "尔湾", "tustin": "塔斯廷",
    "tokyo": "东京", "osaka": "大阪", "seoul": "首尔", "singapore": "新加坡",
    "hong kong": "香港", "taipei": "台北", "sydney": "悉尼", "melbourne": "墨尔本",
    "london": "伦敦", "slough": "斯劳", "newport": "纽波特", "frankfurt": "法兰克福", "amsterdam": "阿姆斯特丹",
    "paris": "巴黎", "zurich": "苏黎世", "stockholm": "斯德哥尔摩",
    "toronto": "多伦多", "montreal": "蒙特利尔", "vancouver": "温哥华",
    "mumbai": "孟买", "delhi": "德里", "bangalore": "班加罗尔",
    "sao paulo": "圣保罗", "johannesburg": "约翰内斯堡", "dubai": "迪拜",
    "milan": "米兰", "madrid": "马德里", "warsaw": "华沙", "vienna": "维也纳",
    "prague": "布拉格", "helsinki": "赫尔辛基", "oslo": "奥斯陆",
    "copenhagen": "哥本哈根", "dublin": "都柏林", "brussels": "布鲁塞尔",
    "newark": "纽瓦克", "buffalo": "布法罗", "columbus": "哥伦布",
    "detroit": "底特律", "minneapolis": "明尼阿波利斯", "st. louis": "圣路易斯",
    "nashville": "纳什维尔", "charlotte": "夏洛特", "orlando": "奥兰多",
    "tampa": "坦帕", "austin": "奥斯汀", "san antonio": "圣安东尼奥",
    "albuquerque": "阿尔伯克基", "tucson": "图森", "mesa": "梅萨",
    "scottsdale": "斯科茨代尔", "tempe": "坦佩", "chandler": "钱德勒",
}
_PROVIDER_ALIASES = [
    (r"\bAS36352\b|hostpapa|colocrossing", "DediRock"),
    (r"\bAS35913\b|dedipath", "DediPath"),
    (r"\bAS31898\b|oracle", "Oracle"), (r"dedirock", "DediRock"),
    (r"greencloud", "GreenCloud"), (r"racknerd", "RackNerd"),
    (r"cloudcone", "CloudCone"), (r"digitalocean", "DigitalOcean"),
    (r"amazon|\baws\b", "Amazon AWS"), (r"google", "Google Cloud"),
    (r"microsoft|azure", "Microsoft Azure"), (r"vultr", "Vultr"),
    (r"linode|akamai", "Linode"), (r"hetzner", "Hetzner"), (r"\bovh\b", "OVH"),
    (r"alibaba|aliyun", "阿里云"), (r"tencent", "腾讯云"), (r"huawei", "华为云"),
    (r"cloudflare", "Cloudflare"), (r"contabo", "Contabo"),
    (r"hostinger", "Hostinger"), (r"ionos", "IONOS"), (r"scaleway", "Scaleway"),
    (r"upcloud", "UpCloud"), (r"kamatera", "Kamatera"),
    (r"interserver", "InterServer"), (r"buyvm|frantech", "BuyVM"),
    (r"hosthatch", "HostHatch"), (r"servarica", "ServaRICA"),
    (r"crunchbits", "Crunchbits"), (r"multacom", "MULTACOM"),
]

def clean_ip(v):
    s = str(v or "").strip().lower()
    if re.fullmatch(r"(\d{1,3}\.){3}\d{1,3}", s) and all(int(x) <= 255 for x in s.split(".")):
        a, b = [int(x) for x in s.split(".")[:2]]
        if a in (0, 10, 127) or (a == 172 and 16 <= b <= 31) or (a == 192 and b == 168) \
                or (a == 169 and b == 254) or a >= 224:
            return ""
        return s
    if re.fullmatch(r"[0-9a-f:]+", s) and ":" in s and not s.startswith(("::1", "fe80", "fc", "fd")):
        return s
    return ""

def clean_geo_text(v, maxlen=48):
    return re.sub(r"\s+", " ", re.sub(r"[<>&\"'`\\]", "", str(v or ""))).strip()[:maxlen]

# 国家代码大小写不敏感；uk 是英国常用写法但国旗/ISO 代码是 gb
# （flagcdn 没有 uk.png，填 uk 国旗显示破图 ?）。常见别名/三字母/中文名
# 保存和显示时都规范成两位代码，存量 uk 也自动变 gb。
_COUNTRY_ALIASES = {
    "uk": "gb", "gbr": "gb", "eng": "gb", "英国": "gb", "英格兰": "gb", "大不列颠": "gb",
    "usa": "us", "美国": "us", "chn": "cn", "中国": "cn", "hkg": "hk", "香港": "hk",
    "twn": "tw", "台湾": "tw", "jpn": "jp", "日本": "jp", "kor": "kr", "韩国": "kr",
    "sgp": "sg", "新加坡": "sg", "deu": "de", "德国": "de", "fra": "fr", "法国": "fr",
    "nld": "nl", "荷兰": "nl", "can": "ca", "加拿大": "ca", "aus": "au", "澳大利亚": "au",
    "ind": "in", "印度": "in", "tp": "tl",
}
def normalize_country_code(v):
    c = str(v or "").strip().lower()
    if c in _COUNTRY_ALIASES:
        return _COUNTRY_ALIASES[c]
    return c if re.fullmatch(r"[a-z]{2}", c) else ""

def normalize_provider(org, isp=""):
    both = clean_geo_text("%s %s" % (org or "", isp or ""), 120)
    for pat, name in _PROVIDER_ALIASES:
        if re.search(pat, both, re.I):
            return name
    raw_org = clean_geo_text(org, 80)
    raw = clean_geo_text(isp or org or "", 80) if re.match(
        r"(noc|network operations?|operator|unknown)\b", raw_org, re.I) else clean_geo_text(org or isp or "", 80)
    raw = re.sub(r"^AS\d+\s*[-–—:]?\s*", "", raw, flags=re.I).strip()
    if not raw or re.fullmatch(r"AS\d+", raw, re.I):
        return ""
    cleaned = re.sub(r"\b(llc|inc\.?|ltd\.?|corp\.?|corporation|company|co\.?|gmbh|s\.?a\.?s?\.?|b\.?v\.?|p\.?l\.?c\.?)\b", "", raw, flags=re.I)
    cleaned = re.sub(r"\b(technologies|technology|solutions|networks|network|systems|hosting|cloud|datacenter|data center|internet services?)\b", "", cleaned, flags=re.I)
    cleaned = re.sub(r"\s+", " ", cleaned).strip(" ,")
    return clean_geo_text(cleaned or raw, 32)

def city_zh(city_en, zh_raw=""):
    zh = clean_geo_text(zh_raw, 32)
    if zh and re.search(r"[\u3400-\u9fff]", zh):
        return zh
    # 查不到中文就用已知城市表，没有就留空；绝不把英文城市 echo 进
    # 中文字段（那会让卡片看起来像中文城市被"翻译"成了英文）。
    return _CITY_ZH.get(str(city_en or "").strip().lower(), "")

_CITY_EN = {}
for _en, _zh in _CITY_ZH.items():
    _CITY_EN.setdefault(_zh, _en.title())
def city_en(city_zh_name):
    """手填中文城市配英文名（伦敦->London），地区胶囊中英并显。"""
    zh = clean_geo_text(city_zh_name, 32)
    if zh in _CITY_EN:
        return _CITY_EN[zh]
    bare = re.sub(r"(市|地区|区)$", "", zh)
    if bare in _CITY_EN:
        return _CITY_EN[bare]
    best = ""
    for name in _CITY_EN:
        if len(name) >= 2 and name in zh and len(name) > len(best):
            best = name
    return _CITY_EN.get(best, "")

def geo_view(srv):
    g = srv.get("ip_geo") if isinstance((srv or {}).get("ip_geo"), dict) else {}
    manual_zh = clean_geo_text(srv.get("region_zh_manual"), 32)
    manual_en = clean_geo_text(srv.get("region_en_manual"), 48)
    # 旧缓存 city_zh 可能是英文（如 Slough），重新推导成中文（斯劳）。
    auto_zh = city_zh(g.get("city_en"), g.get("city_zh"))
    auto_en = clean_geo_text(g.get("city_en"), 48)
    # 地区胶囊中英并显（伦敦/London）：手填中文原样显示，已知城市自动
    # 配英文名（伦敦->London，不被自动查到的 Slough 顶掉）；手填英文
    # 配中文名；只有一种就只显一种。
    # 城市只填在名称（伦敦）或填错栏时也配中英（同步 CF .7 根因修）
    zh_in, en_in = manual_zh, manual_en
    if re.search(r"[\u3400-\u9fff]", en_in) and city_en(en_in):
        zh_in = zh_in or en_in; en_in = city_en(en_in)
    if zh_in and not re.search(r"[\u3400-\u9fff]", zh_in) and city_zh(zh_in, ""):
        en_in = en_in if en_in and not re.search(r"[\u3400-\u9fff]", en_in) else zh_in
        zh_in = city_zh(zh_in, "")
    name_city = ""
    if not zh_in and not en_in:
        nm = clean_geo_text(srv.get("name"), 48)
        for z in _CITY_EN:
            if len(z) >= 2 and z in nm and len(z) > len(name_city): name_city = z
    region_zh = zh_in or name_city or (city_zh(en_in, "") if en_in else auto_zh)
    region_en = (city_en(zh_in) if zh_in else "") or (_CITY_EN.get(name_city, "") if name_city else "") or en_in or auto_en
    return {
        "provider": clean_geo_text(srv.get("provider_manual"), 32) or normalize_provider(g.get("provider", "")),
        "region_zh": region_zh,
        "region_en": region_en,
        "provider_auto": normalize_provider(g.get("provider", "")),
        "region_zh_auto": auto_zh,
        "region_en_auto": auto_en,
    }

def server_display_name(srv):
    """手动名可为空：空时只显示服务商，服务商也没有才退回 id（同步 CF 版 v20261221.11）。"""
    name = str((srv or {}).get("name") or "").strip()
    provider = geo_view(srv or {})["provider"]
    if not name:
        return provider or (srv or {}).get("id", "")
    return (provider + " " + name) if provider and provider.lower() not in name.lower() else name

def geo_needs_lookup(srv, now_sec):
    ip = clean_ip((srv or {}).get("last_ip"))
    if not ip:
        return False
    if clean_geo_text(srv.get("provider_manual"), 32) and (
            clean_geo_text(srv.get("region_zh_manual"), 32) or clean_geo_text(srv.get("region_en_manual"), 48)):
        return False
    g = srv.get("ip_geo") if isinstance(srv.get("ip_geo"), dict) else {}
    if g.get("ip") != ip:
        return True
    age = now_sec - int(g.get("checked_at") or 0)
    if not g.get("ok"):
        return age > 60
    if not clean_geo_text(g.get("provider"), 32) or not (
            clean_geo_text(g.get("city_zh"), 32) or clean_geo_text(g.get("city_en"), 48)):
        return age > 3600
    return age > 30 * 86400

def _geo_fetch_json(url):
    req = urllib.request.Request(url, headers={"Accept": "application/json", "User-Agent": "vps-panel"})
    with urllib.request.urlopen(req, timeout=3) as r:
        return json.loads(r.read().decode("utf-8", "replace"))

def _geo_result(ip, org, isp, city, country, zh_raw=""):
    city_en = clean_geo_text(city, 48)
    zh = city_zh(city_en, zh_raw)
    provider = normalize_provider(org, isp)
    cc = normalize_country_code(country)
    if not provider and not city_en and not zh:
        return None
    return {"ip": ip, "provider": provider, "city_zh": zh, "city_en": city_en,
            "country": cc, "ok": True}

def lookup_ip_geo(ip, fetch_fn=None):
    clean = clean_ip(ip)
    if not clean:
        return None
    fetch = fetch_fn or _geo_fetch_json
    e = urllib.parse.quote(clean, safe="")

    def ipwho():
        base = "https://ipwho.is/%s?fields=success,country_code,region,city,connection" % e
        zh = en = None
        try: zh = fetch(base + "&lang=zh-CN")
        except Exception: pass
        try: en = fetch(base + "&lang=en")
        except Exception: pass
        d = en if (en or {}).get("success") else (zh if (zh or {}).get("success") else None)
        if not d:
            return None
        conn = d.get("connection") or {}
        return _geo_result(clean, conn.get("org"), conn.get("isp"),
                           (en or {}).get("city") or (zh or {}).get("city"),
                           d.get("country_code"), (zh or {}).get("city"))

    def ipapi_co():
        j = fetch("https://ipapi.co/%s/json/" % e) or {}
        if j.get("error"):
            return None
        return _geo_result(clean, j.get("org") or j.get("organization"), j.get("isp"),
                           j.get("city"), j.get("country_code") or j.get("country"))

    def ip_sb():
        j = fetch("https://api.ip.sb/geoip/%s" % e) or {}
        return _geo_result(clean, j.get("organization") or j.get("org"), j.get("isp"),
                           j.get("city"), j.get("country_code") or j.get("country"))

    def ipapi_is():
        j = fetch("https://api.ipapi.is/?q=%s" % e) or {}
        comp = (j.get("company") or {}).get("name")
        loc = j.get("location") or {}
        return _geo_result(clean, comp or (j.get("asn") or {}).get("org"), comp,
                           loc.get("city"), loc.get("country_code"))

    def ipinfo():
        j = fetch("https://ipinfo.io/%s/json" % e) or {}
        return _geo_result(clean, j.get("org"), j.get("org"), j.get("city"), j.get("country"))

    def freeipapi():
        j = fetch("https://freeipapi.com/api/json/%s" % e) or {}
        return _geo_result(clean, j.get("isp") or j.get("organization"), j.get("isp"),
                           j.get("cityName") or j.get("city"), j.get("countryCode"))

    results = [None] * 6
    def run(i, fn):
        try: results[i] = fn()
        except Exception: results[i] = None
    threads = [threading.Thread(target=run, args=(i, fn), daemon=True)
               for i, fn in enumerate((ipwho, ipapi_co, ip_sb, ipapi_is, ipinfo, freeipapi))]
    for t in threads: t.start()
    for t in threads: t.join(4)
    for r in results:
        if r and r.get("provider") and (r.get("city_en") or r.get("city_zh")):
            return r
    for r in results:
        if r:
            return r
    return None

_GEO_SYNCING = {"on": False}

def sync_ip_geo(cfg, now_sec=None):
    """现有服务器按已知 IP 自动同步服务商/地区；只查到期的，查完存回档案。"""
    now_sec = int(now_sec or time.time())
    changed = False
    for srv in cfg.get("servers", []) or []:
        if not geo_needs_lookup(srv, now_sec):
            continue
        ip = clean_ip(srv.get("last_ip"))
        try:
            geo = lookup_ip_geo(ip)
        except Exception:
            geo = None
        srv["ip_geo"] = dict(geo, checked_at=now_sec) if geo else {
            "ip": ip, "provider": "", "city_zh": "", "city_en": "",
            "country": "", "ok": False, "checked_at": now_sec}
        _stored_cc = normalize_country_code(srv.get("country"))
        if _stored_cc and _stored_cc != srv.get("country"):
            srv["country"] = _stored_cc
        elif geo and geo.get("country") and not srv.get("country"):
            srv["country"] = normalize_country_code(geo["country"])
        changed = True
    if changed:
        try: save_config(cfg)
        except Exception: pass
    return changed

def sync_ip_geo_async(cfg):
    if _GEO_SYNCING["on"]:
        return
    if not any(geo_needs_lookup(s, int(time.time())) for s in cfg.get("servers", []) or []):
        return
    _GEO_SYNCING["on"] = True
    def job():
        try: sync_ip_geo(cfg)
        except Exception: pass
        finally: _GEO_SYNCING["on"] = False
    threading.Thread(target=job, daemon=True).start()


def _pool_account_monthly(views):
    groups = {}
    for v in views:
        groups.setdefault(str(v.get("account_id") or v["id"]).lower(), []).append(v)
    for g in groups.values():
        if len(g) < 2:
            continue
        total = sum(float(v["monthly"]["used"]) for v in g)
        pool = max(float(v["monthly"]["quota"]) for v in g)
        for v in g:
            v["monthly"]["account_count"] = len(g)
            v["monthly"]["account_used"] = total
            v["monthly"]["account_quota"] = pool
            v["monthly"]["account_pct"] = (total / pool * 100) if pool > 0 else 0.0
    return views


def server_view(srv, now, idx=0):
    st = STATE.get(srv["id"], {})
    p = st.get("payload", {})
    last_ts = st.get("last_ts", 0)
    online = bool(last_ts and now - last_ts <= 150)
    now_dt = datetime.fromtimestamp(now)
    p_now = period_now(srv, now)
    ps = period_start(p_now, srv.get("reset_day", 1))
    nr = next_reset(p_now, srv.get("reset_day", 1))
    mrx, mtx = db_get_monthly(srv["id"], ps.strftime("%Y-%m-%d"))
    mode = srv.get("net_mode", "tx")
    used = monthly_used(srv, ps.strftime("%Y-%m-%d"), mrx, mtx)
    quota = quota_bytes(srv)
    sla_pct, sla_blocks = db_sla(srv["id"], now) if last_ts else (0.0, [None] * 48)
    # IPv4/IPv6 标识：新 Agent 分别上报 ip4/ip6（空 = 没有）；旧 Agent 只报
    # 一个 ip，按形状分类。
    ip4 = clean_ip(p.get("ip4") or srv.get("last_ip4") or "")
    ip6 = clean_ip(p.get("ip6") or srv.get("last_ip6") or "")
    if ":" in ip4:
        ip4 = ""
    if ip6 and ":" not in ip6:
        ip6 = ""
    if not ip4 and not ip6:
        legacy = clean_ip(p.get("ip") or srv.get("last_ip") or "")
        if ":" in legacy:
            ip6 = legacy
        else:
            ip4 = legacy
    exp = (srv.get("expire_date") or "").strip()
    exp_days = None
    if exp and not is_oracle_type(srv):
        try:
            exp_days = (datetime.strptime(exp, "%Y-%m-%d").date() - now_dt.date()).days
        except ValueError:
            exp_days = None
    return {
        "id": srv["id"], "account_id": account_id_of(srv),
        "name": str(srv.get("name") or "").strip(),
        "display_name": server_display_name(srv),
        "color": server_color(idx),
        "flag": srv.get("flag", ""),
        "country": normalize_country_code(srv.get("country")) or normalize_country_code((srv.get("ip_geo") or {}).get("country") if isinstance(srv.get("ip_geo"), dict) else ""),
        "tags": srv.get("tags", []),
        "online": online,
        "last_ts": last_ts,
        "cpu_model": p.get("cpu_model", ""),
        "os": p.get("os", "") or srv.get("os", ""),
        "arch": clean_sysinfo(p.get("arch")) or srv.get("arch", ""),
        "virt": clean_sysinfo(p.get("virt")) or srv.get("virt", ""),
        "cores": p.get("cores", 0),
        "cpu_pct": p.get("cpu_pct", 0),
        "mem_used": p.get("mem_used", 0),
        "mem_total": spec_total_bytes(srv, "mem", p.get("mem_total", 0)),
        "disk_used": p.get("disk_used", 0),
        "disk_total": spec_total_bytes(srv, "disk", p.get("disk_total", 0), p.get("disk_device_total", 0)),
        "rx_speed": st.get("rx_speed", 0.0),
        "tx_speed": st.get("tx_speed", 0.0),
        "load1": p.get("load1", 0),
        "tcp": p.get("tcp", 0),
        "uptime_sec": p.get("uptime_sec", 0),
        "pings": p.get("pings", []),
        "tcp_retrans": p.get("tcp_retrans"),
        "spark": st.get("speed_hist", []),
        "monthly": {
            "used": used,
            "quota": quota,
            "pct": (used / quota * 100) if quota > 0 else 0.0,
            "mode": mode,
            "reset_day": srv.get("reset_day", 1),
            "days_left": max(0, (nr - p_now).days),
            "period_tz": period_tz(srv),
        },
        "sla_pct": round(sla_pct, 2),
        "sla_blocks": sla_blocks,
        "ip": ip4 or ip6 or p.get("ip", "") or srv.get("last_ip", ""),
        "ip4": ip4,
        "ip6": ip6,
        "expire_date": exp,
        "expire_days": exp_days,
        "server_type": server_type(srv),
        **geo_view(srv),
        "alive_days": alive_days(srv, last_ts if (last_ts and not online) else None),
        "online_sec": online_seconds(srv, now),
        "online_days": (online_seconds(srv, now) // 86400) if online_seconds(srv, now) is not None else None,
        "throttle": throttle_instruction(srv, now),
        "throttle_applied": p.get("throttle_state", ""),
        "agent_sha": p.get("agent_sha", ""),
        "agent_latest_sha": latest_versions().get("agent_sha", ""),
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
<meta name="theme-color" media="(prefers-color-scheme: light)" content="__BG_COLOR__">
<meta name="theme-color" media="(prefers-color-scheme: dark)" content="#000000">
<meta name="color-scheme" content="light dark">
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
<title>__SITE_TITLE__</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { background: __BG_COLOR__; font-family: -apple-system, "PingFang SC", "Microsoft YaHei", sans-serif; color: #2b3440; padding: 18px; }
  h1 { font-size: 17px; font-weight: 600; margin: 2px 2px 14px; color: #3a4656; }
  h1 small { color: #8a97a5; font-weight: 400; font-size: 12px; margin-left: 8px; }
  .grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(min(330px, 100%), 1fr)); gap: 14px; position: relative; }
  .drop-ph { border: 2px dashed #b9c4cf; border-radius: 14px; background: rgba(43,52,64,.05); box-sizing: border-box; }
  body.dragging .card { animation: none; }
  .card { background: #fff; border: 1px solid #dde4ea; border-radius: 14px; padding: 14px 16px 12px; box-shadow: 0 1px 3px rgba(30,50,80,.05); -webkit-touch-callout: none; }
  .head { display: flex; align-items: center; gap: 7px; }
  .flag { font-size: 17px; }
  .flagimg { width: 23px; height: auto; border-radius: 3px; display: block; }
  .dot { width: 9px; height: 9px; border-radius: 50%; background: #2fbf71; flex: none; }
  .dot.off { background: #c3ccd4; }
  .head { flex-wrap: wrap; }
  .name { font-size: 16px; font-weight: 700; color: #1f2937; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; flex: none; max-width: 100%; }
  .regionbadge { margin-left: auto; margin-right: 0; flex: none; display: inline-flex; flex-direction: column; align-items: center; text-align: center; line-height: 1.2; padding: 2px 8px; color: #2f6fb2; background: #eaf2fb; border-color: #d3e4f5; white-space: nowrap; }
  .osline .uptime { margin-left: auto; flex: none; }
  .regionbadge .rzh { font-size: 11.5px; }
  .regionbadge .ren { font-size: 10px; opacity: .85; }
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
  .net b { color: #2b3440; font-weight: 600; }\n  .net .netip { flex: 1 1 auto; white-space: nowrap; text-align: center; }
  .month { display: flex; justify-content: space-between; font-size: 12.5px; color: #54687c; margin-top: 7px; }
  .month b { color: #2b3440; font-weight: 600; }
  .pings { display: flex; gap: 6px; margin-top: 10px; flex-wrap: wrap; align-items: center; }
  .pill { font-size: 11.5px; border-radius: 5px; padding: 2px 8px; min-width: 80px; text-align: center; box-sizing: border-box; }
  .pill.good { background: #fdf3e3; color: #9a6a14; }
  .pill.mid { background: #fdeeda; color: #b35c12; }
  .pill.bad { background: #fdeceb; color: #b3352a; }
  .pill.none { background: #eef1f4; color: #8a97a5; }
  .lossrow { display: flex; gap: 6px; margin-top: 6px; flex-wrap: wrap; align-items: center; }
  .pings .lab, .lossrow .lab { font-size: 11.5px; color: #8a97a5; flex-shrink: 0; }
  .lpill { font-size: 11.5px; border-radius: 5px; padding: 2px 8px; min-width: 80px; text-align: center; box-sizing: border-box; }
  .lpill.ok { background: #dcf5e8; color: #177245; }
  .lpill.mid { background: #fdf3e3; color: #9a6a14; }
  .lpill.bad { background: #fdeceb; color: #b3352a; }
  .lpill.none { background: #eef1f4; color: #8a97a5; }
  .osline { font-size: 12px; color: #54687c; margin-top: 3px; display: flex; align-items: center; flex-wrap: wrap; }
  .archvirt { margin-left: 26px; color: #8a97a5; white-space: nowrap; }
  .detsub { font-size: 12.5px; color: #54687c; margin: -4px 2px 12px; display: flex; align-items: center; flex-wrap: wrap; }
  .sla { display: flex; align-items: center; gap: 8px; margin-top: 11px; }
  .sla .lab { font-size: 12px; color: #54687c; white-space: nowrap; }
  .blocks { display: flex; gap: 2px; flex: 1; }
  .blocks i { flex: 1; height: 14px; border-radius: 2px; background: #2fbf71; }
  .blocks i.down { background: #e8a09a; }
  .blocks i.na { background: #edf1f4; }
  .sla .pct { font-size: 12px; font-weight: 700; color: #1d9e5f; background: #e7f7ee; border-radius: 5px; padding: 1px 6px; white-space: nowrap; }
  .off-note { color: #a33; font-size: 12px; margin-top: 8px; }
  .summary { display: flex; gap: 8px; flex-wrap: wrap; margin: 0 2px 14px; align-items: center; }
  .summary span { font-size: 12.5px; color: #54687c; background: #fff; border: 1px solid #dde4ea; border-radius: 999px; padding: 4px 12px; }
  .summary b { color: #2b3440; }
  .summary .viewseg { margin-left: auto; display: inline-flex; background: #e9edf2; border: 0; border-radius: 9px; padding: 2px; gap: 2px; flex: none; }
  .viewseg button { border: 0; background: transparent; color: #66788c; font-size: 12.5px; padding: 4px 12px; border-radius: 7px; cursor: pointer; font-family: inherit; white-space: nowrap; }
  .viewseg button.on { background: #2563eb; color: #fff; font-weight: 600; box-shadow: 0 1px 3px rgba(30,50,80,.15); }
  .summary .countcap { white-space: nowrap; }
  .summary .countcap.hasoff { border-color: #f0b3ad; background: #fdf0ef; }
  .cdot { display: inline-block; width: 7px; height: 7px; border-radius: 50%; margin: 0 3px 1px 1px; }
  .cdot.on { background: #30d158; } .cdot.off { background: #ff453a; }
  .con { font-style: normal; color: #1d9e5f; font-weight: 600; }
  .coff { font-style: normal; color: #d92d20; font-weight: 700; }
  .grouphead { grid-column: 1 / -1; display: flex; align-items: baseline; gap: 8px; margin: 8px 2px -4px; padding-bottom: 7px; border-bottom: 1px solid #dde4ea; color: #3a7cc0; font-size: 14px; font-weight: 700; }
  .grouphead:first-child { margin-top: 0; }
  .grouphead small { color: #8a97a5; font-size: 12px; font-weight: 400; }
  .ipbadge { font-size: 10.5px; font-weight: 700; color: #fff; border-radius: 5px; padding: 1px 6px; vertical-align: 1px; white-space: nowrap; }
  .ipbadge.v4 { background: #7c4dff; }
  .ipbadge.v6 { background: #0a9d6c; }
  .ipbadge.dual { background: linear-gradient(90deg, #7c4dff, #0a9d6c); }
  .pairbar { display: none; background: #fff7e6; border: 1px solid #f0d9a8; color: #8a6414; border-radius: 10px; padding: 9px 13px; font-size: 13px; margin: 0 2px 12px; }
  .events { margin-top: 18px; background: #fff; border: 1px solid #dde4ea; border-radius: 14px; padding: 12px 16px; }
  .events h2 { font-size: 13.5px; color: #3a4656; margin-bottom: 6px; }
  .events .ev { font-size: 12.5px; color: #54687c; padding: 3px 0; border-top: 1px dashed #edf1f4; }
  .events .et { color: #93a3b1; margin-right: 8px; }
  .eventshead { display: flex; align-items: center; gap: 10px; margin-bottom: 6px; }
  .eventshead h2 { margin-bottom: 0; }
  .eventshead .evswlab { margin-left: auto; font-size: 12.5px; color: #8a97a5; white-space: nowrap; }
  .evswitch { position: relative; width: 51px; height: 31px; flex: none; cursor: pointer; touch-action: none; -webkit-tap-highlight-color: transparent; display: inline-block; }
  .evswitch.dragging .knob, .evswitch.dragging .track { transition: none; }
  .evswitch input { opacity: 0; width: 0; height: 0; position: absolute; }
  .evswitch .track { position: absolute; inset: 0; background: #e9e9ea; border-radius: 999px; transition: .2s; }
  .evswitch .knob { position: absolute; top: 2px; left: 2px; width: 27px; height: 27px; background: #fff; border-radius: 50%; box-shadow: 0 2px 6px rgba(0,0,0,.25); transition: .2s; }
  .evswitch input:checked ~ .track { background: #30d158; }
  .evswitch input:checked ~ .knob { transform: translateX(20px); }
  .events.collapsed .eventshead { margin-bottom: 0; }
  .events.collapsed #events { display: none; }
  .tag.warn { color: #b35c12; background: #fdeeda; border-color: #f3d3ac; }
  .tag.bad { color: #b3352a; background: #fdeceb; border-color: #f3c1bb; }
  .sortbtn { float: right; font-size: 13px; color: #3a7cc0; background: #fff; border: 1px solid #c9d8e6; border-radius: 999px; padding: 4px 14px; cursor: pointer; }
  .sortbtn.done { background: #2563eb; color: #fff; border-color: #2563eb; }
  .sortbar { display: none; background: #dbeafe; color: #1e40af; border-radius: 10px; padding: 8px 13px; font-size: 13px; margin: 0 2px 12px; }
  body.editing .sortbar { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
  .sortexit { flex: none; font-size: 13px; font-weight: 600; color: #fff; background: #2563eb; border: 0; border-radius: 999px; padding: 5px 14px; cursor: pointer; }
  body.editing .card { touch-action: pinch-zoom; }
  body.editing .card { animation: jiggle .35s ease-in-out infinite; cursor: grab; touch-action: none; user-select: none; -webkit-user-select: none; -webkit-touch-callout: none; }
  body.editing .card.dragging { animation: none; cursor: grabbing; box-shadow: 0 10px 24px rgba(30,50,80,.25); opacity: .96; position: relative; z-index: 5; will-change: transform; }
  body.editing .grip { display: inline-block; }
  .grip { display: none; color: #9fb0c0; font-size: 15px; letter-spacing: 1px; }
  @keyframes jiggle { 0% { transform: rotate(-.5deg); } 50% { transform: rotate(.5deg); } 100% { transform: rotate(-.5deg); } }
  .throttlebar { display: flex; align-items: center; gap: 10px; border-radius: 10px; padding: 9px 12px; font-size: 13px; margin-top: 11px; }
  .throttlebar.limit { background: #fff7e6; color: #b45309; }
  .throttlebar.cutoff { background: #fdeceb; color: #991b1b; }
  .throttlebar.held { background: #eef3f7; color: #54687c; }
  .throttlebar .pill2 { font-weight: 700; background: rgba(0,0,0,.08); border-radius: 6px; padding: 2px 8px; white-space: nowrap; }
  .throttlebar .info { flex: 1; }
  .unthrottle { flex: none; border: 0; border-radius: 8px; background: #dc2626; color: #fff; font-size: 13px; padding: 6px 12px; cursor: pointer; }
  .cmpbtn { float: right; font-size: 13px; color: #fff; background: #2563eb; border: 1px solid #2563eb; border-radius: 999px; padding: 4px 14px; cursor: pointer; margin-right: 8px; }
  .view { display: none; }
  .view.on { display: block; }
  /* 电脑版详情/对比页居中限宽，版块不再贴满全屏；首页不限宽，手机宽度下不生效 */
  #viewDetail, #viewCompare { max-width: 980px; margin: 0 auto; }
  .topbar { display: flex; align-items: center; gap: 10px; margin: 2px 2px 12px; flex-wrap: wrap; }
  .backbtn { font-size: 20px; color: #2563eb; background: none; border: 0; cursor: pointer; padding: 8px 6px 8px 2px; white-space: nowrap; }
  .viewtitle { font-size: 17px; font-weight: 700; color: #1f2937; display: flex; align-items: center; gap: 7px; }
  .seg { display: inline-flex; background: #e7edf2; border-radius: 9px; padding: 2px; gap: 2px; flex-wrap: wrap; }
  .seg button { border: 0; background: transparent; color: #54687c; font-size: 13px; padding: 5px 12px; border-radius: 7px; cursor: pointer; white-space: nowrap; }
  .seg button.on { background: #fff; color: #1f2937; font-weight: 600; box-shadow: 0 1px 3px rgba(30,50,80,.18); }
  .switcher { display: inline-flex; gap: 6px; flex-wrap: wrap; }
  .switcher button { display: inline-flex; align-items: center; gap: 6px; font-size: 13px; color: #54687c; background: #fff; border: 1px solid #dde4ea; border-radius: 999px; padding: 5px 12px; cursor: pointer; }
  .switcher button.on { color: #1f2937; font-weight: 700; border-color: #2563eb; box-shadow: 0 0 0 1px #2563eb inset; }
  .cdot { width: 9px; height: 9px; border-radius: 50%; flex: none; display: inline-block; }
  .minitags { display: flex; gap: 8px; flex-wrap: wrap; margin: 0 2px 12px; }
  .minitags span { font-size: 12.5px; color: #54687c; background: #fff; border: 1px solid #dde4ea; border-radius: 999px; padding: 4px 12px; }
  .minitags b { color: #2b3440; }
  .chartcard { background: #fff; border: 1px solid #dde4ea; border-radius: 14px; padding: 14px 16px 10px; box-shadow: 0 1px 3px rgba(30,50,80,.05); margin-bottom: 14px; }
  .charthead { display: flex; align-items: baseline; gap: 10px; flex-wrap: wrap; margin-bottom: 6px; }
  .charthead .t { font-size: 14.5px; font-weight: 700; color: #1f2937; }
  .charthead .note { font-size: 12px; color: #8a97a5; }
  .charthead .peak { margin-left: auto; font-size: 12.5px; color: #54687c; }
  .charthead .peak b { color: #2b3440; }
  .legend { display: flex; gap: 14px; flex-wrap: wrap; font-size: 12.5px; color: #54687c; margin: 2px 0 6px; }
  .legend .li { display: inline-flex; align-items: center; gap: 6px; }
  .legend b { color: #2b3440; font-weight: 600; }
  /* 对比页图例：名字列定宽，「平均」左对齐成列（详情页图例不变） */
  .legend.cmp { display: grid; grid-template-columns: max-content max-content; column-gap: 10px; row-gap: 4px; justify-content: start; align-items: center; }
  .legend.cmp .li { white-space: nowrap; }
  .legend.cmp b { white-space: nowrap; font-variant-numeric: tabular-nums; }
  /* 电脑版：菜单与时间范围拉开距离（同对比页）；详情页时间范围整组不拆，
     服务器多放不下时整组换到下一行，上面留给服务器按钮；手机端（<=520px）布局不变 */
  @media (min-width: 521px) {
    .topbar .seg.rangeseg { margin-left: 34px; }
    #viewDetail .seg.rangeseg { flex: none; flex-wrap: nowrap; }
    #viewDetail .switcher button { white-space: nowrap; }
  }
  .empty { text-align: center; color: #8a97a5; font-size: 13px; padding: 42px 0; }
  /* 排名表限宽：宽屏时数值列靠左成组，不贴卡片右边缘；手机宽度下限宽不生效，布局不变 */
  .ranktable { width: 100%; max-width: 860px; table-layout: fixed; border-collapse: collapse; font-size: 13px; }
  .ranktable th { text-align: right; color: #8a97a5; font-weight: 500; padding: 6px 3px; border-bottom: 1px solid #e7edf2; white-space: nowrap; overflow: hidden; vertical-align: bottom; }
  .ranktable th .hwrap { display: inline-block; }
  .ranktable th:first-child { text-align: left; width: 32%; }
  .ranktable th:nth-child(2) { width: 24%; }
  .ranktable th:nth-child(3), .ranktable th:nth-child(4) { width: 22%; }
  .ranktable td { text-align: right; color: #2b3440; padding: 8px 3px; border-bottom: 1px dashed #edf1f4; white-space: nowrap; overflow: hidden; font-variant-numeric: tabular-nums; }
  .ranktable td:first-child { text-align: left; font-weight: 600; }
  .rankname { display: flex; align-items: center; gap: 3px 6px; flex-wrap: wrap; }
  .rankname .nm { display: flex; align-items: center; gap: 4px; min-width: 0; overflow: hidden; }
  .rankname .nmt { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .ranktag { font-size: 11px; border-radius: 5px; padding: 1px 6px; font-weight: 600; white-space: nowrap; }
  @media (max-width: 520px) {
    body { padding: 12px; }
    .chartcard { padding: 12px 12px 8px; }
    .ranktable th { padding: 6px 2px; white-space: normal; }
    .ranktable th:first-child { width: 40%; }
    .ranktable th:nth-child(2) { width: 20.5%; }
    .ranktable th:nth-child(3), .ranktable th:nth-child(4) { width: 19.75%; }
    .ranktable td { padding: 8px 2px; }
  }
  .ranktag.best { color: #1d9e5f; background: #e7f7ee; }
  .ranktag.worst { color: #b3352a; background: #fdeceb; }
  .resgroup { margin: 10px 0 0; padding: 10px 12px 8px; background: #f4f8fc; border: 1.5px solid #c9d8e6; border-radius: 10px; }
  .resgroup > .reshead { margin: -10px -12px 8px; padding: 7px 12px; background: #e3edf7; border-bottom: 2px solid #b9cfe2; border-radius: 8px 8px 0 0; font-size: 14.5px; }
  .ressrv { padding: 2px 0 6px; border-bottom: 1px dashed #c9d8e6; }
  .ressrv:last-child { border-bottom: none; padding-bottom: 0; }
  .reshead { display: flex; flex-wrap: wrap; justify-content: space-between; align-items: baseline; gap: 2px 8px; font-weight: 600; font-size: 13.5px; margin-bottom: 5px; }
  .reshead.sub { font-weight: 600; font-size: 13px; margin: 7px 0 3px; }
  .reshead .nm { display: flex; align-items: center; gap: 4px; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .resmeta { color: #8a97a5; font-weight: 400; font-size: 12px; white-space: nowrap; }
  .rescur { color: #2f6fb2; font-weight: 600; font-size: 12.5px; white-space: nowrap; }
  .resrow { display: flex; align-items: center; gap: 8px; margin: 3px 0; font-size: 12.5px; }
  .reslab { width: 42px; flex: none; color: #8a97a5; }
  .restrack { flex: 1; height: 9px; border-radius: 5px; background: #edf1f4; overflow: hidden; }
  .restrack i { display: block; height: 100%; border-radius: 5px; }
  .resval { width: 52px; flex: none; text-align: right; font-variant-numeric: tabular-nums; }
  .cmpnote { font-size: 12.5px; color: #8a97a5; margin: 0 2px 12px; }
  @media (prefers-color-scheme: dark) {
    body { background: #000; color: #e5e5ea; }
    h1 { color: #e5e5ea; }
    h1 small { color: #8e8e93; }
    .card { background: #1c1c1e; border-color: #38383a; box-shadow: none; }
    .name { color: #fff; }
    .uptime { color: #8e8e93; background: #2c2c2e; }
    .osline { color: #aeaeb2; }
    .archvirt { color: #8e8e93; }
    .detsub { color: #aeaeb2; }
    .row .lab { color: #aeaeb2; }
    .row .lab b { color: #fff; }
    .bar { background: #3a3a3c; }
    .spark { border-top-color: #2c2c2e; border-bottom-color: #2c2c2e; }
    .net { color: #aeaeb2; }
    .net b { color: #fff; }
    .month { color: #aeaeb2; }
    .month b { color: #fff; }
    .tag { color: #aeaeb2; background: #2c2c2e; border-color: #38383a; }
    .regionbadge { color: #7fb3ff; background: #12294d; border-color: #1e40af; }
    .tag.green { color: #4ade80; background: #1c3a26; border-color: #2a5238; }
    .tag.warn { color: #f0b429; background: #33270f; border-color: #5a4517; }
    .tag.bad { color: #ff8a80; background: #3d1f1c; border-color: #5c2b26; }
    .pill.good { background: #33270f; color: #e5a83d; }
    .pill.mid { background: #3a2313; color: #e07b39; }
    .pill.bad { background: #3d1f1c; color: #ff8a80; }
    .pill.none { background: #2c2c2e; color: #8e8e93; }
    .lpill.ok { background: #123d2a; color: #7ddba8; }
    .lpill.mid { background: #33270f; color: #e5a83d; }
    .lpill.bad { background: #3d1f1c; color: #ff8a80; }
    .lpill.none { background: #2c2c2e; color: #8e8e93; }
    .sla .lab { color: #aeaeb2; }
    .blocks i.down { background: #7a3a34; }
    .blocks i.na { background: #2c2c2e; }
    .sla .pct { color: #4ade80; background: #1c3a26; }
    .off-note { color: #ff8a80; }
    .summary span { color: #aeaeb2; background: #1c1c1e; border-color: #38383a; }
    .summary b { color: #fff; }
    .summary .viewseg { background: #2c2c2e; }
    .viewseg button { color: #aeaeb2; }
    .viewseg button.on { background: #0a84ff; color: #fff; box-shadow: none; }
    .summary .countcap.hasoff { border-color: #7a3a34; background: #3d1f1c; }
    .con { color: #4ade80; } .coff { color: #ff8a80; }
    .grouphead { border-bottom-color: #38383a; color: #5ac8fa; }
    .grouphead small { color: #8e8e93; }
    .pairbar { background: #33270f; border-color: #5a4517; color: #e5a83d; }
    .sortbar { background: #12294d; color: #7fb3ff; }
    .sortbtn { color: #5ac8fa; background: #1c1c1e; border-color: #38383a; }
    .sortbtn.done { background: #0a84ff; color: #fff; border-color: #0a84ff; }
    .events { background: #1c1c1e; border-color: #38383a; }
    .events h2 { color: #e5e5ea; }
    .events .ev { color: #aeaeb2; border-top-color: #2c2c2e; }
    .events .et { color: #8e8e93; }
    .eventshead .evswlab { color: #8e8e93; }
    .grip { color: #636366; }
    .throttlebar.limit { background: #33270f; color: #e5a83d; }
    .throttlebar.cutoff { background: #3d1f1c; color: #ff8a80; }
    .throttlebar.held { background: #2c2c2e; color: #aeaeb2; }
    .drop-ph { border-color: #48484a; background: rgba(255,255,255,.05); }
    .dot.off { background: #48484a; }
    body.editing .card.dragging { box-shadow: 0 10px 24px rgba(0,0,0,.6); }
    .cmpbtn { background: #0a84ff; border-color: #0a84ff; }
    .backbtn { color: #5ac8fa; }
    .viewtitle { color: #fff; }
    .seg { background: #2c2c2e; }
    .seg button { color: #aeaeb2; }
    .seg button.on { background: #48484a; color: #fff; box-shadow: none; }
    .switcher button { color: #aeaeb2; background: #1c1c1e; border-color: #38383a; }
    .switcher button.on { color: #fff; border-color: #0a84ff; box-shadow: 0 0 0 1px #0a84ff inset; }
    .minitags span { color: #aeaeb2; background: #1c1c1e; border-color: #38383a; }
    .minitags b { color: #fff; }
    .chartcard { background: #1c1c1e; border-color: #38383a; box-shadow: none; }
    .charthead .t { color: #fff; }
    .charthead .note { color: #8e8e93; }
    .charthead .peak { color: #aeaeb2; }
    .charthead .peak b { color: #fff; }
    .legend { color: #aeaeb2; }
    .legend b { color: #fff; }
    .empty { color: #8e8e93; }
    .ranktable th { color: #8e8e93; border-bottom-color: #38383a; }
    .ranktable td { color: #e5e5ea; border-bottom-color: #2c2c2e; }
    .ranktag.best { color: #4ade80; background: #1c3a26; }
    .ranktag.worst { color: #ff8a80; background: #3d1f1c; }
    .resgroup { background: #24272c; border-color: #454b54; }
    .resgroup > .reshead { background: #2e343c; border-bottom-color: #55606c; }
    .ressrv { border-bottom-color: #454b54; }
    .restrack { background: #2c2c2e; }
    .resmeta, .reslab { color: #8e8e93; }
    .cmpnote { color: #8e8e93; }
  }
  .domstatus { font-size: 12px; margin: 0 2px 8px; }
  .domstatus .ok { color: #1d9e5f; } .domstatus .off { color: #d33a2c; }
  .domcard { background: #fff; border: 1px solid #dde4ea; border-radius: 14px; padding: 14px 16px; margin-top: 14px; }
  .domcard h2 { font-size: 15px; margin-bottom: 8px; color: #3a4656; }
  .domcard small { color: #8a97a5; }
  .domswrow { display: flex; align-items: center; gap: 10px; }
  .domswrow .grow { flex: 1; font-size: 14px; }
  .domswrow .grow small { display: block; margin-top: 3px; }
  .switch { position: relative; width: 51px; height: 31px; flex: none; }
  .switch input { opacity: 0; width: 100%; height: 100%; position: absolute; margin: 0; cursor: pointer; z-index: 2; }
  .switch .track { position: absolute; inset: 0; border-radius: 16px; background: #e5e5ea; transition: background .2s; }
  .switch .knob { position: absolute; top: 2px; left: 2px; width: 27px; height: 27px; border-radius: 50%; background: #fff; box-shadow: 0 2px 6px rgba(0,0,0,.25); transition: left .2s; }
  .switch input:checked ~ .track { background: #30d158; }
  .switch input:checked ~ .knob { left: 22px; }
  .domlead { display: flex; align-items: center; gap: 8px; margin-top: 10px; flex-wrap: wrap; font-size: 14px; }
  .domlead input { width: 76px; }
  .domcard input[type="text"], .domcard input[type="number"] { padding: 8px 10px; border: 1px solid #d5dde5; border-radius: 8px; font-size: 14px; background: #fff; color: #2b3440; }
  .domrow { border-top: 1px dashed #e3eaf0; padding: 10px 0; }
  .domhead { display: flex; align-items: center; gap: 8px; }
  .domhead b { flex: 1; font-size: 15px; word-break: break-all; }
  .domdates { display: flex; align-items: center; gap: 6px; margin-top: 7px; }
  .domdates input { flex: 1; min-width: 0; }
  .dommeta { color: #8a97a5; font-size: 12.5px; margin-top: 6px; line-height: 1.5; }
  .domcard button { padding: 7px 14px; border: 0; border-radius: 8px; background: #2f7de1; color: #fff; font-size: 13.5px; cursor: pointer; margin: 8px 8px 0 0; }
  .domcard button.ghost { background: #fff; color: #2f7de1; border: 1px solid #c9d8e8; }
  .domcard button.danger { background: #d33a2c; }
  .domcard button:disabled { background: #e5e5ea; color: #8a97a5; cursor: default; }
  .domdates .datebtn { flex: 1; min-width: 0; margin: 0; padding: 8px 6px; border: 1px solid #d5dde5; border-radius: 8px; font-size: 13.5px; min-height: 36px; background: #fff; color: #2b3440; text-align: center; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; cursor: pointer; }
  .domdates .datebtn.empty { color: #a7b0ba; }
  .datewrap { display: none; position: fixed; inset: 0; background: rgba(0,0,0,.45); z-index: 130; align-items: flex-end; justify-content: center; }
  .datewrap.show { display: flex; }
  .datesheet { background: #fff; color: #2b3440; width: 100%; max-width: 520px; border-radius: 20px 20px 0 0; padding: 10px 18px calc(16px + env(safe-area-inset-bottom)); box-shadow: 0 -8px 36px rgba(0,0,0,.28); max-height: 92vh; overflow: auto; box-sizing: border-box; }
  .datehandle { width: 42px; height: 5px; border-radius: 999px; background: #c7c7cc; margin: 2px auto 12px; touch-action: none; }
  .datehead { display: flex; align-items: center; justify-content: space-between; gap: 12px; }
  .datehead h3 { margin: 0; font-size: 17px; }
  .datecancel { margin: 0; padding: 6px 2px; background: transparent; border: 0; color: #2563eb; font-size: 15px; cursor: pointer; }
  .datesub { color: #8a97a5; font-size: 12.5px; line-height: 1.55; margin: 6px 0 10px; }
  .datemonthrow { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
  .datemonth { margin: 0; padding: 6px 2px; background: transparent; border: 0; color: inherit; font-size: 20px; font-weight: 700; cursor: pointer; }
  .datemonth:after { content: " \203a"; color: #2563eb; font-weight: 400; }
  .datenav { display: flex; gap: 4px; }
  .datenav button { margin: 0; width: 40px; height: 40px; padding: 0; background: transparent; border: 0; color: #2563eb; font-size: 30px; line-height: 1; cursor: pointer; }
  .datejump { display: none; gap: 10px; margin: 8px 0 4px; }
  .datejump.show { display: flex; }
  .datejump select { flex: 1; padding: 8px; border: 1px solid #d5dde5; border-radius: 8px; font-size: 14px; background: #fff; color: #2b3440; }
  .dateweek, .dategrid { display: grid; grid-template-columns: repeat(7, minmax(0,1fr)); }
  .dateweek span { text-align: center; color: #8a97a5; font-size: 12.5px; padding: 8px 0 4px; }
  .dateday { margin: 2px; padding: 0; height: 44px; background: transparent; border: 0; color: inherit; border-radius: 50%; font-size: 16px; cursor: pointer; }
  .dateday.today { box-shadow: inset 0 0 0 2px #2563eb; color: #2563eb; font-weight: 700; }
  .dateday.sel { background: #2563eb; color: #fff; font-weight: 700; }
  .datefoot { display: flex; align-items: center; justify-content: space-between; gap: 12px; margin-top: 12px; }
  .datefoot button { margin: 0; padding: 7px 14px; border: 1px solid #c9d8e8; border-radius: 8px; background: #fff; color: #2f7de1; font-size: 13.5px; cursor: pointer; }
  .datefoot button:disabled { background: #e9e9ea; color: #a7b0ba; border-color: #e9e9ea; cursor: default; }
  .datefoot small { text-align: right; line-height: 1.5; color: #8a97a5; }
  @media (min-width: 1024px) { .datewrap { align-items: center; padding: 20px; } .datesheet { border-radius: 20px; max-width: 460px; padding: 18px; } .datehandle { display: none; } }
  @media (prefers-color-scheme: dark) {
    .domdates .datebtn, .datesheet { background: #1c1c1e; border-color: #38383a; color: #fff; }
    .domdates .datebtn.empty { color: #8e8e93; }
    .datejump select { background: #2c2c2e; border-color: #38383a; color: #fff; }
    .datefoot button { background: #2c2c2e; }
    .datefoot button:disabled { background: #2c2c2e; }
  }
  .modalwrap { display: none; position: fixed; inset: 0; background: rgba(0,0,0,.4); z-index: 50; align-items: center; justify-content: center; padding: 20px; }
  .modalwrap.show { display: flex; }
  .modal { background: #fff; border-radius: 14px; padding: 18px; max-width: 380px; width: 100%; }
  .modal h3 { font-size: 16px; margin-bottom: 8px; }
  .modal p { font-size: 14px; color: #54687c; line-height: 1.6; }
  .mbtns { display: flex; gap: 10px; margin-top: 14px; }
  .mbtns button { flex: 1; padding: 10px; border-radius: 9px; border: 0; font-size: 14px; cursor: pointer; background: #2f7de1; color: #fff; }
  .mbtns button.ghost { background: #eef1f4; color: #2b3440; }
  .mbtns button.danger { background: #d33a2c; }
  .grouplabels { display: flex; gap: 10px; flex-wrap: wrap; }
  .grouplabels > div { flex: 1 1 160px; min-width: 0; }
  .grouplabels label { display: block; font-size: 12.5px; color: #8a97a5; margin-bottom: 4px; }
  .grouplabels input { width: 100%; box-sizing: border-box; }
  .cgtitle { font-size: 13px; font-weight: 700; color: #2563eb; margin: 16px 0 2px; }
  .cgrow { display: flex; align-items: center; gap: 8px; padding: 8px 0; border-top: 1px dashed #edf1f4; }
  .cgrow input { flex: 1; min-width: 0; }
  .cgrow button { margin: 0; padding: 8px 12px; font-size: 13.5px; white-space: nowrap; }
  .backupmsg { font-size: 13px; color: #1d9e5f; margin-top: 8px; min-height: 16px; line-height: 1.5; }
  .backupmsg.err { color: #d33a2c; }
  .domcard textarea.backuptext { width: 100%; box-sizing: border-box; padding: 8px 10px; border: 1px solid #d5dde5; border-radius: 8px; font-size: 13px; background: #fff; color: #2b3440; margin-top: 8px; resize: vertical; }
  @media (prefers-color-scheme: dark) { .domcard textarea.backuptext { background: #2c2c2e; border-color: #444; color: #f2f2f7; } }
  .domcard button.addgroup { display: block; width: 100%; margin: 12px 0 0; padding: 13px; background: transparent; color: #2563eb; border: 1.5px dashed #b9cfe8; border-radius: 12px; font-size: 15px; font-weight: 600; }
  .groupmsg { font-size: 13px; color: #1d9e5f; margin-top: 8px; min-height: 16px; }
  .groupmsg.err { color: #d33a2c; }
  .groupsearch { display: flex; align-items: center; gap: 7px; background: #e9e9ee; border-radius: 999px; padding: 8px 14px; margin: 10px 0; color: #8a97a5; }
  .groupsearch input { flex: 1; border: 0; background: transparent; padding: 0; font-size: 15px; outline: none; min-width: 0; color: inherit; }
  .grouprow { display: flex; align-items: center; gap: 10px; width: 100%; margin: 0; padding: 13px 2px; background: transparent; color: inherit; border: 0; border-bottom: 1px solid #e5e5ea; border-radius: 0; font-size: 15px; text-align: left; cursor: pointer; font-family: inherit; }
  .grouprow .gname { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .grouprow .gcheck { color: #2563eb; font-weight: 800; font-size: 17px; width: 22px; text-align: center; flex: none; }
  .groupdone { width: 100%; margin: 14px 0 0; padding: 13px; border: 0; background: #2f7de1; color: #fff; font-size: 15px; font-weight: 700; border-radius: 12px; cursor: pointer; }
  .groupnamefield label { display: block; font-size: 12.5px; color: #8a97a5; margin-bottom: 4px; }
  .groupnamefield input { width: 100%; box-sizing: border-box; padding: 8px 10px; border: 1px solid #d5dde5; border-radius: 8px; font-size: 14px; background: #fff; color: #2b3440; }
  @media (prefers-color-scheme: dark) {
    .cgrow { border-top-color: #38383a; }
    .domcard button.addgroup { border-color: #3a4a63; }
    .groupsearch { background: #2c2c2e; }
    .grouprow { border-bottom-color: #38383a; }
    .groupnamefield input { background: #2c2c2e; border-color: #444; color: #f2f2f7; }
  }
  @media (prefers-color-scheme: dark) {
    .domcard, .modal { background: #1c1c1e; border-color: #333; }
    .domcard h2, .domhead b, .modal h3 { color: #f2f2f7; }
    .domcard input[type="text"], .domcard input[type="number"] { background: #2c2c2e; border-color: #444; color: #f2f2f7; }
    .domcard button.ghost { background: #2c2c2e; }
  }

  /* 全部对比：选择服务器（苹果风底部弹出勾选菜单） */
  .cmpselbtn { margin-left: auto; flex: none; font-size: 13px; font-weight: 600; color: #fff; background: #007aff; border: 0; border-radius: 999px; padding: 6px 14px; cursor: pointer; white-space: nowrap; }
  @media (min-width: 521px) { .topbar .cmpselbtn { order: 3; } }
  .sheetwrap { display: none; position: fixed; inset: 0; z-index: 60; }
  .sheetwrap.show { display: block; }
  .sheetmask { position: absolute; inset: 0; background: rgba(0,0,0,.35); opacity: 0; transition: opacity .3s; }
  .sheetwrap.show .sheetmask { opacity: 1; }
  .sheet { position: absolute; left: 0; right: 0; bottom: 0; max-width: 560px; margin: 0 auto; background: #f2f2f7; border-radius: 20px 20px 0 0; padding: 8px 16px calc(16px + env(safe-area-inset-bottom)); box-shadow: 0 -8px 32px rgba(0,0,0,.22); transform: translateY(105%); transition: transform .34s cubic-bezier(.32,.72,.35,1); }
  .sheetwrap.show .sheet { transform: translateY(0); }
  .sheethandle { width: 38px; height: 5px; border-radius: 3px; background: #c7c7cc; margin: 2px auto 10px; }
  .sheethead { display: flex; align-items: center; justify-content: space-between; margin-bottom: 10px; touch-action: none; }
  .sheettitle { font-size: 17px; font-weight: 700; color: #1f2937; }
  .sheettools { display: flex; gap: 16px; }
  .sheettools button { border: 0; background: none; color: #007aff; font-size: 14px; padding: 4px 0; cursor: pointer; }
  .sheetsearch { display: flex; align-items: center; gap: 7px; background: #e3e3e8; border-radius: 999px; padding: 8px 14px; margin-bottom: 12px; color: #8e8e93; }
  .sheetsearch input { flex: 1; min-width: 0; border: 0; background: transparent; outline: none; font-size: 15px; color: #1f2937; padding: 0; }
  .sheetsearch input::placeholder { color: #8e8e93; }
  .sheetlist { max-height: 46vh; overflow-y: auto; -webkit-overflow-scrolling: touch; background: #fff; border-radius: 14px; }
  .sheetrow { display: flex; align-items: center; gap: 11px; width: 100%; text-align: left; border: 0; border-bottom: 1px solid #e5e5ea; background: none; padding: 13px 14px; cursor: pointer; font: inherit; }
  .sheetrow:last-child { border-bottom: 0; }
  .sheetrow .nm { flex: 1; min-width: 0; }
  .sheetrow .sn { display: block; font-size: 15px; font-weight: 600; color: #1f2937; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .sheetrow .sr { display: block; font-size: 12.5px; color: #8e8e93; margin-top: 1px; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .sheetcheck { flex: none; width: 24px; text-align: center; font-size: 19px; font-weight: 700; color: #007aff; visibility: hidden; }
  .sheetrow.on .sheetcheck { visibility: visible; }
  .sheetempty { text-align: center; color: #8e8e93; font-size: 13.5px; padding: 26px 0; }
  .sheethint { text-align: center; color: #8e8e93; font-size: 12.5px; min-height: 18px; margin-top: 9px; }
  .sheetdone { width: 100%; border: 0; border-radius: 14px; background: #007aff; color: #fff; font-size: 16px; font-weight: 600; padding: 14px; margin-top: 6px; cursor: pointer; }
  .sheetdone:disabled { background: #c7c7cc; cursor: default; }
  @media (prefers-color-scheme: dark) {
    .sheet { background: #1c1c1e; }
    .sheethandle { background: #48484a; }
    .sheettitle { color: #fff; }
    .sheetsearch { background: #2c2c2e; }
    .sheetsearch input { color: #fff; }
    .sheetlist { background: #2c2c2e; }
    .sheetrow { border-bottom-color: #38383a; }
    .sheetrow .sn { color: #fff; }
    .sheetdone:disabled { background: #48484a; color: #8e8e93; }
  }
  /* 补货提醒：首页按钮 + 底部弹出层（复用 .sheet/.sheetwrap/.evswitch） */
  .restockbtn { float: right; margin-right: 6px; font-size: 13px; color: #3a7cc0; background: #fff; border: 1px solid #c9d8e6; border-radius: 999px; padding: 4px 14px; cursor: pointer; white-space: nowrap; }
  .restockbtn.unseen { background: #30d158; border-color: #30d158; color: #fff; font-weight: 700; }
  @media (max-width: 520px) {
    /* 手机：补货提醒在排序/齿轮上方独立一行靠右，域名行/标题行不动 */
    #viewHome > h1 { position: relative; overflow: visible; margin-top: 44px; }
    h1 .restockbtn { position: absolute; right: 0; top: -48px; float: none; margin: 0; padding: 4px 12px; }
  }
  @media (max-width: 400px) { h1 .restockbtn { font-size: 12.5px; padding: 4px 10px; } }
  .rrow.plan { cursor: pointer; }
  @media (max-width: 520px) { html, body { overscroll-behavior-y: none; } }
  #ptr { position: fixed; left: 50%; top: 6px; transform: translate(-50%,-56px); z-index: 200; display: flex; align-items: center; gap: 7px; background: rgba(255,255,255,.94); border: 1px solid #d7e0ea; color: #3a7cc0; font-size: 13px; border-radius: 999px; padding: 6px 14px; box-shadow: 0 4px 16px rgba(20,40,70,.14); pointer-events: none; transition: transform .18s ease; }
  #ptr .spin { width: 14px; height: 14px; border-radius: 50%; border: 2px solid #c9d8e6; border-top-color: #0a84ff; display: none; }
  #ptr.busy .spin { display: block; animation: ptrspin .7s linear infinite; }
  @keyframes ptrspin { to { transform: rotate(360deg); } }
  @media (prefers-color-scheme: dark) { #ptr { background: rgba(44,44,46,.94); border-color: #48484a; color: #5ac8fa; } #ptr .spin { border-color: #48484a; border-top-color: #5ac8fa; } }
  .rnew { display: inline-block; white-space: nowrap; margin-top: 5px; border: 0; border-radius: 999px; background: #30d158; color: #fff; font-size: 12px; font-weight: 700; padding: 3px 10px; cursor: pointer; }
  .rrow.plan .grow { flex: 1 1 0; min-width: 0; }
  .rerr { display: block; font-size: 11px; color: #d98a1f; margin-top: 2px; white-space: normal; word-break: break-word; line-height: 1.45; }
  .rfix { display: inline-block; margin-top: 4px; border: 1px solid #e8b26a; background: #fdf3e3; color: #b96f12; border-radius: 999px; font-size: 12px; font-weight: 700; padding: 3px 14px; cursor: pointer; }
  .rfix:disabled { opacity: .55; cursor: default; }
  @media (min-width: 521px) { .sheet.rsheet { max-width: 720px; } }
  .rstcol { display: block; text-align: right; flex: none; width: 230px; }
  .rsheet { max-height: 88vh; max-width: 100vw; overflow-y: auto; overflow-x: hidden; -webkit-overflow-scrolling: touch; }
  @media (max-width: 520px) { .rsheet .rform input, .rsheet .rform select, .rsheet .rform textarea, .sheet .sheetsearch input { font-size: 16px; } }
  .rsub { font-size: 12.5px; color: #8a97a5; margin: -4px 0 12px; line-height: 1.5; }
  .rcard { background: #fff; border-radius: 14px; padding: 4px 14px; margin-bottom: 12px; }
  .rrow { display: flex; align-items: center; gap: 10px; padding: 11px 0; border-bottom: 1px solid #e5e5ea; }
  .rrow:last-child { border-bottom: 0; }
  .rrow .grow { flex: 1; min-width: 0; }
  .rname { font-size: 14.5px; font-weight: 600; color: #1f2937; }
  .rmeta { font-size: 12px; color: #8a97a5; margin-top: 2px; line-height: 1.45; word-break: break-all; }
  .rstatus { font-size: 12px; font-weight: 700; white-space: nowrap; }
  .rstatus.out { color: #8a97a5; } .rstatus.in { color: #1d9e5f; } .rstatus.unknown { color: #d98a1f; }
  .rdel { border: 0; background: none; color: #ff453a; font-size: 12.5px; padding: 4px 2px; cursor: pointer; white-space: nowrap; }
  .redit { border: 0; background: none; color: #0a84ff; font-size: 12.5px; padding: 4px 2px; cursor: pointer; white-space: nowrap; }
  .ropen { color: #0a84ff; font-size: 12.5px; padding: 4px 2px; cursor: pointer; white-space: nowrap; text-decoration: none; }
  .racts { display: flex; align-items: center; gap: 10px; flex: none; }
  .ract1, .ract2, .ract3 { display: contents; }
  @media (max-width: 520px) {
    .rrow.plan { align-items: flex-start; }
    .rrow.plan .grow { flex: 1 1 0; min-width: 0; }
    .rrow.plan .rname { white-space: normal; word-break: break-word; }
    .rrow.plan .rmeta { word-break: break-word; }
    .racts { flex-direction: column; align-items: flex-end; gap: 7px; }
    .rstcol { width: 165px; }
    .ract1, .ract2 { display: block; }
    .ract3 { display: flex; align-items: center; gap: 10px; }
    
  }
  .rstep { display: flex; align-items: center; gap: 10px; }
  .rstep button { width: 34px; height: 34px; border-radius: 50%; border: 1px solid #d8dee6; background: #f2f5f8; color: #2563eb; font-size: 18px; cursor: pointer; line-height: 1; }
  .rstep b { min-width: 74px; text-align: center; font-size: 14.5px; color: #1f2937; }
  .rcheck { border: 0; border-radius: 999px; background: #007aff; color: #fff; font-size: 14.5px; font-weight: 600; padding: 9px 20px; cursor: pointer; font-family: inherit; flex: none; }
  .rcheck:disabled { background: #b9c6d4; cursor: default; }
  .radd { width: 100%; border: 0; border-radius: 14px; background: #007aff; color: #fff; font-size: 15.5px; font-weight: 600; padding: 13px; cursor: pointer; }
  .rtimes { font-size: 12px; color: #8a97a5; text-align: center; margin: 10px 0 2px; }
  .rcoupon { display: inline-block; margin-top: 6px; background: rgba(48,209,88,.14); border: 1px dashed rgba(36,138,61,.6); color: #248a3d; border-radius: 999px; padding: 5px 12px; font-size: 13px; cursor: pointer; font-family: inherit; text-align: left; }
  .rform label { display: block; font-size: 13px; font-weight: 600; color: #3a4656; margin: 13px 0 6px; }
  .rform label .auto { font-size: 11px; color: #007aff; background: #eaf2fb; border-radius: 99px; padding: 2px 7px; margin-left: 6px; font-weight: 600; }
  .rform input, .rform select, .rform textarea { width: 100%; box-sizing: border-box; border: 1px solid #d8dee6; background: #fff; border-radius: 11px; padding: 11px 12px; font-size: 14.5px; color: #1f2937; outline: none; }
  .rform .half { display: flex; gap: 10px; } .rform .half > div { flex: 1; min-width: 0; }
  .rmsg { font-size: 14px; font-weight: 600; color: #9a5b00; background: #fff3d6; border: 1px solid #f0c36d; border-radius: 10px; padding: 10px 12px; margin-top: 10px; line-height: 1.5; }
  .rmsg.ok { color: #137333; background: #e6f4ea; border-color: #7fc98f; }
  .rmsg:empty { display: none; }
  .rform input.rbad, .rform textarea.rbad { border-color: #ff3b30; box-shadow: 0 0 0 2px rgba(255,59,48,.25); }
  .rbtnrow { display: flex; gap: 10px; margin-top: 14px; }
  .rbtnrow button { flex: 1; border: 0; border-radius: 12px; padding: 12px; font-size: 15px; font-weight: 700; cursor: pointer; }
  .rbtnrow .grey { background: #e9edf2; color: #3a4656; }
  .rbtnrow .blue { background: #007aff; color: #fff; }
  .rbtnrow button:disabled { opacity: .55; cursor: default; }
  @media (prefers-color-scheme: dark) {
    .restockbtn { color: #5ac8fa; background: #1c1c1e; border-color: #38383a; }
    .restockbtn.unseen { background: #30d158; border-color: #30d158; color: #fff; }
    .rcard { background: #2c2c2e; } .rrow { border-bottom-color: #38383a; }
    .rname, .rstep b { color: #fff; }
    .rstep button { background: #3a3a3c; border-color: #48484a; color: #5ac8fa; }
    .rform label { color: #e5e5ea; }
    .rform input, .rform select, .rform textarea { background: #2c2c2e; border-color: #48484a; color: #fff; }
    .rbtnrow .grey { background: #3a3a3c; color: #e5e5ea; } .rcoupon { color: #4ade80; border-color: rgba(74,222,128,.55); }
  }
</style>
</head>
<body>
<div id="viewHome" class="view on">
<div id="ptr"><span class="spin"></span><span id="ptrTxt">下拉刷新</span></div>
<div class="domstatus" id="domainStatus"></div>
<h1><button class="sortbtn" id="sortBtn" type="button">排序</button><button class="restockbtn" id="restockBtn" type="button">🔔 补货提醒</button><button class="cmpbtn" id="cmpBtn" type="button">全部对比</button>__SITE_TITLE__<small id="clock"></small></h1>
<div class="pairbar" id="pairbar"></div>
<div class="sortbar" id="sortbar"><span>长按拖动卡片调整顺序，松手自动保存，单点任意卡片退出</span><button class="sortexit" id="sortExit" type="button">退出排序</button></div>
<div class="summary" id="summary"></div>
<div class="grid" id="grid"></div>
<div class="events" id="eventsCard"><div class="eventshead"><h2>最近事件</h2><span class="evswlab">显示日志</span><label class="evswitch" aria-label="显示日志"><input type="checkbox" id="eventsToggle" checked onchange="setEventsVisible(this.checked)"><span class="track"></span><span class="knob"></span></label></div><div id="events"><div class="ev">暂无事件</div></div></div>
<div class="domcard" id="domain_card"><h2>域名到期提醒</h2>
<div class="domswrow"><span class="grow">域名到期提醒<small>没有挂任何 VPS 也会提醒；Telegram 和方糖同时发，各连发 3 天</small></span><span id="st_domain_on">开启</span><label class="switch"><input type="checkbox" id="domain_on" checked onchange="toggleDomainReminders(this)"><span class="track"></span><span class="knob"></span></label></div>
<div class="domlead"><span>提前</span><input id="domain_lead" type="number" min="1" max="12" step="1" value="2"><span>个月提醒</span><button class="ghost" style="margin:0" onclick="saveDomainLead()">保存</button><small>默认 2 个月，所有域名共用</small></div>
<div id="domain_list"></div>
<div class="domrow"><b style="font-size:14px">手动添加域名</b>
<div style="margin-top:7px"><input id="nd_domain" type="text" placeholder="域名 example.com" autocapitalize="none" style="width:100%"></div>
<div class="domdates"><input type="hidden" id="nd_start" value=""><button type="button" class="datebtn empty" data-date-for="nd_start" data-date-title="开始时间" aria-label="开始时间" onclick="openDatePicker(this)">未设置</button><span>～</span><input type="hidden" id="nd_expiry" value=""><button type="button" class="datebtn empty" data-date-for="nd_expiry" data-date-title="到期时间" aria-label="到期时间" onclick="openDatePicker(this)">未设置</button></div>
<button onclick="addDomain()">＋ 添加域名</button></div>
<small>系统按开始～到期自动算有效期年限，每周期到期前提前所填月数开始提醒（北京时间上午 9 点后发）；没点「今年已激活」时，1 个月、7 天、到期当天再各提醒一轮。Telegram 和方糖同时发、没有先后顺序，每轮每通道连发 3 个成功天数，没发成功不算、第二天继续；方糖当天免费额度用完就顺延到第二天，直到成功连发满 3 天。</small></div>
<div class="modalwrap" id="domain_modal"><div class="modal"><h3 id="dm_title"></h3><p id="dm_text"></p>
<div class="mbtns"><button class="ghost" onclick="closeDomainModal(false)">取消</button><button id="dm_ok" onclick="closeDomainModal(true)"></button></div></div></div>
<div class="domcard" id="group_card"><h2>首页分组</h2>
<div class="grouplabels">
<div id="s_gl_oracle_wrap" style="display:none"><label>首页分组名 · 甲骨文组</label><input id="s_gl_oracle" type="text" maxlength="32" placeholder="甲骨文 Oracle"></div>
<div id="s_gl_aws_wrap" style="display:none"><label>首页分组名 · AWS 组</label><input id="s_gl_aws" type="text" maxlength="32" placeholder="AWS"></div>
<div><label>首页分组名 · 普通组</label><input id="s_gl_vps" type="text" maxlength="32" placeholder="普通 VPS"></div>
</div>
<button onclick="saveGroupLabels()">保存分组名</button>
<div class="cgtitle">自定义分组</div><div id="custom_groups"></div>
<button type="button" class="addgroup" onclick="openGroupSheet(-1)">＋ 新增分组</button>
<div class="groupmsg" id="group_msg"></div>
<small>首页点「按种类」时按分组名显示（甲骨文 / AWS 分组名只在有对应服务器时出现，其他服务器自动归普通组），清空保存恢复默认名。自定义分组里的服务器不再进上面三组，删组后自动回原分组；每组内部可长按拖动排序。旧版没有网页设置页，分组在这里改，分组和组内顺序存面板服务端，电脑手机一致。</small></div>
<div class="domcard" id="backup_card"><h2>备份导出 / 导入</h2>
<button type="button" class="ghost" onclick="exportBackup()">导出备份 JSON</button>
<div style="margin-top:10px"><small>导入（选取备份 JSON 文件，或粘贴备份 JSON / 旧面板 config.json 内容；导入会覆盖服务器与全部设置，现有登录账号不变）</small></div>
<input id="import_file" type="file" accept=".json,application/json" style="display:none" onchange="importBackupFile(this)">
<button type="button" class="ghost" onclick="document.getElementById('import_file').click()">选取文件导入</button>
<textarea id="import_text" class="backuptext" rows="4" placeholder="或把 JSON 内容粘贴到这里"></textarea>
<button type="button" onclick="importBackup()">粘贴导入</button>
<div class="backupmsg" id="backup_msg"></div>
<small>备份含全部设置（补货提醒、分组、域名提醒、通知、服务器字段、浏览器偏好）和历史数据；含服务器 Token 和推送密钥，别发给别人。旧版没有网页设置页，备份在这里。</small></div>
<div class="version-footer" style="text-align:center;color:#8a97a5;font-size:12px;padding:18px 0 6px">Vps Panel __VERSION__</div>
</div>
<div id="viewDetail" class="view"></div>
<div id="viewCompare" class="view"></div>
<div class="datewrap" id="group_wrap" onclick="if(event.target===this)closeGroupSheet()"><div class="datesheet" role="dialog" aria-modal="true" aria-labelledby="group_title">
<div class="datehandle"></div>
<div class="datehead"><h3 id="group_title">新增分组</h3><button type="button" class="datecancel" onclick="closeGroupSheet()">取消</button></div>
<div class="datesub">勾选哪几台服务器放进这一组；已在别的自定义组里的，勾选后会移到这一组。</div>
<div class="groupnamefield"><label>分组名</label><input id="group_name" maxlength="32" placeholder="如：主力机"></div>
<div class="groupsearch"><span>⌕</span><input id="group_search" placeholder="搜索服务器" oninput="renderGroupRows()"></div>
<div id="group_rows"></div>
<button type="button" class="groupdone" id="group_done" onclick="confirmGroupSheet()">创建分组（0 台）</button>
</div></div>
<div class="datewrap" id="date_wrap" onclick="if(event.target===this)closeDatePicker()"><div class="datesheet" id="date_sheet" role="dialog" aria-modal="true" aria-labelledby="date_title">
<div class="datehandle" id="date_handle"></div>
<div class="datehead"><h3 id="date_title">选择日期</h3><button type="button" class="datecancel" onclick="closeDatePicker()">取消</button></div>
<div class="datesub">点具体某一天才填入；点空白处、下滑或取消，都不填。</div>
<div class="datemonthrow"><button type="button" class="datemonth" id="date_month" onclick="toggleDateJump()" aria-label="快速跳到年和月"></button><span class="datenav"><button type="button" onclick="moveDateMonth(-1)" aria-label="上个月">‹</button><button type="button" onclick="moveDateMonth(1)" aria-label="下个月">›</button></span></div>
<div class="datejump" id="date_jump"><select id="date_year" aria-label="年" onchange="jumpDate()"></select><select id="date_month_sel" aria-label="月" onchange="jumpDate()"><option value="0">1月</option><option value="1">2月</option><option value="2">3月</option><option value="3">4月</option><option value="4">5月</option><option value="5">6月</option><option value="6">7月</option><option value="7">8月</option><option value="8">9月</option><option value="9">10月</option><option value="10">11月</option><option value="11">12月</option></select></div>
<div class="dateweek"><span>一</span><span>二</span><span>三</span><span>四</span><span>五</span><span>六</span><span>日</span></div>
<div class="dategrid" id="date_grid"></div>
<div class="datefoot"><button type="button" id="date_clear" onclick="clearDatePick()">清空</button><small id="date_hint"></small></div>
</div></div>
<div id="cmpSheetWrap" class="sheetwrap" aria-hidden="true">
<div class="sheetmask" onclick="closeCmpSheet()"></div>
<div class="sheet" id="cmpSheet" role="dialog" aria-label="选择要对比的服务器">
<div class="sheethandle"></div>
<div class="sheethead" id="cmpSheetHead"><span class="sheettitle">选择服务器</span><span class="sheettools"><button type="button" onclick="cmpSheetAll()">全选</button><button type="button" onclick="cmpSheetClear()">清空</button></span></div>
<div class="sheetsearch"><svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><circle cx="11" cy="11" r="7"></circle><path d="m20 20-3.8-3.8"></path></svg><input id="cmpSheetSearch" type="search" placeholder="搜索服务器或地区" oninput="cmpSheetSearch(this.value)"></div>
<div class="sheetlist" id="cmpSheetList"></div>
<div class="sheethint" id="cmpSheetHint"></div>
<button type="button" class="sheetdone" id="cmpSheetDone" onclick="applyCmpSheet()">完成</button>
</div>
</div>
<div class="sheetwrap" id="restockWrap" aria-hidden="true">
<div class="sheetmask" onclick="closeRestock()"></div>
<div class="sheet rsheet" id="restockSheet" role="dialog" aria-label="补货提醒">
<div class="sheethandle"></div>
<div class="sheethead"><span class="sheettitle">补货提醒</span><span class="sheettools"><button type="button" onclick="closeRestock()">关闭</button></span></div>
<div id="restockBody"><div class="rsub">加载中…</div></div>
</div>
</div>

<script>
function fmtBytes(n, dec) {
  if (n === null || n === undefined) return "-";
  const u = ["B", "KB", "MB", "GB", "TB"];
  let i = 0; n = Number(n);
  while (n >= 1000 && i < u.length - 1) { n /= 1000; i++; }
  return n.toFixed(dec === undefined ? (i === 0 ? 0 : 2) : dec) + " " + u[i];
}
function fmtTraffic(n, dec) {
  /* 流量后台按 GiB（1024 进制）统计，和商家口径一致；显示仍写 GB/TB。
     内存仍用上面的 fmtBytes；磁盘已用/总量也用这个 1024 进制显示，标签仍写 GB。 */
  if (n === null || n === undefined) return "-";
  const u = ["B", "KB", "MB", "GB", "TB"];
  let i = 0; n = Number(n);
  while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; }
  return n.toFixed(dec === undefined ? (i === 0 ? 0 : 2) : dec) + " " + u[i];
}
function fmtSpeed(n) {
  const u = ["B/s", "KB/s", "MB/s", "GB/s"];
  let i = 0; n = Number(n || 0);
  while (n >= 1000 && i < u.length - 1) { n /= 1000; i++; }
  return (i === 0 ? Math.round(n) : n.toFixed(1)) + " " + u[i];
}
function fmtSpeedShort(n) {
  /* 排名表专用紧凑速率：147KB/s / 1.3MB/s，窄屏不溢出；图和图例仍用 fmtSpeed */
  const u = ["B/s", "KB/s", "MB/s", "GB/s"];
  let i = 0; n = Number(n || 0);
  while (n >= 1000 && i < u.length - 1) { n /= 1000; i++; }
  return ((i === 0 || n >= 100) ? Math.round(n) : n.toFixed(1)) + u[i];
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
function throttleBar(s) {
  var t = s.throttle || { mode: "none" };
  var applied = s.throttle_applied || "";
  if (applied === "held") return '<div class="throttlebar held"><span class="pill2">已手动解除</span><span class="info">已在服务器本地手动解除，本周期内不再执行</span></div>';
  if (t.mode === "limit") return '<div class="throttlebar limit"><span class="pill2">限速中</span><span class="info">' + t.limit_mbps + ' Mbps · 已达 ' + t.pct + '%（触发线 ' + t.limit_pct + '%）</span><button class="unthrottle" onclick="unthrottle(\'' + s.id + '\')">解除限速</button></div>';
  if (t.mode === "cutoff") return '<div class="throttlebar cutoff"><span class="pill2">保底断流</span><span class="info">仅 SSH 1 Mbps + 面板在线 · 已达 ' + t.pct + '%（断流线 ' + t.cutoff_pct + '%）</span><button class="unthrottle" onclick="unthrottle(\'' + s.id + '\')">解除断流</button></div>';
  return "";
}
function unthrottle(id) {
  fetch("/api/unthrottle", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ server_id: id }) }).then(function () { tick(); }).catch(function () {});
}
function esc(s) {
  return String(s === null || s === undefined ? "" : s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;").replace(/'/g, "&#39;");
}
function osIcon(os) {
    var o = String(os || "").toLowerCase();
    var st = 'width="16" height="16" viewBox="0 0 24 24" style="vertical-align:-2px;margin-right:4px"';
    if (o.indexOf("ubuntu") >= 0) return '<svg ' + st + '><circle cx="12" cy="12" r="11" fill="#e95420"/><circle cx="12" cy="12" r="5" fill="none" stroke="#fff" stroke-width="1.7"/><circle cx="16.9" cy="7.1" r="1.25" fill="#fff"/><circle cx="5.2" cy="12" r="1.25" fill="#fff"/><circle cx="15.4" cy="17.9" r="1.25" fill="#fff"/></svg>';
    if (o.indexOf("debian") >= 0) return '<svg ' + st + '><path fill="#d70a53" d="M12.9 1.6c4.9.8 8.4 4.6 8.9 9.5.4 4.4-1.9 8.3-5.7 10.2-3.5 1.8-7.7 1.2-10.6-1.4C2.6 17.4 1.4 13.5 2.5 9.8c.6-2 1.9-3.7 3.7-4.8-.9 1.5-1.2 3.3-.8 5 .5 2.2 2 4 4.1 4.9 2 .8 4.3.5 6-.8 1.8-1.4 2.6-3.7 2.1-5.9C16.9 5.4 15.2 3.2 12.9 1.6z"/></svg>';
    if (o.indexOf("centos") >= 0) return '<svg ' + st + '><path fill="#932279" d="M12 2l3.2 5.6L12 12 8.8 7.6z"/><path fill="#e8a33d" d="M22 12l-5.6 3.2L12 12l4.4-3.2z"/><path fill="#4c8c2b" d="M12 22l-3.2-5.6L12 12l3.2 4.4z"/><path fill="#2a6db0" d="M2 12l5.6-3.2L12 12l-4.4 3.2z"/></svg>';
    if (o.indexOf("alpine") >= 0) return '<svg ' + st + '><path fill="#0d597f" d="M2 19L9.5 6l4 6.5L16 9l6 10z"/><path fill="#fff" d="M9.5 6L7 10.5l2.5-1 2.4 1z"/></svg>';
    if (o.indexOf("rocky") >= 0) return '<svg ' + st + '><circle cx="12" cy="12" r="9.5" fill="#10b981"/><path fill="#fff" d="M5 16l4.5-6 3 3.6L15 10l4 6z"/></svg>';
    if (o.indexOf("alma") >= 0) return '<svg ' + st + '><circle cx="12" cy="12" r="9.5" fill="none" stroke="#0f4266" stroke-width="2.4"/><path fill="#e11d48" d="M12 5l5 12h-3.4l-1.6-4-1.6 4H7z"/></svg>';
    if (o.indexOf("fedora") >= 0) return '<svg ' + st + '><circle cx="12" cy="12" r="9.5" fill="#3c6eb4"/><path fill="#fff" d="M15.5 5.5c-2.6 0-4 1.7-4 4.2v1.6H9v3h2.5v6.2h3.4v-6.2h2.6l.5-3h-3.1V9.9c0-.8.4-1.2 1.3-1.2h1.7V5.6z"/></svg>';
    if (o.indexOf("arch") >= 0) return '<svg ' + st + '><path fill="#1793d1" d="M12 2l7 18-3.4-1.6L12 10l-3.6 8.4L5 20z"/></svg>';
    if (o.indexOf("windows") >= 0) return '<svg ' + st + '><path fill="#00adef" d="M3 5.5l8-1.1v7H3zM13 4.1L21 3v8.4h-8zM3 13h8v7l-8-1.1zM13 13h8v8.4l-8-1.1z"/></svg>';
    if (o.indexOf("oracle") >= 0 || o.indexOf("red hat") >= 0 || o.indexOf("rhel") >= 0) return '<svg ' + st + '><circle cx="12" cy="12" r="9.5" fill="none" stroke="#c74634" stroke-width="2.6"/></svg>';
    return '<svg ' + st + '><rect x="5" y="4" width="14" height="11" rx="1.5" fill="#333e4d"/><rect x="6.8" y="5.8" width="10.4" height="7.4" fill="#a8c8e8"/><rect x="3" y="16.5" width="18" height="2.6" rx="1.3" fill="#7a8794"/></svg>';
  }
/* 首页显示方式：手动顺序（默认，长按拖动的顺序）/ 按种类分组（同步 CF 版
   v20261229.9-.12）。选择记在本机浏览器；分组名和自定义分组在首页最下面
   「首页分组」卡里改，服务端随 /api/state 下发。 */
var homeViewMode = "manual";
try { if (localStorage.getItem("home_view_mode") === "kind") homeViewMode = "kind"; } catch (e) {}
var groupLabels = { oracle: "甲骨文 Oracle", aws: "AWS", vps: "普通 VPS" };
var homeGroups = { custom: [], orders: {} };
function serverKind(s) {
  if (s.server_type === "oracle") return "oracle";
  var t = ((s.provider || "") + " " + (s.name || "") + " " + (s.display_name || "") + " " + (s.id || "")).toLowerCase();
  if (/(^|[^a-z])aws([^a-z]|$)|amazon|亚马逊/.test(t)) return "aws";
  return "vps";
}
function groupKeyOf(s) {
  var custom = homeGroups.custom || [];
  for (var i = 0; i < custom.length; i++)
    if ((custom[i].members || []).indexOf(s.id) >= 0) return custom[i].id;
  return serverKind(s);
}
function orderInGroup(list, key) {
  var ord = (homeGroups.orders || {})[key] || [];
  var rank = {};
  ord.forEach(function (id, i) { rank[id] = i; });
  return list.slice().sort(function (a, b) {
    var ra = rank[a.id] === undefined ? 1e9 : rank[a.id];
    var rb = rank[b.id] === undefined ? 1e9 : rank[b.id];
    return ra - rb;
  });
}
var lastRenderArgs = null;
function setHomeViewMode(m) {
  homeViewMode = m === "kind" ? "kind" : "manual";
  try { localStorage.setItem("home_view_mode", homeViewMode); } catch (e) {}
  if (typeof editMode !== "undefined" && editMode) setEdit(false);
  if (lastRenderArgs) render(lastRenderArgs[0], lastRenderArgs[1], lastRenderArgs[2]);
}
function orderedCarrierPings(pings) {
  var order = { "电信": 0, "联通": 1, "移动": 2 };
  return (pings || []).map(function (p, i) { return [p, i]; }).sort(function (a, b) {
    var ra = order[a[0].label] === undefined ? 3 : order[a[0].label];
    var rb = order[b[0].label] === undefined ? 3 : order[b[0].label];
    return ra - rb || a[1] - b[1];
  }).map(function (x) { return x[0]; });
}
function ipBadgeHtml(s) {
  var ip4 = s.ip4 || "", ip6 = s.ip6 || "";
  if (!ip4 && !ip6 && s.ip) { if (String(s.ip).indexOf(":") >= 0) ip6 = s.ip; else ip4 = s.ip; }
  var ip = ip4 || ip6;
  if (!ip) return "";
  var badge = ip4 && ip6 ? '<span class="ipbadge dual" title="IPv4 ' + esc(ip4) + ' · IPv6 ' + esc(ip6) + '">双栈</span>'
    : ip6 ? '<span class="ipbadge v6">IPv6</span>' : '<span class="ipbadge v4">IPv4</span>';
  return '<span class="netip">IP <b>' + esc(ip) + '</b> ' + badge + '</span>';
}
function countCapHtml(total, online) {
  var off = total - online;
  return '<span class="countcap' + (off > 0 ? " hasoff" : "") + '">共 <b>' + total + ' 台</b> · ' +
    '<i class="cdot on"></i><em class="con">在线 ' + online + ' 台</em>' +
    (off > 0 ? ' · <i class="cdot off"></i><em class="coff">离线 ' + off + ' 台</em>' : "") + '</span>';
}
var monitorPaused = false;
function render(servers, labels, groups) {
  lastServers = servers;
  lastRenderArgs = [servers, labels, groups];
  if (groups && typeof groups === "object") homeGroups = { custom: Array.isArray(groups.custom) ? groups.custom : [], orders: groups.orders || {} };
  if (labels && typeof labels === "object") { for (var gk in groupLabels) { if (labels[gk]) groupLabels[gk] = String(labels[gk]); } }
  syncGroupCard(servers);
  document.getElementById("clock").textContent = "更新于 " + new Date().toLocaleTimeString("zh-CN");
  const onlineN = servers.filter(s => s.online).length;
  let totalUsed = 0; servers.forEach(s => { totalUsed += s.monthly.used || 0; });
  let near = null; servers.forEach(s => { if (s.expire_days !== null && s.expire_days !== undefined && (near === null || s.expire_days < near.expire_days)) near = s; });
  document.getElementById("summary").innerHTML =
    (monitorPaused ? "<span>已暂停 <b>" + servers.length + " 台</b></span>" : countCapHtml(servers.length, onlineN)) +
    "<span>本月总流量 <b>" + fmtTraffic(totalUsed) + "</b></span>" +
    (near ? "<span>最近到期 <b>" + esc(near.display_name || near.name || near.id) + "</b>（" + (near.expire_days < 0 ? "已过期 " + (-near.expire_days) + " 天" : "剩 " + near.expire_days + " 天") + "）</span>" : "") +
    '<span class="viewseg" role="group" aria-label="首页显示方式"><button type="button" class="' + (homeViewMode === "manual" ? "on" : "") + '" onclick="setHomeViewMode(\'manual\')">手动顺序</button><button type="button" class="' + (homeViewMode === "kind" ? "on" : "") + '" onclick="setHomeViewMode(\'kind\')">按种类</button></span>';
  var cardHtml = function (s, gk) {
    const memPct = s.mem_total ? s.mem_used / s.mem_total * 100 : 0;
    const diskPct = s.disk_total ? s.disk_used / s.disk_total * 100 : 0;
    const modeName = { tx: "仅出站 (Tx)", rx: "仅入站 (Rx)", both: "双向", max: "双向取大" }[s.monthly.mode] || s.monthly.mode;
    const tags = s.tags.map(t => '<span class="tag">' + esc(t) + '</span>').join("");
    const orderedPings = orderedCarrierPings(s.pings);
    const pills = orderedPings.map(function (p) {
      if (p.ms === null || p.ms === undefined) return '<span class="pill none">' + esc(p.label) + ' 超时</span>';
      const cls = p.ms < 150 ? "good" : (p.ms < 280 ? "mid" : "bad");
      return '<span class="pill ' + cls + '">' + esc(p.label) + ' ' + Math.round(p.ms) + 'ms</span>';
    }).join("");
    const hasLoss = (s.pings || []).some(function (p) { return p.loss !== null && p.loss !== undefined; });
    const lossRow = orderedPings.map(function (p) {
      if (p.loss === null || p.loss === undefined) return '<span class="lpill none">' + esc(p.label) + ' —</span>';
      const cls = p.loss <= 0 ? "ok" : (p.loss <= 5 ? "mid" : "bad");
      return '<span class="lpill ' + cls + '">' + esc(p.label) + ' ' + Math.round(p.loss) + '%</span>';
    }).join("");
    const tcpCls = (s.tcp_retrans === null || s.tcp_retrans === undefined) ? "none" : (s.tcp_retrans < 1 ? "ok" : (s.tcp_retrans <= 3 ? "mid" : "bad"));
    const tcpTxt = (s.tcp_retrans === null || s.tcp_retrans === undefined) ? "—" : Number(s.tcp_retrans).toFixed(1) + "%";
    const tcpRow = '<span class="lpill ' + tcpCls + '">' + tcpTxt + '</span>';
    const blocks = (s.sla_blocks || []).map(b => '<i class="' + (b === null ? "na" : (b ? "" : "down")) + '"></i>').join("");
    let expTag = "";
    if (s.expire_days === null || s.expire_days === undefined) expTag = '<span class="tag">∞ 无限期</span>';
    else if (s.expire_days < 0) expTag = '<span class="tag bad">已过期 ' + (-s.expire_days) + ' 天</span>';
    else if (s.expire_days <= 7) expTag = '<span class="tag warn">剩 ' + s.expire_days + ' 天到期</span>';
    else expTag = '<span class="tag">剩 ' + s.expire_days + ' 天到期</span>';
    const daysTag = s.server_type === "oracle" ? (s.alive_days ? '<span class="tag">存活 ' + s.alive_days + ' 天</span>' : "") : (s.online_sec !== null && s.online_sec !== undefined ? '<span class="tag">在线 ' + (s.online_days >= 1 ? s.online_days + ' 天' : (s.online_sec >= 3600 ? Math.floor(s.online_sec / 3600) + ' 小时' : Math.max(1, Math.floor(s.online_sec / 60)) + ' 分钟')) + '</span>' : "");
    const archBadge = s.server_type === "oracle" ? ((s.arch === "arm64" || s.arch === "aarch64") ? '<span class="tag" style="flex:none">ARM</span>' : ((s.arch === "x86_64" || s.arch === "amd64") ? '<span class="tag" style="flex:none">AMD</span>' : "")) : "";
    const providerPrefix = s.provider && String(s.name || "").toLowerCase().indexOf(String(s.provider).toLowerCase()) < 0 ? '<span style="color:' + (s.provider === "Oracle" ? "#c74634" : "inherit") + '">' + esc(s.provider) + '</span> ' : "";
    const regionParts = [s.region_zh, s.region_en].filter(Boolean).filter(function (x, i, a) { return a.indexOf(x) === i; });
    const regionBadge = regionParts.length ? '<span class="tag regionbadge">' + regionParts.map(function (x, i) { return '<span class="' + (i === 0 ? "rzh" : "ren") + '">' + esc(x) + '</span>'; }).join("") + '</span>' : "";
    const flagCc = String(s.country || "").trim().toLowerCase() === "uk" ? "gb" : String(s.country || "").trim().toLowerCase();
    const flagHtml = s.flag ? s.flag : (/^[a-z]{2}$/.test(flagCc) ? "<img class=flagimg src=https://flagcdn.com/w80/" + flagCc + ".png alt=" + flagCc.toUpperCase() + " onerror=\"this.outerHTML='🖥️'\">" : "🖥️");
    const av = [s.arch, s.virt].filter(Boolean).join(" · ");
    const avHtml = av ? '<span class="archvirt"' + (s.os ? "" : ' style="margin-left:0"') + '>' + esc(av) + '</span>' : "";
    return '<div class="card" data-id="' + s.id + '" data-group="' + esc(gk || "") + '">' +
      '<div class="head"><span class="flag">' + flagHtml + '</span><span class="dot' + (s.online ? "" : " off") + '"></span>' +
      '<span class="name">' + providerPrefix + esc(s.name || (s.provider ? "" : s.id)) + '</span>' + archBadge + regionBadge + '<span class="grip">⋮⋮</span></div>' +
      '<div class="osline">' + ((s.os || av) ? osIcon(s.os) + esc(s.os) + avHtml : "") + '<span class="uptime">⏱ ' + fmtUptime(s.uptime_sec) + '</span></div>' +
      ((tags || expTag || daysTag) ? '<div class="tags">' + tags + expTag + daysTag + '</div>' : "") +
      '<div class="row"><div class="lab"><span><svg width=\"16\" height=\"16\" viewBox=\"0 0 24 24\" style=\"vertical-align:-2px;margin-right:4px\"><g fill=\"#cea83c\"><rect x=\"5.9\" y=\"0\" width=\"2.6\" height=\"3.8\"/><rect x=\"10.7\" y=\"0\" width=\"2.6\" height=\"3.8\"/><rect x=\"15.5\" y=\"0\" width=\"2.6\" height=\"3.8\"/><rect x=\"5.9\" y=\"20.2\" width=\"2.6\" height=\"3.8\"/><rect x=\"10.7\" y=\"20.2\" width=\"2.6\" height=\"3.8\"/><rect x=\"15.5\" y=\"20.2\" width=\"2.6\" height=\"3.8\"/><rect x=\"0\" y=\"5.9\" width=\"3.8\" height=\"2.6\"/><rect x=\"0\" y=\"10.7\" width=\"3.8\" height=\"2.6\"/><rect x=\"0\" y=\"15.5\" width=\"3.8\" height=\"2.6\"/><rect x=\"20.2\" y=\"5.9\" width=\"3.8\" height=\"2.6\"/><rect x=\"20.2\" y=\"10.7\" width=\"3.8\" height=\"2.6\"/><rect x=\"20.2\" y=\"15.5\" width=\"3.8\" height=\"2.6\"/></g><rect x=\"3.8\" y=\"3.8\" width=\"16.4\" height=\"16.4\" rx=\"2\" fill=\"#333e4d\"/><rect x=\"5.4\" y=\"5.4\" width=\"13.2\" height=\"1.8\" fill=\"#606f84\"/><rect x=\"7.8\" y=\"7.8\" width=\"8.4\" height=\"8.4\" fill=\"#70829a\"/><rect x=\"10\" y=\"10\" width=\"4\" height=\"4\" fill=\"#26313f\"/></svg>CPU (' + s.cores + 'C) ' + (esc(s.cpu_model || "")) + '</span><b>' + Number(s.cpu_pct).toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(s.cpu_pct) + '" style="width:' + Math.min(100, s.cpu_pct) + '%"></i></div></div>' +
      '<div class="row"><div class="lab"><span><svg width=\"16\" height=\"16\" viewBox=\"0 0 24 15\" style=\"vertical-align:-2px;margin-right:4px\"><rect x=\"0\" y=\"0\" width=\"24\" height=\"11\" rx=\"1.5\" fill=\"#228b4c\"/><rect x=\"1.5\" y=\"1.5\" width=\"21\" height=\"1.6\" fill=\"#40aa64\"/><g fill=\"#212b37\"><rect x=\"2.2\" y=\"3.4\" width=\"5.4\" height=\"5.4\"/><rect x=\"9.3\" y=\"3.4\" width=\"5.4\" height=\"5.4\"/><rect x=\"16.4\" y=\"3.4\" width=\"5.4\" height=\"5.4\"/></g><g fill=\"#4a5868\"><rect x=\"2.2\" y=\"3.4\" width=\"5.4\" height=\"1.4\"/><rect x=\"9.3\" y=\"3.4\" width=\"5.4\" height=\"1.4\"/><rect x=\"16.4\" y=\"3.4\" width=\"5.4\" height=\"1.4\"/></g><g fill=\"#e3b341\"><rect x=\"2.1\" y=\"11\" width=\"2.2\" height=\"3.6\"/><rect x=\"6.7\" y=\"11\" width=\"2.2\" height=\"3.6\"/><rect x=\"15.9\" y=\"11\" width=\"2.2\" height=\"3.6\"/><rect x=\"20.4\" y=\"11\" width=\"2.2\" height=\"3.6\"/></g></svg>内存 ' + fmtBytes(s.mem_used) + '/' + fmtBytes(s.mem_total) + '</span><b>' + memPct.toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(memPct) + '" style="width:' + memPct + '%"></i></div></div>' +
      '<div class="row"><div class="lab"><span>💽 磁盘 ' + fmtTraffic(s.disk_used) + '/' + fmtTraffic(s.disk_total) + '</span><b>' + diskPct.toFixed(1) + '%</b></div>' +
      '<div class="bar"><i class="' + barClass(diskPct) + '" style="width:' + diskPct + '%"></i></div></div>' +
      '<div class="spark">' + sparkSVG(s.spark) + '</div>' +
      '<div class="net"><span>↓ <b>' + fmtSpeed(s.rx_speed) + '</b></span><span>↑ <b>' + fmtSpeed(s.tx_speed) + '</b></span>' +
      ipBadgeHtml(s) +
      '<span style="margin-left:auto">Load <b>' + Number(s.load1).toFixed(2) + '</b> · TCP <b>' + s.tcp + '</b></span></div>' +
      '<div class="month"><span>月流量（' + modeName + '）</span><span><b' + (s.monthly.pct >= 80 ? ' style=\"color:#dd3a2e\"' : '') + '>' + fmtTraffic(s.monthly.used) + ' / ' + fmtTraffic(s.monthly.quota) + ' (' + s.monthly.pct.toFixed(1) + '%)</b> · ' + s.monthly.days_left + ' 天后重置' + (s.monthly.period_tz === 'utc' ? '（UTC）' : '') + '</span></div>' +
      (s.monthly.account_count > 1 ? '<div class="month"><span>账号共用（' + s.monthly.account_count + ' 台合计）</span><span><b' + (s.monthly.account_pct >= 80 ? ' style="color:#dd3a2e"' : '') + '>' + fmtTraffic(s.monthly.account_used) + ' / ' + fmtTraffic(s.monthly.account_quota) + ' (' + s.monthly.account_pct.toFixed(1) + '%)</b></span></div>' : '') +
      throttleBar(s) +
      (pills ? '<div class="pings"><span class="lab">延迟</span>' + pills + '</div>' : "") +
      (hasLoss ? '<div class="lossrow"><span class="lab">丢包</span>' + lossRow + '</div>' : "") +
      '<div class="lossrow"><span class="lab">TCP 重传</span>' + tcpRow + '</div>' +
      '<div class="sla"><span class="lab">SLA (24h)</span><div class="blocks">' + blocks + '</div><span class="pct">' + s.sla_pct.toFixed(2) + '%</span></div>' +
      (s.online ? "" : '<div class="off-note">⚠ 已离线或尚未上报</div>') +
      '</div>';
  };
  if (homeViewMode === "kind") {
    var sections = [{ key: "oracle", name: groupLabels.oracle }, { key: "aws", name: groupLabels.aws }]
      .concat((homeGroups.custom || []).map(function (g) { return { key: g.id, name: g.name }; }))
      .concat([{ key: "vps", name: groupLabels.vps }]);
    document.getElementById("grid").innerHTML = sections.map(function (sec) {
      var list = orderInGroup(servers.filter(function (s) { return groupKeyOf(s) === sec.key; }), sec.key);
      if (!list.length) return "";
      return '<div class="grouphead" data-group="' + esc(sec.key) + '">' + esc(sec.name || sec.key) + '<small>' + list.length + ' 台</small></div>' +
        list.map(function (s) { return cardHtml(s, sec.key); }).join("");
    }).join("");
  } else {
    document.getElementById("grid").innerHTML = servers.map(cardHtml).join("");
  }
}
function renderEvents(list) {
  const box = document.getElementById("events");
  if (!list || !list.length) { box.innerHTML = '<div class="ev">暂无事件</div>'; return; }
  box.innerHTML = list.map(function (e) {
    const t = new Date(e.ts * 1000).toLocaleString("zh-CN", { hour12: false });
    return '<div class="ev"><span class="et">' + t + '</span>' + esc(e.text) + '</div>';
  }).join("");
}
/* 最近事件折叠开关：默认展开，关掉只剩标题一行，选择记在本机浏览器。 */
function setEventsVisible(on) {
  var card = document.getElementById("eventsCard");
  var t = document.getElementById("eventsToggle");
  if (t && t.checked !== !!on) t.checked = !!on;
  if (card) card.classList.toggle("collapsed", !on);
  try { localStorage.setItem("events_visible", on ? "1" : "0"); } catch (e) {}
}
(function initEventsToggle() {
  var on = true;
  try { on = localStorage.getItem("events_visible") !== "0"; } catch (e) {}
  var card = document.getElementById("eventsCard");
  var t = document.getElementById("eventsToggle");
  if (t) t.checked = on;
  if (card) card.classList.toggle("collapsed", !on);
})();
/* 苹果风开关：拖动圆钮跟手，松手过半定开/关；轻点切换（与 CF 版同一套）。 */
document.addEventListener("pointerdown", function (ev) {
  var sw = ev.target.closest ? ev.target.closest(".evswitch") : null;
  if (!sw) return;
  var input = sw.querySelector("input[type=checkbox]"), knob = sw.querySelector(".knob"), track = sw.querySelector(".track");
  if (!input || !knob) return;
  ev.preventDefault();
  var startX = ev.clientX, startOn = input.checked, moved = false, pos = startOn ? 20 : 0;
  sw.classList.add("dragging");
  try { sw.setPointerCapture(ev.pointerId); } catch (e) {}
  function onMove(e2) {
    var dx = e2.clientX - startX;
    if (Math.abs(dx) > 3) moved = true;
    pos = Math.max(0, Math.min(20, (startOn ? 20 : 0) + dx));
    knob.style.transform = "translateX(" + pos + "px)";
    if (track) track.style.background = pos > 10 ? "#30d158" : "#e9e9ea";
  }
  function onUp() {
    sw.removeEventListener("pointermove", onMove);
    sw.removeEventListener("pointerup", onUp);
    sw.removeEventListener("pointercancel", onUp);
    sw.classList.remove("dragging");
    knob.style.transform = ""; if (track) track.style.background = "";
    var next = moved ? (pos > 10) : !startOn;
    if (next !== input.checked) { input.checked = next; input.dispatchEvent(new Event("change", { bubbles: true })); }
  }
  sw.addEventListener("pointermove", onMove);
  sw.addEventListener("pointerup", onUp);
  sw.addEventListener("pointercancel", onUp);
});
document.addEventListener("click", function (ev) {
  if (ev.target.closest && ev.target.closest(".evswitch")) ev.preventDefault();
}, true);
function renderPairing(list) {
  const bar = document.getElementById("pairbar");
  if (!list || !list.length) { bar.style.display = "none"; bar.innerHTML = ""; return; }
  bar.style.display = "block";
  bar.innerHTML = "⏳ 有 <b>" + list.length + "</b> 台 Agent 在等绑定：" + list.map(x => esc(x.hostname) + "（" + esc(x.ip) + "）").join("、") + " —— 去面板机运行 setup.sh，在「服务器管理 → 待绑定的 Agent」里批准";
}
function applyStateMeta(d) {
  if (d && d.monitor) monitorPaused = !!d.monitor.paused;
  if (typeof setRestockUnseen === "function") setRestockUnseen((d && d.restock_unseen) || 0);
}
function tick() {
  if (editMode || curView !== "home") return;
  fetch("/api/state").then(r => r.json()).then(function (d) { applyStateMeta(d); render(d.servers || [], d.group_labels, d.home_groups); }).catch(function () {});
  fetch("/api/events").then(r => r.json()).then(renderEvents).catch(function () {});
  fetch("/api/pairing").then(r => r.json()).then(renderPairing).catch(function () {});
}
var editMode = false;
var dragEl = null, dragMoved = false, dragX0 = 0, dragDx = 0, dragY0 = 0, dragDy = 0, ph = null;
var longTimer = null, pendingCard = null, pendingX = 0, pendingY = 0, pendingPid = null;
var dragPid = null, dragGroup = "", dragTapExit = false, activePointers = {}, activePointerCount = 0, suppressCardClickUntil = 0;
function cancelPendingDrag() { if (longTimer) { clearTimeout(longTimer); longTimer = null; } pendingCard = null; pendingPid = null; }
function cancelSortGesture() { cancelPendingDrag(); if (dragEl) endDrag(false); }
function trackPointer(e) { if (!activePointers[e.pointerId]) { activePointers[e.pointerId] = true; activePointerCount++; } if (activePointerCount > 1) cancelSortGesture(); return activePointerCount; }
function untrackPointer(e) { if (activePointers[e.pointerId]) { delete activePointers[e.pointerId]; activePointerCount--; } }
function setEdit(on) {
  if (!on) cancelSortGesture();
  editMode = on;
  document.body.classList.toggle("editing", on);
  var b = document.getElementById("sortBtn");
  b.textContent = on ? "完成" : "排序";
  var sb = document.querySelector("#sortbar span");
  if (sb) sb.textContent = homeViewMode === "kind" ? "在本组内拖动卡片调整顺序（拖不出组），松手自动保存；点任意卡片退出" : "长按拖动卡片调整顺序，松手自动保存，单点任意卡片退出";
  b.classList.toggle("done", on);
  if (!on) tick();
}
document.getElementById("sortBtn").addEventListener("click", function () { setEdit(!editMode); });
document.getElementById("sortExit").addEventListener("click", function () { setEdit(false); });
document.addEventListener("click", function (e) { if (!editMode) return; if (e.target.closest(".card, button, a")) return; setEdit(false); });
function saveOrder() {
  if (homeViewMode === "kind" && dragGroup) {
    var gids = Array.prototype.map.call(document.querySelectorAll('#grid .card[data-group="' + dragGroup + '"]'), function (c) { return c.getAttribute("data-id"); });
    homeGroups.orders = homeGroups.orders || {};
    homeGroups.orders[dragGroup] = gids;
    fetch("/api/group-order", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ group: dragGroup, order: gids }) }).catch(function () {});
    return;
  }
  var ids = Array.prototype.map.call(document.querySelectorAll("#grid .card"), function (c) { return c.getAttribute("data-id"); });
  fetch("/api/order", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ order: ids }) }).catch(function () {});
}
function startDrag(c, x, y, pid) {
  dragEl = c; dragPid = pid; dragGroup = c.getAttribute("data-group") || ""; dragX0 = x; dragDx = 0; dragY0 = y; dragDy = 0; dragMoved = false;
  var r = c.getBoundingClientRect();
  var g = gridEl.getBoundingClientRect();
  ph = document.createElement("div");
  ph.className = "drop-ph";
  ph.style.height = r.height + "px";
  gridEl.insertBefore(ph, c);
  c.style.position = "absolute";
  c.style.left = (r.left - g.left) + "px";
  c.style.top = (r.top - g.top) + "px";
  c.style.width = r.width + "px";
  c.style.margin = "0";
  c.classList.add("dragging");
  document.body.classList.add("dragging");
  if (pid !== null && pid !== undefined) { try { c.setPointerCapture(pid); } catch (e) {} }
}
function nextInFlow(el) {
  var n = el ? el.nextSibling : null;
  while (n === dragEl || n === ph) n = n.nextSibling;
  return n;
}
function dropTarget(x, y) {
  var kids = gridEl.children, best = null, bestD = Infinity;
  for (var i = 0; i < kids.length; i++) {
    var k = kids[i];
    if (k === dragEl || k === ph) continue;
    if (homeViewMode === "kind" && (!k.classList || !k.classList.contains("card") || k.getAttribute("data-group") !== dragGroup)) continue;
    var r = k.getBoundingClientRect();
    var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
    var d = (x - cx) * (x - cx) + (y - cy) * (y - cy);
    if (d < bestD) { bestD = d; best = k; }
  }
  if (!best) return null;
  var r = best.getBoundingClientRect();
  var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
  var after;
  if (y < r.top) after = false;
  else if (y > r.top + r.height) after = true;
  else {
    var multi = false;
    for (var i = 0; i < kids.length; i++) {
      var k2 = kids[i];
      if (k2 === dragEl || k2 === ph || k2 === best) continue;
      if (homeViewMode === "kind" && (!k2.classList || !k2.classList.contains("card") || k2.getAttribute("data-group") !== dragGroup)) continue;
      var r2 = k2.getBoundingClientRect();
      if (Math.abs(r2.top - r.top) < 10) { multi = true; break; }
    }
    if (multi) after = (x > cx);
    else after = (y > cy);
  }
  if (!after) return best;
  return nextInFlow(best);
}
function movePlaceholder(x, y) {
  if (!ph) return;
  var target = dropTarget(x, y);
  if (nextInFlow(ph) === target) return;
  var cards = gridEl.querySelectorAll(".card:not(.dragging)");
  var pos = {};
  for (var i = 0; i < cards.length; i++) {
    var rr = cards[i].getBoundingClientRect();
    pos[cards[i].getAttribute("data-id")] = [rr.left, rr.top];
  }
  if (target) gridEl.insertBefore(ph, target); else gridEl.appendChild(ph);
  for (var i = 0; i < cards.length; i++) {
    var c = cards[i];
    var rr = c.getBoundingClientRect();
    var dx = pos[c.getAttribute("data-id")][0] - rr.left;
    var dy = pos[c.getAttribute("data-id")][1] - rr.top;
    if (dx || dy) {
      c.style.transition = "none";
      c.style.transform = "translate(" + dx + "px," + dy + "px)";
      (function (el) {
        requestAnimationFrame(function () {
          el.style.transition = "transform .2s ease";
          el.style.transform = "";
          setTimeout(function () { el.style.transition = ""; }, 220);
        });
      })(c);
    }
  }
}
var gridEl = document.getElementById("grid");
gridEl.addEventListener("pointerdown", function (e) {
  if (trackPointer(e) > 1) return;
  var c = e.target.closest(".card");
  if (!c) return;
  if (!editMode) {
    pendingCard = c; pendingX = e.clientX; pendingY = e.clientY; pendingPid = e.pointerId;
    longTimer = setTimeout(function () {
      longTimer = null; dragTapExit = false;
      setEdit(true);
      startDrag(pendingCard, pendingX, pendingY, pendingPid);
    }, 550);
    return;
  }
  e.preventDefault();
  dragTapExit = true;
  startDrag(c, e.clientX, e.clientY, e.pointerId);
});
gridEl.addEventListener("pointermove", function (e) {
  if (activePointerCount > 1) return;
  if (longTimer && e.pointerId === pendingPid && (Math.abs(e.clientY - pendingY) > 10 || Math.abs(e.clientX - pendingX) > 10)) cancelPendingDrag();
  if (!dragEl || e.pointerId !== dragPid) return;
  dragDx = e.clientX - dragX0;
  dragDy = e.clientY - dragY0;
  if (Math.abs(dragDx) > 6 || Math.abs(dragDy) > 6) dragMoved = true;
  dragEl.style.transform = "translate3d(" + dragDx + "px," + dragDy + "px,0) scale(1.03)";
  movePlaceholder(e.clientX, e.clientY);
});
function endDrag(save) {
  if (longTimer) { clearTimeout(longTimer); longTimer = null; }
  if (!dragEl) return;
  var c = dragEl;
  var moved = dragMoved;
  if (!moved || !ph) {
    if (ph) { gridEl.insertBefore(c, ph); ph.remove(); ph = null; }
    c.style.position = ""; c.style.left = ""; c.style.top = ""; c.style.width = ""; c.style.margin = "";
    c.style.transform = "";
    c.classList.remove("dragging");
    document.body.classList.remove("dragging");
    dragEl = null; dragPid = null; dragMoved = false;
    return;
  }
  var vis = c.getBoundingClientRect();
  gridEl.insertBefore(c, ph);
  ph.remove(); ph = null;
  c.style.position = ""; c.style.left = ""; c.style.top = ""; c.style.width = ""; c.style.margin = "";
  var nat = c.getBoundingClientRect();
  var dx = vis.left - nat.left, dy = vis.top - nat.top;
  c.style.transition = "none";
  c.style.transform = "translate3d(" + dx + "px," + dy + "px,0) scale(1.03)";
  document.body.classList.remove("dragging");
  void c.offsetHeight;
  c.style.transition = "transform .2s ease";
  c.style.transform = "";
  dragEl = null; dragPid = null; dragMoved = false;
  setTimeout(function () {
    c.style.transition = "";
    c.classList.remove("dragging");
  }, 220);
  if (save && moved) saveOrder();
}
gridEl.addEventListener("pointerup", function (e) {
  var tapExit = editMode && dragTapExit && !dragMoved && e.pointerId === dragPid;
  if (e.pointerId === dragPid) endDrag(true);
  cancelPendingDrag(); dragTapExit = false;
  if (tapExit) { suppressCardClickUntil = Date.now() + 400; setEdit(false); }
});
gridEl.addEventListener("pointercancel", function (e) { if (e.pointerId === dragPid) endDrag(false); cancelPendingDrag(); });
document.addEventListener("pointerdown", function (e) { trackPointer(e); }, true);
document.addEventListener("pointerup", untrackPointer, true);
document.addEventListener("pointercancel", untrackPointer, true);
document.addEventListener("gesturestart", function () { cancelSortGesture(); });

/* ---------- 单机详情 / 全部对比 ---------- */
var curView = "home";
var lastServers = [];
var detailId = null, detailRange = "24h";
var cmpMetric = "ping1", cmpRange = "24h";
var RANGES = [{ k: "24h", label: "24小时" }, { k: "7d", label: "7天" }, { k: "30d", label: "30天" }];
var CMP_METRICS = [
  { k: "ping1", label: "电信延迟", fmt: function (v) { return v === null ? "—" : Math.round(v) + " ms"; }, yfmt: function (v) { return Math.round(v) + ""; } },
  { k: "ping2", label: "联通延迟", fmt: function (v) { return v === null ? "—" : Math.round(v) + " ms"; }, yfmt: function (v) { return Math.round(v) + ""; } },
  { k: "ping3", label: "移动延迟", fmt: function (v) { return v === null ? "—" : Math.round(v) + " ms"; }, yfmt: function (v) { return Math.round(v) + ""; } },
  { k: "loss", label: "平均丢包", fmt: function (v) { return v === null ? "—" : v.toFixed(1) + "%"; }, yfmt: function (v) { return v.toFixed(0) + "%"; } },
  { k: "cpu", label: "CPU", fmt: function (v) { return v === null ? "—" : v.toFixed(1) + "%"; }, yfmt: function (v) { return v.toFixed(0) + "%"; } },
  { k: "tx_speed", label: "上行速率", fmt: function (v) { return v === null ? "—" : fmtSpeed(v); }, yfmt: function (v) { return fmtSpeed(v); }, tfmt: function (v) { return v === null ? "—" : fmtSpeedShort(v); } },
  { k: "rx_speed", label: "下行速率", fmt: function (v) { return v === null ? "—" : fmtSpeed(v); }, yfmt: function (v) { return fmtSpeed(v); }, tfmt: function (v) { return v === null ? "—" : fmtSpeedShort(v); } }
];
function cmpMetricDef() {
  for (var i = 0; i < CMP_METRICS.length; i++) if (CMP_METRICS[i].k === cmpMetric) return CMP_METRICS[i];
  return CMP_METRICS[0];
}
function showView(name) {
  curView = name;
  document.getElementById("viewHome").classList.toggle("on", name === "home");
  document.getElementById("viewDetail").classList.toggle("on", name === "detail");
  document.getElementById("viewCompare").classList.toggle("on", name === "compare");
  window.scrollTo(0, 0);
  if (name === "home") tick();
}
function fmtBJ(ts, range) {
  /* 北京时间（UTC+8）显式换算，不受看面板的设备时区影响 */
  var d = new Date((ts + 8 * 3600) * 1000);
  var hh = ("0" + d.getUTCHours()).slice(-2), mm = ("0" + d.getUTCMinutes()).slice(-2);
  if (range === "24h") return hh + ":" + mm;
  return (d.getUTCMonth() + 1) + "-" + d.getUTCDate() + " " + hh + ":" + mm;
}
function segHTML(items, cur, fn, cls) {
  return '<span class="seg' + (cls ? ' ' + cls : '') + '">' + items.map(function (it) {
    return '<button type="button" class="' + (it.k === cur ? "on" : "") + '" onclick="' + fn + '(\'' + it.k + '\')">' + it.label + '</button>';
  }).join("") + '</span>';
}
function hasData(seriesList) {
  return seriesList.some(function (s) {
    return s.points.some(function (p) { return p[1] !== null && p[1] !== undefined; });
  });
}
function lineChart(seriesList, opts) {
  /* 手写 SVG 折线图：points = [[ts, avg, max], ...]，avg 为 null 或缺桶处断开 */
  if (!hasData(seriesList)) return '<div class="empty">暂无历史数据，升级后开始积累，过一会儿再看</div>';
  var W = 720, H = opts.height || 190, L = 72, R = 10, T = 10, B = 24;
  var iw = W - L - R, ih = H - T - B;
  var from = opts.from, to = opts.to, bucket = opts.bucket || 60;
  var yMax = opts.yMaxFixed || 0;
  if (!yMax) {
    seriesList.forEach(function (s) {
      s.points.forEach(function (p) {
        var v = (p[2] !== null && p[2] !== undefined) ? p[2] : p[1];
        if (v !== null && v !== undefined && v > yMax) yMax = v;
      });
    });
    yMax = yMax * 1.15 || 1;
  }
  function X(ts) { return L + (ts - from) / (to - from) * iw; }
  function Y(v) { return T + ih - Math.min(v, yMax) / yMax * ih; }
  var out = '<svg width="100%" viewBox="0 0 ' + W + ' ' + H + '" preserveAspectRatio="none" style="display:block">';
  for (var g = 0; g <= 3; g++) {
    var gv = yMax * g / 3, gy = Y(gv);
    out += '<line x1="' + L + '" y1="' + gy.toFixed(1) + '" x2="' + (W - R) + '" y2="' + gy.toFixed(1) + '" stroke="rgba(138,151,165,.28)" stroke-width="1"/>';
    out += '<text x="' + (L - 5) + '" y="' + (gy + 4).toFixed(1) + '" font-size="11" fill="#8a97a5" text-anchor="end">' + opts.yFmt(gv) + '</text>';
  }
  for (var t = 0; t <= 4; t++) {
    var ts = from + (to - from) * t / 4;
    var anch = t === 0 ? "start" : (t === 4 ? "end" : "middle");
    out += '<text x="' + X(ts).toFixed(1) + '" y="' + (H - 6) + '" font-size="11" fill="#8a97a5" text-anchor="' + anch + '">' + fmtBJ(ts, opts.range) + '</text>';
  }
  if (opts.bars && opts.bars.points.length) {
    var bMax = 10;
    opts.bars.points.forEach(function (p) { if (p[1] !== null && p[1] > bMax) bMax = p[1]; });
    var bw = Math.max(1, bucket / (to - from) * iw);
    opts.bars.points.forEach(function (p) {
      if (p[1] === null || p[1] === undefined || p[1] <= 0) return;
      var bh = Math.min(p[1], bMax) / bMax * ih;
      out += '<rect x="' + X(p[0]).toFixed(1) + '" y="' + (T + ih - bh).toFixed(1) + '" width="' + bw.toFixed(1) + '" height="' + bh.toFixed(1) + '" fill="#dd5f4e" opacity="0.28"/>';
    });
  }
  function pathFor(points, idx) {
    var d = "", pen = false, prevTs = null;
    points.forEach(function (p) {
      var v = p[idx];
      if (v === null || v === undefined || (prevTs !== null && p[0] - prevTs > bucket * 1.6)) pen = false;
      if (v !== null && v !== undefined) {
        d += (pen ? " L" : " M") + X(p[0]).toFixed(1) + " " + Y(v).toFixed(1);
        pen = true;
      }
      prevTs = p[0];
    });
    return d;
  }
  seriesList.forEach(function (s) {
    if (opts.showMax) {
      var dm = pathFor(s.points, 2);
      if (dm) out += '<path d="' + dm + '" fill="none" stroke="' + s.color + '" stroke-width="1" opacity="0.3" stroke-dasharray="3 3"/>';
    }
    var d = pathFor(s.points, 1);
    if (d) out += '<path d="' + d + '" fill="none" stroke="' + s.color + '" stroke-width="1.8" stroke-linejoin="round"/>';
  });
  out += '</svg>';
  return out;
}
function legendHTML(items) {
  return '<div class="legend">' + items.map(function (it) {
    return '<span class="li"><span class="cdot" style="background:' + it.color + '"></span>' + esc(it.name) +
      (it.extra ? ' <b>' + it.extra + '</b>' : '') + '</span>';
  }).join("") + '</div>';
}
function cmpLegendHTML(items) {
  /* 对比页专用：名字与「平均」分两列，平均值左对齐成列 */
  return '<div class="legend cmp">' + items.map(function (it) {
    return '<span class="li"><span class="cdot" style="background:' + it.color + '"></span>' + esc(it.name) + '</span>' +
      '<b>' + (it.extra || "") + '</b>';
  }).join("") + '</div>';
}
function resPct(v) { return v === null || v === undefined ? "—" : Number(v).toFixed(1) + "%"; }
function resBar(label, v, color, opacity) {
  var w = v === null || v === undefined ? 0 : Math.max(0, Math.min(100, Number(v)));
  if (v !== null && v !== undefined && Number(v) >= 85) color = "#c93a2a";
  else if (v !== null && v !== undefined && Number(v) >= 70) color = "#d98a1f";
  return '<div class="resrow"><span class="reslab">' + label + '</span>' +
    '<span class="restrack"><i style="width:' + w + '%;background:' + color + ';opacity:' + opacity + '"></i></span>' +
    '<b class="resval">' + resPct(v) + '</b></div>';
}
function resCur(st, kind) {
  if (!st || !st.total) return "";
  var fmt = kind === "disk" ? fmtTraffic : fmtBytes;
  return ' <span class="rescur">当前 ' + fmt(st.used) + ' / ' + fmt(st.total) + '</span>';
}
function resPair(st, color) {
  st = st || {};
  return resBar("白天", st.daytime, color, 0.45) + resBar("晚高峰", st.evening, color, 1);
}
function resourceDetailCard(d) {
  var r = d.resources || {};
  var items = [
    { k: "cpu", name: "CPU", color: "#3a7cc0" },
    { k: "mem", name: "内存", color: "#1d9e5f" },
    { k: "disk", name: "硬盘", color: "#e67e22" }
  ];
  return '<div class="chartcard"><div class="charthead"><span class="t">资源占用对比</span>' +
    '<span class="note">白天 08:00–18:00 / 晚高峰 20:00–23:00</span></div>' +
    items.map(function (it) {
      var st = r[it.k] || {};
      return '<div class="resgroup"><div class="reshead"><span>' + it.name + resCur(st, it.k) + '</span>' +
        '<span class="resmeta">全天平均 ' + resPct(st.day) + ' · 峰值 ' + resPct(st.peak) + '</span></div>' +
        resPair(st, it.color) + '</div>';
    }).join("") + '</div>';
}
function resourceCompareCard(servers) {
  var items = [
    { k: "cpu", name: "CPU" }, { k: "mem", name: "内存" }, { k: "disk", name: "硬盘" }
  ];
  return '<div class="chartcard"><div class="charthead"><span class="t">资源占用对比</span>' +
    '<span class="note">白天 08:00–18:00 / 晚高峰 20:00–23:00</span></div>' +
    items.map(function (it) {
      return '<div class="resgroup"><div class="reshead"><span>' + it.name + '</span></div>' +
        (servers || []).map(function (s) {
          var st = (s.resources || {})[it.k] || {};
          return '<div class="ressrv"><div class="reshead sub"><span class="nm"><span class="cdot" style="background:' + s.color + '"></span>' + esc(s.name) + resCur(st, it.k) + '</span>' +
            '<span class="resmeta">全天平均 ' + resPct(st.day) + ' · 峰值 ' + resPct(st.peak) + '</span></div>' +
            resPair(st, s.color) + '</div>';
        }).join("") + '</div>';
    }).join("") + '</div>';
}
function openDetail(id) {
  detailId = id;
  showView("detail");
  loadDetail();
}
function setDetailRange(r) { detailRange = r; loadDetail(); }
function switchDetail(id) { detailId = id; loadDetail(); }
function loadDetail() {
  var box = document.getElementById("viewDetail");
  fetch("/api/history?id=" + encodeURIComponent(detailId) + "&range=" + detailRange)
    .then(function (r) { return r.json(); })
    .then(function (d) { if (!swipeBusy && curView === "detail" && d && d.series) renderDetail(d); })
    .catch(function () { if (!swipeBusy) box.innerHTML = '<div class="topbar"><button class="backbtn" onclick="showView(\'home\')">‹ 返回</button></div><div class="empty">加载失败，检查网络后重试</div>'; });
}
function renderDetail(d) {
  var st = d.stats || {};
  function pct(v) { return v === null || v === undefined ? "—" : v.toFixed(1) + "%"; }
  function ms(v) { return v === null || v === undefined ? "—" : Math.round(v) + " ms"; }
  var switcher = '<span class="switcher">' + lastServers.map(function (s) {
    return '<button type="button" class="' + (s.id === detailId ? "on" : "") + '" onclick="switchDetail(\'' + s.id + '\')">' +
      '<span class="cdot" style="background:' + (s.color || "#888") + '"></span>' + esc(s.name) + '</button>';
  }).join("") + '</span>';
  var base = { from: d.from, to: d.to, bucket: d.bucket, range: d.range, showMax: true };
  var cpuChart = lineChart([
    { name: "CPU", color: "#3a7cc0", points: d.series.cpu },
    { name: "内存", color: "#1d9e5f", points: d.series.mem }
  ], Object.assign({}, base, { yMaxFixed: 100, yFmt: function (v) { return v.toFixed(0) + "%"; } }));
  var netChart = lineChart([
    { name: "上行", color: "#e67e22", points: d.series.tx },
    { name: "下行", color: "#3a7cc0", points: d.series.rx }
  ], Object.assign({}, base, { yFmt: function (v) { return fmtSpeed(v); } }));
  var pingChart = lineChart([
    { name: "电信", color: "#3a7cc0", points: d.series.ping1 },
    { name: "联通", color: "#e67e22", points: d.series.ping2 },
    { name: "移动", color: "#1d9e5f", points: d.series.ping3 }
  ], Object.assign({}, base, {
    yFmt: function (v) { return Math.round(v) + ""; },
    bars: { points: d.series.loss }
  }));
  var av = [d.arch, d.virt].filter(Boolean).join(" · ");
  var detsub = (d.os || av) ? '<div class="detsub">' + esc(d.os || "") +
    (av ? '<span class="archvirt"' + (d.os ? "" : ' style="margin-left:0"') + '>' + esc(av) + '</span>' : "") + '</div>' : "";
  document.getElementById("viewDetail").innerHTML =
    '<div class="topbar"><button class="backbtn" onclick="showView(\'home\')">‹ 返回</button>' +
    '<span class="viewtitle"><span class="cdot" style="background:' + d.color + '"></span>' + esc(d.name) + '</span>' +
    switcher + segHTML(RANGES, detailRange, "setDetailRange", "rangeseg") + '</div>' + detsub +
    '<div class="minitags">' +
    '<span>在线率 <b>' + pct(st.online_pct) + '</b></span>' +
    '<span>平均 CPU <b>' + pct(st.cpu_avg) + '</b></span>' +
    '<span>电信平均延迟 <b>' + ms(st.ping1_avg) + '</b></span>' +
    '<span>移动平均延迟 <b>' + ms(st.ping3_avg) + '</b></span></div>' +
    '<div class="chartcard"><div class="charthead"><span class="t">CPU / 内存</span>' +
    '<span class="peak">CPU 峰值 <b>' + pct(st.cpu_peak) + '</b></span></div>' +
    legendHTML([{ name: "CPU", color: "#3a7cc0" }, { name: "内存", color: "#1d9e5f" }]) + cpuChart + '</div>' +
    '<div class="chartcard"><div class="charthead"><span class="t">网络速率</span>' +
    '<span class="peak">上行峰值 <b>' + (st.tx_peak === null || st.tx_peak === undefined ? "—" : fmtSpeed(st.tx_peak)) + '</b></span></div>' +
    legendHTML([{ name: "上行", color: "#e67e22" }, { name: "下行", color: "#3a7cc0" }]) + netChart + '</div>' +
    '<div class="chartcard"><div class="charthead"><span class="t">三网延迟</span><span class="note">红色柱为平均丢包</span>' +
    '<span class="peak">平均丢包 <b>' + pct(st.loss_avg) + '</b></span></div>' +
    legendHTML([{ name: "电信", color: "#3a7cc0" }, { name: "联通", color: "#e67e22" }, { name: "移动", color: "#1d9e5f" }]) + pingChart + '</div>' + resourceDetailCard(d);
}
function openCompare() {
  showView("compare");
  loadCompare();
}
function setCmpMetric(m) { cmpMetric = m; loadCompare(); }
function setCmpRange(r) { cmpRange = r; loadCompare(); }
function loadCompare() {
  var box = document.getElementById("viewCompare");
  fetch("/api/compare?metric=" + cmpMetric + "&range=" + cmpRange)
    .then(function (r) { return r.json(); })
    .then(function (d) { if (!swipeBusy && curView === "compare" && d && d.servers) renderCompare(d); })
    .catch(function () { if (!swipeBusy) box.innerHTML = '<div class="topbar"><button class="backbtn" onclick="showView(\'home\')">‹ 返回</button></div><div class="empty">加载失败，检查网络后重试</div>'; });
}

/* 全部对比勾选服务器：默认全选（记的是「取消勾选」的名单，
   所以新加的机器自动在对比里）；选择记在本机浏览器，下次打开保持。
   勾选同时作用于曲线图、晚高峰/白天排名和资源占用对比，颜色固定不变。 */
var cmpExcluded = [];
try { var _ce = JSON.parse(localStorage.getItem("cmp_excluded_servers") || "[]"); if (Array.isArray(_ce)) cmpExcluded = _ce; } catch (e) {}
var cmpLastData = null, cmpSheetTemp = null, cmpSheetQuery = "";
function cmpSelectedServers(d) {
  var sel = (d.servers || []).filter(function (s) { return cmpExcluded.indexOf(s.id) < 0; });
  return sel.length ? sel : (d.servers || []).slice(0, 1);
}
function cmpRegionText(s) {
  return [s.region_zh, s.region_en].filter(Boolean).filter(function (x, i, a) { return a.indexOf(x) === i; }).join(" · ");
}
function openCmpSheet() {
  if (!cmpLastData || !cmpLastData.servers || !cmpLastData.servers.length) return;
  cmpSheetTemp = cmpSelectedServers(cmpLastData).map(function (s) { return s.id; });
  cmpSheetQuery = "";
  var inp = document.getElementById("cmpSheetSearch"); if (inp) inp.value = "";
  renderCmpSheet();
  var wrap = document.getElementById("cmpSheetWrap");
  wrap.classList.add("show"); wrap.setAttribute("aria-hidden", "false");
  document.body.style.overflow = "hidden";
}
function closeCmpSheet() {
  var wrap = document.getElementById("cmpSheetWrap");
  wrap.classList.remove("show"); wrap.setAttribute("aria-hidden", "true");
  document.body.style.overflow = "";
  var sheet = document.getElementById("cmpSheet"); if (sheet) sheet.style.transform = "";
}
function renderCmpSheet() {
  if (!cmpLastData || cmpSheetTemp === null) return;
  var q = cmpSheetQuery.trim().toLowerCase();
  var rows = cmpLastData.servers.filter(function (s) {
    if (!q) return true;
    return (s.name + " " + cmpRegionText(s) + " " + s.id).toLowerCase().indexOf(q) >= 0;
  }).map(function (s) {
    var on = cmpSheetTemp.indexOf(s.id) >= 0;
    var region = cmpRegionText(s);
    return '<button type="button" class="sheetrow' + (on ? " on" : "") + '" data-id="' + esc(s.id) + '" onclick="toggleCmpSheet(this.getAttribute(\'data-id\'))">' +
      '<span class="cdot" style="background:' + s.color + '"></span>' +
      '<span class="nm"><span class="sn">' + esc(s.name) + '</span>' +
      (region ? '<span class="sr">' + esc(region) + '</span>' : "") + '</span>' +
      '<span class="sheetcheck">✓</span></button>';
  }).join("");
  document.getElementById("cmpSheetList").innerHTML = rows || '<div class="sheetempty">没有找到服务器</div>';
  var n = cmpSheetTemp.length;
  var done = document.getElementById("cmpSheetDone");
  done.textContent = "完成（" + n + " 台）";
  done.disabled = n < 1;
  document.getElementById("cmpSheetHint").textContent = n < 1 ? "至少选 1 台" : "";
}
function toggleCmpSheet(id) {
  if (cmpSheetTemp === null) return;
  var i = cmpSheetTemp.indexOf(id);
  if (i >= 0) cmpSheetTemp.splice(i, 1); else cmpSheetTemp.push(id);
  renderCmpSheet();
}
function cmpSheetAll() { if (cmpLastData) { cmpSheetTemp = cmpLastData.servers.map(function (s) { return s.id; }); renderCmpSheet(); } }
function cmpSheetClear() { cmpSheetTemp = []; renderCmpSheet(); }
function cmpSheetSearch(v) { cmpSheetQuery = String(v || ""); renderCmpSheet(); }
function applyCmpSheet() {
  if (!cmpLastData || !cmpSheetTemp || cmpSheetTemp.length < 1) return;
  cmpExcluded = cmpLastData.servers.map(function (s) { return s.id; })
    .filter(function (id) { return cmpSheetTemp.indexOf(id) < 0; });
  try { localStorage.setItem("cmp_excluded_servers", JSON.stringify(cmpExcluded)); } catch (e) {}
  closeCmpSheet();
  renderCompare(cmpLastData);
}
document.addEventListener("keydown", function (e) {
  if (e.key === "Escape" && document.getElementById("cmpSheetWrap").classList.contains("show")) closeCmpSheet();
});
/* 底部菜单下拉关闭：按住标题/拖动条往下拉，超过一小段松手关闭 */
(function () {
  var head = document.getElementById("cmpSheetHead"), sheet = document.getElementById("cmpSheet");
  if (!head || !sheet) return;
  var startY = null, dy = 0;
  head.addEventListener("touchstart", function (e) { startY = e.touches[0].clientY; dy = 0; sheet.style.transition = "none"; }, { passive: true });
  head.addEventListener("touchmove", function (e) {
    if (startY === null) return;
    dy = Math.max(0, e.touches[0].clientY - startY);
    sheet.style.transform = "translateY(" + dy + "px)";
  }, { passive: true });
  function end() {
    if (startY === null) return;
    startY = null; sheet.style.transition = "";
    if (dy > 70) closeCmpSheet(); else sheet.style.transform = "";
    dy = 0;
  }
  head.addEventListener("touchend", end, { passive: true });
  head.addEventListener("touchcancel", end, { passive: true });
})();
function renderCompare(d) {
  cmpLastData = d;
  var def = cmpMetricDef();
  var selServers = cmpSelectedServers(d);
  var selIds = {};
  selServers.forEach(function (s) { selIds[s.id] = true; });
  var chart = lineChart(selServers.map(function (s) {
    return { name: s.name, color: s.color, points: s.series };
  }), { from: d.from, to: d.to, bucket: d.bucket, range: d.range, height: 220, yFmt: def.yfmt });
  var legend = cmpLegendHTML(selServers.map(function (s) {
    return { name: s.name, color: s.color, extra: "平均 " + def.fmt(s.day_avg) };
  }));
  var byId = {};
  selServers.forEach(function (s) { byId[s.id] = s; });
  function rankCard(title, colLabel, field, ranking, bestTag, worstTag) {
    var rows = (ranking || []).map(function (id, i) {
      var s = byId[id]; if (!s) return "";
      var tag = "";
      if (ranking.length >= 2 && s[field] !== null && s[field] !== undefined) {
        if (i === 0) tag = '<span class="ranktag best">' + bestTag + '</span>';
        else if (i === ranking.length - 1) tag = '<span class="ranktag worst">' + worstTag + '</span>';
      }
      return '<tr><td><div class="rankname"><span class="nm"><span class="cdot" style="background:' + s.color + '"></span><span class="nmt">' + esc(s.name) + '</span></span>' + tag + '</div></td>' +
        '<td>' + (def.tfmt || def.fmt)(s[field]) + '</td><td>' + (def.tfmt || def.fmt)(s.day_avg) + '</td><td>' + (def.tfmt || def.fmt)(s.peak) + '</td></tr>';
    }).join("");
    return '<div class="chartcard"><div class="charthead"><span class="t">' + title + '</span></div>' +
      '<table class="ranktable"><tr><th>服务器</th><th><span class="hwrap">' + colLabel + '</span><span class="hwrap">平均</span></th><th><span class="hwrap">全天</span><span class="hwrap">平均</span></th><th>峰值</th></tr>' + rows + '</table></div>';
  }
  var note = (cmpMetric === "cpu" || cmpMetric === "tx_speed" || cmpMetric === "rx_speed")
    ? '<div class="cmpnote">这个指标比的是谁当时忙，不是性能。</div>' : "";
  document.getElementById("viewCompare").innerHTML =
    '<div class="topbar"><button class="backbtn" onclick="showView(\'home\')">‹ 返回</button>' +
    '<span class="viewtitle">全部对比</span>' +
    '<button type="button" class="cmpselbtn" onclick="openCmpSheet()">已选 ' + selServers.length + ' 台</button>' +
    segHTML(CMP_METRICS, cmpMetric, "setCmpMetric") +
    segHTML(RANGES, cmpRange, "setCmpRange", "rangeseg") + '</div>' + note +
    '<div class="chartcard"><div class="charthead"><span class="t">' + def.label + '</span>' +
    '<span class="note">北京时间：白天 08:00–18:00 · 晚高峰 20:00–23:00</span></div>' + legend + chart + '</div>' +
    rankCard("排名（晚高峰 20:00–23:00 平均，越小越好）", "晚高峰", "evening_avg", (d.ranking || []).filter(function (id) { return selIds[id]; }), "晚高峰最稳", "晚高峰最差") +
    rankCard("排名（白天 08:00–18:00 平均，越小越好）", "白天", "daytime_avg", (d.daytime_ranking || d.ranking || []).filter(function (id) { return selIds[id]; }), "白天最稳", "白天最差") + resourceCompareCard(selServers);
}
document.getElementById("cmpBtn").addEventListener("click", openCompare);
/* 手机左边缘右滑返回（跟手动画）：仅详情/对比页；横向锁定后才接管，
   上下滚动与点击不受影响，首页不生效。页面跟手右移，首页在底下视差露出；
   松手超过四成宽或快速轻扫则顺势返回，未过则弹回。 */
var swipeBusy = false;   /* 手势进行/动画中：60 秒自动刷新不重渲染 */
var edgeSwipe = null;
var swipeSuppressClickUntil = 0;
document.addEventListener("click", function (e) {
  if (Date.now() < swipeSuppressClickUntil) { e.preventDefault(); e.stopPropagation(); }
}, true);
function swipeCleanup(g, goHome) {
  if (!g || g.cleaned) return;
  g.cleaned = true;
  try {
    if (g.dim && g.dim.parentNode) g.dim.parentNode.removeChild(g.dim);
    [g.curEl, g.homeEl].forEach(function (el) {
      if (!el) return;
      el.style.position = ""; el.style.top = ""; el.style.left = ""; el.style.right = "";
      el.style.bottom = ""; el.style.padding = ""; el.style.overflow = "";
      el.style.background = ""; el.style.transform = ""; el.style.transition = "";
      el.style.boxShadow = ""; el.style.zIndex = ""; el.style.willChange = "";
    });
    document.body.style.minHeight = "";
    if (goHome) {
      g.curEl.classList.remove("on");
      g.homeEl.classList.add("on");
    } else {
      g.homeEl.classList.remove("on");
      g.curEl.classList.add("on");
      window.scrollTo(0, g.scrollY || 0);
    }
  } catch (err) {}
  edgeSwipe = null;
  swipeBusy = false;
  if (goHome) showView("home");
}
function swipeSetX(g, dx) {
  var p = Math.max(0, Math.min(1, dx / g.W));
  g.curEl.style.transform = "translate3d(" + dx + "px," + (-g.scrollY) + "px,0)";
  g.homeEl.style.transform = "translateX(" + (-30 + 30 * p) + "%)";
  g.dim.style.opacity = (0.25 * (1 - p)).toFixed(3);
}
function swipeSetup(g) {
  var homeEl = document.getElementById("viewHome");
  var curEl = document.getElementById(g.view === "detail" ? "viewDetail" : "viewCompare");
  var cs = getComputedStyle(document.body);
  g.homeEl = homeEl; g.curEl = curEl;
  g.scrollY = window.scrollY || 0;
  g.W = window.innerWidth || document.documentElement.clientWidth;
  /* 两页改 fixed 后文档高度会塌陷、滚动位置被钳到 0，先撑住高度 */
  document.body.style.minHeight = document.documentElement.scrollHeight + "px";
  homeEl.classList.add("on");
  [homeEl, curEl].forEach(function (el) {
    el.style.position = "fixed"; el.style.top = "0"; el.style.left = "0";
    el.style.right = "0"; el.style.bottom = "0";
    el.style.padding = cs.paddingTop + " " + cs.paddingRight + " " + cs.paddingBottom + " " + cs.paddingLeft;
    el.style.overflow = "hidden";
    el.style.background = cs.backgroundColor;
    el.style.willChange = "transform";
  });
  homeEl.style.zIndex = "40";
  curEl.style.zIndex = "42";
  curEl.style.boxShadow = "-12px 0 24px rgba(0,0,0,.18)";
  var dim = document.createElement("div");
  dim.style.cssText = "position:fixed;top:0;left:0;right:0;bottom:0;background:#000;opacity:.25;z-index:41;pointer-events:none;will-change:opacity";
  g.dim = dim;
  document.body.appendChild(dim);
  swipeSetX(g, 0);
}
function swipeFinish(g, goHome) {
  swipeSuppressClickUntil = Date.now() + 400;
  var done = false;
  function fin() { if (!done) { done = true; swipeCleanup(g, goHome); } }
  try {
    var tr = "transform .28s cubic-bezier(.32,.72,.35,1)";
    g.curEl.style.transition = tr;
    g.homeEl.style.transition = tr;
    g.dim.style.transition = "opacity .28s";
    g.curEl.addEventListener("transitionend", fin);
    swipeSetX(g, goHome ? g.W : 0);
    setTimeout(fin, 340);
  } catch (err) { fin(); }
}
document.addEventListener("touchstart", function (e) {
  if (swipeBusy || edgeSwipe) return;
  if (curView !== "detail" && curView !== "compare") return;
  if (e.touches.length !== 1) return;
  var t = e.touches[0];
  if (!t || t.clientX > 24) return;
  edgeSwipe = { id: t.identifier, view: curView, x0: t.clientX, y0: t.clientY, dx: 0, locked: false,
                samples: [{ x: t.clientX, t: Date.now() }] };
  /* 首页露出前先刷新成最新数据；编辑排序中不动，避免打断拖动状态 */
  if (!editMode) {
    fetch("/api/state").then(function (r) { return r.json(); }).then(function (d) { applyStateMeta(d); if (!editMode) render(d.servers || [], d.group_labels, d.home_groups); }).catch(function () {});
    fetch("/api/events").then(function (r) { return r.json(); }).then(renderEvents).catch(function () {});
    fetch("/api/pairing").then(function (r) { return r.json(); }).then(renderPairing).catch(function () {});
  }
}, { passive: true });
document.addEventListener("touchmove", function (e) {
  var g = edgeSwipe;
  if (!g) return;
  var t = null;
  for (var i = 0; i < e.touches.length; i++) if (e.touches[i].identifier === g.id) t = e.touches[i];
  if (!t) return;
  var dx = t.clientX - g.x0, dy = t.clientY - g.y0;
  if (!g.locked) {
    if (Math.abs(dy) > 10 && Math.abs(dy) >= Math.abs(dx)) { edgeSwipe = null; return; }  /* 竖滑意图：放行滚动 */
    if (dx <= 10 || dx <= Math.abs(dy)) return;
    try {
      g.locked = true;
      swipeBusy = true;
      swipeSetup(g);
    } catch (err) { swipeCleanup(g, false); return; }
  }
  if (e.cancelable) e.preventDefault();
  g.dx = Math.max(0, Math.min(g.W, dx));
  g.samples.push({ x: t.clientX, t: Date.now() });
  while (g.samples.length > 2 && Date.now() - g.samples[0].t > 120) g.samples.shift();
  try { swipeSetX(g, g.dx); } catch (err) { swipeCleanup(g, false); }
}, { passive: false });
function swipeEnd(e, cancelled) {
  var g = edgeSwipe;
  if (!g) return;
  var t = null;
  for (var i = 0; i < e.changedTouches.length; i++) if (e.changedTouches[i].identifier === g.id) t = e.changedTouches[i];
  if (!t) return;
  if (!g.locked) { edgeSwipe = null; return; }
  edgeSwipe = null;   /* 动画期间 swipeBusy 继续挡新触摸与自动刷新，cleanup 时释放 */
  g.dx = Math.max(0, Math.min(g.W, t.clientX - g.x0));
  g.samples.push({ x: t.clientX, t: Date.now() });
  while (g.samples.length > 1 && Date.now() - g.samples[0].t > 120) g.samples.shift();
  var v = 0, s = g.samples;
  if (s.length >= 2 && s[s.length - 1].t > s[0].t) v = (s[s.length - 1].x - s[0].x) / (s[s.length - 1].t - s[0].t);
  swipeFinish(g, !cancelled && (g.dx > g.W * 0.4 || v > 0.55));
}
document.addEventListener("touchend", function (e) { swipeEnd(e, false); }, { passive: true });
document.addEventListener("touchcancel", function (e) { swipeEnd(e, true); }, { passive: true });
var clickGuard = { x: 0, y: 0 };
gridEl.addEventListener("pointerdown", function (e) { clickGuard = { x: e.clientX, y: e.clientY }; });
gridEl.addEventListener("click", function (e) {
  if (Date.now() < suppressCardClickUntil) { suppressCardClickUntil = 0; return; }
  if (editMode) return;
  if (Math.abs(e.clientX - clickGuard.x) > 10 || Math.abs(e.clientY - clickGuard.y) > 10) return;
  if (e.target.closest("button")) return;
  var c = e.target.closest(".card");
  if (c) openDetail(c.getAttribute("data-id"));
});
tick();
setInterval(tick, 5000);
setInterval(function () {
  if (swipeBusy) return;
  if (curView === "detail") loadDetail();
  else if (curView === "compare") loadCompare();
}, 60000);

/* 自定日期选择器（同步 CF 版 v20261229.8）：iOS 原生日期框空值点开会
   默认填今天，所以日期是按钮 + 隐藏 ISO 值，只有点了具体某一天才写入；
   点空白处、下滑、取消或 Esc 都不填，原有日期没选就关也不变。 */
function parseYmd(val){var m=/^(\d{4})-(\d{2})-(\d{2})$/.exec(String(val||""));if(!m)return null;var y=+m[1],mo=+m[2]-1,d=+m[3];var dt=new Date(Date.UTC(y,mo,d));if(dt.getUTCFullYear()!==y||dt.getUTCMonth()!==mo||dt.getUTCDate()!==d)return null;return{y:y,m:mo,d:d};}
function fmtYmd(y,m,d){function p2(n){return String(n).padStart(2,"0");}return y+"-"+p2(m+1)+"-"+p2(d);}
function dateLabel(val){var p=parseYmd(val);return p?p.y+"年"+(p.m+1)+"月"+p.d+"日":"未设置";}
function dateField(id,title,val){var ok=parseYmd(val)?val:"";return '<input type="hidden" id="'+id+'" value="'+domEsc(ok)+'"><button type="button" class="datebtn'+(ok?"":" empty")+'" data-date-for="'+id+'" data-date-title="'+domEsc(title)+'" aria-label="'+domEsc(title)+'" onclick="openDatePicker(this)">'+domEsc(dateLabel(ok))+"</button>";}
function syncDateBtn(id){var inp=document.getElementById(id),btn=document.querySelector('[data-date-for="'+id+'"]');if(!inp||!btn)return;var ok=parseYmd(inp.value)?inp.value:"";inp.value=ok;btn.textContent=dateLabel(ok);btn.classList.toggle("empty",!ok);}
function setDateValue(id,val){var inp=document.getElementById(id);if(!inp)return;inp.value=parseYmd(val)?val:"";syncDateBtn(id);}
function bjToday(){var d=new Date(Date.now()+8*3600*1000);return{y:d.getUTCFullYear(),m:d.getUTCMonth(),d:d.getUTCDate()};}
var datePick={id:"",year:0,month:0,selected:""};
function openDatePicker(btn){
 var id=btn.getAttribute("data-date-for"),inp=document.getElementById(id);if(!inp)return;
 var cur=parseYmd(inp.value),today=bjToday();
 datePick={id:id,year:cur?cur.y:today.y,month:cur?cur.m:today.m,selected:cur?inp.value:""};
 document.getElementById("date_title").textContent=btn.getAttribute("data-date-title")||"选择日期";
 document.getElementById("date_jump").className="datejump";
 renderDatePicker();
 document.getElementById("date_wrap").className="datewrap show";
 document.body.style.overflow="hidden";
}
function closeDatePicker(){
 document.getElementById("date_wrap").className="datewrap";
 document.body.style.overflow="";
 datePick.id="";
}
function renderDatePicker(){
 var y=datePick.year,m=datePick.month,today=bjToday(),todayVal=fmtYmd(today.y,today.m,today.d);
 document.getElementById("date_month").textContent=y+"年"+(m+1)+"月";
 var yearSel=document.getElementById("date_year"),lo=Math.min(1990,y),hi=Math.max(2070,y),opts="";
 for(var yy=lo;yy<=hi;yy++)opts+='<option value="'+yy+'"'+(yy===y?" selected":"")+">"+yy+"年</option>";
 yearSel.innerHTML=opts;
 document.getElementById("date_month_sel").value=String(m);
 var first=new Date(Date.UTC(y,m,1)),offset=(first.getUTCDay()+6)%7,days=new Date(Date.UTC(y,m+1,0)).getUTCDate(),html="";
 for(var i=0;i<offset;i++)html+="<span></span>";
 for(var d=1;d<=days;d++){
  var val=fmtYmd(y,m,d),cls="dateday"+(val===todayVal?" today":"")+(val===datePick.selected?" sel":"");
  html+='<button type="button" class="'+cls+'" data-date-day="'+d+'" onclick="pickDateDay('+d+')" aria-label="'+y+"年"+(m+1)+"月"+d+'日">'+d+"</button>";
 }
 document.getElementById("date_grid").innerHTML=html;
 document.getElementById("date_clear").disabled=!datePick.selected;
 document.getElementById("date_hint").textContent=datePick.selected?("已选 "+dateLabel(datePick.selected)+"，点新日期才更换"):"今天只蓝圈标出，不会自动填";
}
function moveDateMonth(delta){
 var t=new Date(Date.UTC(datePick.year,datePick.month+delta,1));
 datePick.year=t.getUTCFullYear();datePick.month=t.getUTCMonth();renderDatePicker();
}
function toggleDateJump(){
 var j=document.getElementById("date_jump");
 j.className=j.className.indexOf("show")>=0?"datejump":"datejump show";
}
function jumpDate(){
 datePick.year=Number(document.getElementById("date_year").value);
 datePick.month=Number(document.getElementById("date_month_sel").value);
 renderDatePicker();
}
function pickDateDay(day){
 if(!datePick.id)return;
 setDateValue(datePick.id,fmtYmd(datePick.year,datePick.month,day));
 closeDatePicker();
}
function clearDatePick(){
 if(!datePick.id||!datePick.selected)return;
 setDateValue(datePick.id,"");
 closeDatePicker();
}
document.addEventListener("keydown",function(ev){
 if(ev.key==="Escape"&&document.getElementById("date_wrap").className.indexOf("show")>=0)closeDatePicker();
});
(function(){
 var handle=document.getElementById("date_handle"),startY=null;
 if(!handle)return;
 handle.addEventListener("touchstart",function(e){startY=e.touches[0].clientY;},{passive:true});
 handle.addEventListener("touchmove",function(e){
  if(startY===null)return;
  if(e.touches[0].clientY-startY>60){startY=null;closeDatePicker();}
 },{passive:true});
 handle.addEventListener("touchend",function(){startY=null;},{passive:true});
})();

var DOMAIN_DATA = null;
function domEsc(s) { return String(s == null ? "" : s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;"); }
function domVal(id) { var e = document.getElementById(id); return e ? e.value : ""; }
function renderDomains(dr) {
  if (!dr) return;
  DOMAIN_DATA = dr;
  var on = dr.enabled !== false;
  document.getElementById("domainStatus").innerHTML = on
    ? '<span class="ok">域名到期提醒 ✓</span>' : '<span class="off">域名到期提醒 ✕</span>';
  document.getElementById("domain_on").checked = on;
  document.getElementById("st_domain_on").textContent = on ? "开启" : "关闭";
  document.getElementById("domain_lead").value = dr.lead_months || 2;
  var list = dr.domains || [];
  document.getElementById("domain_list").innerHTML = list.length ? list.map(function (d) {
    return '<div class="domrow"><div class="domhead"><b>' + domEsc(d.domain) + '</b>' +
      '<button style="margin:0;flex:none" ' + (d.can_activate ? '' : 'disabled ') + 'data-id="' + d.id + '" onclick="activateDomain(this.dataset.id)">' + (d.last_activated_at && !d.can_activate ? '今年已激活 ✓' : '今年已激活') + '</button></div>' +
      '<input type="hidden" id="dm_domain_' + d.id + '" value="' + domEsc(d.domain) + '">' +
      '<div class="domdates">' + dateField("dm_start_" + d.id, "开始时间", d.start) + '<span>～</span>' + dateField("dm_expiry_" + d.id, "到期时间", d.expiry) + '</div>' +
      '<div class="dommeta">有效期 <b>' + domEsc(d.validity) + '</b> · 下次提醒：<b>' + domEsc(d.next_reminder) + '</b>' +
      (d.can_activate ? '' : '<br>' + domEsc(d.activate_from) + ' 开始提醒后「今年已激活」按钮才亮') +
      (d.last_activated_text ? '<br>上次点「已激活」：' + domEsc(d.last_activated_text) + '（北京时间）' : '') + '</div>' +
      '<button class="ghost" data-id="' + d.id + '" onclick="saveDomain(this.dataset.id)">保存修改</button>' +
      '<button class="danger" data-id="' + d.id + '" onclick="deleteDomain(this.dataset.id)">删除域名</button>' +
      (d.can_undo ? '<button class="ghost" style="color:#dc2626;border-color:#f0c9c9" data-id="' + d.id + '" onclick="undoDomain(this.dataset.id)">点错了，恢复上一周期（' + domEsc(d.prev_range) + '）</button>' : '') +
      '</div>';
  }).join("") : '<div class="dommeta" style="padding:10px 0">还没有添加域名，在下面手动添加。</div>';
}
function findDomain(id) { return ((DOMAIN_DATA || {}).domains || []).filter(function (x) { return x.id === id; })[0]; }
var domainModalCb = null;
function showDomainModal(title, html, okText, danger, cb) {
  document.getElementById("dm_title").textContent = title;
  document.getElementById("dm_text").innerHTML = html;
  var ok = document.getElementById("dm_ok");
  ok.textContent = okText; ok.className = danger ? "danger" : "";
  domainModalCb = cb;
  document.getElementById("domain_modal").className = "modalwrap show";
}
function closeDomainModal(yes) {
  document.getElementById("domain_modal").className = "modalwrap";
  var cb = domainModalCb; domainModalCb = null; if (cb) cb(yes);
}
function domainPost(body) {
  return fetch("/api/domain-reminders", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) })
    .then(function (r) { return r.json().then(function (d) { if (!r.ok) throw new Error(d.error || "保存失败"); return d; }); })
    .then(function (d) { renderDomains(d.domain_reminders); return d; });
}
function toggleDomainReminders(input) {
  var on = input.checked;
  if (!on) {
    input.checked = true;
    showDomainModal("确定关闭域名到期提醒？", "关闭后，域名到期前不再发 Telegram 和方糖提醒，可能错过激活时间，域名会失效。", "确定关闭", true, function (yes) {
      if (!yes) return;
      input.disabled = true;
      domainPost({ action: "toggle", enabled: false }).catch(function (e) { renderDomains(DOMAIN_DATA); alert(e.message); })
        .then(function () { input.disabled = false; });
    });
    return;
  }
  input.disabled = true;
  domainPost({ action: "toggle", enabled: true }).catch(function (e) { input.checked = false; alert(e.message); })
    .then(function () { input.disabled = false; });
}
function saveDomainLead() {
  domainPost({ action: "lead", lead_months: Number(domVal("domain_lead") || 2) }).catch(function (e) { alert(e.message); });
}
function addDomain() {
  domainPost({ action: "add", domain: domVal("nd_domain").trim(), start: domVal("nd_start"), expiry: domVal("nd_expiry") })
    .then(function () { document.getElementById("nd_domain").value = ""; setDateValue("nd_start", ""); setDateValue("nd_expiry", ""); })
    .catch(function (e) { alert(e.message); });
}
function saveDomain(id) {
  domainPost({ action: "update", id: id, domain: domVal("dm_domain_" + id).trim(), start: domVal("dm_start_" + id), expiry: domVal("dm_expiry_" + id) })
    .catch(function (e) { alert(e.message); });
}
function deleteDomain(id) {
  var d = findDomain(id); if (!d) return;
  showDomainModal("删除这个域名？", domEsc(d.domain) + "（" + domEsc(d.start) + " ～ " + domEsc(d.expiry) + "）<br>删除后不再提醒这个域名。", "确定删除", true, function (yes) {
    if (!yes) return;
    domainPost({ action: "delete", id: id }).catch(function (e) { alert(e.message); });
  });
}
function activateDomain(id) {
  var d = findDomain(id); if (!d || !d.can_activate) return;
  showDomainModal("确认今年已激活？",
    domEsc(d.domain) + "<br>" + domEsc(d.start) + " ～ " + domEsc(d.expiry) + "<br>↓ 滚到下一周期 ↓<br><b>" + domEsc(d.next_cycle.start) + " ～ " + domEsc(d.next_cycle.expiry) + "</b><br>确认后本轮提醒停止。请确认你已经在域名网站激活成功。",
    "已激活，确认", false, function (yes) {
      if (!yes) return;
      domainPost({ action: "activate", id: id }).catch(function (e) { alert(e.message); });
    });
}
function undoDomain(id) {
  domainPost({ action: "undo", id: id }).catch(function (e) { alert(e.message); });
}
function loadDomains() {
  fetch("/api/domain-reminders").then(function (r) { return r.json(); })
    .then(function (d) { renderDomains(d.domain_reminders); }).catch(function () {});
}
/* 首页分组卡（旧版没有网页设置页，放首页最下面，和域名卡一样）：
   分组名保存、自定义分组增删改、选服务器弹层。甲骨文/AWS 分组名栏
   只在有对应服务器时显示（判定和首页按种类一致），隐藏时输入框还在
   页面里，保存不会清掉以前填好的名字。5 秒刷新只在数据变了且没在
   卡里打字时才重画，不打断输入。 */
var groupCardSig = "";
function groupMsg(text, err) {
  var m = document.getElementById("group_msg");
  if (m) { m.textContent = text || ""; m.className = "groupmsg" + (err ? " err" : ""); }
}
function groupPost(path, body) {
  return fetch(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) })
    .then(function (r) { return r.json().then(function (d) { if (!r.ok) throw new Error(d.error || "保存失败"); return d; }); });
}
function syncGroupCard(servers) {
  var card = document.getElementById("group_card");
  if (!card) return;
  var sig = JSON.stringify([groupLabels, homeGroups,
    (servers || []).map(function (s) { return [s.id, s.display_name || s.name || s.id, serverKind(s)]; })]);
  if (sig === groupCardSig) return;
  var ae = document.activeElement;
  if (ae && card.contains(ae) && (ae.tagName === "INPUT" || ae.tagName === "TEXTAREA")) return;
  if (document.getElementById("group_wrap").className.indexOf("show") >= 0) return;
  groupCardSig = sig;
  document.getElementById("s_gl_oracle").value = groupLabels.oracle || "";
  document.getElementById("s_gl_aws").value = groupLabels.aws || "";
  document.getElementById("s_gl_vps").value = groupLabels.vps || "";
  document.getElementById("s_gl_oracle_wrap").style.display =
    (servers || []).some(function (s) { return serverKind(s) === "oracle"; }) ? "" : "none";
  document.getElementById("s_gl_aws_wrap").style.display =
    (servers || []).some(function (s) { return serverKind(s) === "aws"; }) ? "" : "none";
  renderCustomGroups();
}
function renderCustomGroups() {
  var box = document.getElementById("custom_groups");
  if (!box) return;
  var list = homeGroups.custom || [];
  box.innerHTML = list.length ? list.map(function (g, i) {
    return '<div class="cgrow"><input type="text" value="' + esc(g.name) + '" maxlength="32" aria-label="分组名" onchange="renameGroup(' + i + ',this.value)">' +
      '<button type="button" class="ghost" onclick="openGroupSheet(' + i + ')">选服务器（' + (g.members || []).length + ' 台）</button>' +
      '<button type="button" class="danger" onclick="deleteGroup(' + i + ')">删除</button></div>';
  }).join("") : "<small>还没有自定义分组，点下面「＋ 新增分组」建一个。</small>";
}
function saveGroupLabels() {
  var labels = {
    oracle: document.getElementById("s_gl_oracle").value,
    aws: document.getElementById("s_gl_aws").value,
    vps: document.getElementById("s_gl_vps").value
  };
  groupPost("/api/settings/group-labels", { group_labels: labels }).then(function (d) {
    if (d.group_labels) groupLabels = d.group_labels;
    groupCardSig = "";
    groupMsg("分组名已保存，首页「按种类」里看");
    if (lastRenderArgs) render(lastRenderArgs[0], groupLabels, homeGroups);
  }).catch(function (e) { groupMsg(e.message, 1); });
}
function saveGroups(okText) {
  groupPost("/api/settings/groups", { home_groups: homeGroups }).then(function (d) {
    if (d.home_groups) homeGroups = d.home_groups;
    groupCardSig = "";
    groupMsg(okText || "分组已保存");
    if (lastRenderArgs) render(lastRenderArgs[0], groupLabels, homeGroups);
  }).catch(function (e) { groupMsg(e.message, 1); tick(); });
}
function renameGroup(i, name) {
  var g = (homeGroups.custom || [])[i];
  if (!g) return;
  name = String(name || "").replace(/\s+/g, " ").trim().slice(0, 32);
  if (!name) { groupMsg("分组名不能为空", 1); renderCustomGroups(); return; }
  g.name = name;
  saveGroups("分组名已保存");
}
function deleteGroup(i) {
  var g = (homeGroups.custom || [])[i];
  if (!g) return;
  if (!confirm("删除分组「" + g.name + "」？组里的服务器会回到原来的自动分组。")) return;
  homeGroups.custom.splice(i, 1);
  saveGroups("分组已删除，服务器已回原分组");
}
var groupPick = { idx: -1, sel: {} };
function openGroupSheet(idx) {
  var g = idx >= 0 ? (homeGroups.custom || [])[idx] : null;
  groupPick = { idx: idx, sel: {} };
  (g ? (g.members || []) : []).forEach(function (id) { groupPick.sel[id] = 1; });
  document.getElementById("group_title").textContent = g ? ("选服务器 · " + g.name) : "新增分组";
  document.getElementById("group_name").value = g ? g.name : "";
  document.getElementById("group_search").value = "";
  renderGroupRows();
  document.getElementById("group_wrap").className = "datewrap show";
  document.body.style.overflow = "hidden";
}
function closeGroupSheet() {
  document.getElementById("group_wrap").className = "datewrap";
  document.body.style.overflow = "";
}
function renderGroupRows() {
  var q = String(document.getElementById("group_search").value || "").trim().toLowerCase();
  var rows = (lastServers || []).filter(function (sv) {
    return !q || ((sv.display_name || sv.name || sv.id) + " " + sv.id).toLowerCase().indexOf(q) >= 0;
  });
  document.getElementById("group_rows").innerHTML = rows.length ? rows.map(function (sv) {
    var on = !!groupPick.sel[sv.id];
    var suffix = String(sv.name || "").trim() ? "（" + esc(sv.id) + "）" : "";
    return '<button type="button" class="grouprow" onclick="toggleGroupPick(\'' + esc(sv.id) + '\')"><span class="gname">' +
      esc(sv.display_name || sv.name || sv.id) + suffix + '</span><span class="gcheck">' + (on ? "✓" : "") + "</span></button>";
  }).join("") : "<small>没有符合的服务器</small>";
  var n = Object.keys(groupPick.sel).length;
  document.getElementById("group_done").textContent = (groupPick.idx >= 0 ? "完成" : "创建分组") + "（" + n + " 台）";
}
function toggleGroupPick(id) {
  if (groupPick.sel[id]) delete groupPick.sel[id]; else groupPick.sel[id] = 1;
  renderGroupRows();
}
function confirmGroupSheet() {
  var name = String(document.getElementById("group_name").value || "").replace(/\s+/g, " ").trim().slice(0, 32);
  if (!name) { groupMsg("先填分组名", 1); document.getElementById("group_name").focus(); return; }
  var members = Object.keys(groupPick.sel);
  homeGroups.custom = homeGroups.custom || [];
  homeGroups.custom.forEach(function (g, i) {
    if (i !== groupPick.idx) g.members = (g.members || []).filter(function (id) { return members.indexOf(id) < 0; });
  });
  if (groupPick.idx >= 0) {
    homeGroups.custom[groupPick.idx].name = name;
    homeGroups.custom[groupPick.idx].members = members;
  } else {
    homeGroups.custom.push({ id: "g" + Date.now().toString(36) + Math.random().toString(36).slice(2, 7), name: name, members: members });
  }
  closeGroupSheet();
  saveGroups(groupPick.idx >= 0 ? "分组已保存" : "分组已创建，首页「按种类」里看");
}
document.addEventListener("keydown", function (ev) {
  if (ev.key === "Escape" && document.getElementById("group_wrap").className.indexOf("show") >= 0) closeGroupSheet();
});

/* 补货提醒：首页按钮开底部弹出层；总开关/每档开关拨动自动保存；
   新增先贴库存页地址自动获取，字段可手改。 */
var restockCfg = null;
var restockAdd = null;
var restockChecking = false;
var restockPollTimer = null;
function setRestockUnseen(n) {
  var b = document.getElementById("restockBtn");
  if (b) b.classList.toggle("unseen", Number(n) > 0);
}
function syncRestockBtn() {
  if (!restockCfg) return;
  var n = restockCfg.unseen_count !== undefined ? restockCfg.unseen_count
    : restockCfg.plans.filter(function (p) { return p.unseen; }).length;
  setRestockUnseen(n);
}
function rBj(ts) {
  if (!ts) return "还没查过";
  var d = new Date((Number(ts) + 8 * 3600) * 1000);
  var p = function (n) { return String(n).padStart(2, "0"); };
  return p(d.getUTCMonth() + 1) + "-" + p(d.getUTCDate()) + " " + p(d.getUTCHours()) + ":" + p(d.getUTCMinutes());
}
function rSwitch(checked, onchange, label) {
  return '<label class="evswitch" aria-label="' + esc(label) + '"><input type="checkbox"' +
    (checked ? " checked" : "") + ' onchange="' + onchange + '"><span class="track"></span><span class="knob"></span></label>';
}
function rPost(body) {
  return fetch("/api/restock", { method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body) }).then(function (r) { return r.json(); });
}
function openRestock() {
  var wrap = document.getElementById("restockWrap");
  wrap.classList.add("show"); wrap.setAttribute("aria-hidden", "false");
  document.body.style.overflow = "hidden";
  restockAdd = null;
  fetch("/api/restock").then(function (r) { return r.json(); }).then(function (d) {
    restockCfg = d.restock; syncRestockBtn(); renderRestock();
    if ((restockCfg.probe_tasks || []).length) restockPollStart();
  }).catch(function () {
    document.getElementById("restockBody").innerHTML = '<div class="rsub">加载失败，关掉重开试试</div>';
  });
}
function restockPollStart() {
  if (restockPollTimer) return;
  restockPollTimer = setInterval(function () {
    var wrap = document.getElementById("restockWrap");
    if (!wrap.classList.contains("show") || restockAdd || restockChecking) return;
    if (!restockCfg || !(restockCfg.probe_tasks || []).length) { restockPollStop(); return; }
    fetch("/api/restock", { cache: "no-store" }).then(function (r) { return r.json(); }).then(function (d) {
      if (d && d.restock) { restockCfg = d.restock; syncRestockBtn(); renderRestock(); }
      if (!restockCfg || !(restockCfg.probe_tasks || []).length) restockPollStop();
    }).catch(function () {});
  }, 10000);
}
function restockPollStop() {
  if (restockPollTimer) { clearInterval(restockPollTimer); restockPollTimer = null; }
}
function checkRestockNow() {
  if (restockChecking) return;
  restockChecking = true; renderRestock();
  rPost({ action: "check_now" }).then(function (d) {
    restockChecking = false;
    if (d && d.restock) { restockCfg = d.restock; syncRestockBtn(); }
    renderRestock();
    if (d && d.error) alert(d.error);
    if (restockCfg && (restockCfg.probe_tasks || []).length) restockPollStart();
  }).catch(function () {
    restockChecking = false; renderRestock(); alert("检查失败，再试一次");
  });
}
function closeRestock() {
  var wrap = document.getElementById("restockWrap");
  wrap.classList.remove("show"); wrap.setAttribute("aria-hidden", "true");
  document.body.style.overflow = "";
  restockPollStop();
}
function renderRestock() {
  var c = restockCfg; if (!c) return;
  if (restockAdd) { renderRestockAdd(); return; }
  var rows = c.plans.map(function (p) {
    var st = p.last_result === "unknown"
      ? '<span class="rstatus unknown">无法识别</span>'
      : p.status === "in" ? '<span class="rstatus in">有货</span>'
      : p.status === "out" ? '<span class="rstatus out">售罄</span>'
      : '<span class="rstatus unknown">未查</span>';
    if (p.last_result === "unknown") st = '<span class="rstcol">' + st + '<span class="rerr">' + esc(p.last_error || "等下一轮检查确认原因") + (p.last_diag ? '<br>' + esc(p.last_diag) : '') + '</span><button type="button" class="rfix" onclick="event.stopPropagation();fixRestockPlan(this,\'' + esc(p.id) + '\')">修复</button></span>';
    var newMark = p.unseen
      ? '<button type="button" class="rnew" onclick="event.stopPropagation();ackRestockPlan(\'' + esc(p.id) + '\')">🟢 新货上架 · 点我确认</button>'
      : "";
    var meta = [p.note, p.price !== null && p.price !== undefined ? "$" + p.price + "/年" : ""]
      .filter(Boolean).join(" · ");
    var coupon = p.coupon
      ? '<div><button type="button" class="rcoupon" onclick="event.stopPropagation();copyRestockCoupon(this,\'' + esc(p.id) + '\')">优惠码 <b>' + esc(p.coupon) + '</b> · 点我复制</button></div>'
      : '<div class="rmeta">优惠码：暂无</div>';
    var openUrl = /^https?:\/\//i.test(p.order_url || "") ? p.order_url
      : (/^https?:\/\//i.test(p.stock_url || "") ? p.stock_url : "");
    var openBtn = openUrl ? '<a class="ropen" href="' + esc(openUrl) + '" target="_blank" rel="noopener noreferrer" onclick="event.stopPropagation()">打开↗</a>' : "";
    return '<div class="rrow plan" onclick="openRestockEdit(\'' + esc(p.id) + '\')">' +
      '<div class="grow"><div class="rname">' + esc(p.name) + '</div>' +
      (meta ? '<div class="rmeta">' + esc(meta) + '</div>' : "") + coupon + newMark + '</div>' +
      '<div class="racts"><div class="ract1">' + st + '</div>' +
      '<div class="ract2"><span onclick="event.stopPropagation()">' +
      rSwitch(p.enabled, "toggleRestockPlan(\'" + esc(p.id) + "\', this.checked)", p.name + "开关") + '</span></div>' +
      '<div class="ract3">' + openBtn +
      '<button type="button" class="redit" onclick="event.stopPropagation();openRestockEdit(\'' + esc(p.id) + '\')">编辑</button>' +
      '<button type="button" class="rdel" onclick="event.stopPropagation();deleteRestockPlan(\'' + esc(p.id) + '\')">删除</button></div></div></div>';
  }).join("");
  document.getElementById("restockBody").innerHTML =
    '<div class="rsub">售罄变有货时通知：先方糖，方糖当天免费额度用完改 Telegram。持续有货不重复发。' +
    '每档开关单独控制，关掉只停盯这一档。</div>' +
    '<div class="rcard">' +
    '<div class="rrow"><div class="grow"><div class="rname">补货提醒总开关</div>' +
    '<div class="rmeta">关掉全部停查停通知，每档开关状态保留</div></div>' +
    rSwitch(c.enabled, "toggleRestockMaster(this.checked)", "补货提醒总开关") + '</div>' +
    '<div class="rrow"><div class="grow"><div class="rname">检查间隔</div>' +
    '<div class="rmeta">默认 20 分钟，可调 5–120 分钟</div></div>' +
    '<div class="rstep"><button type="button" onclick="stepRestockInterval(-5)">−</button>' +
    '<b>' + c.interval_min + ' 分钟</b>' +
    '<button type="button" onclick="stepRestockInterval(5)">＋</button></div></div>' +
    '<div class="rrow"><div class="grow"><div class="rmeta">不用等自动检查，点一下马上查一轮（含探针代查）</div></div>' +
    '<button type="button" class="rcheck" onclick="checkRestockNow()"' +
    (restockChecking || !c.enabled ? " disabled" : "") + '>' +
    (restockChecking ? "检查中…" : "立即检查") + '</button></div>' +
    '</div>' +
    '<div class="rcard">' + (rows || '<div class="rrow"><div class="grow rmeta">还没有盯货套餐，点下面新增</div></div>') + '</div>' +
    '<button type="button" class="radd" onclick="openRestockAdd()">＋ 新增盯货套餐</button>' +
    '<div class="rtimes">上次检查：' + rBj(c.last_check_at) + ' · 下次约 ' +
    (c.enabled ? rBj(c.next_check_at) : "总开关已关") + '（北京时间）</div>';
}
function applyRestock(d) {
  if (d && d.restock) { restockCfg = d.restock; syncRestockBtn(); renderRestock(); }
  else if (d && d.error) alert(d.error);
}
function toggleRestockMaster(on) {
  rPost({ action: "toggle_master", enabled: on }).then(applyRestock)
    .catch(function () { alert("保存失败，再试一次"); renderRestock(); });
}
function toggleRestockPlan(id, on) {
  rPost({ action: "toggle_plan", id: id, enabled: on }).then(applyRestock)
    .catch(function () { alert("保存失败，再试一次"); renderRestock(); });
}
function stepRestockInterval(delta) {
  var mins = Math.min(120, Math.max(5, restockCfg.interval_min + delta));
  if (mins === restockCfg.interval_min) return;
  rPost({ action: "set_interval", interval_min: mins }).then(applyRestock)
    .catch(function () { alert("保存失败，再试一次"); });
}
function deleteRestockPlan(id) {
  var p = restockCfg.plans.filter(function (x) { return x.id === id; })[0];
  if (!confirm("删除「" + (p ? p.name : id) + "」？删掉后不再盯这一档。")) return;
  rPost({ action: "delete_plan", id: id }).then(applyRestock)
    .catch(function () { alert("删除失败，再试一次"); });
}
function copyRestockCoupon(btn, id) {
  var p = restockCfg.plans.filter(function (x) { return x.id === id; })[0];
  if (!p || !p.coupon) return;
  var done = function () {
    if (!btn) return;
    var old = btn.innerHTML;
    btn.innerHTML = "已复制 ✓";
    setTimeout(function () { btn.innerHTML = old; }, 1600);
  };
  var fallback = function () {
    var ta = document.createElement("textarea");
    ta.value = p.coupon; ta.style.position = "fixed"; ta.style.opacity = "0";
    document.body.appendChild(ta); ta.select();
    try { document.execCommand("copy"); done(); } catch (e) { alert("优惠码：" + p.coupon); }
    document.body.removeChild(ta);
  };
  if (navigator.clipboard && navigator.clipboard.writeText)
    navigator.clipboard.writeText(p.coupon).then(done).catch(fallback);
  else fallback();
}
function ackRestockPlan(id) {
  rPost({ action: "ack_plan", id: id }).then(applyRestock)
    .catch(function () { alert("确认失败，再试一次"); });
}
function fixRestockPlan(btn, id) {
  if (btn.disabled) return;
  btn.disabled = true; btn.textContent = "修复中…";
  rPost({ action: "fix_plan", id: id }).then(function (d) {
    if (d && d.restock) { restockCfg = d.restock; syncRestockBtn(); renderRestock(); }
    if (d && d.error) alert(d.error);
    var fp = restockCfg && restockCfg.plans.filter(function (x) { return x.id === id; })[0];
    if (fp && fp.last_result === "unknown" && !d.error) alert("已重查，还是无法识别：" + (fp.last_error || "等探针回传") + "。探针回传后会自动刷新。");
    if (restockCfg && (restockCfg.probe_tasks || []).length) restockPollStart();
  }).catch(function () { btn.disabled = false; btn.textContent = "修复"; alert("修复失败，再试一次"); });
}
function openRestockEdit(id) {
  var p = restockCfg.plans.filter(function (x) { return x.id === id; })[0];
  if (!p) return;
  restockAdd = { id: p.id, stock_url: p.stock_url, name: p.name, note: p.note || "",
    price: p.price === null || p.price === undefined ? "" : p.price,
    status: p.status || "unknown", coupon: p.coupon || "",
    coupon_note: p.coupon_note || "", order_url: p.order_url || "",
    msg: "", fetched: false };
  renderRestockAdd();
}
function openRestockAdd() {
  restockAdd = { stock_url: "", name: "", note: "", price: "", status: "unknown",
    coupon: "", coupon_note: "", order_url: "", msg: "", fetched: false };
  renderRestockAdd();
}
function rField(id) { var el = document.getElementById(id); return el ? el.value.trim() : ""; }
function renderRestockAdd() {
  var a = restockAdd;
  var auto = a.fetched ? '<span class="auto">自动获取 · 可改</span>' : "";
  document.getElementById("restockBody").innerHTML =
    '<div class="rform">' +
    '<div class="rname" style="font-size:16px;margin-bottom:2px">' +
    (a.id ? "编辑盯货套餐" : "新增盯货套餐") + '</div>' +
    '<label>库存页地址</label>' +
    '<input id="rStockUrl" type="url" placeholder="先粘贴库存页 / 套餐页地址，按回车自动获取" value="' + esc(a.stock_url) + '" onkeydown="if(event.key===\'Enter\'){event.preventDefault();fetchRestockInfo()}">' +
    '<div class="rbtnrow"><button type="button" class="grey" id="rFetchBtn" onclick="fetchRestockInfo()">自动获取信息</button></div>' +
    '<label>或者粘贴页面文字解析</label>' +
    '<textarea id="rPaste" rows="3" placeholder="从商家页面复制套餐那段文字粘贴到这里，再点下面解析" style="resize:vertical">' + esc(a.paste || "") + '</textarea>' +
    '<div class="rbtnrow"><button type="button" class="grey" id="rPasteBtn" onclick="parsePastedRestock()">解析粘贴文字</button></div>' +
    '<div class="rmsg' + (a.msgOk ? " ok" : "") + '" id="rMsg" role="alert">' + esc(a.msg) + '</div>' +
    '<div class="rsub" style="margin-top:8px">点一下（或在地址框按回车）自动填下面几项，填错的直接改，以你改的为准。' +
    '优惠码只在添加时和有货上架时搜。</div>' +
    '<label>套餐名' + auto + '</label><input id="rName" value="' + esc(a.name) + '" placeholder="例如：绿云 BudgetKVMAZ-2">' +
    '<label>机房 / 配置说明' + auto + '</label><input id="rNote" value="' + esc(a.note) + '" placeholder="例如：凤凰城 · 2核4G · 4TB">' +
    '<div class="half"><div><label>价格（美元/年）<span class="auto">自动 · 可改</span></label>' +
    '<input id="rPrice" type="number" min="0" step="0.01" value="' + esc(a.price) + '" placeholder="没获取到，手动填"></div>' +
    '<div><label>当前库存<span class="auto">自动 · 可改</span></label><select id="rStatus">' +
    '<option value="unknown"' + (a.status === "unknown" ? " selected" : "") + '>未查/无法识别</option>' +
    '<option value="out"' + (a.status === "out" ? " selected" : "") + '>售罄</option>' +
    '<option value="in"' + (a.status === "in" ? " selected" : "") + '>有货</option></select></div></div>' +
    '<label>优惠码' + auto + '</label><input id="rCoupon" value="' + esc(a.coupon) + '" placeholder="暂无（页面有就自动显示）">' +
    '<label>下单链接' + auto + '</label><input id="rOrderUrl" type="url" value="' + esc(a.order_url) + '" placeholder="通知里点开直接下单（可留空）">' +
    '<div class="rbtnrow"><button type="button" class="grey" onclick="restockAdd=null;renderRestock()">取消</button>' +
    '<button type="button" class="blue" onclick="saveRestockAdd()">' +
    (a.id ? "保存修改" : "保存并开始盯") + '</button></div>' +
    '</div>';
}
function syncRestockForm() {
  if (!restockAdd) return;
  restockAdd.stock_url = rField("rStockUrl"); restockAdd.name = rField("rName");
  restockAdd.note = rField("rNote"); restockAdd.price = rField("rPrice");
  restockAdd.status = rField("rStatus"); restockAdd.coupon = rField("rCoupon");
  restockAdd.order_url = rField("rOrderUrl");
  var pasteEl = document.getElementById("rPaste");
  if (pasteEl) restockAdd.paste = pasteEl.value;
}
function fetchRestockInfo() {
  syncRestockForm();
  var url = restockAdd.stock_url;
  if (!url) { restockAdd.msgOk = false; restockAdd.msg = "先粘贴库存页地址，再点自动获取"; renderRestockAdd();
    var u0 = document.getElementById("rStockUrl"); if (u0) { u0.classList.add("rbad"); u0.focus(); } return; }
  restockAdd.msgOk = false; restockAdd.msg = "获取中…正在读取库存页，稍等几秒";
  renderRestockAdd();
  var btn = document.getElementById("rFetchBtn");
  if (btn) { btn.disabled = true; btn.textContent = "获取中…"; }
  fetch("/api/restock/fetch-info", { method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ url: url }) }).then(function (r) { return r.json(); }).then(function (d) {
    if (d.pending && d.nonce) {
      restockAdd.msgOk = false;
      restockAdd.msg = "面板抓不到这个页面，已下发探针代抓，探针获取中…（探针约一分钟上报一次，领取加回传最长约三分钟，先别关）";
      renderRestockAdd();
      var started = Date.now(), late = false, lastStage = "";
      var poll = function () {
        if (!restockAdd) return;
        fetch("/api/restock/fetch-info?nonce=" + encodeURIComponent(d.nonce))
          .then(function (r) { return r.json(); }).then(function (pd) {
            if (!restockAdd) return;
            var elapsed = (Date.now() - started) / 1000;
            if (pd.pending) {
              if (elapsed < 300) {
                var stageMsg = "探针代抓中：" + (pd.stage_text || "等待探针回传…") + "，先别关";
                if (stageMsg !== lastStage) { lastStage = stageMsg; syncRestockForm();
                  restockAdd.msgOk = false; restockAdd.msg = stageMsg; renderRestockAdd(); }
                setTimeout(poll, 3000);
              } else if (elapsed < 900) {
                if (!late) { late = true; syncRestockForm(); restockAdd.msgOk = false;
                  restockAdd.msg = "探针代抓还没回传，可以先手动填写；表单开着时回传到了会自动补上没填的项";
                  renderRestockAdd(); }
                setTimeout(poll, 15000);
              } else {
                syncRestockForm(); restockAdd.msgOk = false;
                restockAdd.msg = "探针代抓超时没回传，手动填写下面几项再保存";
                renderRestockAdd();
              }
              return;
            }
            if (late) { syncRestockForm(); applyFetchInfo(pd, true); }
            else applyFetchInfo(pd);
          }).catch(function () {
            if ((Date.now() - started) / 1000 < 900) setTimeout(poll, late ? 15000 : 3000);
          });
      };
      setTimeout(poll, 3000);
      return;
    }
    applyFetchInfo(d);
  }).catch(function () {
    restockAdd.msgOk = false;
    restockAdd.msg = "自动获取失败：网络请求没成功，可以手动填写下面几项再保存";
    renderRestockAdd();
  });
}
function parsePastedRestock() {
  syncRestockForm();
  var text = (restockAdd.paste || "").trim();
  if (!text) { restockAdd.msgOk = false;
    restockAdd.msg = "先把商家页面文字粘贴到上面框里，再点解析";
    renderRestockAdd();
    var p0 = document.getElementById("rPaste");
    if (p0) { p0.classList.add("rbad"); p0.focus(); }
    return; }
  restockAdd.msgOk = false; restockAdd.msg = "解析中…";
  renderRestockAdd();
  fetch("/api/restock/parse-text", { method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ text: text, url: restockAdd.stock_url || "" }) })
    .then(function (r) { return r.json(); })
    .then(function (d) { if (restockAdd) applyFetchInfo(d); })
    .catch(function () { if (!restockAdd) return;
      restockAdd.msgOk = false;
      restockAdd.msg = "解析失败：网络请求没成功，可以手动填写下面几项再保存";
      renderRestockAdd(); });
}
function rIsLabelName(n) { var t = String(n || "").replace(/&mdash;|&ndash;/gi, "—").trim(); if (/^(?:create|deploy|order|configure|checkout|buy|创建|新建|部署|订购|购买|配置|开通)\s*(?:a\s+|the\s+|your\s+|new\s+)?(?:vps|server|instance|服务器|实例|主机|云服务器)\b/i.test(t)) return true; return /^(?:cores?|cpu|vcpu|vcore|ram|memory|storage|disk|ssd|nvme|bandwidth|transfer|traffic|port|ipv4|ipv6|location|datacenter|region|os|内存|硬盘|存储|带宽|流量|端口|机房|数据中心|位置|操作系统)(?:\s*[:：]?\s*\d+(?:\.\d+)?\s*(?:GB|TB|MB|G|T)?)?$/i.test(String(n || "").trim()) || /^\d+(?:\.\d+)?\s*(?:GB|TB|MB|G|T)?\s*(?:cores?|cpu|ram|storage|bandwidth)$/i.test(String(n || "").trim()); }
function rConfigMissing(note) {
  var t = String(note || ""); var miss = [];
  if (!/\d+\s*(?:核|vCPU|vCore|CPU|cores?)\b/i.test(t) && !/\d+C\d+G/i.test(t)) miss.push("CPU");
  if (!/核\s*\d+(?:\.\d+)?\s*G/i.test(t) && !/\d+C\d+G/i.test(t) && !/\d+(?:\.\d+)?\s*G(?:B)?\s*(?:内存|RAM|Memory)/i.test(t) && !/(?:内存|RAM|Memory)\s*[:：]?\s*\d/i.test(t)) miss.push("内存");
  if (!/\d+\s*G(?:B)?[^·]{0,10}(?:SSD|NVMe|固态硬盘|硬盘|磁盘|Disk|Storage)/i.test(t) && !/(?:SSD|NVMe|固态硬盘|硬盘|磁盘|Disk|Storage)[^·]{0,10}\d/i.test(t)) miss.push("磁盘");
  if (!/Gbps|Mbps|Gb\/s|Mb\/s|带宽|端口/i.test(t)) miss.push("带宽");
  if (!/\d+(?:\.\d+)?\s*(?:TB|GB)\s*(?:\/\s*月|月|流量|Bandwidth|Transfer)/i.test(t) && !/月流量|流量\s*[:：]?\s*\d/i.test(t)) miss.push("月流量");
  return miss;
}
function applyFetchInfo(d, lateOnlyEmpty) {
    if (d.error && !d.info) { restockAdd.msgOk = false; restockAdd.msg = "自动获取失败：" + d.error; renderRestockAdd(); return; }
    var i = d.info || {};
    restockAdd.fetched = true;
    var filled = [];
    if (i.name && !rIsLabelName(i.name) && !(lateOnlyEmpty && restockAdd.name && !rIsLabelName(restockAdd.name))) { restockAdd.name = i.name; filled.push("套餐名"); }
    if (i.note && !(lateOnlyEmpty && restockAdd.note)) { restockAdd.note = i.note; filled.push("机房/配置"); }
    if (i.price !== null && i.price !== undefined && !(lateOnlyEmpty && restockAdd.price !== "" && restockAdd.price !== null && restockAdd.price !== undefined)) { restockAdd.price = i.price; filled.push("价格"); }
    if (i.status && i.status !== "unknown" && !(lateOnlyEmpty && restockAdd.status && restockAdd.status !== "unknown")) { restockAdd.status = i.status; filled.push("当前库存"); }
    else if (i.status) restockAdd.status = i.status;
    if (i.coupon) filled.push("优惠码");
    restockAdd.coupon = i.coupon || restockAdd.coupon || "";
    restockAdd.coupon_note = i.coupon_note || "";
    if (i.order_url && !(lateOnlyEmpty && restockAdd.order_url)) { restockAdd.order_url = i.order_url; filled.push("下单链接"); }
    var miss = (i.missing && i.missing.length) ? "没获取到：" + i.missing.join("、") + "，手动补上再保存" : "";
    var cfgMiss = rConfigMissing(restockAdd.note);
    if (cfgMiss.length) miss += (miss ? "。" : "") + "配置缺必填项：" + cfgMiss.join("、") + "，手动补上再保存";
    restockAdd.msgOk = !d.error && !miss;
    restockAdd.msg = (d.error ? "自动获取失败：" + d.error + "。" : "获取完成。")
      + (filled.length ? "已填：" + filled.join("、") + "。" : "一项都没填上。")
      + (i.name_note ? i.name_note + "。" : "") + (restockAdd.note ? "配置：" + restockAdd.note + "。" : "") + miss;
    renderRestockAdd();
}
function saveRestockAdd() {
  var body = { action: restockAdd.id ? "update_plan" : "add_plan", id: restockAdd.id || "",
    stock_url: rField("rStockUrl"), name: rField("rName"),
    note: rField("rNote"), price: rField("rPrice") === "" ? null : Number(rField("rPrice")),
    status: rField("rStatus"), coupon: rField("rCoupon"),
    coupon_note: restockAdd.coupon_note || "", order_url: rField("rOrderUrl") };
  if (!body.stock_url || !body.name || body.price === null) {
    syncRestockForm(); restockAdd.msgOk = false;
    restockAdd.msg = !body.stock_url ? "还不能保存：库存页地址没填"
      : !body.name ? "还不能保存：套餐名没填——先点上面「自动获取信息」，或手动填套餐名"
      : "还不能保存：价格没填——自动获取没拿到价格，手动填上价格（美元/年）再保存";
    renderRestockAdd();
    var bad = document.getElementById(!body.stock_url ? "rStockUrl" : !body.name ? "rName" : "rPrice");
    if (bad) { bad.classList.add("rbad"); bad.focus(); bad.scrollIntoView({ block: "center" }); }
    return;
  }
  var cfgMiss = rConfigMissing(body.note);
  if (cfgMiss.length && restockAdd.cfgConfirmed !== body.note) {
    syncRestockForm(); restockAdd.cfgConfirmed = body.note; restockAdd.msgOk = false;
    restockAdd.msg = "配置缺必填项：" + cfgMiss.join("、") + "。补上再保存；就这样存的话，再点一次保存确认";
    renderRestockAdd();
    var nb = document.getElementById("rNote");
    if (nb) { nb.classList.add("rbad"); nb.focus(); nb.scrollIntoView({ block: "center" }); }
    return;
  }
  rPost(body).then(function (d) {
    if (d.error) { syncRestockForm(); restockAdd.msgOk = false; restockAdd.msg = "保存失败：" + d.error; renderRestockAdd(); return; }
    restockAdd = null; applyRestock(d);
  }).catch(function () { syncRestockForm(); restockAdd.msgOk = false; restockAdd.msg = "保存失败：网络请求没成功，再试一次"; renderRestockAdd(); });
}
/* 手机下拉刷新：仅首页顶部纵向下拉超阈值触发；弹出层打开/排序拖动/横滑时不触发。
   松开后查 /api/state 版本号，有新版整页加载新版，无新版只刷新数据。 */
var ptrEl = document.getElementById("ptr"), ptrTxt = document.getElementById("ptrTxt");
var ptrOn = false, ptrBusy = false, ptrY0 = 0, ptrX0 = 0, ptrDy = 0;
function ptrHide() { ptrEl.style.transform = "translate(-50%,-56px)"; ptrEl.classList.remove("busy"); }
var ptrVerTimer = 0;
function ptrShowVersion(txt) {
  ptrTxt.textContent = txt;
  ptrEl.classList.remove("busy");
  ptrEl.style.transform = "translate(-50%,10px)";
  clearTimeout(ptrVerTimer);
  ptrVerTimer = setTimeout(function () { ptrBusy = false; ptrHide(); }, 2500);
}
function ptrVerNum(v) {
  var m = /^v(\d+)\.(\d+)$/.exec(v || "");
  return m ? Number(m[1]) * 1000 + Number(m[2]) : 0;
}
function ptrVersionMsg(pull, lastVer, ver, width, now) {
  if ((pull && pull.v && pull.v !== ver) || (lastVer && ptrVerNum(ver) > ptrVerNum(lastVer))) {
    return "已更新到 " + ver;
  }
  if (width <= 520 && pull && now - pull.t < 60000) return "已是最新 " + ver;
  return null;
}
try {
  var ptrPullRaw = localStorage.getItem("ptrPull");
  var ptrPull = null;
  if (ptrPullRaw) {
    localStorage.removeItem("ptrPull");
    try { ptrPull = JSON.parse(ptrPullRaw); } catch (e) {}
  }
  var ptrLastVer = localStorage.getItem("panelLastVersion");
  localStorage.setItem("panelLastVersion", "__VERSION__");
  var ptrMsg = ptrVersionMsg(ptrPull, ptrLastVer, "__VERSION__", window.innerWidth, Date.now());
  if (ptrMsg) ptrShowVersion(ptrMsg);
} catch (e) {}
function ptrAllowed() {
  return window.innerWidth <= 520 && curView === "home" && !editMode && !dragEl &&
    window.scrollY <= 0 &&
    document.getElementById("restockWrap").getAttribute("aria-hidden") === "true" &&
    document.getElementById("cmpSheetWrap").getAttribute("aria-hidden") === "true";
}
document.addEventListener("touchstart", function (e) {
  ptrOn = !ptrBusy && e.touches.length === 1 && ptrAllowed();
  if (ptrOn) { clearTimeout(ptrVerTimer); ptrDy = 0; ptrY0 = e.touches[0].clientY; ptrX0 = e.touches[0].clientX; }
}, { passive: true });
document.addEventListener("touchmove", function (e) {
  if (!ptrOn || e.touches.length !== 1) return;
  var dy = e.touches[0].clientY - ptrY0, dx = e.touches[0].clientX - ptrX0;
  if (Math.abs(dx) > 24 && Math.abs(dx) > Math.abs(dy)) { ptrOn = false; ptrHide(); return; }
  if (dy <= 0) { ptrDy = 0; ptrHide(); return; }
  ptrDy = dy;
  if (dy > 8) e.preventDefault();
  ptrTxt.textContent = dy > 70 ? "松开刷新" : "下拉刷新";
  ptrEl.style.transform = "translate(-50%," + Math.min(dy * 0.55, 58) + "px)";
}, { passive: false });
document.addEventListener("touchend", function () {
  if (!ptrOn) return;
  ptrOn = false;
  if (ptrDy <= 70) { ptrHide(); return; }
  ptrBusy = true;
  try { localStorage.setItem("ptrPull", JSON.stringify({ v: "__VERSION__", t: Date.now() })); } catch (e) {}
  ptrTxt.textContent = "刷新中…";
  ptrEl.classList.add("busy");
  ptrEl.style.transform = "translate(-50%,10px)";
  fetch("/api/state", { cache: "no-store" }).then(function (r) { return r.json(); }).then(function (d) {
    if (d.version && d.version !== "__VERSION__") {
      try { localStorage.setItem("ptrPull", JSON.stringify({ v: "__VERSION__", to: d.version, t: Date.now() })); } catch (e) {}
      location.reload(); return;
    }
    try { localStorage.removeItem("ptrPull"); } catch (e) {}
    ptrShowVersion("已是最新 __VERSION__");
    tick(true);
  }).catch(function () {
    try { localStorage.removeItem("ptrPull"); } catch (e) {}
    ptrShowVersion("当前版本 __VERSION__");
    tick(true);
  });
}, { passive: true });
document.getElementById("restockBtn").addEventListener("click", openRestock);

/* 备份导出/导入（全部设置；旧版无设置页，卡在首页最下面） */
function backupMsg(t, err) {
  var m = document.getElementById("backup_msg");
  if (m) { m.textContent = t || ""; m.className = "backupmsg" + (err ? " err" : ""); }
}
function exportBackup() {
  backupMsg("正在导出…");
  fetch("/api/settings/export", { cache: "no-store" }).then(function (r) { return r.json(); }).then(function (out) {
    try {
      out.settings = out.settings || {};
      var bp = {};
      ["home_view_mode", "events_visible", "cmp_excluded_servers"].forEach(function (k) {
        var val = localStorage.getItem(k); if (val != null) bp[k] = val;
      });
      out.settings.browser_prefs = bp;
    } catch (e) {}
    var blob = new Blob([JSON.stringify(out, null, 2)], { type: "application/json" });
    var bj = new Date(Date.now() + 8 * 3600 * 1000);
    var p2 = function (n) { return String(n).padStart(2, "0"); };
    var fname = "vps-panel-备份-" + bj.getUTCFullYear() + p2(bj.getUTCMonth() + 1) + p2(bj.getUTCDate()) +
      "-" + p2(bj.getUTCHours()) + p2(bj.getUTCMinutes()) + p2(bj.getUTCSeconds()) + ".json";
    var a = document.createElement("a");
    a.href = URL.createObjectURL(blob); a.download = fname;
    document.body.appendChild(a); a.click();
    setTimeout(function () { URL.revokeObjectURL(a.href); a.remove(); }, 1000);
    backupMsg("已导出 " + fname + "（含 Token 和推送密钥，别发给别人）");
  }).catch(function () { backupMsg("导出失败，再试一次", 1); });
}
function importBackupFile(input) {
  var file = input.files && input.files[0];
  if (!file) return;
  file.text().then(function (raw) { importBackup(raw, file.name); })
    .catch(function () { backupMsg("读文件失败，再试一次", 1); });
  input.value = "";
}
function importBackup(rawOverride, sourceName) {
  var raw = (rawOverride == null ? document.getElementById("import_text").value : String(rawOverride)).trim();
  if (!raw) { backupMsg(sourceName ? "选取的文件是空的" : "导入框是空的，先选取文件或把备份 JSON 粘贴进来", 1); return; }
  var data;
  try { data = JSON.parse(raw); } catch (e) {
    backupMsg(sourceName ? "选取的文件不是完整的 JSON，请确认选的是备份文件" : "粘贴的内容不是完整的 JSON（可能没复制全），请重新全选复制再粘贴", 1);
    return;
  }
  if (!confirm("导入会覆盖服务器与全部设置（现有登录账号不变），确定导入？")) return;
  backupMsg("正在导入…");
  fetch("/api/settings/import", { method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify(data) }).then(function (r) { return r.json(); }).then(function (d) {
    if (!d.ok) { backupMsg("导入失败：" + (d.error || "未知错误"), 1); return; }
    try {
      var bp2 = data && data.settings && data.settings.browser_prefs;
      if (bp2 && typeof bp2 === "object") {
        ["home_view_mode", "events_visible", "cmp_excluded_servers"].forEach(function (k) {
          if (typeof bp2[k] === "string") localStorage.setItem(k, bp2[k]);
        });
      }
    } catch (e) {}
    backupMsg("导入完成：服务器 " + d.servers + " 台" + (d.login_preserved ? "；登录账号保持不变" : "") + "，正在刷新…");
    setTimeout(function () { location.reload(); }, 800);
  }).catch(function () { backupMsg("导入失败：网络请求没成功，再试一次", 1); });
}

loadDomains();

</script>
</body>
</html>
"""


ICON_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAALQAAAC0CAIAAACyr5FlAAAo4UlEQVR4nO19aZgcV3nu951zqnpfprtnpNGKwYssL9jCi2wTbOOVJWwBb6y24ZLEidkuyU2eEJKAH27yJCHc5MYKNwkJ2BgTkpsbCMYGh4AxYMvWgiNrs3ZpRjOjWXp6rapzznd/nO6e6p4ZaZYedUvdr2ZGVdXV1dV13vq289Y5CM0D5xwRpZS1LWvXrr3ooouu3nhNX1/fZZddxhi/5NJLheBETfzYTgEi7Nq1q1go7N+//+CBA9u3b/uvHTt279pVu+Dm+iulqEnXF5twCETGmNbanFMsFrv++htuuOGGqzduXL/+olRPwr+zp6hZp96BsAXzr+YLpb17976w+flnn/3JD55++tjRo2Y757zWHIvBoshhaKGUMqu33HLL3Xff88abblq7ZrXZogCkp7TWZmcAYIzNdrQuTgmqAgAQUQhRY8v4xOSPfvSf//LP//z4499wXRcAhBCLtCILJwfn3NDCtu173vve++//8Ouvu9a8VHIlac0YQ0TDiS6WAoYoWmtADNgWRwCAl3fufPzxxzdt2jQ8NASLsyILaTnT5FprQ4tPfOKTl15yMQCUXaW1Mp5vAYftYjGosAQgFLAAYPD48U2bNm16+OHh4WEAMH5/vsecdyvWDMbtt7/pj//kTwwtSo5nXprv0bpoOrTWWutg0GYAx4eGHvr8Q5s2PSylrDXc3DE/cgghpJT9/f1/+md/fs/ddwFAyfFM5DGv43Sx1CAipZShyM9+/vOPf+zjzz//HOdM63kkBHMlR82V3HLrrX//919ZtXJF2ZXQDTDbG0SklA4HLdfzfuvTv/WlL/0F+Gz/KTGnpmWMGZf2md//7FNPPrly5Ypi2WWMdZnR5kBEIXjJ8QD5X/zFFx/7xuPJZI9Sao4BwKkth4llenp6/vrhTXfdeUfXYJyJMF4mHLS3bNl63/33bd+2zUQIJ3/XKchhmJHs6Xniie9tvPqqQskRltVNRc5QeJ6MhOzRsfHbbrv1xRdeOCU/TtbQDczIlxzLspp9wl2cVkgpQ0F7bGzs9ttuOyU/ZiVHo80ou0KIpTnhLk4rlFLBgFXjx0ni05nJYapYiWTyu09875ouM846VPgxOnbbbbduefHF2UpkM8eVnHMienjTl6+5+qp8yeky4ywD57xU9jLp1GOPfzOVShPRjEXtGchh/NDvfeazd93x7nzRsYQFBN2fs+xHcF4ouee/5tWPPPp1Ipox/Wzki/FAN91081Pff8pxJSLrdpScxZBSRkL2Z37/Dz7/uT+cHpzWNbwpdmUymS3bfrF8+TLPU916xtkN060bsMXNN9/yw/94uiE4rWt7RCSiL37pL1etWO44XpcZZz0QEQCB4OGHN8Xj8YbgY6r5DWtuvvmW9959Z8nxukFoh4AxVnK8C84/91P//be01n6LUKGJ6VcTQry4dfv6Cy9w3K5D6SAQESJppS577aV79+41PawAUDEPRu13x513Xbx+XaHscc5p0R9ZUQc2Q6baZCAAASB0Y+0KED2poqHAp3/7dz5y/701u4BQLXlZlvVCxWxIxtji5KWEiAHBoJo6mU9qq6bQAFKB1lpThcQ+qrTVmZ4GEAEggJbysssu3btnjymLCaiajTvvuvuS9esKZbfan7tw24GIUqqtL+30XDcRj1m2BYCqAg1g7Ekr71siiMciqWQ8HAqGbIEAkkAqTVoTAMLMRaGzGAggpYyGAr/927/z4fvvNV+/ogjXWv/kZz+/9uqri467SLUfEVmWOHFi7At/8w2NGLZFOhlfsSzTm+5JxGLhSIghU1orpZVSmnSVJae1MRChVCqVSyUkCgUDsWioN9WTSMSDAcv4HKlIKU1AWNn/7OcKEXHOioXCBeedOzw8jIjCJCk33HDj1VdeUfZks3SgRNTX15tIZ1zHdT33wNDEweNjQUukEtFUMr5iWSaZiMdjUdPNK5WSsvYEgzErTTmLkwERtSbP83L5QqFQHNl/REtpC56IR3uS8Xg0Go2EBUcAUHVG5awlCiK6rpeMxz7y0V996HN/xDlHUxf7u6/8w30f+mBTulGM5RgZGf3yt56KJnqINCIiQyCQSrmu53melp5gGI8EexKxZZlUf18mEY8FAjZjXGktpdRaa6LT0BKIyDnnjAGi63nlspPL5QuFgvRcBAoF7J5ELBGLJpPxYMBm5kkcabT+hGddSKu1DtrWzj17Nlx6ied5CIjRSGTHzt0rVq7wPLn4b+snRyyZ0rpWcSMAZIjIGABoIs/zXNeTnsdAh2wrGYss70ulk4m+TCocDgnLMnySUmpNJshdosaoPSbEGOOcITKtddlxSqVyNjtZLpdJyVDAikbC6Z5EMh4PhgIWQwKQuqL2Nsc5C7hCRBZn115zzebNzwsgev0b3rBm1YrikpdEEQA0EVQLtJYQtmWZsqxU6kTBGdh1iLSyOYuEAsvSyUw62ZtOpZKJcCgAiCZMMU9xVeKUJjVG7Thaa+U7vUAink4lAdDzvHyhWCgU9x0ddt0jFmORUCAejaR6EtFIOBi00aQ/xuSdyd5HKRWyxTve9c7Nm58XAHDjjW8EgIbq2GlA7ck+AGCIoWAgHAoBgNLakXLvwOiuw8cZUCRop+LRTCrZvyyTiMdi0QjnXBMpqaRSTTcqteMY3aXpi0LEeDSSTMQRQSntOG4unx/Nl44MjWqtwgG7JxFLJmKJeCwcCjIEAlAa/E8jnilcYcgI4A1vuJ4xJhhjGzdeQwAM2SKyVx/IV9yYD7QmAN9da1mASASelAMTxcMjWdq5z+Y8GQunErH+ZZl0TyIei9WMiqzGAqa/oFltUTuQ0lrWjIolejNpxpAIpJSFYnFyMjd8aFDJI4JjNBRKJWLxWCQeiwZsARWinBlGBRGlpnXrLlyxYoVYuWrV+vXrpWqvzJ6IVPWeEwytcAgxDABK60nXGx0Y3XVokCFEgnZvT6Iv05PuSWbSyWAgKATXRFIqVTEq0MSw0W9UpJS1SCUWiSTicTP8RNlxCoXisdHsgYFh0ipgiZ5ELJNKxqLRUDDAmfE+ZCJuaD+uIKLnykwqec2114lLLrk0nUqWHImILTUcJz1gJeIjAAzYVihgA0bNXXtkdHL/4CiQDlo8Fgn196bSPYm+TCoWjQRDAQCUldqbhln0Tos9PSKpFElVqQvbViiY6uvNEJHreqVyeXIyN7zviJRewLKikVAyHu1JxMOhUCAgEEAqUGpqIIJ2IIph7VVXXS02bHgdAmitz4QnXRHqjQpnGAmHMYIAIJXKuXJ0/4BWhwXDcNBKJyrFt3g8FgmHGGNKayUVmCZoIn/rQQDV8QdEMBjPpHsAQCldLJXy+cLwRP7w4AgChQOBaDScSSWT8XgoaAGAq2C+j7MuBQxBN2zYIFasWNHqk1k4fEYFECBgW6FgAACMZzk6lj9wfBRJB20rFY+kkvGVy3uTyYTWWkrJkMGScqR6igQAQAjIGAvYdjAQ0MmkKb4dGx7fc+Colp7grDedevWrVicTsZaPbWPKg719feKyyy+HNnN7C4bJL8xyJVKJhM19fKLgHs8e37brAHfzP3r2+WA4rKSUsgl1nfmcX5UqvuKbCVuKxXI+l/3yn38u03OhK1VrmwMRHanPv2CdaFao0W7wRyoIGAoEeCRcsu1//acn3/Tmt3iu07tsWSqdllK2SlRAAERaCOvI4YOCsf0HD//ff//+VZetd7y2SA601uLiSy4926U9teKbdhwnHIkq6Z44uLdcyK1bvx5aZ8SJiAuRzWaP7t0dFCwQTh4+dqRVJzMjhBCic0ZwY4xJz+vtW1bMTZ5z3gW/2LrtyOHDlmUj0NzvVSLQzbhgiCg9b93FF60573ynVPKIjx9vvcHwo4OYAQAIoKTsSafPu/DCl7Zu//pXHyEiBChJ1DQn70IAFgO7GYNlIqKSatuWrfd+9COrVq/+6bPPLmBkpiVF56mIzUipREcOHSKiWDwupXptRoVt0voUqhIiEAyGC+zwBLN4EzwSYyyXy40cP7569ap2YwZ0Ijlqskjb5gi5kr79vPLvv7HgSjilZyEAjpBz8De/Ez80zmy+2DyYiDjnol3HLuhEchgYf6oJViU0EeRcFHMIypWGWID6InrfKA/M4pPnmmsQQX3vY7tBNP28ml4+X1KYnjBbgMVAzKFEzLA+4MDqt2VT31kqTUBABNXeE84MEdFEsmieF+Kcz0Sj9rl6nWs5AIAAbA5bB8WhccYQyDtFTEoAgsHBcevAOK9QRBIIBAuhqMFGIuAAmZ44Q4a2DcJCIkWYdxkRhCxtjI0GKAJzR0eKjtte+Uk9RPMTfSJT32nyYZcAmiAqaNuAdf+/xANiTgkqQ8i76CmwOJAGCDL7gzGW5s5XJmlAAVcYjgff+DYeDHk7XlTHj0geSATlBy6fCAr99L7o7hO2JSiOdHfQPV+WvjQOWzxs9GZVk9NydLTlAGM8BJUllry5voUxsBgQApXIekOIX2CTJOv2sPt3BXCLfONV2de+Hki7rnaee2YcYr96xei7zxkBwmgp8rEt/dKCDwWdO6Nlj4kPRqwXiu3b39np5AAAIuDzeeJqKiZgQDkNAGgjTWogAmRUyJGSyDjlswTAEEZLHBQCoxNFQQQMaJzQI7CARjVrCxMxC7rkAFhYAKgBg6heLHvLOctw74kiCAIWUDteTKxZI2IJZ+82etWrl3Pxi1L/P76yMhlS/zYQX/MqbnHaQfBoSKYnhv82DwGQbcuPLjkWB4by3wpAABYCAyAEhs5Pf+AhYiAIXAARAnx1W0ITRm1tcSICBHisZI/lgpwcC9slN5mOLjkWBwQIVB0SASJorYfGJiolFKiksgwJEQoaa48NM4Ag58CY06oznwO65Fg0pt34wmjqpgWaDXUU89RWO6NzybF0mol5VTzbRDc6Izq1QoroeR4AMN5KIQtjrFwu+wVpbXX1OtFymIEoVqxcgYi5ydzS60hnOQ1EJVUy1VMRpLWf/ehIcjDmOM76Sy664567Bo4NWFZrRC2I6HnywosuzPRljBlrN3QiOQAAEcul8oYrX7fxumtb2CnKGBbyhXw+H4vFWnUOJ0GHkoOIgqHgls0vtoPlWLl6VXv22nciOUjrQCDwi23bv/n1bxiZYAtjju1bt33w/ntXV2fibSt0JDkAmBADxwaIKBaPadUyfR5jLJ/LjY2OnvPqc9rQeIjm3zVtlY3NBiIz4pRWuoXizYpMsPYAgLlobXP1OtFyGEy7Uxvdy3R3M0cHNMeklNpfJtjqE2gDIAIRkAJWUZQjgibQBIJBTdinATSAAJh6NneaQNBAet5cWrv9p+7ueHIggueBEGgFdKmIlo1EnkKbky0o67CgICDwCGwECyGnIYBA2CgQrDwuTcQ57121ijN2cnuAiGMnTriue5q+5oLAyBckNPfnTACC1hgIRt7769Ff+z3Rvxo8VwGLWPpLbxl87M4j6zKOI5EQIgz+OF76h2ThPKEdAKYAgsy+Px78ZBJXCnCbM4zq0rXFwn462nIgQyqX7OvfLM69CJQMvPGXnUf+ctJl77ty/Io1RdD461ePPfjt/gLhHSHnaltKwg+HnU/lw+Bocb1PIPh/JmsDhWutjx87NpdPb/9Zm9v65JYcBMCYLkwCAFo25SaJiDEYM7pOQSMFQYAMYUwjAASRRjUCAGCDQPDsHC29oy0HkcZAxNv2c6e3n6X7yk//PxJ2lKtv74q9OuWuTnj/+7mUxUkAPVG2XsX1Kq6/XAwEiCiI2i8QtOpjjuXLz46YQyxBeHBGRR0AwHnpe98CABQWMAFEgsOf/iQDAAFOghERCIS/LAQJIIBUuWR+gWCTr2K7XL2OthxVIAZCAAAw9Yxa1NYAlUdwzJYIEvjbrV4gWD0Qaq2PHz06x1S2zWOOLjkAAIAai6TTH3CaoYw6CwXm+GB029a+auhccnRlgqdEp5KjXWWCbYVOJEd7ygRPPTzIaccSCozb1qO2p0zQWLC2unRL1mXf3mhrmWDbXMBOdCsAXZngnNCJ5GhPmWAbsqPF5OCM4UmfJK7OPNFMUFcmODe0mBzZQlmpWXutECgaspakjNieMsE2Q8vIwTnL5srnDH/r3GSprBrbnwAEh4m8fKH8y8llq7XnNj3Ta2iPhYoCZ9irKxNsAiTBuYnSVf3FvMd4/fXUADbHkay3JX+qkWMXjQWKAqeJC6e+V1cmuHgggKNZwWNFj7H6q0QAnsaiXPLyJSK4cgGiQAQp/eLC2qCiZ5VMsLUfjwAMT/az1J+uNM5bFOgBQKO4sA3rm4tHJ6ayNXCEvIv3XDE5P1Hg3xWonA/ccFNNXFj42l/Vprw/m2SCnTo+BwCYEAKniwLpVKJAahAXAtGcH2ppRAM/2urqdbTlUARRW89bFCgIedAvLkTLMg06P5ng6KjrOMVi8XR93Xmjo8lhIDjNTxRoEha/uJDPeyBoRCStiejSS9Zjuwp/uuRYsCiwUVwI85EJMsbKZeeD73/PB977ns0vbh8eGrIsi9rFn1TQYnIQoCbU04bVIzPHwOkS/C9QFDhNXGgwF5kgY8xx3XNfc47juMl4bGhiCE/ej9AKLNHA+HO6B4gggG5UOKBnqHNYHIvMW7oh4lsrEzT7uK6LiErrqZOh6gVsA7TMchBRwMLNJ9Ye9sqeZtNbijPMlyQkgrPdoItCq2WCJo81nGjbCknLyKE1hYNWYe1b9uhZb2FEiHKpVZMldO0gE2SMFYul9oxDa2hlzEEEIfROfgrTw5HFo/UyQQIueDY7aVlWO/OjxQGphtZEYS2WCRJZtjU8PGKR09bk6MwKaYtlglXL8dZb39AQF7fV1evEOkc7yARNzHHbjde0c699R5KjDWSCjDFo42fdDDqRHABtIRNswymoG9Cp5JiDTHAmnHrEQZhbea3NbYZB55KjhoWJAqeLC2uYi0yQnarbth3Q6eRAAHf+osDpIw5WBpmds0yQc37k8GHShO1bIG21TLC1QAAFCxEFNow4WJa41IrGlqCjLQcDKBDeEXTnJQqcPuLgr3+73xxw7jJBxpjjOMiw3brp/ehoywEADE45UmCjKHD6iINt3He2KHTqwPgAYHwKzlsUOH3EwQCvjznmIBOcNeZop6vXoeVzP+YtCpw24qDFmpN4tNvQJh0dcxgsTBQ4XVwI85QJOo4DCJqa/6R4s9AlB8BCRYHTxYUGc5cJBgIB27IEZ9SW1dLODUiXVCY4FyDij378s5ETo0ePj0TiCa1nVz21CJ1qOVotEwSAcCj0zLPP/eSnz73zPe++cuPVcods1ZnMhk4kh5EJ9rd8NEFATToej/f29Xqu24a9LR1JDsYcx7no4ovuuOeuwYHB1o4Jtm79helMRkrZdtTo2IHxEdF13Q1XvI4L3sJkARFdx8nn81ZdDNsuV68TLUdFCbZ12zM//E87YLe2dxQR3/rOdyR7etqwk7YTyQEAgKiUHhg8HrBtqD4EjYhEZNIYswC17UuxAwBpbdl2da3t0InkIABEzGaztm1HolHXdRnjjKH0pLCE1qS1sixLSgkAQgjP85ZiByEEIpbL5UK+wBhrQ3Z07gSAnHMgkFKuXL0qFA5qrdecs1ZrHQoHV61eVS6X072ZdG+mXC6vWoIdVq5eJaU0SkF/nrJ0zbGAn84tghkfr7Ves3ZNOBpBxHPOfTUihqORNa9a67lu37JlfcuWea675lVrm7/D2jXkf0S2LdGJbqUBnueRJgDwXA8ASJPneYhonAIiLtEOLfq680BHd9kb1G7fhoXZtjdxh0a0mVfuXLfSxSnRJUcXs6I1MQcR1UanaED7P+rTOWgNOYQQjuMopWoe2HRha60DgQDnvEuRdsDpJgcRWZZ17OjRn/34GS2VkfSTJsaZUoohC0cj199yczgc7vKj5TjtMQcR43xoYDA7PpFKpyzLsi0rkUwoqXp7+5RSJ4ZHxsfGOOdt2NfQaWiNwFgIAUS9y/rMaiqdnsxOrlq9anhoyBSVm31SZwzaKZNtXUAKALX6sSkWmbrQXAwG+pa69mXp0NIpNWYpGZ3yXVJp031GREI0TnfSRbNwhtU5EFl+MmvJsk2epZ0geMXsePtq+89wnEl9KwgglYoFrI/e9VYNoLWOhkOPf+fpV4ay0Ug3u2k+zjDLAQDImIbK2BiaANt7ypIzGmeS5ahBa60JtNZK627Gu3Q488iBiNFwSBMorYMWs0S3IrJUWLqB8ed92FO2MQFwziazxW9+52lkzKQq+44MBgKRs4cfBAu7ekuB1lgOk7XW+t7MVFZc8FO/kygYS+wZymJljQKBiNWuk/ae6WgNOZRUjLFisSg9CQjFYhER85M5M4zayfMOhhiPhA0XEEC38aS9ZzpOe/kckYhiiTjjfN+eV8y2keERxtjLO15GRGFZ0WhUn1Rfqc7SrLXNhGBLaTmIyExj5m9mRPRc95xzXxOLx4zQsrKzGdxCqUg0muzpUUot3Yl1MUcsITmEZQVCISU9pZS/sc2DPcv6+2ewDYi6fucuWoilIgdj7BcvvpBIZdKZTDyRCEcinAsAMkQhItdxan0qDe/t5F7ZtoJgjDW98GxUgCNDx1/Zu9e2rEAwFIvHEz09fcuX96Qy4UjYDgSME1Faa6Wg+uRglxZtBbF7186LL7mkVCo3fepsy7KCoZBgTHruieGh4cGBvTtftu1AKBJJZTKJnp5Mb18sHg+FQlwIoCmjYt7eJUprQUSiVCwu0YzqrDqrHyJalgW2bQZEKkxmJ8fHNJEQwg4GE4lkTzrTk0qle3sj0ahl2wigdcWs1I62hFyp5gZTKTGd9h3aDEbNKQ4c2H/NddcsxdGzk7my44aDQc4ZIquVI7gQXAgTlkrXHT4+MHjsKCLagUAsnognEr3Ll8cTyUQyGQwGGedEpCtGRRuhT3OJwnilFieEMAc3Y0HV7pml26E9QUS2bR0+dFjs37ePs6ZOl42otQ6Hgu9++1te3PZfQ8Mj2eyk63mc84BtWZZl5pCtDZpmWbZlo1mfGDsxNjJ8YO9exnkkGo3G46lMJp3pjScS0XjcFgET0mqttdYmUlkYUSoJNgLnfNfLO8ulMhG9tG07EU1OZHfu2BkIBI4cPAQAgUBg546d5VKpuTvsenmn4X0bek8iEkIMDhwTe3bv8lQz70WsGqXf/Oj7S0V3dDx74NDh3Xv3vbL/0J5X9g+fGHUdFxAtwW3b5pwbE2K4KYRVy59KxUIhNzl45DAg2nYglkyk0r3JVE+mty8ciQZDQcYYVb0PaT33kNZ0yniep5TinGcnsqaQPz42zjn3PM9xHGFZhUIBAIRlZScmlmIHzjljzHM90rqtZtggIsFp966dYvu2rZOTedu2m5uzEFE2W2ScpdPJ/uW9b7judVLC+MTkoSNHDh059ov/2nX4yMCRgYFcLq+U5pzZljEqDIhMRZwxzjk3E50Q0cSJE6PDQ0AgbDsYDPWk08lUKpXJJHtSoVDIDoWASGmtpDxlSGtZ1sTE5IUXr9++ZWtuMscFr1VWphakMlJVU+Bfih201q7rvubcc/tW9OdyeTONqBnytsU0QVSEL2zejJZt/cczP798w+WFQqnpkWnDsJucc9u2hWBEUC47A4NDR44N7Nqzb/fefccGhoaGRxzXZYi2bQkhOOeVGXCqbwdAQCCta+EqY8wOBKPRaLpvWaavL55IxBMJy7ZrRsVfT+OcF/L5p5988rbbbzu8Z+ea8y7oX7V6ZGiYC96q1tCkly3v37F1s3QcCMYGD+3b9MWHCtUUoaGyfNrOiiFzPPf6a64Unutt2bz5mqs25JRm2Bxy1O5dAgKCytjvBNKTruOaVxli/7LeNSv7f2njlZ6U2ezkoSPHdu3Zd+Dw0T2v7B8dHc8VClopIYRlWUJwhkjVIzPGav5IKzkxNjp6YnjPyyiEiMbj0Viid1lfMpVO1BffiMxI0khaWxxLhcKKVStXrFwJLZr0gIgY5/l83i2Xbc48IsdxlVJaaUPWCiHMqFBYGUJ/qVmitQ5FAztf3nHwwH4BAM/+5McPPPDRxX/qFCeIoGo2apurq2adpAav6Gld2cg5X3f+ay6+8HwimszlR8cmXjlwcP/BI/sPHDpybHAyly87DmdMCGFZwtxYVJlOC4VlCbDMlnw2mx0fO3pwPzIWDIV9xbd0JBYLRyLlUnFoeCSU6bfD0e1btmndylI9EViWiKR6EXH/zl0br7gMiKSUxmoCoF+Xj4hYfW4UlowlWuugwBeef85zXQSAvmXLXtj+cjQak1Iu+COnCAFAmiq/mqByv9ZiCaj+1tHF9NRrTQDEOeec25ZAZI7rTmQnjw+N7H5l/959B48PjwwNnyg7DhBxwa2K96lLfwAqU7JVvI9SJqQNRyKJnlQ2mx0eGjIDdtXC2BbCpAZGO/3gRz90242vdz3PRK8mFUOsLdetmbc3nSJK6Z5E+C1vuv0HTz2JjHGt1Tf+6V/f+StvH58ocD4Hxc1M8IcXWuvq36k/02G8Tv1i5UiaiDRpIobIOReWEJwrpYql8uDx4cHhkb37Dh4bGBwaOZGdzJmHbC1LmPgffLQz17OyrpTreYlUJhqNKqX8l7i1ICKGWHScFb3pz376AT85WPWXMbOt8tcsQbPJQUR2wBo8NnjlZRfl8znBGGoN//ytx9/1K29fzEGh2kevK7+q2nNSIwrVccTvdnz+pvK/+Qcgicj1qEimAsYY9i/vW72y/6rLL/WkHB/PDg6PHB04vu/AoWODx3O5fL5QRAAhuBCipjSrFd9sxhDRxB81J9gOIETSFAoGyo7jeZLxCjuY+WfAOWcExJCB6REzCXAT+aGUigRDTz7x7/l8jvPKc6lo2/azz2+9YN35xaIz/5yFiKBmLbTWUiqlZKVapXSlaOVjh/E2UBedwFR04luqLGCFMVCVfhEAQxScCyE4Z0rpXL4wNpE9dOTo4PHhw0ePjY6NF4slKSXjzBJCCMEQldbhaDwYDLYVMwAAER3HXbuq/4H77vI8yRhHhgyRVZnBGWOcC86ZcbqMIWes6mOaeCacwTVXbti9aydjTBCBENxxnMcfe/R/fuHz+byeLzlqs9FUjbeuZpFKSqUq7KDqvyk/4nMnlbcDABAQVu0GmLveMAemNgAAgNJaKk3V9Idzvryvd9WKfkAsl51cPj84NHz02MDA8aGBgeMTk5NKSq1J2EHGWi9Yp/pFRHQ813Fdz1OeVAy1aXdeMRpMc26qg6IafnBNxMgfoi4SSqlkIvLEd5/cvXuXsUxTcW9PKvX8lpfSmbTnyUpRYW5fkypBJ5nig5RSSiWlJ6WfHFpXIwkfOXymo3KdqrSonzSxjh1GNlahTd0uNQvEGDNGhTGmtM7nC8MjJ4ZPnHhl/8FS2bXtOQ1pXX/Bayu0+MwXpy0houd5/cv63vGmm6RSNZtQMxucmy4pLgy4YNyEIU0xHgQAWlMsErzlphuffebHnPOpoXXMyqf/x+9+4QsPDY/lLDEPEVAtCDUWo0YNKZVUUimtVM2tGNsBjTbD51Bqqnyqu7ka7UZ92zY2WC1xItKAyBmzLItzTpqkWsC0JjT3yK/W3IAA0Di/H/rY0JBvmEKO0pqZV31upUoOIUyCZpY49yU1i+WrUioRj3zviafe+cu31yQ+dWfYk0pt3rajJ9VTNR5zQo0cpLXSWnqeVEpWoCpxqZ5KWXQ1HIWp2NNnM8DfsW1WococnOnl2l4V4LQtUx5soeH9Sd+DNdcw3apg/X+VRLtuDRCh8q9iB6CajyBjyJBVIg3BhRBWxXJw1mRy6GQicvMN19fMBtRkgkTEOR8bHX3ojz77N1/eNDLmiPkYD/NNzW2CjKHWVYtYiScRdKWgSYS6lqX4nQv6XArWhRqV+mqFGbW7sZ5ABIBmC1Zfmtpr4ZVf/4dMkzOak0No5EDtJHyNNr0wUSVE5cVqHWMKrHIRkXHGOOPMF4FOEasJ0YaUMpOKffWrj/qZUf91qk7uyR8+s3HjVZO54hxrHlQdJ9pYD6WqzkVVilC6YjmoWryY4gZpqDze5YtAqgUPswhQZzvMzjUC+L1P3X073RMtCvXeYvqrWLdSK3ZPvTjFCVY1H756eKXFAQGB+dhhkhXOK5ks50JwxgU36UvNcizmmxER58wpl6+9csPhQwcRsdYFK/w7IaKU8uO/8as//ulznM81h54KmBlDDUbFgoiMSc0Y06whja0lLA35is+aTKU/Pl7UhaXk3za1aWqZfLZmsfA5Kmygh99N1L1Yt1wr206Vws0uWNvmNxtTddBaKlspczSQoklJSiYR/vAnPnbo4AG/2fB/7wrMyx/5tQce/uu/GppPZDoVeVSXphLYitEwxfRK1FF7y7TyaDUcgSodqLqMfpnd9Py2PnXxveIj1DyBADTlESr/zRxi1vxEbdeptTofgHWs8LNjyrEwQKj4kLo6WLVEik2KNjxP9qVjX3vksfvef48Qwoy/5f/2jTA7/f3Xvv7B9919fHTSmsMsqVBXzqrFnUCVHKXaw+J3JcZQaH/Y0UATgCkrUl8L8Se/Pio0mBLwk2cx9gN9YYVvI0573d9UdSbCF3X6utNqJsPvVvzmAxDqeGACEeOZpmi1UCipYrHwK3v3Xn/dxslsFqaF+jMc2pxELB7/7pNPX75hw0Q2J6w5jZ9fa7D62vhMnbS+CGPa36n81p/D1DFmekJTI011feol3+9C0Hj5/bZhppfr28xnLBpfbfjb8N9MC3Wbpnm4+UFrbVlCus6tN924fduWGZ9QmfnoxrmsW3/R95/+YTzZUyiWxXw65PztDXWBRH08Mc0SNHqNGUxFPS98y40Jbp3R8KUv80MlyPXHEjX4DYo/5qxb9psO/8K07MVvaRp2m5Fwi4HWxBDi8fAH3vu+b37j0ekOZdp3rYfhx2sv3/Dt7z6ZSPYUiqV58cNghqaddTvV2f7Zqx4N642vVrdCk9IUP+qyDv/26cXUaf5lhmXfL8zS9rMtLwZaE2MQi4Y/ct99j3z1K7MxA05CDqgGH1P8KBTnW/yYjtlYMtvGmXagSqB4qkBiZt4sAidvnvrApCFqnb5al3hPP3KzqNAArTVjGIuGP3L/fY/848mYAae0tDV+/Nt3n0xnMhMTk7ZlNf2OBKi0JE6/3YmMIKOyNuOrDVuWwGbU4G/Phg+drTNm+kuzHmcpgQBSKdu2w2H7v917CptRe8spUOPHP3zt0QsvWnfiRE5Y4jR9oVnQdJPQXCzRTb9IeJ4Xj8cK+clPPvjgY49+9ZTMgDnGaCb+SCZ7/vYfH3nb2948NlE08xw045y7WHIQkVIqk469vGPXvR9437YtL86FGTDHcUiVUozxiYnxd7/9Lb/3u58Jh0PhSNjzPGjvO7gLADBy5b507OuPPHbjL107d2bA3Aep1VohImPsT77w+be/+da9e3Yty8TBTIDYpUhbwuit0ulYuVR44NceuPf990yMj3PO58gMWEDqb3gXi8Uf/OSnHvzEp5KJyMRkWXpeTQXeRcth5NPxeAQIHv/6ow997g/3vbLXCE7nFa4tpDlr3TPrLlz/Gx/7+HvuvDuZjE7mHNd1TQ/AAo7ZxeJhYgshRDQW0gp+8NT3/tcX/+yHT/8AfE02LyzwXjcupkKR9et/48GPv+0d7+pblnYcKpVKSqmm9CZ3MQeQefgDEIPBUDjMc7nyT378nzVamHt1YQ9CL6rxWFXpDwArVq78wIfuf9d73nPBBReGgtyVUC67nueZ3vwuUZqIWt8mInIhgoFAwAal4eD+g99/6ntf3vTXO156CepbZ2FoQoP5T4Jz/rorrnzzW992zXWvP++CdZlMrxAgJSilXddZ/Gd1QQSWZbSCQATZieyB/fu2vPjCd7/z7Wef+VEulwPTOceYXvSgjE27mxGRca58kfCatWtfd+VVG664csOGK1Pp9Lnnnd+dEmWRICJL8KNHjw4PD7380vbt27Y+9/Of7d61q5aAmIkTm3Wd/z9Cnp19W9bB2wAAAABJRU5ErkJggg=="
)


LOGIN_HTML = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>__SITE_TITLE__</title>
<meta name="apple-mobile-web-app-title" content="__SITE_TITLE__">
<link rel="apple-touch-icon" href="/apple-touch-icon.png">
<style>
body{font-family:-apple-system,system-ui,sans-serif;background:#eef1f4;margin:0;display:flex;align-items:center;justify-content:center;min-height:100vh}
.card{background:#fff;border-radius:14px;padding:28px 24px;width:min(320px,86vw);box-shadow:0 4px 24px rgba(0,0,0,.08)}
h1{font-size:19px;margin:0 0 14px;text-align:center}
label{display:block;font-size:13px;color:#666;margin:12px 0 6px}
input{width:100%;box-sizing:border-box;padding:11px;border:1px solid #d5dae0;border-radius:9px;font-size:16px}
button{width:100%;margin-top:20px;padding:12px;border:0;border-radius:9px;background:#2563eb;color:#fff;font-size:16px}
.err{color:#d33;font-size:13px;min-height:18px;text-align:center}
.tip{color:#999;font-size:12px;text-align:center;margin-top:14px}
@media (prefers-color-scheme: dark){body{background:#000}.card{background:#1c1c1e;box-shadow:none}h1{color:#fff}label{color:#aeaeb2}input{background:#2c2c2e;border-color:#38383a;color:#fff}.err{color:#ff8a80}.tip{color:#8e8e93}}
</style>
</head>
<body>
<form class="card" method="post" action="/login">
<h1>Vps Panel 登录</h1>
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
        key = hashlib.sha256(("vps-session:" + str(self.cfg.get("dashboard_password", ""))).encode("utf-8")).digest()
        sig = hmac.new(key, ("%s:%d" % (user, expiry)).encode("utf-8"), hashlib.sha256).hexdigest()
        return "%d.%s" % (expiry, sig)

    def _session_ok(self):
        raw = self.headers.get("Cookie", "")
        token = ""
        for part in raw.split(";"):
            part = part.strip()
            if part.startswith("vps_session="):
                token = part[len("vps_session="):]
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
        title = str(self.cfg.get("site_title") or "Boss j的服务器")
        title = title.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")
        body = LOGIN_HTML.replace("__SITE_TITLE__", title).replace("__LOGIN_ERROR__", error).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-cache, no-store, must-revalidate")
        self.send_header("Pragma", "no-cache")
        self.send_header("Expires", "0")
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
        if _login_locked_out(self.client_address[0] if self.client_address else "?"):
            return self._login_page("输错太多次，已临时锁定，请 15 分钟后再试")
        pw_ok, legacy = _verify_password(pwd, self.cfg.get("dashboard_password", ""))
        ok = user == self.cfg.get("dashboard_user", "admin") and pw_ok
        if not ok:
            self._note_login_fail()
            return self._login_page("用户名或密码不对，请重试")
        if legacy:
            _migrate_password(self.cfg)
        expiry = int(time.time()) + 90 * 24 * 3600
        token = self._session_token(user, expiry)
        self.send_response(302)
        self.send_header("Location", "/")
        # Secure 只在 https（隧道转发）时加；http://IP:25800 直连加了浏览器不回传 Cookie，会登录死循环
        _proto = (self.headers.get("X-Forwarded-Proto") or "").split(",")[0].strip().lower()
        _secure = "; Secure" if _proto == "https" else ""
        self.send_header("Set-Cookie", "vps_session=%s; Max-Age=%d; Path=/; HttpOnly%s; SameSite=Lax" % (token, 90 * 24 * 3600, _secure))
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
        if _login_locked_out(self.client_address[0] if self.client_address else "?"):
            return False
        pw_ok, legacy = _verify_password(pwd, self.cfg.get("dashboard_password", ""))
        ok = user == self.cfg.get("dashboard_user", "admin") and pw_ok
        if not ok:
            self._note_login_fail()
        elif legacy:
            _migrate_password(self.cfg)
        return ok

    def _note_login_fail(self):
        try:
            ip = self.client_address[0] if self.client_address else "?"
            now = int(time.time())
            fails = [t for t in LOGIN_FAILS.get(ip, []) if now - t < 600]
            fails.append(now)
            LOGIN_FAILS[ip] = fails
            if len(fails) >= 5:
                LOGIN_LOCKED[ip] = now + 900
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
        self.send_header("WWW-Authenticate", 'Basic realm="Vps Panel"')
        self.end_headers()

    def _same_origin(self):
        """改状态的 POST 只接受同源请求：没带 Origin/Referer 的（curl、API 调用）放行，
        带了的必须和 Host 一致，跨站页面带不上本面板的 Origin。"""
        origin = self.headers.get("Origin", "") or self.headers.get("Referer", "")
        if not origin:
            return True
        try:
            host = urllib.parse.urlparse(origin).netloc
        except Exception:
            return False
        return host == (self.headers.get("Host", "") or "")

    def do_GET(self):
        path = self.path.split("?")[0]
        maybe_reload_config(self.cfg)
        if path == "/login":
            if self._session_ok():
                self.send_response(302)
                self.send_header("Location", "/")
                self.end_headers()
                return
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
            sync_ip_geo_async(self.cfg)
            rcfg = restock_cfg(self.cfg, persist=True)
            data = {"version": PANEL_VERSION,
                    "servers": _pool_account_monthly([server_view(s, now, i) for i, s in enumerate(self.cfg.get("servers", []))]),
                    "group_labels": group_labels_of(self.cfg),
                    "home_groups": home_groups_of(self.cfg),
                    "monitor": {"paused": monitor_paused(self.cfg)},
                    "restock_unseen": sum(1 for x in rcfg["plans"] if x["unseen"])}
            body = json.dumps(data, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path == "/api/restock":
            if not self._auth_ok():
                return self._need_auth()
            return self._send_json({"ok": True,
                                    "restock": restock_view(restock_cfg(self.cfg, persist=True), int(time.time()))})
        elif path == "/api/restock/fetch-info":
            if not self._auth_ok():
                return self._need_auth()
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            nonce = (qs.get("nonce") or [""])[0]
            rcfg = restock_cfg(self.cfg)
            task = next((t for t in rcfg["fetch_tasks"] if t["nonce"] == nonce), None)
            if not task:
                return self._send_json({"ok": False, "error": "探针代抓任务已过期，重新点自动获取"}, 404)
            if not task["result"]:
                out = {"ok": False, "pending": True}
                out.update(fetch_task_stage(task, int(time.time())))
                return self._send_json(out)
            rcfg["fetch_tasks"] = [t for t in rcfg["fetch_tasks"] if t is not task]
            self.cfg["restock"] = rcfg
            try:
                save_config(self.cfg)
            except Exception:
                pass
            if task["result"].get("ok"):
                return self._send_json({"ok": True, "info": task["result"]["info"]})
            return self._send_json({"ok": False, "error": task["result"].get("error", "")})
        elif path == "/api/settings/export":
            if not self._auth_ok():
                return self._need_auth()
            return self._send_json(export_backup(self.cfg))
        elif path == "/api/domain-reminders":
            if not self._auth_ok():
                return self._need_auth()
            domain_cfg(self.cfg, persist=True)
            return self._send_json({"ok": True, "domain_reminders": domain_view(self.cfg)})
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
            rows = conn.execute("SELECT agent_id, hostname, ip, first_ts, last_ts FROM pairing ORDER BY first_ts").fetchall()
            conn.close()
            data = [{"agent_id": r[0], "hostname": r[1], "ip": r[2], "first_ts": r[3], "last_ts": r[4]} for r in rows]
            body = json.dumps(data, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path == "/api/history":
            if not self._auth_ok():
                return self._need_auth()
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            data = history_api(self.cfg, (qs.get("id") or [""])[0], (qs.get("range") or ["24h"])[0])
            if data is None:
                return self._send_json({"status": "error"}, 404)
            return self._send_json(data)
        elif path == "/api/compare":
            if not self._auth_ok():
                return self._need_auth()
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            data = compare_api(self.cfg, (qs.get("metric") or ["ping1"])[0], (qs.get("range") or ["24h"])[0])
            return self._send_json(data)
        elif path == "/dl/agent.sh":
            # agent 自更新用的下载口：凭 agent token 取，不用面板登录。文件本身不含任何密钥。
            token = self.headers.get("X-Agent-Token", "")
            ok = False
            if token:
                for s in self.cfg.get("servers", []):
                    if secrets.compare_digest(str(s.get("token", "")), token):
                        ok = True
                        break
            if not ok:
                self.send_response(403)
                self.end_headers()
                return
            try:
                with open(AGENT_DL_PATH, "rb") as f:
                    body = f.read()
            except OSError:
                self.send_response(404)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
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
            page = DASHBOARD_HTML.replace("__SITE_TITLE__", title).replace("__BG_COLOR__", bg).replace("__VERSION__", PANEL_VERSION)
            body = page.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-cache, no-store, must-revalidate")
            self.send_header("Pragma", "no-cache")
            self.send_header("Expires", "0")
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
        pair_ip = self.client_address[0] if self.client_address else ""
        pair_now = int(time.time())
        pair_hits = [t for t in PAIR_HITS.get(pair_ip, []) if pair_now - t < 60]
        pair_hits.append(pair_now)
        PAIR_HITS[pair_ip] = pair_hits
        if len(pair_hits) > 10:
            return self._send_json({"status": "error"}, 429)
        agent_id = str(payload.get("agent_id") or "").strip()
        hostname = "".join(c for c in str(payload.get("hostname") or "").strip()[:64]
                           if c.isalnum() or c in "._- ") or "?"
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

    def _handle_github_webhook(self):
        """GitHub push webhook：只验签名、不直接改文件。验签通过就 detached 启动 updater.sh 去拉取；
        面板本身不向任何服务器下发命令，agent 是下次上报时自己看到新版才去拉。"""
        secret = str(self.cfg.get("webhook_secret") or "")
        if not secret:
            self.send_response(403)
            self.end_headers()
            return
        try:
            length = int(self.headers.get("Content-Length", 0))
            raw = self.rfile.read(length)
        except Exception:
            self.send_response(400)
            self.end_headers()
            return
        sig = self.headers.get("X-Hub-Signature-256", "")
        expect = "sha256=" + hmac.new(secret.encode("utf-8"), raw, hashlib.sha256).hexdigest()
        if not hmac.compare_digest(sig, expect):
            self.send_response(403)
            self.end_headers()
            return
        if self.headers.get("X-GitHub-Event", "") != "push":
            return self._send_json({"status": "ignored"})
        try:
            data = json.loads(raw.decode("utf-8"))
        except Exception:
            self.send_response(400)
            self.end_headers()
            return
        repo = str((data.get("repository") or {}).get("full_name") or "")
        want_repo = str(self.cfg.get("github_repo") or "caoj8898-tech/vps-panel")
        if repo and repo != want_repo:
            return self._send_json({"status": "ignored"})
        branch = str(self.cfg.get("github_branch") or "main")
        ref = str(data.get("ref") or "")
        if ref and ref != "refs/heads/" + branch:
            return self._send_json({"status": "ignored"})
        commit = str(data.get("after") or "")
        try:
            db_add_event("", "update", "📦 仓库有新推送（%s），开始自动同步…" % (commit[:7] if commit else "?"))
        except Exception:
            pass
        try:
            subprocess.Popen(["bash", UPDATER_PATH, commit], start_new_session=True,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except Exception:
            pass
        return self._send_json({"status": "ok"})

    def do_POST(self):
        path = self.path.split("?")[0]
        maybe_reload_config(self.cfg)
        try:
            _clen = int(self.headers.get("Content-Length", 0) or 0)
        except Exception:
            _clen = 0
        if _clen > (33554432 if path == "/api/settings/import" else 1048576):
            self.send_response(413)
            self.end_headers()
            return
        if path == "/login":
            return self._handle_login()
        if path == "/api/pair":
            return self._handle_pair()
        if path in ("/api/restock", "/api/restock/fetch-info", "/api/restock/parse-text",
                    "/api/settings/import"):
            if not self._auth_ok():
                return self._need_auth()
            if not self._same_origin():
                return self._send_json({"error": "请求来源不对"}, 403)
            try:
                length = int(self.headers.get("Content-Length", 0))
                data = json.loads(self.rfile.read(length).decode("utf-8"))
                if not isinstance(data, dict):
                    raise ValueError("not an object")
            except Exception:
                return self._send_json({"error": "请求格式不对"}, 400)
            now = int(time.time())
            if path == "/api/settings/import":
                res = import_backup(self.cfg, data, now)
                if res.get("error"):
                    return self._send_json({"ok": False, "error": res["error"]}, res.get("status", 400))
                return self._send_json(res)
            if path == "/api/restock/parse-text":
                text = str(data.get("text") or "")[:65536]
                if not text.strip():
                    return self._send_json({"ok": False, "error": "先把商家页面文字粘贴进来，再点解析"}, 400)
                url = data.get("url") if data.get("url") and validate_public_url(data["url"])["ok"] else ""
                return self._send_json({"ok": True, "info": parse_pasted_text(text, url)})
            if path == "/api/restock/fetch-info":
                v = validate_public_url(data.get("url") or "")
                if not v["ok"]:
                    return self._send_json({"error": v["error"]}, 400)
                page = fetch_stock_page(v["url"])
                if not page["ok"]:
                    slug = plan_info_from_url(v["url"])
                    missing = []
                    if not slug["name"]:
                        missing.append("套餐名")
                    if not slug["note"]:
                        missing.append("机房/配置说明")
                    missing += ["价格", "当前库存"]
                    info = {"name": slug["name"], "note": slug["note"], "price": None,
                            "status": "unknown", "coupon": "", "coupon_note": "",
                            "order_url": v["url"], "missing": missing}
                    if _probe_online_count(now) <= 0:
                        return self._send_json({"ok": False, "info": info,
                            "error": page["error"] + "，且无在线探针可代抓，已按地址先填能填的，其余手动补"})
                    rcfg = restock_cfg(self.cfg)
                    task = queue_fetch_task(rcfg, v["url"], now)
                    self.cfg["restock"] = rcfg
                    try:
                        save_config(self.cfg)
                    except Exception:
                        pass
                    out = {"ok": False, "pending": True, "nonce": task["nonce"], "info": info,
                           "error": page["error"] + "，已下发探针代抓这个页面，稍等自动填"}
                    out.update(fetch_task_stage(task, now))
                    return self._send_json(out)
                return self._send_json({"ok": True,
                                        "info": parse_plan_info(page["text"], page["final_url"] or v["url"])})
            # /api/restock 动作
            rcfg = restock_cfg(self.cfg, persist=True)
            action = str(data.get("action") or "")
            if action == "fix_plan":
                if not rcfg["enabled"]:
                    return self._send_json({"ok": False, "error": "补货提醒总开关关着，先打开再修复",
                                            "restock": restock_view(rcfg, now)}, 409)
                if monitor_paused(self.cfg):
                    return self._send_json({"ok": False, "error": "监控总开关暂停中，恢复监控后才能修复",
                                            "restock": restock_view(rcfg, now)}, 409)
                plan = next((x for x in rcfg["plans"] if x["id"] == str(data.get("id") or "")), None)
                if not plan:
                    return self._send_json({"error": "套餐不存在"}, 404)
                if not plan["enabled"]:
                    return self._send_json({"ok": False, "error": "这一档开关关着，先打开再修复",
                                            "restock": restock_view(rcfg, now)}, 409)
                # No server rate limit on 修复 (Alex 2027-01-01: still
                # told "7 秒后再点" retrying a still-unknown plan). The
                # button disables itself while in flight; last_fix_at
                # is a diagnostic stamp only.
                plan["last_fix_at"] = now
                self.cfg["restock"] = rcfg
                try:
                    save_config(self.cfg)
                except Exception:
                    pass
                res = check_restock(self.cfg, now, force=True, only_plan_id=plan["id"])
                return self._send_json({"ok": True, "checked": res["checked"],
                                        "notified": res["notified"],
                                        "restock": restock_view(restock_cfg(self.cfg), now)})
            if action == "check_now":
                if not rcfg["enabled"]:
                    return self._send_json({"ok": False, "error": "补货提醒总开关关着，先打开再检查",
                                            "restock": restock_view(rcfg, now)}, 409)
                if monitor_paused(self.cfg):
                    return self._send_json({"ok": False, "error": "监控总开关暂停中，恢复监控后才能检查",
                                            "restock": restock_view(rcfg, now)}, 409)
                wait = RESTOCK_MANUAL_MIN_GAP_SEC - (now - (rcfg["last_manual_check_at"] or 0))
                if rcfg["last_manual_check_at"] and wait > 0:
                    return self._send_json({"ok": False, "wait_sec": wait,
                        "error": "刚查过，%d 秒后再点立即检查" % wait,
                        "restock": restock_view(rcfg, now)}, 429)
                rcfg["last_manual_check_at"] = now
                self.cfg["restock"] = rcfg
                try:
                    save_config(self.cfg)
                except Exception:
                    pass
                res = check_restock(self.cfg, now, force=True)
                return self._send_json({"ok": True, "checked": res["checked"],
                                        "notified": res["notified"],
                                        "restock": restock_view(restock_cfg(self.cfg), now)})
            plan = next((x for x in rcfg["plans"] if x["id"] == str(data.get("id") or "")), None)
            if action == "toggle_master":
                if not isinstance(data.get("enabled"), bool):
                    return self._send_json({"error": "enabled 必须是 true 或 false"}, 400)
                rcfg["enabled"] = data["enabled"]  # 每档开关不动
            elif action == "set_interval":
                try:
                    mins = int(data.get("interval_min"))
                except (TypeError, ValueError):
                    mins = 0
                if not RESTOCK_MIN_INTERVAL <= mins <= RESTOCK_MAX_INTERVAL:
                    return self._send_json(
                        {"error": "检查间隔填 %d-%d 分钟" % (RESTOCK_MIN_INTERVAL, RESTOCK_MAX_INTERVAL)}, 400)
                rcfg["interval_min"] = mins
            elif action == "toggle_plan":
                if not plan:
                    return self._send_json({"error": "套餐不存在"}, 404)
                if not isinstance(data.get("enabled"), bool):
                    return self._send_json({"error": "enabled 必须是 true 或 false"}, 400)
                plan["enabled"] = data["enabled"]  # 只动这一档
            elif action == "ack_plan":
                if not plan:
                    return self._send_json({"error": "套餐不存在"}, 404)
                plan["unseen"] = False
                plan["acked"] = True
            elif action == "delete_plan":
                if not plan:
                    return self._send_json({"error": "套餐不存在"}, 404)
                rcfg["plans"] = [x for x in rcfg["plans"] if x["id"] != plan["id"]]
            elif action in ("add_plan", "update_plan"):
                stock_v = validate_public_url(data.get("stock_url") or "")
                if not stock_v["ok"]:
                    return self._send_json({"error": "库存页地址：" + stock_v["error"]}, 400)
                order_url = str(data.get("order_url") or "").strip()
                if order_url:
                    ov = validate_public_url(order_url)
                    if not ov["ok"]:
                        return self._send_json({"error": "下单链接：" + ov["error"]}, 400)
                    order_url = ov["url"]
                if not str(data.get("name") or "").strip():
                    return self._send_json({"error": "套餐名不能为空"}, 400)
                if action == "add_plan":
                    if len(rcfg["plans"]) >= RESTOCK_MAX_PLANS:
                        return self._send_json(
                            {"error": "最多盯 %d 档，先删掉不盯的" % RESTOCK_MAX_PLANS}, 400)
                    new_plan = normalize_restock_plan({
                        "id": "r" + secrets.token_hex(6), "name": data.get("name"),
                        "note": data.get("note"), "price": data.get("price"),
                        "stock_url": stock_v["url"], "order_url": order_url, "enabled": True,
                        "status": data.get("status") if data.get("status") in ("in", "out") else "unknown",
                        "last_result": data.get("status") if data.get("status") in ("in", "out") else "",
                        "last_checked_at": now, "coupon": data.get("coupon"),
                        "coupon_note": data.get("coupon_note"),
                        "coupon_at": now if data.get("coupon") else 0})
                    if not new_plan:
                        return self._send_json({"error": "套餐信息不完整"}, 400)
                    rcfg["plans"].append(new_plan)
                else:
                    if not plan:
                        return self._send_json({"error": "套餐不存在"}, 404)
                    addr_changed = stock_v["url"] != plan["stock_url"]
                    coupon_in = str(data.get("coupon") or "") if data.get("coupon") is not None else plan["coupon"]
                    merged_in = dict(plan, name=data.get("name"), note=data.get("note"),
                                     price=data.get("price"), stock_url=stock_v["url"],
                                     order_url=order_url)
                    if addr_changed:
                        merged_in.update({
                            "status": data.get("status") if data.get("status") in ("in", "out") else "unknown",
                            "last_result": data.get("status") if data.get("status") in ("in", "out") else "",
                            "last_error": "", "unseen": False,
                            "coupon": "" if coupon_in == plan["coupon"] else coupon_in,
                            "coupon_note": "" if coupon_in == plan["coupon"]
                                           else (data.get("coupon_note") if data.get("coupon_note") is not None
                                                 else plan["coupon_note"]),
                            "coupon_at": 0 if coupon_in == plan["coupon"] else now})
                    else:
                        merged_in["coupon"] = coupon_in
                        merged_in["coupon_note"] = data.get("coupon_note")                             if data.get("coupon_note") is not None else plan["coupon_note"]
                        if data.get("status") in ("in", "out"):
                            merged_in.update({"status": data["status"],
                                              "last_result": data["status"], "last_error": ""})
                    merged = normalize_restock_plan(merged_in)
                    if not merged:
                        return self._send_json({"error": "套餐信息不完整"}, 400)
                    plan.update(merged)
            else:
                return self._send_json({"error": "未知操作"}, 400)
            self.cfg["restock"] = rcfg
            try:
                save_config(self.cfg)
            except Exception:
                return self._send_json({"error": "保存失败"}, 500)
            return self._send_json({"ok": True, "restock": restock_view(rcfg, now)})
        if path == "/api/domain-reminders":
            if not self._auth_ok():
                return self._need_auth()
            if not self._same_origin():
                return self._send_json({"error": "请求来源不对"}, 403)
            try:
                length = int(self.headers.get("Content-Length", 0))
                data = json.loads(self.rfile.read(length).decode("utf-8"))
            except Exception:
                return self._send_json({"error": "请求格式不对"}, 400)
            dc = domain_cfg(self.cfg, persist=True)
            action = str(data.get("action") or "")
            def find_domain():
                return next((x for x in dc["domains"] if x["id"] == str(data.get("id") or "")), None)
            def valid_input(domain, start, expiry):
                dm = str(domain or "").strip().lower()
                if not re.fullmatch(r"(?=.{1,253}$)[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+", dm):
                    return "域名格式不对，要像 example.com"
                if not _ymd(start) or not _ymd(expiry):
                    return "开始时间和到期时间都要填（年-月-日）"
                if not start < expiry:
                    return "到期时间要晚于开始时间"
                return ""
            if action == "toggle":
                if not isinstance(data.get("enabled"), bool):
                    return self._send_json({"error": "enabled 必须是 true 或 false"}, 400)
                dc["enabled"] = data["enabled"]
            elif action == "lead":
                try:
                    lead = int(data.get("lead_months"))
                except (TypeError, ValueError):
                    lead = 0
                if not 1 <= lead <= 12:
                    return self._send_json({"error": "提前月数填 1-12"}, 400)
                dc["lead_months"] = lead
            elif action == "add":
                err = valid_input(data.get("domain"), data.get("start"), data.get("expiry"))
                if err:
                    return self._send_json({"error": err}, 400)
                dm = str(data["domain"]).strip().lower()
                if any(x["domain"] == dm for x in dc["domains"]):
                    return self._send_json({"error": "这个域名已经添加过了"}, 409)
                if len(dc["domains"]) >= 20:
                    return self._send_json({"error": "域名最多添加 20 个"}, 400)
                dc["domains"].append({"id": "d" + secrets.token_hex(6), "domain": dm,
                    "start": data["start"], "expiry": data["expiry"],
                    "last_activated_at": 0, "prev": None, "rounds": {}})
            elif action == "update":
                d = find_domain()
                if not d:
                    return self._send_json({"error": "域名不存在"}, 404)
                err = valid_input(data.get("domain"), data.get("start"), data.get("expiry"))
                if err:
                    return self._send_json({"error": err}, 400)
                dm = str(data["domain"]).strip().lower()
                if any(x["id"] != d["id"] and x["domain"] == dm for x in dc["domains"]):
                    return self._send_json({"error": "这个域名已经添加过了"}, 409)
                if dm != d["domain"] or data["start"] != d["start"] or data["expiry"] != d["expiry"]:
                    d["domain"], d["start"], d["expiry"] = dm, data["start"], data["expiry"]
                    d["rounds"], d["prev"] = {}, None
            elif action == "delete":
                d = find_domain()
                if not d:
                    return self._send_json({"error": "域名不存在"}, 404)
                dc["domains"] = [x for x in dc["domains"] if x["id"] != d["id"]]
            elif action == "activate":
                d = find_domain()
                if not d:
                    return self._send_json({"error": "域名不存在"}, 404)
                first = _reminder_stages(_ymd(d["expiry"]), dc["lead_months"])[0]
                if _beijing_now().date() < first[2]:
                    return self._send_json({"error": "还没到提醒时间（%s 开始），按钮暂时不能点" % first[2]}, 409)
                ns, ne = _next_cycle(_ymd(d["start"]), _ymd(d["expiry"]))
                d["prev"] = {"start": d["start"], "expiry": d["expiry"],
                             "last_activated_at": d["last_activated_at"], "rounds": d["rounds"]}
                d["start"], d["expiry"] = ns.strftime("%Y-%m-%d"), ne.strftime("%Y-%m-%d")
                d["rounds"] = {}
                d["last_activated_at"] = int(time.time())
                db_add_event("", "domain", "✅ 域名已激活并滚到下一周期：%s（%s ～ %s）" % (d["domain"], d["start"], d["expiry"]))
            elif action == "undo":
                d = find_domain()
                if not d:
                    return self._send_json({"error": "域名不存在"}, 404)
                if not d.get("prev"):
                    return self._send_json({"error": "没有可恢复的上一周期"}, 409)
                d["start"], d["expiry"] = d["prev"]["start"], d["prev"]["expiry"]
                d["last_activated_at"] = d["prev"].get("last_activated_at", 0)
                d["rounds"] = d["prev"].get("rounds") or {}
                d["prev"] = None
                db_add_event("", "domain", "↩️ 域名已恢复上一周期：%s（%s ～ %s），本轮提醒继续" % (d["domain"], d["start"], d["expiry"]))
            else:
                return self._send_json({"error": "未知操作"}, 400)
            self.cfg["domain_reminders"] = dc
            try:
                save_config(self.cfg)
            except Exception:
                return self._send_json({"error": "保存失败"}, 500)
            return self._send_json({"ok": True, "domain_reminders": domain_view(self.cfg)})
        if path in ("/api/group-order", "/api/settings/groups", "/api/settings/group-labels"):
            if not self._auth_ok():
                return self._need_auth()
            if not self._same_origin():
                return self._send_json({"error": "请求来源不对"}, 403)
            try:
                length = int(self.headers.get("Content-Length", 0))
                data = json.loads(self.rfile.read(length).decode("utf-8"))
                if not isinstance(data, dict):
                    raise ValueError("not an object")
            except Exception:
                return self._send_json({"error": "请求格式不对"}, 400)
            ids = {s.get("id") for s in self.cfg.get("servers", [])}
            if path == "/api/settings/group-labels":
                if not isinstance(data.get("group_labels"), dict):
                    return self._send_json({"error": "分组名格式不对"}, 400)
                labels = group_labels_of({"group_labels": data["group_labels"]})
                self.cfg["group_labels"] = labels
                try:
                    save_config(self.cfg)
                except Exception:
                    return self._send_json({"error": "保存失败"}, 500)
                return self._send_json({"ok": True, "group_labels": labels})
            if path == "/api/group-order":
                # 按种类视图的组内手动顺序：每组独立，不动手动顺序。
                group = str(data.get("group") or "")
                order = data.get("order")
                if not isinstance(order, list):
                    return self._send_json({"status": "error"}, 400)
                order = [str(x) for x in order]
                groups = normalize_home_groups(self.cfg.get("home_groups") or {}, ids)
                if group not in DEFAULT_GROUP_LABELS and not any(g["id"] == group for g in groups["custom"]):
                    return self._send_json({"status": "error"}, 400)
                if len(set(order)) != len(order) or not all(i in ids for i in order):
                    return self._send_json({"status": "error"}, 400)
                if order:
                    groups["orders"][group] = order
                else:
                    groups["orders"].pop(group, None)
                self.cfg["home_groups"] = groups
                try:
                    save_config(self.cfg)
                except Exception:
                    return self._send_json({"status": "error"}, 500)
                return self._send_json({"status": "ok", "home_groups": groups})
            # /api/settings/groups：保存自定义分组，保留存活组的组内顺序。
            if not isinstance(data.get("home_groups"), dict):
                return self._send_json({"error": "分组格式不对"}, 400)
            prev = normalize_home_groups(self.cfg.get("home_groups") or {}, ids)
            groups = normalize_home_groups(data["home_groups"], ids)
            for k, v in prev["orders"].items():
                if k not in groups["orders"] and (k in DEFAULT_GROUP_LABELS
                        or any(g["id"] == k for g in groups["custom"])):
                    groups["orders"][k] = v
            self.cfg["home_groups"] = groups
            try:
                save_config(self.cfg)
            except Exception:
                return self._send_json({"error": "保存失败"}, 500)
            return self._send_json({"ok": True, "home_groups": groups})
        if path == "/api/order":
            if not self._auth_ok():
                return self._need_auth()
            if not self._same_origin():
                return self._send_json({"status": "error"}, 403)
            try:
                length = int(self.headers.get("Content-Length", 0))
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                order = [str(x) for x in payload.get("order", [])]
            except Exception:
                return self._send_json({"status": "error"}, 400)
            servers = self.cfg.get("servers", [])
            by_id = {s.get("id"): s for s in servers}
            if set(order) != set(by_id.keys()) or len(order) != len(by_id):
                return self._send_json({"status": "error"}, 400)
            self.cfg["servers"] = [by_id[i] for i in order]
            try:
                save_config(self.cfg)
            except Exception:
                return self._send_json({"status": "error"}, 500)
            return self._send_json({"status": "ok"})
        if path == "/api/unthrottle":
            if not self._auth_ok():
                return self._need_auth()
            if not self._same_origin():
                return self._send_json({"status": "error"}, 403)
            try:
                length = int(self.headers.get("Content-Length", 0))
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                server_id = str(payload.get("server_id") or "").strip()
            except Exception:
                return self._send_json({"status": "error"}, 400)
            srv = None
            for s in self.cfg.get("servers", []):
                if s.get("id") == server_id:
                    srv = s
                    break
            if srv is None:
                return self._send_json({"status": "error"}, 400)
            now = int(time.time())
            nr = next_reset(period_now(srv, now), int(srv.get("reset_day", 1) or 1))
            srv["throttle_cleared_until"] = next_reset_ts(srv, now)
            try:
                save_config(self.cfg)
            except Exception:
                return self._send_json({"status": "error"}, 500)
            db_add_event(server_id, "throttle", "🔓 手动解除了 %s 的限速/断流（到 %s 号重置前不再执行）" % (server_display_name(srv), nr.strftime("%m-%d")))
            return self._send_json({"status": "ok"})
        if path == "/api/webhook/github":
            return self._handle_github_webhook()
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
        cc = normalize_country_code(payload.get("country"))
        _stored_cc = normalize_country_code(srv.get("country"))
        if _stored_cc and _stored_cc != srv.get("country"):
            srv["country"] = _stored_cc
            try:
                save_config(self.cfg)
            except Exception:
                pass
        elif cc and not srv.get("country"):
            srv["country"] = cc
            try:
                save_config(self.cfg)
            except Exception:
                pass
        handle_report(srv, payload, self.cfg)
        # 补货探针：只收与已下发任务 nonce + 地址对得上的回传，
        # 再把待抓任务随回包下发（窄能力，无命令执行）。
        restock_probe = []
        try:
            now = int(time.time())
            rcfg = restock_cfg(self.cfg)
            before_probe = json.dumps(rcfg, sort_keys=True, ensure_ascii=False)
            results = payload.get("restock_probe_results")
            if isinstance(results, list) and results:
                def _persist_probe():
                    self.cfg["restock"] = rcfg
                    save_config(self.cfg)
                def _notify_probe(text, plan):
                    res = notify_restock(self.cfg, text, now)
                    if res["ok"]:
                        db_add_event("", "restock", text.split("\n")[0])
                    return res
                apply_probe_results(self.cfg, rcfg, results, now, server_id=srv["id"],
                                    probe_count=max(1, _probe_online_count(now)),
                                    notify_fn=_notify_probe, persist_fn=_persist_probe)
            restock_probe = take_probe_tasks(rcfg, srv["id"], now)
            if json.dumps(rcfg, sort_keys=True, ensure_ascii=False) != before_probe:
                self.cfg["restock"] = rcfg
                try:
                    save_config(self.cfg)
                except Exception:
                    pass
        except Exception:
            restock_probe = []
        ins = throttle_instruction(srv, int(time.time()))
        lv = latest_versions()
        upd = {}
        if lv.get("agent_sha"):
            upd = {"agent_sha": lv["agent_sha"], "agent_url": "/dl/agent.sh"}
        resp_obj = {"ok": True, "throttle": ins, "update": upd}
        if restock_probe:
            resp_obj["restock_probe"] = restock_probe[:8]
        body = json.dumps(resp_obj, ensure_ascii=False).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def add_server(server_id, name, country="", quota_gb="0", net_mode="tx", reset_day="1", expire_date=""):
    if (not server_id) or any(not (ch.isascii() and ch.isalnum()) and ch not in "-_" for ch in server_id):
        print("服务器 ID 只能用英文字母、数字、- 和 _（不能有空格或中文），如 oracle、dedirock-la")
        return
    cc = normalize_country_code(country)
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
    _is_new_cfg = not os.path.exists(CONFIG_PATH)
    _new_pwd = secrets.token_urlsafe(12) if _is_new_cfg else ""
    cfg = load_config() if os.path.exists(CONFIG_PATH) else {
        "port": 25800,
        "dashboard_user": "admin",
        "dashboard_password": _new_pwd,
        "servers": [],
    }
    # Same ID again = another machine on that account; ID stays, name differs.
    siblings = [x for x in cfg.get("servers", []) if account_id_of(x).lower() == server_id.lower()]
    internal_id = unique_internal_id(server_id, cfg.get("servers", []))
    name = unique_machine_name(name, cfg.get("servers", []))
    if not name and siblings:
        name = unique_machine_name("%s %s" % (server_id, str(len(siblings) + 1).zfill(2)), cfg.get("servers", []))
    if not q and siblings:
        q = max(quota_bytes(x) for x in siblings) / GIB
    token = secrets.token_urlsafe(24)
    cfg.setdefault("servers", []).append({
        "id": internal_id, "account_id": account_id_of(siblings[0]) if siblings else server_id, "name": name, "token": token,
        "flag": "", "country": cc, "tags": [], "quota_gb": q, "quota_unit": "gib", "reset_day": rd, "net_mode": mode,
        "expire_date": exp, "last_ip": "",
        "period_tz": "local",
        "show_alive": True, "show_alive_set": True, "server_type": "auto",
        "created_manual": "",
    })
    if _new_pwd:
        cfg["dashboard_password"] = _hash_password(_new_pwd)
    save_config(cfg)
    mode_cn = {"tx": "仅出站", "both": "双向", "rx": "仅入站", "max": "双向取大"}.get(mode, mode)
    print("已添加服务器:", server_id, name, ("（同账号第 %d 台，流量共用额度）" % (len(siblings) + 1)) if siblings else "")
    print("该服务器的 Agent Token:", token, "（只显示这一次，请立即记好；之后可用自动绑定模式，不用再粘贴 Token）")
    print("流量设置: 上限 %s GB | 计费 %s | 每月 %s 号重置%s" % (q, mode_cn, rd, (" | 到期 " + exp) if exp else ""))
    if _new_pwd:
        print("面板登录: 用户", cfg.get("dashboard_user", "admin"), "密码", _new_pwd, "（只显示这一次，请立即记好）")
    else:
        print("面板登录: 用户", cfg.get("dashboard_user", "admin"), "密码", _mask(cfg.get("dashboard_password")))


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
        if period_tz(s) == "utc":
            extra += " | UTC重置"
        if str(s.get("used_offset_period", "")) == period_key(s):
            extra += " | 本周期已校准官方已用"
        print("%s | %s | 上限 %s GB | 计费 %s | 每月%s号重置%s" % (
            s.get("id"), server_display_name(s), s.get("quota_gb", 0),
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
            s["quota_unit"] = "gib"
            s["net_mode"] = mode
            save_config(cfg)
            print("已设置：%s 上限 %s GB，计费 %s（商家口径，2TB=2048，10TB=10240；只改了这一台，其他服务器不受影响）" % (server_id, gb_val, mode))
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


def set_throttle(server_id, field, value):
    field = (field or "").strip()
    value = (value or "").strip()
    cfg = load_config()
    srv = None
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            srv = s
            break
    if srv is None:
        print("找不到 id 为 %s 的服务器，现在有：" % server_id)
        list_servers()
        return
    th = srv.setdefault("throttle", {"enabled": False, "pct": 80, "mbps": 5})
    co = srv.setdefault("cutoff", {"enabled": False, "pct": 95})
    if field == "enabled":
        th["enabled"] = value.lower() in ("on", "1", "yes", "y", "true", "启用")
        print("已设置：%s 限速%s" % (server_id, "启用" if th["enabled"] else "关闭"))
    elif field == "pct":
        try:
            v = float(value)
        except (TypeError, ValueError):
            print("触发百分比不对，要填 1 到 99 的数字：", value)
            return
        if v < 1 or v > 99:
            print("触发百分比要在 1 到 99 之间：", value)
            return
        th["pct"] = v
        print("已设置：%s 限速触发百分比 %s%%" % (server_id, v))
    elif field == "mbps":
        try:
            v = int(float(value))
        except (TypeError, ValueError):
            print("限速值不对，要填 1 到 1000 的整数（Mbps）：", value)
            return
        if v < 1 or v > 1000:
            print("限速值要在 1 到 1000 Mbps 之间：", value)
            return
        th["mbps"] = v
        print("已设置：%s 限速值 %s Mbps" % (server_id, v))
    elif field == "cutoff_enabled":
        co["enabled"] = value.lower() in ("on", "1", "yes", "y", "true", "启用")
        print("已设置：%s 断流%s" % (server_id, "启用" if co["enabled"] else "关闭"))
    elif field == "cutoff_pct":
        try:
            v = float(value)
        except (TypeError, ValueError):
            print("断流百分比不对，要填 1 到 99 的数字：", value)
            return
        if v < 1 or v > 99:
            print("断流百分比要在 1 到 99 之间：", value)
            return
        co["pct"] = v
        print("已设置：%s 断流触发百分比 %s%%" % (server_id, v))
    else:
        print("字段不对：enabled / pct / mbps / cutoff_enabled / cutoff_pct")
        return
    save_config(cfg)


def unthrottle_cmd(server_id):
    cfg = load_config()
    srv = None
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            srv = s
            break
    if srv is None:
        print("找不到 id 为 %s 的服务器，现在有：" % server_id)
        list_servers()
        return
    now = int(time.time())
    nr = next_reset(period_now(srv, now), int(srv.get("reset_day", 1) or 1))
    srv["throttle_cleared_until"] = next_reset_ts(srv, now)
    save_config(cfg)
    print("已解除：%s 的限速/断流到 %s 号重置前不再执行" % (server_id, nr.strftime("%m-%d")))


def throttle_status(server_id=""):
    cfg = load_config()
    now = int(time.time())
    servers = cfg.get("servers", [])
    if server_id:
        servers = [s for s in servers if s.get("id") == server_id]
    if not servers:
        print("找不到 id 为 %s 的服务器" % server_id)
        list_servers()
        return
    for srv in servers:
        ins = throttle_instruction(srv, now)
        th = srv.get("throttle") or {}
        co = srv.get("cutoff") or {}
        print("%s（%s）：限速%s（触发 %s%%，限 %s Mbps），断流%s（触发 %s%%）；本月已用 %s%%，当前状态：%s" % (
            server_display_name(srv), srv["id"],
            "启用" if th.get("enabled") else "关闭", th.get("pct", 80), th.get("mbps", 5),
            "启用" if co.get("enabled") else "关闭", co.get("pct", 95),
            ins["pct"], {"none": "不限速", "limit": "限速中", "cutoff": "保底断流"}.get(ins["mode"], ins["mode"])))


def set_spec(server_id, mem_gb, disk_gb):
    """规格总量（开机输入）：内存/磁盘 GB，0 = 按实测总量显示。"""
    try:
        mem_val = min(100000.0, max(0.0, float(mem_gb)))
        disk_val = min(1000000.0, max(0.0, float(disk_gb)))
    except (TypeError, ValueError):
        print("规格要填不小于 0 的数字（0 = 按实测），如 set-spec Oracle 12 100")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["spec_mem_gb"] = int(mem_val) if mem_val == int(mem_val) else mem_val
            s["spec_disk_gb"] = int(disk_val) if disk_val == int(disk_val) else disk_val
            save_config(cfg)
            print("已设置规格总量：%s 内存 %s GB、磁盘 %s GB（0 = 按实测；总量按填的显示，已用按实际）"
                  % (server_id, s["spec_mem_gb"], s["spec_disk_gb"]))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_name(server_id, name):
    name = (name or "").strip()
    # 名称可清空：首页只显示服务商（同步 CF 版 v20261221.11）
    if len(name) > 40:
        print("名称太长了（最多 40 个字）")
        return
    cfg = load_config()
    if name and any(x.get("id") != server_id and str(x.get("name") or "").strip() == name
                    for x in cfg.get("servers", [])):
        print("名称「%s」已被另一台服务器使用，换一个名称（如圣何塞02）" % name)
        return
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            old = str(s.get("name") or "").strip()
            s["name"] = name
            save_config(cfg)
            print("已改名：%s 从「%s」改成「%s」（只改了显示名字，id、Token、绑定都不动）" % (server_id, old, name or "（空，只显示服务商）"))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_id(server_id, new_id):
    """后期修改显示 ID（account_id）：内部档案键不动，历史/月流量/Agent
    绑定都不丢；改成已有账号 ID = 这台并入那个账号共用额度，只改这台。"""
    new_id = (new_id or "").strip()
    if not re.fullmatch(r"[A-Za-z0-9\-_]+", new_id):
        print("服务器 ID 只能用英文字母、数字、- 和 _（不能有空格或中文），如 Oracle、dedirock-la")
        return
    cfg = load_config()
    servers = cfg.get("servers", [])
    for s in servers:
        if s.get("id") == server_id:
            old = account_id_of(s)
            target = next((x for x in servers if x.get("id") != server_id
                           and account_id_of(x).lower() == new_id.lower()), None)
            s["account_id"] = account_id_of(target) if target else new_id
            save_config(cfg)
            print("已改 ID：%s 从「%s」改成「%s」（只改这台，历史、月流量、Agent 绑定都不动%s）"
                  % (s.get("name") or server_id, old, s["account_id"],
                     "，已并入该账号共用额度" if target else ""))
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


def set_github_token(token):
    token = (token or "").strip()
    cfg = load_config()
    if token:
        cfg["github_token"] = token
        save_config(cfg)
        print("GitHub token 已保存（只读 token，只放在面板机上，agent 不用它）。")
    else:
        cfg.pop("github_token", None)
        save_config(cfg)
        print("GitHub token 已清除（仓库改公开后就不需要它了）。")


def set_webhook_secret(secret):
    secret = (secret or "").strip()
    cfg = load_config()
    if secret:
        cfg["webhook_secret"] = secret
        save_config(cfg)
        print("Webhook 密钥已保存。去 GitHub 仓库 Settings → Webhooks 里填同一个密钥。")
    else:
        cfg.pop("webhook_secret", None)
        save_config(cfg)
        print("Webhook 密钥已清除（自动更新随之关闭）。")


def set_github_repo(repo):
    repo = (repo or "").strip()
    if not repo or "/" not in repo:
        print("仓库格式不对，要像这样：caoj8898-tech/vps-panel")
        return
    cfg = load_config()
    cfg["github_repo"] = repo
    save_config(cfg)
    print("仓库已设为：%s" % repo)


def github_status():
    cfg = load_config()
    print("仓库：%s（分支 %s）" % (cfg.get("github_repo") or "caoj8898-tech/vps-panel", cfg.get("github_branch") or "main"))
    print("GitHub token：%s" % _mask(cfg.get("github_token")))
    print("Webhook 密钥：%s" % _mask(cfg.get("webhook_secret")))
    lv = latest_versions()
    if lv:
        print("最新版本：agent %s | panel %s | 提交 %s | %s" % (
            (lv.get("agent_sha") or "")[:12], (lv.get("panel_sha") or "")[:12],
            (lv.get("commit") or "")[:7],
            datetime.fromtimestamp(lv.get("updated_ts", 0)).strftime("%Y-%m-%d %H:%M") if lv.get("updated_ts") else ""))
    else:
        print("最新版本：还没有同步过（等仓库推送一次 webhook，或手动跑 updater.sh）")
    st = update_status()
    if st:
        print("最近一次同步：%s | %s | %s" % (
            st.get("result", ""), st.get("commit", "")[:7],
            datetime.fromtimestamp(st.get("ts", 0)).strftime("%Y-%m-%d %H:%M") if st.get("ts") else ""))
        if st.get("error"):
            print("  失败原因：%s" % st.get("error"))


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
    cfg["dashboard_password"] = _hash_password(pwd)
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


def alive_status(server_id):
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            t = server_type(s)
            print("服务器类型：%s（设置：%s）" % ("甲骨文" if t == "oracle" else "普通 VPS", s.get("server_type") or "auto"))
            print("显示开关：%s" % ("开" if show_days(s) else "关"))
            if t == "oracle":
                print("自动识别开通日期：%s" % (clean_created(s.get("created")) or "暂未识别到"))
                print("手动开通日期：%s" % (clean_created(s.get("created_manual")) or "（未填）"))
                days = alive_days(s)
                print("当前存活天数：%s" % (("%d 天" % days) if days else "（不显示）"))
            else:
                sec = db_online_get(s["id"], period_key(s))
                print("当前在线天数：%d 天（累计 %d 秒，本周期）" % (sec // 86400, sec))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_alive(server_id, action):
    action = (action or "").strip().lower()
    if action not in ("on", "off", "toggle"):
        print("用法: set-alive 服务器id on|off|toggle")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["show_alive"] = (not show_days(s)) if action == "toggle" else (action == "on")
            s["show_alive_set"] = True
            save_config(cfg)  # 开关拨动即保存，不用另点保存
            print("已设置：%s 的存活/在线天数显示为%s（只改了这一台）" % (server_id, "开" if s["show_alive"] else "关"))
            alive_status(server_id)
            return
    print("找不到 id 为 %s 的服务器" % server_id)


def set_days(server_id, days_str):
    try:
        days = int(days_str)
    except (TypeError, ValueError):
        print("天数不对，填整数天数（如 18）")
        return
    days = max(0, min(36500, days))
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            if is_oracle_type(s):
                d = beijing_today() - timedelta(days=max(0, days - 1))
                s["created_manual"] = d.strftime("%Y-%m-%d")
            else:
                db_online_set(s["id"], period_key(s), days * 86400)
            s["show_alive"] = True; s["show_alive_set"] = True
            save_config(cfg)
            print("已设置：%s 的%s为 %d 天，之后接着累计" % (server_id, "存活天数" if is_oracle_type(s) else "在线天数", days))
            alive_status(server_id)
            return
    print("找不到 id 为 %s 的服务器" % server_id)


def set_type(server_id, t):
    t = (t or "").strip().lower()
    if t not in ("auto", "oracle", "vps"):
        print("用法: set-type 服务器id auto|oracle|vps")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["server_type"] = t
            save_config(cfg)
            print("已设置：%s 类型为 %s" % (server_id, t))
            alive_status(server_id)
            return
    print("找不到 id 为 %s 的服务器" % server_id)


def set_created(server_id, date_str):
    date_str = (date_str or "").strip()
    if date_str and date_str != "clear" and not clean_created(date_str):
        print("日期不对，要像 2026-10-02 这样（年-月-日，不能是未来日期），或用 clear 清除恢复自动识别")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["created_manual"] = "" if date_str == "clear" else date_str
            save_config(cfg)
            print("已设置：%s 的手动开通日期为 %s（只改了这一台）"
                  % (server_id, s["created_manual"] or "（已清除，恢复自动识别）"))
            alive_status(server_id)
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_country(server_id, cc):
    raw = (cc or "").strip().lower()
    if raw == "clear":
        cc = ""
    else:
        cc = normalize_country_code(cc)
        if not cc:
            print("国家代码不对，要两个英文字母（如 us、cn、jp；英国 uk/gb 都行），或用 clear 清除")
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


def set_offset(server_id, gb_str=None):
    """官方已用流量校准（同步 CF 版 v20261229.3 起；旧版没有网页设置页，
    走服务器管理菜单 7 / 命令 set-official-used，set-offset 是旧命令名保留兼容）。
    填商家页面当前已用 GB：本周期月流量对齐官方值，之后继续累计；
    再校准是替换不是叠加；留空只看面板当前数不改；填 0 清除校准；
    负数拒绝；下个周期自动失效。内部仍存 used_offset 差值（字节），
    旧版已存的起点差值原样继续生效，直到重新校准或清除。"""
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            pkey = period_key(s)
            mrx, mtx = db_get_monthly(server_id, pkey)
            cur = monthly_used(s, pkey, mrx, mtx)
            if gb_str is None or str(gb_str).strip() == "":
                print("面板当前：%s 本周期已用 %s（%.2f GB）。校准就填商家页面当前已用 GB，保存后对齐官方值、之后继续累计；填 0 清除校准；不填不改。"
                      % (server_id, fmt_traffic_gb(cur), cur / GIB))
                return
            try:
                gb = float(gb_str)
            except (TypeError, ValueError):
                print("官方已用校准要填不小于 0 的数字（留空不改，填 0 清除校准）")
                return
            if gb < 0 or gb != gb or gb == float("inf"):
                print("官方已用校准要填不小于 0 的数字（留空不改，填 0 清除校准）")
                return
            if gb == 0:
                s["used_offset"] = 0
                s["used_offset_period"] = ""
                save_config(cfg)
                print("已清除校准：%s 本周期已用回到面板累计 %s（只改了这一台）"
                      % (server_id, fmt_traffic_gb(monthly_used(s, pkey, mrx, mtx))))
                return
            s["used_offset"] = official_calibration_offset(s, pkey, mrx, mtx, gb)
            s["used_offset_period"] = pkey
            save_config(cfg)
            print("已校准：%s 本周期已用对齐官方 %s（面板原来 %s），之后继续累计；再校准直接填新官方数（替换不叠加），下个周期自动失效"
                  % (server_id, fmt_traffic_gb(gb * GIB), fmt_traffic_gb(cur)))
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
            print("已设置：%s 的流量每月 %d 号重置（和服务商周期对齐后，再用服务器管理菜单 7 校准官方已用）" % (server_id, day))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def set_period_tz(server_id, tz):
    tz = (tz or "").strip().lower()
    if tz not in ("utc", "local"):
        print("时区不对，只能填 utc（按 UTC 零点重置）或 local（面板主机本地时间）；甲骨文固定 UTC 不用改")
        return
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            if is_oracle_type(s):
                s["period_tz"] = "utc"
                save_config(cfg)
                print("甲骨文服务器固定按 UTC 重置流量（官方 UTC 自然月），不用改")
                return
            s["period_tz"] = tz
            save_config(cfg)
            print("已设置：%s 的流量重置周期按 %s 计算（只改了这一台）" % (
                server_id, "UTC" if tz == "utc" else "面板主机本地时间"))
            return
    print("找不到 id 为 %s 的服务器，现在有：" % server_id)
    list_servers()


def pair_list():
    conn = db()
    rows = conn.execute("SELECT agent_id, hostname, ip, first_ts, last_ts FROM pairing ORDER BY first_ts").fetchall()
    conn.close()
    if not rows:
        print("（没有等待绑定的 Agent）")
        return
    for r in rows:
        first = datetime.fromtimestamp(r[3]).strftime("%m-%d %H:%M") if r[3] else "?"
        print("%s | %s | %s | 首次出现 %s" % (r[0], r[1] or "?", r[2] or "?", first))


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
    db_add_event(server_id, "pair", "✅ 已绑定 Agent：%s（主机名 %s）绑定到 %s" % (agent_id[:8], row[0] or "?", server_display_name(srv)))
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
        conn.execute("DELETE FROM history WHERE server_id=?", (server_id,))
        conn.execute("DELETE FROM sent_alerts WHERE key LIKE ?", ("traffic:" + server_id + ":%",))
        conn.execute("DELETE FROM sent_alerts WHERE key=?", ("offline:" + server_id,))
        conn.execute("DELETE FROM bindings WHERE server_id=?", (server_id,))
        conn.commit()
        conn.close()
    except Exception:
        pass
    print("已删除服务器：%s（配置和它的历史流量记录都清掉了，其他服务器不受影响）" % server_id)


def set_provider(server_id, value):
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            s["provider_manual"] = "" if value.strip().lower() == "clear" else clean_geo_text(value, 32)
            save_config(cfg)
            print("已设置：%s 的服务商为 %s（留空/clear 恢复按 IP 自动查）" % (server_id, s["provider_manual"] or "（自动）"))
            return
    print("找不到 id 为 %s 的服务器" % server_id)

def set_region(server_id, zh, en=""):
    cfg = load_config()
    for s in cfg.get("servers", []):
        if s.get("id") == server_id:
            if zh.strip().lower() == "clear":
                s["region_zh_manual"] = ""; s["region_en_manual"] = ""
            else:
                s["region_zh_manual"] = clean_geo_text(zh, 32)
                s["region_en_manual"] = clean_geo_text(en, 48)
                paired = city_en(s["region_zh_manual"])
                if paired and city_zh(s["region_en_manual"], "") != re.sub(r"(市|地区|区)$", "", s["region_zh_manual"]):
                    s["region_en_manual"] = paired
            save_config(cfg)
            print("已设置：%s 的地区为 %s %s（clear 恢复按 IP 自动查）" % (
                server_id, s["region_zh_manual"] or "（自动）", s["region_en_manual"]))
            return
    print("找不到 id 为 %s 的服务器" % server_id)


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
        notify(cfg, "✅ Vps Panel 告警测试：能收到这条，说明推送通道配好了。")
        print("测试告警已发出（发到哪个通道取决于 config.json 里 alerts 的配置）")
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "list":
        list_servers()
        return
    if len(sys.argv) >= 5 and sys.argv[1] == "set-quota":
        set_quota(sys.argv[2], sys.argv[3], sys.argv[4])
        return
    if len(sys.argv) >= 5 and sys.argv[1] == "set-throttle":
        set_throttle(sys.argv[2], sys.argv[3], sys.argv[4])
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "unthrottle":
        unthrottle_cmd(sys.argv[2])
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "throttle-status":
        throttle_status(sys.argv[2] if len(sys.argv) >= 3 else "")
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
    if len(sys.argv) >= 4 and sys.argv[1] == "set-id":
        set_id(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 5 and sys.argv[1] == "set-spec":
        set_spec(sys.argv[2], sys.argv[3], sys.argv[4])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-name":
        set_name(sys.argv[2], " ".join(sys.argv[3:]))
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "set-bg":
        set_bg(sys.argv[2])
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "set-github-token":
        set_github_token(sys.argv[2] if len(sys.argv) >= 3 else "")
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "set-webhook-secret":
        set_webhook_secret(sys.argv[2] if len(sys.argv) >= 3 else "")
        return
    if len(sys.argv) >= 3 and sys.argv[1] == "set-github-repo":
        set_github_repo(sys.argv[2])
        return
    if len(sys.argv) >= 2 and sys.argv[1] == "github-status":
        github_status()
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
    if len(sys.argv) >= 3 and sys.argv[1] == "alive-status":
        alive_status(sys.argv[2])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-alive":
        set_alive(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-days":
        set_days(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-type":
        set_type(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-created":
        set_created(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-provider":
        set_provider(sys.argv[2], " ".join(sys.argv[3:]))
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-region":
        set_region(sys.argv[2], sys.argv[3], " ".join(sys.argv[4:]))
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-country":
        set_country(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 3 and sys.argv[1] in ("set-offset", "set-official-used"):
        set_offset(sys.argv[2], sys.argv[3] if len(sys.argv) >= 4 else None)
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-reset":
        set_reset(sys.argv[2], sys.argv[3])
        return
    if len(sys.argv) >= 4 and sys.argv[1] == "set-period-tz":
        set_period_tz(sys.argv[2], sys.argv[3])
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
    try:
        _migrate_password(cfg)
    except Exception:
        pass
    try:
        _migrate_period_tz(cfg)
    except Exception:
        pass
    try:
        _migrate_show_alive(cfg)
    except Exception:
        pass
    history_prune()
    Handler.cfg = cfg
    try:
        _CFG_MTIME["t"] = os.path.getmtime(CONFIG_PATH)
    except OSError:
        pass
    port = int(cfg.get("port", 25800))
    threading.Thread(target=alert_loop, args=(cfg,), daemon=True).start()
    httpd = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    print("Vps Panel 已启动: http://0.0.0.0:%d  (服务器 %d 台)" % (port, len(cfg.get("servers", []))))
    httpd.serve_forever()


if __name__ == "__main__":
    main()
VPS_PANEL_PY_EOF
}

write_agent_sh() {
mkdir -p "$1"
cat > "$1/agent.sh" <<'VPS_AGENT_SH_EOF'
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
VPS_AGENT_SH_EOF
chmod +x "$1/agent.sh"
}

write_updater_sh() {
mkdir -p "$1"
cat > "$1/updater.sh" <<'VPS_UPDATER_SH_EOF'
#!/usr/bin/env bash
# Vps Panel 自动更新器（Oracle 面板机专用）
# 由 GitHub webhook 触发（面板 _handle_github_webhook detached 启动），也可以手动跑。
# 只做：从 GitHub 拉新文件 -> 校验 -> 备份 -> 替换 -> 重启 -> 健康检查 -> 失败回滚。
# 面板本身不向任何服务器下命令；DediRock/CC 的 agent 是下次上报时自己从面板拉新版。
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG="$DIR/config.json"
LOG="$DIR/update.log"
STATUS="$DIR/update-status.json"
COMMIT="${1:-}"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null; echo "$*" >&2; }

write_status() {
  # $1=success|failed  $2=错误信息（可空）
  python3 - "$STATUS" "$1" "$COMMIT" "$2" <<'PYEOF' 2>/dev/null
import json, sys, time
p, result, commit, err = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
d = {"result": result, "commit": commit, "ts": int(time.time())}
if err:
    d["error"] = err
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False)
PYEOF
}

cfg_get() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else ""))' "$CONFIG" "$1" "${2:-}" 2>/dev/null
}

REPO="$(cfg_get github_repo "caoj8898-tech/vps-panel")"
BRANCH="$(cfg_get github_branch "main")"
TOKEN="$(cfg_get github_token "")"
PORT="$(cfg_get port "25800")"
RAW_BASE="${VPS_GITHUB_RAW_BASE:-${CORG_GITHUB_RAW_BASE:-https://raw.githubusercontent.com}}"

log "自动更新开始：仓库 $REPO@$BRANCH，提交 ${COMMIT:-（未知）}"
if [ -z "$REPO" ] || [ "${REPO#*/}" = "$REPO" ]; then
  log "仓库名不对：$REPO"
  write_status failed "仓库名不对：$REPO"
  exit 1
fi

# 1) 拉新文件（私有仓库用 token；公开仓库不用）
AUTH=()
AUTH_CFG=""
if [ -n "$TOKEN" ]; then
  AUTH_CFG="$(mktemp)"
  chmod 600 "$AUTH_CFG" 2>/dev/null || true
  printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" > "$AUTH_CFG"
  AUTH=(--config "$AUTH_CFG")
fi
trap '[ -n "$AUTH_CFG" ] && rm -f "$AUTH_CFG"' EXIT
TMPD="$(mktemp -d)"
if ! curl -fsSL -m 60 "${AUTH[@]}" -o "$TMPD/panel.py" "$RAW_BASE/$REPO/$BRANCH/panel.py?t=$(date +%s)"; then
  log "下载 panel.py 失败"
  write_status failed "下载 panel.py 失败"
  rm -rf "$TMPD"
  exit 1
fi
if ! curl -fsSL -m 60 "${AUTH[@]}" -o "$TMPD/agent.sh" "$RAW_BASE/$REPO/$BRANCH/agent.sh?t=$(date +%s)"; then
  log "下载 agent.sh 失败"
  write_status failed "下载 agent.sh 失败"
  rm -rf "$TMPD"
  exit 1
fi
if ! curl -fsSL -m 60 "${AUTH[@]}" -o "$TMPD/setup.sh" "$RAW_BASE/$REPO/$BRANCH/setup.sh?t=$(date +%s)"; then
  log "下载 setup.sh 失败"
  write_status failed "下载 setup.sh 失败"
  rm -rf "$TMPD"
  exit 1
fi
if ! curl -fsSL -m 60 "${AUTH[@]}" -o "$TMPD/updater.sh" "$RAW_BASE/$REPO/$BRANCH/updater.sh?t=$(date +%s)"; then
  log "下载 updater.sh 失败"
  write_status failed "下载 updater.sh 失败"
  rm -rf "$TMPD"
  exit 1
fi

# 2) 校验：语法不过就直接停，什么都不换
if ! python3 -m py_compile "$TMPD/panel.py" 2>/dev/null; then
  log "panel.py 语法检查失败，不更新"
  write_status failed "panel.py 语法检查失败"
  rm -rf "$TMPD"
  exit 1
fi
if ! bash -n "$TMPD/agent.sh" 2>/dev/null; then
  log "agent.sh 语法检查失败，不更新"
  write_status failed "agent.sh 语法检查失败"
  rm -rf "$TMPD"
  exit 1
fi
if ! bash -n "$TMPD/setup.sh" 2>/dev/null; then
  log "setup.sh 语法检查失败，不更新"
  write_status failed "setup.sh 语法检查失败"
  rm -rf "$TMPD"
  exit 1
fi
if ! bash -n "$TMPD/updater.sh" 2>/dev/null; then
  log "updater.sh 语法检查失败，不更新"
  write_status failed "updater.sh 语法检查失败"
  rm -rf "$TMPD"
  exit 1
fi
PANEL_SHA="$(sha256sum "$TMPD/panel.py" | cut -d' ' -f1)"
AGENT_SHA="$(sha256sum "$TMPD/agent.sh" | cut -d' ' -f1)"
SETUP_SHA="$(sha256sum "$TMPD/setup.sh" | cut -d' ' -f1)"
UPDATER_SHA="$(sha256sum "$TMPD/updater.sh" | cut -d' ' -f1)"
log "校验通过：panel $PANEL_SHA，agent $AGENT_SHA，setup $SETUP_SHA，updater $UPDATER_SHA"

# 3) 备份 + 替换（面板先换，agent 后换，setup.sh 一起换；updater.sh 自己最后换；latest.json 写好，agent 下次上报就能看到新版）
TS="$(date +%Y%m%d%H%M%S)"
cp -f "$DIR/panel.py" "$DIR/panel.py.bak-$TS" 2>/dev/null
cp -f "$DIR/setup.sh" "$DIR/setup.sh.bak-$TS" 2>/dev/null
cp -f "$TMPD/panel.py" "$DIR/panel.py"
cp -f "$TMPD/agent.sh" "$DIR/agent.sh"
cp -f "$TMPD/setup.sh" "$DIR/setup.sh"
cp -f "$DIR/setup.sh" /usr/local/bin/vps
chmod +x /usr/local/bin/vps
if [ "$(sha256sum /usr/local/bin/vps | cut -d' ' -f1)" != "$SETUP_SHA" ]; then
  log "菜单命令 /usr/local/bin/vps 更新失败（校验不一致）"
  write_status failed "菜单命令更新失败"
  cp -f "$DIR/panel.py.bak-$TS" "$DIR/panel.py" 2>/dev/null
  cp -f "$DIR/setup.sh.bak-$TS" "$DIR/setup.sh" 2>/dev/null
  cp -f "$DIR/setup.sh.bak-$TS" /usr/local/bin/vps 2>/dev/null
  systemctl restart vps-panel 2>/dev/null
  exit 1
fi
cp -f "$TMPD/updater.sh" "$DIR/updater.sh.new" 2>/dev/null
python3 - "$DIR/latest.json" "$AGENT_SHA" "$PANEL_SHA" "$SETUP_SHA" "$UPDATER_SHA" "$COMMIT" <<'PYEOF' 2>/dev/null
import json, sys, time
p, agent_sha, panel_sha, setup_sha, updater_sha, commit = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
d = {"agent_sha": agent_sha, "panel_sha": panel_sha, "setup_sha": setup_sha, "updater_sha": updater_sha, "commit": commit, "updated_ts": int(time.time())}
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False)
PYEOF
rm -rf "$TMPD"
log "文件已替换，重启面板…"

# 4) 重启面板 + 健康检查（/login 应返回 200），不行就回滚
systemctl restart vps-panel 2>/dev/null
OK=0
for i in $(seq 1 15); do
  sleep 1
  code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/login" 2>/dev/null || echo 000)
  if [ "$code" = "200" ]; then OK=1; break; fi
done
if [ "$OK" != "1" ]; then
  log "面板重启后不健康（/login 不是 200），回滚到备份并重启"
  cp -f "$DIR/panel.py.bak-$TS" "$DIR/panel.py" 2>/dev/null
  cp -f "$DIR/setup.sh.bak-$TS" "$DIR/setup.sh" 2>/dev/null
  cp -f "$DIR/setup.sh.bak-$TS" /usr/local/bin/vps 2>/dev/null
  cp -f "$DIR/updater.sh.bak-$TS" "$DIR/updater.sh" 2>/dev/null
  rm -f "$DIR/updater.sh.new" 2>/dev/null
  systemctl restart vps-panel 2>/dev/null
  write_status failed "面板重启后不健康，已回滚到备份"
  exit 1
fi
log "面板已恢复（/login 200），更新 Oracle 本机 agent…"

# 5) Oracle 本机 agent 也换新并重启（DediRock/CC 下次上报时自己从面板拉）
AGENT_DIR="/opt/vps-agent"
if [ -d "$AGENT_DIR" ]; then
  cp -f "$AGENT_DIR/agent.sh" "$AGENT_DIR/agent.sh.bak-$TS" 2>/dev/null
  cp -f "$DIR/agent.sh" "$AGENT_DIR/agent.sh" 2>/dev/null
  chmod +x "$AGENT_DIR/agent.sh" 2>/dev/null
  systemctl restart vps-agent 2>/dev/null
fi

# 6) 最后换更新器自己（脚本已读入内存，换文件不影响本次运行）
cp -f "$DIR/updater.sh" "$DIR/updater.sh.bak-$TS" 2>/dev/null
mv -f "$DIR/updater.sh.new" "$DIR/updater.sh" 2>/dev/null
chmod +x "$DIR/updater.sh" 2>/dev/null || true

write_status success ""
log "自动更新完成：提交 ${COMMIT:-（未知）}，panel $PANEL_SHA，agent $AGENT_SHA，setup $SETUP_SHA，updater $UPDATER_SHA"
exit 0
VPS_UPDATER_SH_EOF
chmod +x "$1/updater.sh" 2>/dev/null || true
}

do_panel() {
need_root
write_panel_py "$DEST_PANEL"
write_updater_sh "$DEST_PANEL"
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
VPS_NEW_USER="${lu:-admin}" VPS_NEW_PASS="$lp" python3 -c "import json,secrets,os; u=os.environ.get('VPS_NEW_USER') or 'admin'; p=os.environ.get('VPS_NEW_PASS') or secrets.token_urlsafe(12); cfg={'port':25800,'dashboard_user':u,'dashboard_password':p,'servers':[],'alerts':{'enabled':True,'traffic_thresholds':[80,90,100],'offline_minutes':5,'telegram':{'bot_token':'','chat_id':''},'serverchan_sendkey':'','webhook_url':''}}; open('/opt/vps-panel/config.json','w',encoding='utf-8').write(json.dumps(cfg,ensure_ascii=False,indent=2)); print('面板登录已设置：用户',u,'| 密码',(p if not os.environ.get('VPS_NEW_PASS') else '你刚设置的那一个'))"
chmod 600 /opt/vps-panel/config.json 2>/dev/null || true
else
echo "已有 config.json，保留原配置（密码在文件里）"
fi
cat > /etc/systemd/system/vps-panel.service <<'SVCEOF'
[Unit]
Description=Vps Panel (server monitor dashboard)
After=network.target

[Service]
Type=simple
WorkingDirectory=/opt/vps-panel
ExecStart=/usr/bin/python3 /opt/vps-panel/panel.py
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
systemctl enable vps-panel
systemctl restart vps-panel
local ip
ip=$(curl -s -m 5 ifconfig.me || echo "本机IP")
echo ""
echo "✅ 面板已启动：http://$ip:25800 （登录名和密码见上方或 config.json）"
echo "⚠ 建议走 Cloudflare 隧道域名访问，不要放行 25800 端口裸奔（主菜单里有隧道绑定）"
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
test -z "$url" && ask "面板地址（如 https://vpspanel.corg.cc.cd 或 http://1.2.3.4:25800）：" url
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
AUTO_UPDATE=1
PING_TARGETS="电信|202.102.134.68,联通|210.21.196.6,移动|211.136.192.6"
CONFEOF
chmod 600 "$DEST_AGENT/agent.conf" 2>/dev/null || true
cat > /etc/systemd/system/vps-agent.service <<'SVCEOF'
[Unit]
Description=Vps Panel Agent (metrics reporter, outbound only)
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/env bash /opt/vps-agent/agent.sh
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
systemctl enable vps-agent
systemctl restart vps-agent
if test -n "$token"; then
echo "✅ Agent 已启动，60 秒内刷新面板应该能看到这台机上线（systemctl status vps-agent 可查状态）"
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
test -z "$gb" && ask "流量上限（GB，商家口径：2TB 填 2048，10TB 填 10240；回车=0 不设上限）：" gb
test -z "$gb" && gb="0"
if test -z "$mode"; then
echo "${C_MENU}计费方式：1) 仅出站（甲骨文这种）  2) 双向（入+出合计）${C_RST}"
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
echo "${C_MENU}当前服务器（数字选机）：${C_RST}"
python3 panel.py list | awk -F'|' '{gsub(/^ +| +$/, "", $1); gsub(/^ +| +$/, "", $2); printf "\033[1;33m  %d) %s (%s)\033[0m\n", NR, $1, $2}'
local n="" sid=""
ask "输入序号（直接回车结束）：" n
test -z "$n" && break
sid=$(python3 panel.py list | awk -F'|' -v n="$n" 'NR==n {gsub(/^ +| +$/, "", $1); print $1}')
if test -z "$sid"; then
echo "没有这个序号，重新选"
continue
fi
local gb=""
ask "$sid 的流量上限（GB，商家口径：2TB 填 2048，10TB 填 10240）：" gb
test -z "$gb" && continue
local mc="" mode="tx"
echo "${C_MENU}计费方式：1) 仅出站（甲骨文这种）  2) 双向（入+出合计）${C_RST}"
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
echo "${C_MENU}当前服务器（数字选机）：${C_RST}"
python3 panel.py list | awk -F'|' '{gsub(/^ +| +$/, "", $1); gsub(/^ +| +$/, "", $2); printf "\033[1;33m  %d) %s (%s)\033[0m\n", NR, $1, $2}'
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
echo "${C_MENU}提醒推送设置（流量快用完、服务器离线时通知你）：${C_RST}"
python3 panel.py alerts
echo "${C_MENU}  1) 设置 Telegram${C_RST}"
echo "${C_MENU}  2) 设置微信（ServerChan）${C_RST}"
echo "${C_MENU}  3) 设置 Webhook${C_RST}"
echo "${C_MENU}  4) 发送一条测试提醒${C_RST}"
echo "${C_MENU}  5) 打开 / 关闭提醒总开关${C_RST}"
echo "${C_MENU}  0) 返回主菜单${C_RST}"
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
python3 panel.py list | awk -F'|' '{printf "\033[1;33m  %d) %s（%s）\033[0m\n", NR, $1, $2}' > /dev/tty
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
echo "${C_MENU}现在面板里的服务器：${C_RST}"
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
echo "${C_MENU}现在面板里的服务器：${C_RST}"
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
echo "${C_MENU}现在面板里的服务器：${C_RST}"
local sid=""
sid=$(pick_server)
test -z "$sid" && return
python3 panel.py set-official-used "$sid"
local gb=""
ask "商家页面当前已用流量（GB，如 258.50；回车不改，填 0 清除校准）：" gb
test -z "$gb" && return
python3 panel.py set-official-used "$sid" "$gb"
}

do_reset() {
need_root
cd "$DEST_PANEL" || return
echo "${C_MENU}现在面板里的服务器：${C_RST}"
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
echo "${C_MENU}等待绑定的 Agent：${C_RST}"
printf '%s\n' "$lst" | awk '{printf "\033[1;33m  %d) %s\033[0m\n", NR, $0}'
local n=""
ask "输入要处理的序号（回车返回）：" n
test -z "$n" && return
local aid=""
aid=$(printf '%s\n' "$lst" | sed -n "${n}p" | cut -d'|' -f1 | tr -d ' ')
test -z "$aid" && return
local how=""
ask "1) 绑到已有服务器  2) 拒绝（删掉这条）  回车取消：" how
case "$how" in
1)
case "$(python3 panel.py list)" in
*还没有任何服务器*)
echo "还没有服务器档案，没法绑定。先回主菜单选 2 建档，再回来批准绑定。"
return;;
esac
local sid=""
sid=$(pick_server)
test -n "$sid" && python3 panel.py pair-approve "$aid" "$sid"
;;
2) python3 panel.py pair-reject "$aid";;
*) ;;
esac
done
}

do_servers() {
need_panel || return
while true; do
echo "${C_MENU}服务器管理：${C_RST}"
echo "${C_MENU}  1) 查看所有服务器${C_RST}"
echo "${C_MENU}  2) 设置流量上限${C_RST}"
echo "${C_MENU}  3) 设置到期日${C_RST}"
echo "${C_MENU}  4) 待绑定的 Agent（自动绑定批准）${C_RST}"
echo "${C_MENU}  5) 删除一台服务器${C_RST}"
echo "${C_MENU}  6) 设置国家代码（国旗）${C_RST}"
echo "${C_MENU}  7) 官方已用流量校准（和商家页面对齐）${C_RST}"
echo "${C_MENU}  8) 设置流量重置日（对齐服务商周期）${C_RST}"
echo "${C_MENU}  9) 限速设置（流量限速 / 断流保护）${C_RST}"
echo "${C_MENU}  10) 修改服务器 ID / 名称${C_RST}"
echo "${C_MENU}  11) 设置存活天数（甲骨文服务器）${C_RST}"
echo "${C_MENU}  12) 设置规格总量（内存/磁盘按开机输入显示）${C_RST}"
echo "${C_MENU}  0) 返回主菜单${C_RST}"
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
9) do_throttle;;
10) do_rename;;
11) do_alive;;
12) do_spec;;
*) return;;
esac
done
}

pick_server_alive() {
cd "$DEST_PANEL" || return
python3 panel.py list | awk -F'|' '{printf "\033[1;33m  %d) %s（%s）\033[0m\n", NR, $1, $2}' > /dev/tty
echo "${C_MENU}  0) 返回${C_RST}" > /dev/tty
local n=""
ask "输入序号：" n
case "$n" in
*[!0-9]*|""|"0") return;;
esac
python3 panel.py list | sed -n "${n}p" | cut -d'|' -f1 | sed 's/^ *//; s/ *$//'
}

do_alive() {
need_root
cd "$DEST_PANEL" || return
echo "${C_MENU}现在面板里的服务器：${C_RST}"
local sid=""
sid=$(pick_server_alive)
test -z "$sid" && return
while true; do
echo "${C_MENU}存活/在线天数设置（$sid）：${C_RST}"
python3 panel.py alive-status "$sid"
echo "${C_MENU}  1) 开启/关闭显示${C_RST}"
echo "${C_MENU}  2) 设置开通日期（手动，甲骨文）${C_RST}"
echo "${C_MENU}  3) 手动修改存活/在线天数${C_RST}"
echo "${C_MENU}  4) 服务器类型（自动/甲骨文/普通VPS）${C_RST}"
echo "${C_MENU}  0) 返回${C_RST}"
local c=""
ask "输入数字：" c
case "$c" in
1)
local cur="关"
python3 panel.py alive-status "$sid" | grep -q "显示开关：开" && cur="开"
echo "${C_MENU}存活天数显示（当前：$cur）：${C_RST}"
echo "${C_MENU}  1) 开启显示${C_RST}"
echo "${C_MENU}  2) 关闭显示${C_RST}"
echo "${C_MENU}  0) 返回${C_RST}"
local v=""
ask "输入数字：" v
case "$v" in
1) if test "$cur" = "开"; then echo "已经是开启状态，不用改"; else python3 panel.py set-alive "$sid" on; fi;;
2) if test "$cur" = "关"; then echo "已经是关闭状态，不用改"; else python3 panel.py set-alive "$sid" off; fi;;
*) ;;
esac
;;
2)
local d=""
ask "开通日期（格式 2026-10-02，回车跳过，输 clear 清除恢复自动识别）：" d
test -n "$d" && python3 panel.py set-created "$sid" "$d"
;;
3)
local d=""
ask "天数（整数，改完接着累计）：" d
test -n "$d" && python3 panel.py set-days "$sid" "$d"
;;
4)
local d=""
ask "类型 auto/oracle/vps：" d
test -n "$d" && python3 panel.py set-type "$sid" "$d"
;;
*) return;;
esac
done
}

do_throttle() {
need_root
cd "$DEST_PANEL" || return
echo "${C_MENU}现在面板里的服务器：${C_RST}"
local sid=""
sid=$(pick_server)
test -z "$sid" && return
while true; do
echo "${C_MENU}限速设置（$sid）：${C_RST}"
python3 panel.py throttle-status "$sid"
echo "说明：只限出站；断流时只保 SSH、DNS 和回面板的流量；每月重置日自动解除；"
echo "      服务器上也可运行 bash /opt/vps-agent/agent.sh unthrottle 手动解除。"
echo "${C_MENU}  1) 启用/关闭限速（默认关闭）${C_RST}"
echo "${C_MENU}  2) 限速触发百分比${C_RST}"
echo "${C_MENU}  3) 限速值（Mbps）${C_RST}"
echo "${C_MENU}  4) 启用/关闭断流（默认关闭）${C_RST}"
echo "${C_MENU}  5) 断流触发百分比${C_RST}"
echo "${C_MENU}  6) 立即解除限速/断流${C_RST}"
echo "${C_MENU}  0) 返回上级菜单${C_RST}"
local c=""
ask "输入数字：" c
case "$c" in
1) local v=""; ask "限速：输入 on 启用 / off 关闭：" v; test -n "$v" && python3 panel.py set-throttle "$sid" enabled "$v";;
2) local v=""; ask "限速触发百分比（1-99，到这个百分比就开始限速）：" v; test -n "$v" && python3 panel.py set-throttle "$sid" pct "$v";;
3) local v=""; ask "限速值（Mbps，如 5）：" v; test -n "$v" && python3 panel.py set-throttle "$sid" mbps "$v";;
4) local v=""; ask "断流：输入 on 启用 / off 关闭：" v; test -n "$v" && python3 panel.py set-throttle "$sid" cutoff_enabled "$v";;
5) local v=""; ask "断流触发百分比（1-99，到这个百分比就只保 SSH 和面板）：" v; test -n "$v" && python3 panel.py set-throttle "$sid" cutoff_pct "$v";;
6) python3 panel.py unthrottle "$sid";;
0) return;;
*) return;;
esac
done
}

do_rename() {
need_root
cd "$DEST_PANEL" || return
echo "${C_MENU}现在面板里的服务器：${C_RST}"
local sid=""
sid=$(pick_server)
test -z "$sid" && return
local nid=""
ask "新的服务器 ID（英文/数字/-/_，改成已有 ID 就并入那个账号共用额度，只改这台；直接回车不改 ID）：" nid
test -n "$nid" && python3 panel.py set-id "$sid" "$nid"
local nm=""
ask "新的服务器名称（最多 40 个字，不能和别的机器重名，输入 - 清空只显示服务商，直接回车不改名称）：" nm
test -z "$nm" && return
test "$nm" = "-" && nm=""
python3 panel.py set-name "$sid" "$nm"
}

do_spec() {
need_root
cd "$DEST_PANEL" || return
echo "${C_MENU}现在面板里的服务器：${C_RST}"
local sid=""
sid=$(pick_server)
test -z "$sid" && return
local mem=""
ask "内存规格 GB（开机时选的，如甲骨文 12；填 0 按实测）： " mem
local disk=""
ask "磁盘规格 GB（开机时选的，如甲骨文 100；填 0 按实测）： " disk
test -n "$mem" && test -n "$disk" && python3 panel.py set-spec "$sid" "$mem" "$disk"
}

do_looks() {
need_panel || return
while true; do
echo "${C_MENU}面板外观设置：${C_RST}"
echo "${C_MENU}  1) 修改左上角名称${C_RST}"
echo "${C_MENU}  2) 修改背景颜色${C_RST}"
echo "${C_MENU}  0) 返回主菜单${C_RST}"
local c=""
ask "输入数字：" c
case "$c" in
1) do_title;;
2) do_bg;;
*) return;;
esac
done
}

do_update() {
need_panel || return
while true; do
echo "${C_MENU}自动更新设置（仓库一更新，所有服务器自动同步，不用手动粘命令）：${C_RST}"
cd "$DEST_PANEL" && python3 panel.py github-status
echo "GitHub 里 Webhook 地址填：https://你的面板域名/api/webhook/github（只选 push 事件）"
echo "${C_MENU}  1) 设置 GitHub 只读 token（私有仓库用，只放面板机，agent 不用）${C_RST}"
echo "${C_MENU}  2) 设置 Webhook 密钥（和 GitHub 里填的同一个）${C_RST}"
echo "${C_MENU}  3) 设置仓库（默认 caoj8898-tech/vps-panel）${C_RST}"
echo "${C_MENU}  4) 现在手动同步一次（立即从仓库拉新版，不用等推送）${C_RST}"
echo "${C_MENU}  0) 返回主菜单${C_RST}"
local c=""
ask "输入数字：" c
case "$c" in
1) local t=""; ask_secret "粘贴 GitHub 只读 token（回车 = 清除）：" t; cd "$DEST_PANEL" && python3 panel.py set-github-token "$t";;
2) local s=""; ask_secret "设置 Webhook 密钥（回车 = 清除）：" s; cd "$DEST_PANEL" && python3 panel.py set-webhook-secret "$s";;
3) local r=""; ask "仓库（格式：用户名/仓库名）：" r; cd "$DEST_PANEL" && python3 panel.py set-github-repo "$r";;
4) echo "开始同步…"; bash "$DEST_PANEL/updater.sh"; echo "同步结束，上面看结果。";;
*) return;;
esac
done
}

do_export() {
need_root
local f="/opt/vps-panel-backup-$(date +%Y-%m-%d_%H%M%S).tar.gz"
if tar -czf "$f" -C /opt vps-panel 2>/dev/null; then
chmod 600 "$f" 2>/dev/null || true
echo "✅ 备份已导出：$f"
echo "导出日期：$(date +%Y-%m-%d)，大小：$(du -h "$f" | cut -f1)"
echo "里面是面板的全部配置和历史数据（含凭证，已设为仅 root 可读）。把这个文件再存一份到别的地方（自己电脑），才算真备份；不要传到公开网盘。"
else
echo "导出失败，请确认 /opt/vps-panel 存在" >&2
fi
local x=""
ask "按回车返回：" x
}

do_restore() {
need_root
local files=()
local f=""
for f in /opt/vps-panel-backup-*.tar.gz; do
test -f "$f" && files+=("$f")
done
if test ${#files[@]} -eq 0; then
echo "在 /opt/ 下没找到备份文件（文件名像 vps-panel-backup-2026-11-18_154743.tar.gz）"
echo "先把备份文件传到这台机的 /opt/ 目录下，再来恢复。"
local x=""
ask "按回车返回：" x
return
fi
echo "${C_MENU}找到这些备份文件：${C_RST}"
local i=1
for f in "${files[@]}"; do
echo "${C_MENU}  $i) $f（大小 $(du -h "$f" | cut -f1)）${C_RST}"
i=$((i+1))
done
local n=""
ask "输入要恢复的序号（回车取消）：" n
case "$n" in
*[!0-9]*|"") return;;
esac
local target="${files[$((n-1))]}"
test -z "$target" && return
if ! tar -tzf "$target" 2>/dev/null | grep -q "vps-panel/config.json"; then
echo "这个文件不像面板备份（里面没有 vps-panel/config.json），已取消" >&2
return
fi
if tar -tzf "$target" 2>/dev/null | grep -Eq '(^|/)\.\.(/|$)|^/'; then
echo "这个备份文件里有可疑路径（../ 或绝对路径），为安全起见已取消" >&2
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
tar -czf "/opt/vps-panel-backup-$(date +%Y-%m-%d_%H%M%S)-before-restore.tar.gz" -C /opt vps-panel 2>/dev/null
chmod 600 /opt/vps-panel-backup-*-before-restore.tar.gz 2>/dev/null || true
systemctl stop vps-panel 2>/dev/null
tar -xzf "$target" -C /opt
systemctl start vps-panel 2>/dev/null
sleep 1
if systemctl is-active --quiet vps-panel 2>/dev/null; then
echo "✅ 恢复完成，面板已重新启动，刷新网页看看数据对不对"
else
echo "⚠️ 文件已恢复，但面板服务没起来：运行 systemctl status vps-panel 看一下；实在不行就把刚才自动备份的 before-restore 文件再恢复回来" >&2
fi
local x=""
ask "按回车返回：" x
}

do_backup_menu() {
need_panel || return
while true; do
echo "${C_MENU}数据备份与恢复：${C_RST}"
echo "${C_MENU}  1) 导出备份（把面板数据打包成一个文件，文件名带日期）${C_RST}"
echo "${C_MENU}  2) 从备份文件恢复${C_RST}"
echo "${C_MENU}  0) 返回主菜单${C_RST}"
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
test -z "$domain" && ask "隧道域名（如 vpspanel.corg.cc.cd）：" domain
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
systemctl stop vps-tunnel 2>/dev/null || true
local cfbin=""
cfbin=$(command -v cloudflared)
printf 'TUNNEL_TOKEN=%s\n' "$token" > /opt/vps-panel/tunnel.env
chmod 600 /opt/vps-panel/tunnel.env 2>/dev/null || true
cat > /etc/systemd/system/vps-tunnel.service <<SVCEOF
[Unit]
Description=Vps Panel Cloudflare Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/opt/vps-panel/tunnel.env
ExecStart=$cfbin --no-autoupdate tunnel run --token \${TUNNEL_TOKEN}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SVCEOF
token=""
systemctl daemon-reload || true
systemctl enable vps-tunnel >/dev/null 2>&1 || true
systemctl restart vps-tunnel || true
sleep 3
if ! systemctl is-active --quiet vps-tunnel; then
echo "⚠️ 隧道服务没启动起来，运行 systemctl status vps-tunnel 看一下" >&2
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
local dir="${1:-./vps-panel-src}"
write_panel_py "$dir"
write_agent_sh "$dir"
write_updater_sh "$dir"
echo "已解出到 $dir（panel.py / agent.sh / updater.sh）"
}

uninstall_agent() {
need_root
systemctl stop vps-agent 2>/dev/null || true
systemctl disable vps-agent 2>/dev/null || true
rm -f /etc/systemd/system/vps-agent.service
systemctl daemon-reload 2>/dev/null || true
rm -rf "$DEST_AGENT"
echo "✔ Agent 已卸载：服务已停用并删除，$DEST_AGENT 已清空"
}

uninstall_panel() {
need_root
local purge="${1:-keep}"
systemctl stop vps-panel 2>/dev/null || true
systemctl disable vps-panel 2>/dev/null || true
rm -f /etc/systemd/system/vps-panel.service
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
echo "${C_MENU}卸载本机的 Vps Panel 组件：${C_RST}"
echo "${C_MENU}  1) 卸载 Agent（采集端）${C_RST}"
echo "${C_MENU}  2) 卸载面板（保留数据，重装可恢复）${C_RST}"
echo "${C_MENU}  3) 卸载面板（连数据一起删，彻底清除）${C_RST}"
echo "${C_MENU}  4) 全部卸载：Agent + 面板（保留面板数据）${C_RST}"
echo "${C_MENU}  5) 全部卸载：Agent + 面板（连数据一起删，彻底清除）${C_RST}"
echo "${C_MENU}  0) 取消${C_RST}"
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
echo "${C_MENU}Vps Panel 一键安装（版本 20261230.37）${C_RST}"
echo "${C_MENU}  1) 在本机安装面板（主控）${C_RST}"
echo "${C_MENU}  2) 给面板添加一台服务器（在面板机上运行）${C_RST}"
echo "${C_MENU}  3) 在本机安装采集端（Agent）${C_RST}"
echo "${C_MENU}  4) 服务器管理（子菜单：在面板机上运行）${C_RST}"
echo "${C_MENU}  5) 提醒推送设置（子菜单：在面板机上运行）${C_RST}"
echo "${C_MENU}  6) 面板外观设置（子菜单：在面板机上运行）${C_RST}"
echo "${C_MENU}  7) 数据备份与恢复（子菜单：在面板机上运行）${C_RST}"
echo "${C_MENU}  8) 卸载（Agent / 面板）${C_RST}"
echo "${C_MENU}  9) 绑定域名隧道（Cloudflare：在面板机上运行）${C_RST}"
echo "${C_MENU}  10) 修改面板登录名和密码（在面板机上运行）${C_RST}"
echo "${C_MENU}  11) 自动更新设置（仓库同步：在面板机上运行）${C_RST}"
echo "${C_MENU}  0) 退出${C_RST}"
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
11) do_update; return 0;;
*) echo "已退出"; return 1;;
esac
}

if test -f "$0"; then
  if test "$0" != "/usr/local/bin/vps"; then
    cp "$0" /usr/local/bin/vps 2>/dev/null || true
    chmod +x /usr/local/bin/vps 2>/dev/null || true
  fi
  rm -f /usr/local/bin/corg 2>/dev/null || true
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
update) do_update;;
servers) do_servers;;
looks) do_looks;;
backup) do_backup_menu;;
export) do_export;;
restore) do_restore;;
tunnel) do_tunnel "${2:-}";;
expire) do_expire;;
offset) do_offset;;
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
