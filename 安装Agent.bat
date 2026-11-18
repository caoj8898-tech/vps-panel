@echo off
chcp 65001 >nul
cd /d %~dp0
net session >nul 2>nul
if errorlevel 1 (
  echo 请右键这个文件，选择「以管理员身份运行」
  pause
  exit /b
)
echo Corg Panel —— 把这台电脑接入面板（只上报，不监听）
set /p PANEL=输入面板地址（如 http://1.2.3.4:25800）：
set /p TOKEN=输入这台电脑的 Token（面板机上 add-server 时给的）：
powershell -NoProfile -Command "$c = Get-Content '%~dp0agent-config.json' -Raw -Encoding UTF8 | ConvertFrom-Json; $c.panel_url = '%PANEL%'; $c.token = '%TOKEN%'; $c | ConvertTo-Json | Set-Content '%~dp0agent-config.json' -Encoding UTF8"
schtasks /Create /TN "CorgAgent" /SC ONSTART /RU SYSTEM /TR "powershell -WindowStyle Hidden -ExecutionPolicy Bypass -File \"%~dp0agent.ps1\"" /F
schtasks /Run /TN "CorgAgent"
echo.
echo 已安装：开机自动运行，现在也已经启动，20 秒内面板上会多出这台电脑的卡片。
echo 以后想卸载：管理员运行  schtasks /Delete /TN CorgAgent /F  再删掉这个文件夹即可。
pause
