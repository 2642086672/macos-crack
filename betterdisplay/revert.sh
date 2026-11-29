#!/bin/bash
# 还原 BetterDisplay 到官方原版
set -euo pipefail

APP="/Applications/BetterDisplay.app"
BACKUP="$HOME/.betterdisplay-crack/backup/BetterDisplay.app"

C_OK=$'\033[32m'; C_ERR=$'\033[31m'; C_0=$'\033[0m'
ok()  { echo "${C_OK}✓${C_0} $*"; }
err() { echo "${C_ERR}✗${C_0} $*" >&2; }

[ -d "$BACKUP" ] || { err "找不到备份: $BACKUP"; exit 1; }

echo "停止 BetterDisplay..."
pkill -f "BetterDisplay.app/Contents/MacOS/BetterDisplay" 2>/dev/null || true
sleep 2

echo "还原官方原版..."
rm -rf "$APP"
cp -R "$BACKUP" "$APP"
xattr -cr "$APP"

ok "已还原到 $APP"
echo
echo "注意：显示器 HiDPI 覆盖文件未改动，显示效果不受影响。"
open "$APP" 2>/dev/null || true
