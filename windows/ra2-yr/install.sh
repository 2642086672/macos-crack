#!/usr/bin/env bash
# 红警2 + 尤里的复仇（免安装破解整合包）→ CrossOver 容器，一键复刻
#
#   ./install.sh                    # 建瓶 → 下载 → 解包 → 装 cnc-ddraw → 写注册表 → 生成启动器
#   ./install.sh --lang cht         # 顺手换成官方繁体中文（需另下 1.5GB 光盘镜像）
#   ./install.sh --status           # 只看现状，不动任何东西
#   ./install.sh --remove           # 删容器 + 删启动器
#
# 只用到 macOS + CrossOver 自带的东西（curl / unzip / cxbottle / wine / osacompile），
# 不碰系统目录，不做 sudo。所有路径都可用环境变量覆盖。
set -euo pipefail

BOTTLE="${BOTTLE:-RA2}"
GAME_SUBDIR="${GAME_SUBDIR:-CNC-RA2}"          # 容器内 C:\Games\<GAME_SUBDIR>
CACHE="${CACHE:-$HOME/Downloads/ra2-yr-src}"   # 下载缓存，脚本可重入
LANG_MODE=""
DO_STATUS=0
DO_REMOVE=0
INSTALL_LAUNCHERS=1

# ---------------------------------------------------------------- 参数
while [ $# -gt 0 ]; do
  case "$1" in
    --bottle)     BOTTLE="$2"; shift 2 ;;
    --cache)      CACHE="$2"; shift 2 ;;
    --lang)       LANG_MODE="$2"; shift 2 ;;
    --status)     DO_STATUS=1; shift ;;
    --remove)     DO_REMOVE=1; shift ;;
    --no-launchers) INSTALL_LAUNCHERS=0; shift ;;
    -h|--help)    sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "未知参数 $1"; exit 2 ;;
  esac
done

CX_BIN="${CX_BIN:-$HOME/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin}"
[ -x "$CX_BIN/wine" ] || CX_BIN="/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin"
[ -x "$CX_BIN/wine" ] || { echo "[!] 找不到 CrossOver，可用 CX_BIN=... 指定"; exit 1; }

BOTTLE_DIR="$HOME/Library/Application Support/CrossOver/Bottles/$BOTTLE"
GAMES_WIN="C:\\Games\\$GAME_SUBDIR"
GAME_DIR="$BOTTLE_DIR/drive_c/Games/$GAME_SUBDIR"
RA2_WIN="$GAMES_WIN\\RA2"
RA2_DIR="$GAME_DIR/RA2"
APPS_DIR="$HOME/Applications"
HERE="$(cd "$(dirname "$0")" && pwd)"

log() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[!]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 状态
status() {
  log "CrossOver: $($CX_BIN/wine --version 2>/dev/null | sed -n 's/Public Version: //p' | head -1)"
  if [ -d "$BOTTLE_DIR" ]; then
    log "容器 $BOTTLE: 存在（$BOTTLE_DIR）"
    [ -f "$RA2_DIR/game.exe" ] && log "游戏: 已安装（$(du -sh "$RA2_DIR" | cut -f1)）" || log "游戏: 未安装"
    [ -f "$RA2_DIR/ddraw.dll" ] && log "渲染层: $( [ -f "$RA2_DIR/ddraw.aqrit.dll.bak" ] && echo 'cnc-ddraw（原 aqrit 已备份）' || echo 'ddraw.dll 存在' )"
    if [ -f "$RA2_DIR/language.mix" ]; then
      if [ -f "$RA2_DIR/language.mix.en" ]; then log "语言: 已替换（英文备份在 language.mix.en / langmd.mix.en）"; else log "语言: 原版英文"; fi
    fi
    "$CX_BIN/wine" --bottle "$BOTTLE" reg query "HKCU\\Software\\Wine\\DllOverrides" /v ddraw 2>/dev/null \
      | grep -q native && log "ddraw override: native ✓" || log "ddraw override: 缺失（cnc-ddraw 不会生效）"
    "$CX_BIN/wine" --bottle "$BOTTLE" reg query "HKLM\\Software\\Westwood\\Red Alert 2" 2>/dev/null \
      | grep -q InstallPath && log "Westwood 注册表键: ✓" || log "Westwood 注册表键: 缺失"
  else
    log "容器 $BOTTLE: 不存在"
  fi
  [ -d "$APPS_DIR/红色警戒2.app" ] && log "启动器: 红色警戒2.app ✓" || log "启动器: 未生成"
  [ -d "$APPS_DIR/尤里的复仇.app" ] && log "启动器: 尤里的复仇.app ✓" || log "启动器: 未生成"
}

