# Vps Panel —— 定制服务器监控面板

> v20261223.3：「资源占用对比」CPU / 内存 / 硬盘三组分隔加强——每组独立小板块（浅灰蓝底 + 明显边框 + 标题带），组内服务器之间浅虚线分隔，分隔层级小于晚高峰/白天排名卡之间，单机详情和全部对比都一样。v20261223.2：「资源占用对比」卡内存、硬盘名称后加蓝色「当前已用 / 总量」数字（单机详情和全部对比每台机器都有，取最近一次上报）；占比条 70% 变黄色警戒、85% 变红色警戒。v20261223.1：单机详情和「全部对比」都新增「资源占用对比」卡——CPU / 内存 / 硬盘只看数据比较和占比（白天 08:00–18:00 与晚高峰 20:00–23:00 两条占比条，带全天平均和峰值），不做排名、不标最高/最低，全部对比按首页顺序排。v20261223：全部对比在晚高峰排名卡下面新增一模一样大小的白天排名卡（北京时间 08:00–18:00，独立排名、白天最稳/最差），两个标题都标明时段（晚高峰 20:00–23:00 / 白天 08:00–18:00）。v20261222.4：修复菜单版本号写死旧版（文件已更新但显示 20261221），更新器复制菜单命令后校验一致才算成功。v20261222.3：同步 CF 版 v20261221.15——首页地区药丸自动保持在服务商名称与最右边开机时长的中间，随名称长短动态居中。v20261222.2：地区药丸再往右挪。v20261222.1：地区药丸往右挪一点；旧版没有网页设置页，菜单选机仍保留 ID 便于操作。v20261222 空名称修复——服务器名称可清空（菜单改名输入 `-`，或 `set-name 服务器id ""`），清空后首页只显示服务商、不再回填 id，服务商也没有才退回 id；改回名字恢复「服务商 名字」。其余同 v20261221.1：同步 CF 版 v20261221.10 服务商/地区自动识别——按出口 IP 自动查服务商（名字前面，Oracle 橙红色）+ 地区中英双显叠两行药丸，现有服务器打开面板自动同步、结果缓存（失败 60 秒后重查）；手动改：`set-provider 服务器id 名称`（clear 恢复自动）、`set-region 服务器id 中文 English`（clear 恢复自动），手动优先。域名到期提醒同 v20261221。

照着参考图做的卡片式面板：CPU/内存/磁盘进度条、实时上下行速率、负载、TCP 连接数、
月流量（可配仅出站/入站/双向）+ 配额 + 重置倒计时、三网延迟（电信/联通/移动）、24 小时 SLA 小格子。

## 安全模型（为什么不用现成探针）

1. **只有上报，没有遥控**：每台服务器上的 Agent 只做一件事——每 60 秒把指标 POST 给面板。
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

安装过程中会让你**自己设定面板登录名和密码**（密码不回显、输两遍确认；
直接回车则用 admin + 系统自动生成，生成的密码会当场打印出来，记下它）。
然后用隧道域名（或内网）打开面板登录，不要在云厂商防火墙/安全组放行 25800 端口裸奔；没有域名时才临时用 `http://主控机IP:25800`。
已经装过、想改登录名/密码的，用主菜单 **10**（见下文），不用重装。

**快捷命令**：用 setup.sh 装面板或装 Agent 时，脚本会顺手把自己装成系统命令 `vps`。
以后在这台机上任何目录输 `vps` 就能调出菜单，不用再找 setup.sh 在哪。
不要了就删掉：`rm -f /usr/local/bin/vps`。已经装好的机器手动补一条也行：
`cp setup.sh /usr/local/bin/vps && chmod +x /usr/local/bin/vps`

**改面板登录名/密码**：主菜单 **10**（输新登录名、新密码输两遍确认，密码输入时不显示），
或命令 `python3 panel.py set-login 新登录名 新密码`（登录名写 `-` 表示不改、只换密码）。
改完自动生效、不用重启，浏览器会要求用新登录名和密码重新登录。忘了密码就看
`/opt/vps-panel/config.json` 里的 `dashboard_password`。

