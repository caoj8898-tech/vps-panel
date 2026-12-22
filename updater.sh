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