if [ "$DO_STATUS" = 1 ]; then status; exit 0; fi

if [ "$DO_REMOVE" = 1 ]; then
  log "删除容器 $BOTTLE 与启动器"
  rm -rf "$APPS_DIR/红色警戒2.app" "$APPS_DIR/尤里的复仇.app"
  rm -f "$HOME/Documents/game/启动-红色警戒2.command" "$HOME/Documents/game/启动-尤里的复仇.command"
  "$CX_BIN/cxbottle" --bottle "$BOTTLE" --delete --force 2>/dev/null || rm -rf "$BOTTLE_DIR"
  log "完成（下载缓存 $CACHE 保留，可手动删）"
  exit 0
fi

mkdir -p "$CACHE"

# ---------------------------------------------------------------- 1. 容器
if [ ! -d "$BOTTLE_DIR" ]; then
  log "创建容器 $BOTTLE（Windows XP 32 位：老 DirectDraw 游戏最稳）"
  "$CX_BIN/cxbottle" --bottle "$BOTTLE" --create --template winxp \
      --description "RA2 + Yuri's Revenge" >/dev/null
else
  log "容器 $BOTTLE 已存在，跳过创建"
fi

# ---------------------------------------------------------------- 2. 游戏包
# archive.org 的免安装整合包：RA2 1.006 + YR 1.001，解压即玩、无 CD 检查
GAME_ZIP="$CACHE/RA2-YR-Win10Fixed.zip"
GAME_MD5="5288b67b3c6f385206c04e24d04d62c2"
GAME_URL="https://archive.org/download/command-conquer-red-alert-2-yuris-revenge-win-10-fixed-v-2-20221007-t-030043-z-001/Command%20%26%20Conquer%20Red%20Alert%202%20%2B%20Yuri%27s%20Revenge%20%5BWin10%20Fixed%5D%20-%20V2-20221007T030043Z-001.zip"

if [ -f "$RA2_DIR/game.exe" ]; then
  log "游戏已安装，跳过下载/解包"
else
  if [ ! -f "$GAME_ZIP" ]; then
    log "下载整合包（1.4 GiB）"
    curl -L --fail --retry 3 -C - -o "$GAME_ZIP" "$GAME_URL"
  fi
  log "校验 MD5"
  got="$(md5 -q "$GAME_ZIP" 2>/dev/null || md5sum "$GAME_ZIP" | cut -d' ' -f1)"
  [ "$got" = "$GAME_MD5" ] || die "MD5 不匹配：$got（期望 $GAME_MD5）"
  log "解包到容器"
  mkdir -p "$BOTTLE_DIR/drive_c/Games"
  unzip -q -o "$GAME_ZIP" -d "$BOTTLE_DIR/drive_c/Games"
  inner="$(ls -1 "$BOTTLE_DIR/drive_c/Games" | grep -i 'Red Alert' | head -1)"
  [ -n "$inner" ] || die "解包后找不到游戏目录"
  rm -rf "$GAME_DIR"
  mv "$BOTTLE_DIR/drive_c/Games/$inner" "$GAME_DIR"
  log "游戏目录：$GAME_DIR"
fi

# ---------------------------------------------------------------- 3. cnc-ddraw
DROP_CACHE="$CACHE/cnc-ddraw"
if [ ! -f "$DROP_CACHE/ddraw.dll" ]; then
  log "下载 cnc-ddraw v7.1.0.0"
  curl -L --fail --retry 3 -o "$CACHE/cnc-ddraw.zip" \
    "https://github.com/FunkyFr3sh/cnc-ddraw/releases/download/v7.1.0.0/cnc-ddraw.zip"
  rm -rf "$DROP_CACHE"; mkdir -p "$DROP_CACHE"
  unzip -q -o "$CACHE/cnc-ddraw.zip" -d "$DROP_CACHE"
fi