### 第 2 步：给每台被监控的服务器建档

在主控机上，每台执行一次。推荐用 `bash setup.sh` 的菜单 2：会一步步问你 ID、名称、国家、**流量上限、计费方式（仅出站/双向）、每月重置日、到期日**，最后输出这台机的 Token。

也可以用命令行（后面的参数可省略，省略就是上限 0、仅出站、1 号重置、无到期日）：

```bash
cd /opt/vps-panel
python3 panel.py add-server oracle-ram 甲骨文-RAM us 10000 tx 1 2027-11-18
python3 panel.py add-server oracle-amd 甲骨文-AMD
```

### 第 3 步：每台被监控机装 Agent（主控自己也要装）

把 `agent.sh` 和 `install-agent.sh` 传到被监控机，以 root 执行：

```bash
bash install-agent.sh http://主控机IP:25800 第2步给这台机的Token
```

60 秒内刷新面板，这台机就会上线。

**自动绑定（不用复制粘贴 Token）**：Token 参数可以不带：

```bash
bash install-agent.sh http://主控机IP:25800
```

这样装的 Agent 会先向面板“报到”，面板网页顶部会出现黄色提示条；你去主控机运行 `bash setup.sh`，在 **服务器管理 → 待绑定的 Agent** 里批准它（可以新建档案绑定，也可以绑到已有档案），它会在 60 秒内自动领到 Token 开始上报，全程不用复制粘贴。批准前它什么数据都报不了，陌生机器报到也不会被信任，必须你亲手批准。

用 `bash setup.sh` 菜单 3 装 Agent 时同理：Token 那一步直接回车就是自动绑定模式；如果这台机本身就是主控机，菜单还会问你要不要从本机面板的档案里选一台，选完 Token 自动带入，连面板地址都不用输。

### 可选：给面板绑一个域名（Cloudflare 隧道）

绑好后用 `https://你的域名` 就能打开面板，不用记 IP、不用暴露 25800 端口，面板换到哪台机就把隧道绑到哪台。

1. 先在 Cloudflare Zero Trust 后台建一条隧道，并给域名加路由：公共主机名（如 `vpspanel.corg.cc.cd`）→ 服务 `http://localhost:25800`，拿到隧道 Token
2. 在面板机运行 `bash setup.sh` 选 **9（绑定域名隧道）**，输入域名、粘贴 Token（输入时不显示，这是故意的）
3. 脚本自动完成：安装 cloudflared → 注册隧道服务并开机自启 → 验证域名能打开面板。机器上已有旧隧道服务时，会先移除旧绑定再绑新的

## 改配置

### 流量上限、到期日、删除服务器：用菜单或命令，不要手改文件

推荐用菜单：主控机运行 `bash setup.sh` 选 **4（服务器管理子菜单）**，里面有查看、流量上限、到期日、待绑定批准、删除，全是选序号操作。也可以用命令（效果一样）：

```bash
cd /opt/vps-panel
python3 panel.py list                                  # 看每台的 id 和当前设置
python3 panel.py set-quota oracle-ram 10000 tx         # 只改这一台：上限 10000 GB，仅出站
python3 panel.py set-quota dedirock-la 2000 both       # 只改这一台：上限 2000 GB，双向
python3 panel.py set-country cc us                     # 只改这一台：国家代码（卡片上的国旗；自动识别不到时手动设）
python3 panel.py set-offset dedirock-la 85.84          # 只改这一台：本月已用流量起点（填服务商控制台的数字，只对当前周期有效）
python3 panel.py set-reset dedirock-la 25              # 只改这一台：每月几号重置流量（和服务商的计费周期对齐，1-28；改完再用 set-offset 补一次已用）
# 装了 vnstat 的机器（装 Agent 时会自动装并启用），面板会自动拿 vnstat 的本月累计对齐流量，不用手填；
# vnstat 本身也是从装上那天开始记的，它缺的那一段再用 set-offset 补一次即可，下个月起全自动一致。
python3 panel.py set-expire oracle-ram 2027-11-18      # 只改这一台：到期日（到期前 7/3/1 天和当天会提醒；clear 清除）
python3 panel.py remove-server oracle-ram              # 删掉这一台（连它的历史流量记录一起清）
```

