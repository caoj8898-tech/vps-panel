@echo off
chcp 65001 >nul
cd /d %~dp0
where python >nul 2>nul
if errorlevel 1 (
  echo 没找到 Python。请先到 python.org 下载安装 Python 3，
  echo 安装第一屏务必勾选「Add python.exe to PATH」，装完再双击本文件。
  pause
  exit /b
)
if not exist config.json (
  python -c "import json,secrets;cfg={'port':25800,'dashboard_user':'admin','dashboard_password':secrets.token_urlsafe(12),'servers':[],'alerts':{'enabled':True,'traffic_thresholds':[80,90,100],'offline_minutes':5,'telegram':{'bot_token':'','chat_id':''},'serverchan_sendkey':'','webhook_url':''}};open('config.json','w',encoding='utf-8').write(json.dumps(cfg,ensure_ascii=False,indent=2));print('已生成 config.json，面板密码是:',cfg['dashboard_password'])"
)
echo 面板地址 http://127.0.0.1:25800 （关掉这个黑窗口 = 关面板）
echo 给这台面板添加服务器：在本文件夹打开 cmd，运行  python panel.py add-server id 名称
start "" http://127.0.0.1:25800
python panel.py
pause
