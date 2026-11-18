# Corg Panel —— Windows 包说明

这个文件夹是给 Windows 10 电脑用的，建议放在简单路径下，例如 `C:\corg-panel`（路径别太复杂）。

## 用法一：把这台电脑变成面板上的一张卡片（推荐）

原理和 Linux 版 Agent 一样：电脑只往外上报，面板碰不到你的电脑。

1. 先在**面板机**（VPS）上给这台电脑建档，拿到它的 Token：
   `python3 panel.py add-server win-pc 家里电脑`（或用 setup.sh 菜单第 3 项）
2. 把整个 `windows` 文件夹拷到这台电脑上
3. 右键 **安装Agent.bat** → 以管理员身份运行 → 按提示输入面板地址和刚才的 Token
4. 完成。它注册了一个开机自启的计划任务，20 秒内面板上就会多出这台电脑的卡片

卸载：管理员 cmd 运行 `schtasks /Delete /TN CorgAgent /F`，再删文件夹。

## 用法二：在 Windows 上跑面板本体

1. 先装 Python 3（python.org，安装时勾选 **Add python.exe to PATH**）
2. 双击 **启动面板.bat**，第一次会自动生成 `config.json` 并打印面板密码，浏览器会自动打开

**但要知道一个限制**：家里宽带一般没有公网 IP，你的 VPS 在外网**连不进**家里的面板，
所以这样装出来的面板只能收同一局域网里机器的上报。主面板还是建议放在 VPS 上（DediRock 那台），
Windows 这边主要用「用法一」把两台电脑接进去就行。

## 和 Linux 版的小差异

- 「Load」在 Windows 上没有对应概念，这里显示的是处理器队列长度，看个大概即可
- 网卡流量取的是当前流量最大的那块网卡；磁盘统计的是 C 盘
- CPU 占用率是即时采样值，可能比 Linux 版跳一点，正常

## 如实说明

这个 Windows Agent 是按 PowerShell 5.1（Win10 自带）语法写的，但我这边没有 Windows 真机可测，
没实际跑过。如果运行后卡片不上线、或黑窗口里有红字，把红字截图发我，我照着改。
手动前台运行可以看到报错：在文件夹里打开 PowerShell，执行 `powershell -ExecutionPolicy Bypass -File .\agent.ps1`。