- set-quota 的三个参数依次是：服务器 id、流量上限（GB）、计费方式（`tx` 仅出站 / `both` 双向合计 / `rx` 仅入站 / `max` 双向取大）
- 每条命令只动 id 对上的那一台，其他服务器不受影响；改完自动生效，不用重启面板
- 删服务器只是删面板这边的档案；那台机上的 Agent 记得再去卸载（`bash setup.sh` 菜单 8，或在那台机上运行 `bash setup.sh uninstall-agent`），不然它还会一直往面板发数据（发了也会被拒，没影响，就是白跑）

### 改名字、国旗、标签、重置日：编辑配置文件

编辑主控机上的 `/opt/vps-panel/config.json`，每台服务器一段，例如：

```json
{
  "id": "oracle-ram",
  "name": "甲骨文-RAM",
  "token": "（不要改，改了对应 Agent 就报不上来）",
  "flag": "",
  "country": "us",
  "tags": ["ARM", "Oracle"],
  "quota_gb": 10000,
  "reset_day": 15,
  "net_mode": "tx",
  "expire_date": "2027-11-18"
}
```

- `country`：两位国家代码（us / jp / cn …），卡片左上角会显示对应国旗图片（Windows 上也能正常显示）。建档时可直接填；留空的话 Agent 首次上报时会自动识别本机出口 IP 的国家。`flag` 是手动覆盖项（在这里填了 emoji 就优先显示它），一般留空即可
- `quota_gb`：月流量配额，甲骨文免费机填 10000（10 TB），DediRock 填 2000
- `reset_day`：每月几号重置流量，填这台机的购买日（几号买的填几号）
- `net_mode`：`tx` 仅出站（和参考图一样）、`rx` 仅入站、`both` 双向合计、`max` 双向取大
- 改完自动生效，不用重启面板（面板会自己重读配置）
- 面板左上角名称和网页背景颜色：用 `bash setup.sh` 主菜单 **6（面板外观设置）** 改，或命令 `python3 panel.py set-title 新名称` / `python3 panel.py set-bg #e3ecf7`（存配置项 `site_title` / `bg_color`，刷新网页即生效）

三网延迟的目标地址在每台 Agent 的 `/opt/vps-agent/agent.conf` 里（`PING_TARGETS`），
默认是电信 202.102.134.68 / 联通 210.21.196.6 / 移动 211.136.192.6，想换本地线路改 IP 即可，
改完 `systemctl restart vps-agent`。

## 安全建议

- 面板密码是安装时随机生成的，存在 `/opt/vps-panel/config.json` 里，别截图外传
- 有域名的话，建议把面板套到 Cloudflare 后面（或只通过内网/隧道访问），不要长期裸奔 25800
- Token 只在装 Agent 时用一次，不要发到任何聊天/截图里

## 告警推送（流量 / 离线 / 磁盘 / 到期 / IP / 登录）

面板每分钟自检一次，触发后推送到你配的通道（哪个配了用哪个，可多选），同时记进网页下方的「最近事件」：

- **流量告警**：本周期用量达到配额的 **80% / 90% / 100%** 各推一次（同一阈值同一周期不重复推）
- **离线告警**：某台机超过 **5 分钟**没上报就推；恢复上线再推一条“已恢复”
- **磁盘告警**：磁盘用到 **90%** 以上推一条，每天最多一条
- **到期提醒**：填了到期日的机器，剩 **7 天 / 3 天 / 1 天 / 当天** 各推一次，过期后再推一条
- **IP 变更**：Agent 上报的出口 IP 变了就推一条（换机房、重装、被换 IP 时能第一时间知道）
- **登录告警**：有人 10 分钟内连续 5 次输错面板密码就推一条

