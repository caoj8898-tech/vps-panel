# Corg Panel —— 定制服务器监控面板

照着参考图做的卡片式面板：CPU/内存/磁盘进度条、实时上下行速率、负载、TCP 连接数、
月流量（可配仅出站/入站/双向）+ 配额 + 重置倒计时、三网延迟（电信/联通/移动）、24 小时 SLA 小格子。

## 安全模型（为什么不用现成探针）

1. **只有上报，没有遥控**：每台服务器上的 Agent 只做一件事——每 20 秒把指标 POST 给面板。
   Agent 不监听任何端口，面板也没有任何向服务器下发命令的接口。
   所以面板账号就算被盗，对方最多看到你的 CPU 曲线，碰不到服务器本身。
2. **代码全在这 4 个文件里**，没有二进制黑盒，你可以逐行看：`panel.py`（服务端，纯 Python 标准库）、
   `agent.sh`（采集端，纯 Bash + /proc 读取）、两个安装脚本。
3. **每台机一个独立 Token**：哪台的 Token 泄露了，改掉那一台即可，不影响其他机器。

## 部署（三步）

### 第 1 步：装面板（选一台常开的机当主控，建议 DediRock 那台）

把 `panel.py` 和 `install-panel.sh` 传到同一目录，以 root 执行：

```bash
bash install-panel.sh
```

记下它打印的面板登录密码，然后在云厂商防火墙/安全组**放行 25800 端口**，
浏览器打开 `http://主控机IP:25800`，用 admin + 刚才的密码登录。

### 第 2 步：给每台被监控的服务器建档

在主控机上，每台执行一次，记下输出的 Token：

```bash
cd /opt/corg-panel
python3 panel.py add-server dedirock-la 洛杉矶-DediRock
python3 panel.py add-server oracle-amd 甲骨文-AMD
```

### 第 3 步：每台被监控机装 Agent（主控自己也要装）

把 `agent.sh` 和 `install-agent.sh` 传到被监控机，以 root 执行：

```bash
bash install-agent.sh http://主控机IP:25800 第2步给这台机的Token
```

20 秒内刷新面板，这台机就会上线。

## 改配置（名字、国旗、标签、流量额度、重置日）

编辑主控机上的 `/opt/corg-panel/config.json`，每台服务器一段，例如：

```json
{
  "id": "dedirock-la",
  "name": "洛杉矶-DediRock",
  "token": "（不要改，改了对应 Agent 就报不上来）",
  "flag": "",
  "country": "us",
  "tags": ["x86", "DediRock"],
  "quota_gb": 2048,
  "reset_day": 15,
  "net_mode": "tx"
}
```

- `country`：两位国家代码（us / jp / cn …），卡片左上角会显示对应国旗图片（Windows 上也能正常显示）。建档时可直接填；留空的话 Agent 首次上报时会自动识别本机出口 IP 的国家。`flag` 是手动覆盖项（在这里填了 emoji 就优先显示它），一般留空即可
- `quota_gb`：月流量配额，DediRock 填 2048，甲骨文免费机填 10240（10 TB）
- `reset_day`：每月几号重置流量，填这台机的购买日（几号买的填几号）
- `net_mode`：`tx` 仅出站（和参考图一样）、`rx` 仅入站、`both` 双向合计、`max` 双向取大
- 改完自动生效，不用重启面板（面板会自己重读配置）

三网延迟的目标地址在每台 Agent 的 `/opt/corg-agent/agent.conf` 里（`PING_TARGETS`），
默认是电信 202.102.134.68 / 联通 210.21.196.6 / 移动 211.136.192.6，想换本地线路改 IP 即可，
改完 `systemctl restart corg-agent`。

## 安全建议

- 面板密码是安装时随机生成的，存在 `/opt/corg-panel/config.json` 里，别截图外传
- 有域名的话，建议把面板套到 Cloudflare 后面（或只通过内网/隧道访问），不要长期裸奔 25800
- Token 只在装 Agent 时用一次，不要发到任何聊天/截图里

## 告警推送（流量 + 离线）

面板每分钟自检一次，触发后推送到你配的通道（哪个配了用哪个，可多选）：

- **流量告警**：本周期用量达到配额的 **80% / 90% / 100%** 各推一次（同一阈值同一周期不重复推）
- **离线告警**：某台机超过 **5 分钟**没上报就推；恢复上线再推一条“已恢复”

通道配置在 `/opt/corg-panel/config.json` 的 `alerts` 段里，改完 `systemctl restart corg-panel` 生效：

- **Telegram**：找 @BotFather 发 `/newbot` 建个机器人拿到 `bot_token`；给机器人随便发一句话，
  再打开 `https://api.telegram.org/bot<你的token>/getUpdates`，里面的 `chat.id` 就是 `chat_id`
- **Server酱（推到微信）**：到 sct.ftqq.com 登录，拿到 SendKey 填到 `serverchan_sendkey`
- **通用 Webhook**：`webhook_url` 填一个能收 POST JSON 的地址，正文是 `{"text": "告警内容"}`

配好后测一条：

```bash
cd /opt/corg-panel && python3 panel.py test-alert
```

阈值和离线分钟数也能改：`traffic_thresholds`（如 `[70, 90]`）、`offline_minutes`（如 `10`）。

## 已知边界（v1）

- 月流量是面板按 Agent 上报的增量自己累计的，**从接入那天开始算**，
  所以第一个月和服务商面板的周期对不齐，第二个月起就对齐了
- 流量上限（`quota_gb`）需要建档时手填一次：面板没有办法自动知道每家服务商给了你多少配额，
  那个数字只存在各家服务商自己的后台里。填一次即可，之后每月按重置日自动滚动，不用再管
- 三网延迟是被监控机到三个运营商 DNS 的 ICMP 延迟，需要系统允许 ping（安装脚本会装 iputils-ping）

## 卸载

在哪台机上卸载，就在哪台机上运行 `bash setup.sh` 选 **4**，或直接用命令：

- 卸载 Agent（被监控机）：`bash setup.sh uninstall-agent`
- 卸载面板、保留数据（重装可恢复配置和历史）：`bash setup.sh uninstall-panel`
- 卸载面板、连数据一起删（彻底清除）：`bash setup.sh uninstall-panel-purge`
