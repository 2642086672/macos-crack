#!/usr/bin/env bash
# 给 CrossOver 里的红警2 / 尤里的复仇换语言文件
#
#   ./lang-cn.sh                       # 换成官方繁体中文（自动下台湾版光盘镜像，约 1.5 GiB）
#   ./lang-cn.sh --from ~/语言包        # 用本地已有的 language.mix / langmd.mix（简体汉化包也走这个）
#   ./lang-cn.sh --restore             # 还原成英文（用游戏目录里的 *.mix.en 备份）
#   ./lang-cn.sh --check               # 只看现在是什么语言
#
# 原理：中文只存在两个文件里，不涉及 exe、不涉及破解
#   language.mix = 红警2 文本    langmd.mix = 尤里的复仇 文本
# 把官方中文版光盘里的这两个文件覆盖过去即可；英文原版自动备份成 *.mix.en。
set -euo pipefail

BOTTLE="${BOTTLE:-RA2}"
GAME_SUBDIR="${GAME_SUBDIR:-CNC-RA2}"
CACHE="${CACHE:-$HOME/Downloads/ra2-yr-src}"
MODE="cht"
FROM_DIR=""
DO_RESTORE=0
DO_CHECK=0
KEEP=0

while [ $# -gt 0 ]; do
  case "$1" in
    --bottle)  BOTTLE="$2"; shift 2 ;;
    --cache)   CACHE="$2"; shift 2 ;;
    --mode)    MODE="$2"; shift 2 ;;
    --from)    FROM_DIR="$2"; shift 2 ;;
    --restore) DO_RESTORE=1; shift ;;
    --check)   DO_CHECK=1; shift ;;
    --keep)    KEEP=1; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "未知参数 $1"; exit 2 ;;
  esac
done

HERE="$(cd "$(dirname "$0")" && pwd)"
CX_BIN="${CX_BIN:-$HOME/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin}"
[ -x "$CX_BIN/wine" ] || CX_BIN="/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin"

RA2_DIR="$HOME/Library/Application Support/CrossOver/Bottles/$BOTTLE/drive_c/Games/$GAME_SUBDIR/RA2"
[ -d "$RA2_DIR" ] || { echo "[!] 找不到游戏目录：$RA2_DIR"; exit 1; }

log() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[!]\033[0m %s\n' "$*" >&2; exit 1; }

size_of() { [ -f "$1" ] && stat -f%z "$1" 2>/dev/null || echo 0; }

# ---------------------------------------------------------------- 检查 / 还原
if [ "$DO_CHECK" = 1 ]; then
  for f in language.mix langmd.mix; do
    if [ -f "$RA2_DIR/$f.en" ]; then
      cur=$(size_of "$RA2_DIR/$f"); en=$(size_of "$RA2_DIR/$f.en")
      if [ "$cur" != "$en" ]; then echo "$f: 已替换（$cur 字节，英文原版 $en 字节）"; else echo "$f: 英文原版"; fi
    else
      echo "$f: $(size_of "$RA2_DIR/$f") 字节（没有 .en 备份，说明还没换过）"
    fi
  done
  exit 0
fi

if [ "$DO_RESTORE" = 1 ]; then
  for f in language.mix langmd.mix; do
    if [ -f "$RA2_DIR/$f.en" ]; then
      cp -f "$RA2_DIR/$f.en" "$RA2_DIR/$f"
      log "$f 已还原为英文"
    else
      log "$f 没有 .en 备份，跳过"
    fi
  done
  exit 0
fi

# ---------------------------------------------------------------- 本地语言包
if [ -n "$FROM_DIR" ]; then
  [ -f "$FROM_DIR/language.mix" ] || die "$FROM_DIR 里没有 language.mix"
  [ -f "$FROM_DIR/langmd.mix" ]   || die "$FROM_DIR 里没有 langmd.mix"
  for f in language.mix langmd.mix; do
    [ -f "$RA2_DIR/$f.en" ] || cp -n "$RA2_DIR/$f" "$RA2_DIR/$f.en"
    cp -f "$FROM_DIR/$f" "$RA2_DIR/$f"
  done
  log "已用 $FROM_DIR 的语言文件覆盖（英文原版保留为 *.mix.en）"
  exit 0
fi

# ---------------------------------------------------------------- 官方繁体中文
case "$MODE" in
  cht|CHT|tw) ;;
  *) die "只内置了官方繁体中文（cht）；简体请用 --from <汉化包目录>" ;;
