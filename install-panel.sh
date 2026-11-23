#!/usr/bin/env bash
# Corg Panel 面板端安装脚本：在选定的主控机上以 root 运行一次。
# 用法：把 panel.py 和本脚本放在同一目录，执行 bash install-panel.sh
set -e

if [ "$(id -u)" != "0" ]; then
  echo "请用 root 运行" >&2
  exit 1
fi

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
DEST="/opt/corg-panel"
mkdir -p "$DEST"
cp "$SRC_DIR/panel.py" "$DEST/panel.py"

if [ ! -f "$DEST/config.json" ]; then
  PASS=$(python3 -c "import secrets; print(secrets.token_urlsafe(12))")
  cat > "$DEST/config.json" <<EOF
{
  "port": 25800,
  "dashboard_user": "admin",
  "dashboard_password": "$PASS",
  "servers": [],
  "alerts": {
    "enabled": true,
    "traffic_thresholds": [80, 90, 100],
    "offline_minutes": 5,
    "telegram": { "bot_token": "", "chat_id": "" },
    "serverchan_sendkey": "",
    "webhook_url": ""
  }
}
EOF
  echo "已生成面板登录密码：$PASS （请记好，也保存在 $DEST/config.json 里）"
fi

cat > /etc/systemd/system/corg-panel.service <<EOF
[Unit]
Description=Corg Panel (server monitor dashboard)
After=network.target

[Service]
Type=simple
WorkingDirectory=$DEST
ExecStart=/usr/bin/python3 $DEST/panel.py
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable corg-panel
systemctl restart corg-panel

echo ""
echo "面板已启动，监听端口 25800。"
echo "记得在云厂商防火墙/安全组放行 25800 端口。"
echo "下一步：添加被监控的服务器（每台执行一次，记下它给出的 Token）："
echo "  cd $DEST && python3 panel.py add-server oracle-ram 甲骨文-RAM"
echo "然后在每台被监控机上运行 install-agent.sh 进行接入。"
