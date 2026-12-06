#!/usr/bin/env bash
# VPS Panel 采集端安装脚本：在每台被监控的服务器上以 root 运行一次。
# 用法：bash install-agent.sh http://面板地址:25800 这台机的Token
set -e

if [ "$(id -u)" != "0" ]; then
  echo "请用 root 运行" >&2
  exit 1
fi

PANEL_URL="${1:-}"
TOKEN="${2:-}"
if [ -z "$PANEL_URL" ]; then
  echo "用法：bash install-agent.sh <面板地址> [Token]" >&2
  echo "例：  bash install-agent.sh http://1.2.3.4:25800 xxxxxxxx" >&2
  echo "不带 Token 也行：装完去面板批准绑定，它会自动领 Token（自动绑定模式）" >&2
  exit 1
fi
if [ -n "$TOKEN" ]; then
  echo "注意：Token 是从命令行参数传入的，会留在 shell 历史里；下次建议不带 Token 安装，走自动绑定模式。" >&2
fi

# 依赖（已装会跳过）
if command -v apt-get >/dev/null 2>&1; then
  apt-get update -qq >/dev/null 2>&1 || true
  apt-get install -y -qq curl iputils-ping iproute2 vnstat >/dev/null 2>&1 || true
systemctl enable --now vnstat >/dev/null 2>&1 || true
fi

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
DEST="/opt/vps-agent"
mkdir -p "$DEST"
cp "$SRC_DIR/agent.sh" "$DEST/agent.sh"
chmod +x "$DEST/agent.sh"

cat > "$DEST/agent.conf" <<EOF
PANEL_URL=$PANEL_URL
TOKEN=$TOKEN
INTERVAL=60
PING_TARGETS="电信|202.102.134.68,联通|210.21.196.6,移动|211.136.192.6"
EOF
chmod 600 "$DEST/agent.conf" 2>/dev/null || true
chown root:root "$DEST/agent.conf" 2>/dev/null || true

cat > /etc/systemd/system/vps-agent.service <<EOF
[Unit]
Description=VPS Panel Agent (metrics reporter, outbound only)
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/env bash $DEST/agent.sh
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable vps-agent
systemctl restart vps-agent

if [ -n "$TOKEN" ]; then
  echo "Agent 已启动。60 秒内面板上应该能看到这台机上线。"
else
  echo "Agent 已启动（自动绑定模式，还没有 Token）。"
  echo "去面板机运行 setup.sh，在「服务器管理 → 待绑定的 Agent」里批准这台机，它会自动领到 Token 开始上报。"
fi
echo "查看状态：systemctl status vps-agent"