esac

CABEXT="$CX_BIN/cabextract"
[ -x "$CABEXT" ] || CABEXT="$({ command -v cabextract || true; })"
[ -n "$CABEXT" ] && [ -x "$CABEXT" ] || die "需要 cabextract：brew install cabextract（CrossOver 自带的那个也可以，用 CX_BIN/cabextract）"

mkdir -p "$CACHE/cht"
RA2_MDF="$CACHE/cht/RA2.mdf"
YR_MDF="$CACHE/cht/YR1.mdf"
BASE="https://archive.org/download/CommandandConquerRedAlert2andYurisRevengeCht"

fetch() { # $1=url $2=目标 $3=期望字节
  if [ -f "$2" ] && [ "$(size_of "$2")" = "$3" ]; then log "已缓存 $(basename "$2")"; return 0; fi
  log "下载 $(basename "$2")（$(( $3 / 1024 / 1024 )) MB）"
  curl -L --fail --retry 3 -C - -o "$2" "$1"
  [ "$(size_of "$2")" = "$3" ] || die "$(basename "$2") 大小不对：$(size_of "$2") != $3"
}

fetch "$BASE/RA2.mdf" "$RA2_MDF" 732619776
fetch "$BASE/YR1.mdf" "$YR_MDF" 817242384

# 光盘是 2352 字节/扇区的裸镜像，hdiutil 认不出来，用自己的 ISO9660 读取器抽 CAB
log "从光盘镜像里抽 INSTALL/GAME1.CAB"
rm -rf "$CACHE/cht/ra2cab" "$CACHE/cht/yrcab"
python3 "$HERE/tools/iso9660_raw.py" extract "$RA2_MDF" "$CACHE/cht/ra2cab" GAME1.CAB
python3 "$HERE/tools/iso9660_raw.py" extract "$YR_MDF"  "$CACHE/cht/yrcab" GAME1.CAB

log "从 CAB 里取语言文件"
rm -rf "$CACHE/cht/lang"; mkdir -p "$CACHE/cht/lang"
"$CABEXT" -q -F language.mix -d "$CACHE/cht/lang" "$CACHE/cht/ra2cab/GAME1.CAB"
"$CABEXT" -q -F langmd.mix   -d "$CACHE/cht/lang" "$CACHE/cht/yrcab/GAME1.CAB"
[ -f "$CACHE/cht/lang/language.mix" ] || die "CAB 里没抽到 language.mix"
[ -f "$CACHE/cht/lang/langmd.mix" ]   || die "CAB 里没抽到 langmd.mix"

for f in language.mix langmd.mix; do
  [ -f "$RA2_DIR/$f.en" ] || cp -n "$RA2_DIR/$f" "$RA2_DIR/$f.en"
  cp -f "$CACHE/cht/lang/$f" "$RA2_DIR/$f"
  log "$f ← $(size_of "$RA2_DIR/$f") 字节（英文原版：$RA2_DIR/$f.en）"
done

if [ "$KEEP" = 0 ]; then
  rm -rf "$CACHE/cht/ra2cab" "$CACHE/cht/yrcab" "$CACHE/cht/lang"
  log "已清理中间文件（光盘镜像保留在 $CACHE/cht，可手动删）"
fi

log "完成。启动游戏看主菜单是不是中文；要还原英文执行：$0 --restore"