log "替换 ddraw 包装器（原 aqrit helper 备份为 *.bak）"
[ -f "$RA2_DIR/ddraw.dll" ] && [ ! -f "$RA2_DIR/ddraw.aqrit.dll.bak" ] && mv "$RA2_DIR/ddraw.dll" "$RA2_DIR/ddraw.aqrit.dll.bak"
[ -f "$RA2_DIR/aqrit.cfg" ] && [ ! -f "$RA2_DIR/aqrit.cfg.bak" ] && mv "$RA2_DIR/aqrit.cfg" "$RA2_DIR/aqrit.cfg.bak"
cp -f "$DROP_CACHE/ddraw.dll" "$RA2_DIR/ddraw.dll"
cp -f "$DROP_CACHE/ddraw.ini" "$RA2_DIR/ddraw.ini"
rm -rf "$RA2_DIR/Shaders"; cp -R "$DROP_CACHE/Shaders" "$RA2_DIR/Shaders"
python3 "$HERE/tools/tune_ddraw.py" "$RA2_DIR/ddraw.ini" windowed

# ---------------------------------------------------------------- 4. Wine 侧
log "ddraw = native（不设这个，Wine 用自带 ddraw，cnc-ddraw 白装）"
"$CX_BIN/wine" --bottle "$BOTTLE" reg add "HKCU\\Software\\Wine\\DllOverrides" \
  /v ddraw /t REG_SZ /d native /f >/dev/null 2>&1

log "写 Westwood 注册表键"
REG_TMP="$(mktemp -t ra2reg).reg"
cat > "$REG_TMP" <<REG
Windows Registry Editor Version 5.00

[HKEY_LOCAL_MACHINE\\SOFTWARE\\Westwood\\Red Alert 2]
"InstallPath"="$RA2_WIN\\\\"
"SKU"="Retail"
"Language"="English"
"MapDir"="$RA2_WIN\\\\Maps\\\\"
"Version"="1.006"

[HKEY_LOCAL_MACHINE\\SOFTWARE\\Westwood\\Yuri's Revenge]
"InstallPath"="$RA2_WIN\\\\"
"SKU"="Retail"
"Language"="English"
"MapDir"="$RA2_WIN\\\\Maps\\\\"
"Version"="1.001"

[HKEY_CURRENT_USER\\Software\\Westwood\\Red Alert 2]
"InstallPath"="$RA2_WIN\\\\"

[HKEY_CURRENT_USER\\Software\\Westwood\\Yuri's Revenge]
"InstallPath"="$RA2_WIN\\\\"
REG
WINREG="Z:$(printf '%s' "$REG_TMP" | tr '/' '\\')"
"$CX_BIN/wine" --bottle "$BOTTLE" regedit "$WINREG" >/dev/null 2>&1 || true
rm -f "$REG_TMP"
mkdir -p "$RA2_DIR/Maps"

# ---------------------------------------------------------------- 5. 启动器
if [ "$INSTALL_LAUNCHERS" = 1 ]; then
  log "生成双击启动器到 ~/Applications"
  mkdir -p "$APPS_DIR"
  make_app() { # $1=app 名  $2=exe
    local app="$APPS_DIR/$1.app"
    rm -rf "$app"
    osacompile -o "$app" -e \
      "do shell script \"cd '$RA2_DIR' && '$CX_BIN/wine' --bottle $BOTTLE '$2' >/tmp/$1.log 2>&1 &\"" >/dev/null
  }
  make_app "红色警戒2" "ra2.exe"
  make_app "尤里的复仇" "ra2md.exe"
fi

# ---------------------------------------------------------------- 6. 中文（可选）
if [ -n "$LANG_MODE" ]; then
  log "替换语言文件：$LANG_MODE"
  "$HERE/lang-cn.sh" --bottle "$BOTTLE" --mode "$LANG_MODE" --cache "$CACHE"
fi

# ---------------------------------------------------------------- 收尾
log "关掉开场动画（[Intro] Play=no），避免每次启动都等过场"
python3 - "$RA2_DIR" <<'PY'
import re, sys, pathlib
for ini in ("RA2.INI", "RA2MD.INI"):
    p = pathlib.Path(sys.argv[1]) / ini
    if not p.exists():
        continue
    s = p.read_text(encoding="latin-1")
    if "[Intro]" in s:
        s = re.sub(r"(?m)^Play=.*$", "Play=no", s)
    else:
        s = "[Intro]\nPlay=no\n\n" + s
    p.write_text(s, encoding="latin-1")
PY

echo
status
cat <<EOF

下一步：
  双击 ~/Applications/红色警戒2.app  或  尤里的复仇.app
  窗口 1024×768，Alt+Enter 切全屏（本机 Wine 下不会放大，只撑窗口）
  地图丢到：$RA2_DIR/Maps/
  换语言/换回英文：./lang-cn.sh --help
EOF