网页上还有：顶部总览条（在线几台、本月总流量、最近到期的一台）、卡片上的出口 IP 和到期标签。

**推荐用菜单设置**：主控机运行 `bash setup.sh` 选 **5（提醒推送设置子菜单）**，分步设置 Telegram、微信（ServerChan）、Webhook，还能直接发测试提醒、开关总开关，全程不用敲命令。主菜单选 0 才退出，做完每件事自动回到主菜单，一次运行全办完。数据备份在主菜单 **7（数据备份与恢复子菜单）**：导出会把配置+数据库打包成一个文件，文件名自动带软件名和日期，如 `vps-panel-backup-2026-11-18_154743.tar.gz`，存在面板机的 /opt/ 下；恢复时在同一子菜单里选备份文件序号即可，恢复前会先自动备份一份当前数据，恢复错了能退回来。换机恢复：把备份文件放到新机的 /opt/，装好面板后用这个恢复功能选它。

也可以用命令（效果一样）：`python3 panel.py alerts` 看当前设置（密钥打码）、`python3 panel.py set-alert telegram <bot_token> <chat_id>`、`python3 panel.py set-alert serverchan <SendKey>`、`python3 panel.py set-alert off` 关总开关、`python3 panel.py test-alert` 发测试提醒。

通道配置最终存在 `/opt/vps-panel/config.json` 的 `alerts` 段里，改完自动生效，不用重启面板：

- **Telegram**：找 @BotFather 发 `/newbot` 建个机器人拿到 `bot_token`；给机器人随便发一句话，
  再打开 `https://api.telegram.org/bot<你的token>/getUpdates`，里面的 `chat.id` 就是 `chat_id`
- **Server酱（推到微信）**：到 sct.ftqq.com 登录，拿到 SendKey 填到 `serverchan_sendkey`
- **通用 Webhook**：`webhook_url` 填一个能收 POST JSON 的地址，正文是 `{"text": "告警内容"}`

配好后测一条：

```bash
cd /opt/vps-panel && python3 panel.py test-alert
```

阈值和离线分钟数也能改：`traffic_thresholds`（如 `[70, 90]`）、`offline_minutes`（如 `10`）。

## 已知边界（v1）

- 月流量是面板按 Agent 上报的增量自己累计的，**从接入那天开始算**，
  所以第一个月和服务商面板的周期对不齐，第二个月起就对齐了
- 流量上限（`quota_gb`）需要建档时手填一次：面板没有办法自动知道每家服务商给了你多少配额，
  那个数字只存在各家服务商自己的后台里。填一次即可，之后每月按重置日自动滚动，不用再管
- 三网延迟是被监控机到三个运营商 DNS 的 ICMP 延迟，需要系统允许 ping（安装脚本会装 iputils-ping）
- 自动绑定目前只有 Linux 版 Agent 支持；Windows 版 Agent（agent.ps1）仍用手动填 Token 的方式

## 卸载

在哪台机上卸载，就在哪台机上运行 `bash setup.sh` 选 **8**，或直接用命令：

- 卸载 Agent（被监控机）：`bash setup.sh uninstall-agent`
- 卸载面板、保留数据（重装可恢复配置和历史）：`bash setup.sh uninstall-panel`
- 卸载面板、连数据一起删（彻底清除）：`bash setup.sh uninstall-panel-purge`
- 全部卸载（本机的 Agent + 面板一起卸）：`bash setup.sh uninstall-all`（保留面板数据）/ `bash setup.sh uninstall-all-purge`（连数据一起删）；菜单 8 里也有对应的 4、5 选项。注意全部卸载只管本机这一台，其他机器上的 Agent 要各自去卸。
