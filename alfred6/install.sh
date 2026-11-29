#!/usr/bin/env bash
#
# Alfred 6.0.3 一键破解 + 汉化
#
#   ./install.sh              破解 + 汉化
#   ./install.sh --no-localize  只破解，不装汉化
#   ./install.sh --revert     恢复原始 Alfred
#   ./install.sh --status     查看当前状态
#
# 原理：首次运行把原始 Alfred.app 备份到 ~/.alfred6/backup/，
#       之后每次改动都从备份重建，保证幂等、可回滚。
#
set -euo pipefail

APP="/Applications/Alfred.app"
BACKUP_DIR="$HOME/.alfred6/backup"
ORIG="$BACKUP_DIR/Alfred.app.orig"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SELF_DIR/src"

RED=$'\033[31m'; GRN=$'\033[32m'; YEL=$'\033[33m'; CYN=$'\033[36m'; RST=$'\033[0m'
ok()   { echo "${GRN}✓${RST} $*"; }
info() { echo "${CYN}·${RST} $*"; }
warn() { echo "${YEL}!${RST} $*"; }
die()  { echo "${RED}✗ $*${RST}" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "缺少 $1"; }

check_env() {
  need codesign; need lipo; need python3
  [ -d "$APP" ] || die "找不到 $APP，请先安装 Alfred 6"
  [ -d "$SRC" ] || die "找不到 $SRC，请在仓库根目录运行"
  ver=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo "?")
  [ "$ver" = "6.0.3" ] || warn "当前版本 $ver，本项目仅适配 6.0.3，补丁偏移可能对不上"
}

quit_alfred() {
  info "退出 Alfred"
  pkill -f "Alfred Preferences" 2>/dev/null || true
  pkill -f "Alfred-real" 2>/dev/null || true
  pkill -f "MacOS/Alfred" 2>/dev/null || true
  sleep 2
}

# ── 备份 / 还原 ────────────────────────────────────────────────
ensure_backup() {
  if [ -d "$ORIG" ]; then
    info "已有原始备份 $ORIG"
    return
  fi
  if [ -f "$APP/Contents/MacOS/Alfred-real" ]; then
    die "当前 Alfred 已是修改版，无法确定原始状态。
   请从官方 DMG 重新安装后，再运行本脚本。"
  fi
  info "首次运行，备份原始 Alfred"
  mkdir -p "$BACKUP_DIR"
  cp -a "$APP" "$ORIG"
  ok "备份到 $ORIG"
}

restore_original() {
  info "从备份还原"
  rm -rf "$APP"
  cp -a "$ORIG" "$APP"
  xattr -cr "$APP" 2>/dev/null || true
  ok "已还原"
}

# ── 破解 ──────────────────────────────────────────────────────
patch_framework() {
  local fw="$APP/Contents/Frameworks/Alfred Framework.framework/Versions/A/Alfred Framework"
  info "打 framework 补丁（13 处）"
  lipo -thin x86_64 "$fw" -output /tmp/_a6_fw.x64
  lipo -thin arm64  "$fw" -output /tmp/_a6_fw.a64
  python3 "$SRC/repatch_all.py" framework /tmp/_a6_fw.x64 /tmp/_a6_fw_p.x64
  lipo -create /tmp/_a6_fw_p.x64 /tmp/_a6_fw.a64 -output /tmp/_a6_fw.fat
  cp /tmp/_a6_fw.fat "$fw"
  rm -f /tmp/_a6_fw.x64 /tmp/_a6_fw.a64 /tmp/_a6_fw_p.x64 /tmp/_a6_fw.fat
  codesign --force --sign - "$APP/Contents/Frameworks/Alfred Framework.framework"
  ok "framework 补丁完成"
}

patch_prefs() {
  local pref="$APP/Contents/Preferences/Alfred Preferences.app/Contents/MacOS/Alfred Preferences-real"
  info "打 Preferences 补丁（2 处，Workflows 解锁）"
  # 原始 app 里没有 -real，先对齐命名
  if [ ! -f "$pref" ]; then
    mv "$APP/Contents/Preferences/Alfred Preferences.app/Contents/MacOS/Alfred Preferences" "$pref"
  fi
  lipo -thin x86_64 "$pref" -output /tmp/_a6_pf.x64
  lipo -thin arm64  "$pref" -output /tmp/_a6_pf.a64
  python3 "$SRC/repatch_all.py" prefs /tmp/_a6_pf.x64 /tmp/_a6_pf_p.x64
  lipo -create /tmp/_a6_pf_p.x64 /tmp/_a6_pf.a64 -output /tmp/_a6_pf.fat
  cp /tmp/_a6_pf.fat "$pref"
  rm -f /tmp/_a6_pf.x64 /tmp/_a6_pf.a64 /tmp/_a6_pf_p.x64 /tmp/_a6_pf.fat
  codesign --force --deep --sign - "$APP/Contents/Preferences/Alfred Preferences.app"
  ok "Preferences 补丁完成"
}

install_license() {
  info "生成 license"
  python3 "$SRC/mklic2.py" | tail -2
  local lic
  lic=$(ls "$HOME/Library/Application Support/Alfred/"powerpack6.*.dat 2>/dev/null | head -1)
  [ -n "$lic" ] || die "license 生成失败"
  chflags uchg "$lic" 2>/dev/null || true
  ok "license: $(basename "$lic")"
}

# ── 汉化 ──────────────────────────────────────────────────────
install_localize() {
  command -v clang >/dev/null 2>&1 || { warn "缺少 clang，跳过汉化"; return; }
  info "编译汉化组件"
  clang -dynamiclib -fobjc-arc -framework Cocoa -o /tmp/_a6_libzh.dylib "$SRC/localize.m" 2>/dev/null \
    || die "汉化 dylib 编译失败"
  clang -O2 -o /tmp/_a6_launcher "$SRC/launcher.c" || die "launcher 编译失败"
  codesign --force --sign - /tmp/_a6_libzh.dylib >/dev/null 2>&1
  codesign --force --sign - /tmp/_a6_launcher  >/dev/null 2>&1

  cp /tmp/_a6_libzh.dylib /tmp/_a6_launcher "$APP/Contents/Resources/" 2>/dev/null || true
  cp /tmp/_a6_libzh.dylib  "$APP/Contents/Resources/libzh.dylib"
  cp "$SRC/zhmap.plist"    "$APP/Contents/Resources/zhmap.plist"

  local mac="$APP/Contents/MacOS"
  cp /tmp/_a6_launcher "$mac/Alfred-launcher"
  [ -f "$mac/Alfred-real" ] || mv "$mac/Alfred" "$mac/Alfred-real"
  cat > "$mac/Alfred" <<'SH'
#!/bin/sh
exec "/Applications/Alfred.app/Contents/MacOS/Alfred-launcher" \
  "/Applications/Alfred.app/Contents/Resources/libzh.dylib" \
  "/Applications/Alfred.app/Contents/MacOS/Alfred-real" "$@"
SH
  chmod +x "$mac/Alfred" "$mac/Alfred-launcher"

  local pmac="$APP/Contents/Preferences/Alfred Preferences.app/Contents/MacOS"
  cp /tmp/_a6_launcher "$pmac/Prefs-launcher"
  [ -f "$pmac/Alfred Preferences-real" ] || mv "$pmac/Alfred Preferences" "$pmac/Alfred Preferences-real"
  cat > "$pmac/Alfred Preferences" <<'SH'
#!/bin/sh
exec "/Applications/Alfred.app/Contents/Preferences/Alfred Preferences.app/Contents/MacOS/Prefs-launcher" \
  "/Applications/Alfred.app/Contents/Resources/libzh.dylib" \
  "/Applications/Alfred.app/Contents/Preferences/Alfred Preferences.app/Contents/MacOS/Alfred Preferences-real" "$@"
SH
  chmod +x "$pmac/Alfred Preferences" "$pmac/Prefs-launcher"

  rm -f /tmp/_a6_libzh.dylib /tmp/_a6_launcher
  ok "汉化组件已部署"
}

resign() {
  info "重签（由内向外）"
  local pref="$APP/Contents/Preferences/Alfred Preferences.app"
  codesign --force --deep --sign - "$pref" >/dev/null 2>&1 || true
  for f in "$APP/Contents/MacOS/Alfred-real" "$APP/Contents/MacOS/Alfred-launcher" \
           "$APP/Contents/Resources/libzh.dylib"; do
    [ -f "$f" ] && codesign --force --sign - "$f" >/dev/null 2>&1 || true
  done
  codesign --force --sign - "$APP" >/dev/null 2>&1 || true
  codesign --verify --deep --strict "$APP" 2>/dev/null && ok "签名有效" || warn "签名校验未通过（adhoc 常见，可能仍可用）"
}

# ── 主流程 ────────────────────────────────────────────────────
do_install() {
  local localize=1
  [ "${1:-}" = "--no-localize" ] && localize=0

  check_env
  ensure_backup
  quit_alfred
  restore_original
  patch_framework
  patch_prefs
  install_license
  [ $localize -eq 1 ] && install_localize || info "跳过汉化"
  resign

  info "启动 Alfred"
  open "$APP"
  sleep 6
  echo
  ok "完成。打开「Alfred 偏好设置 → 功能」应能看到剪贴板历史、片段等功能页正常进入。"
  [ $localize -eq 1 ] && echo "   界面应为中文（个别长句仍英文）。"
  echo "   回滚：./install.sh --revert"
}

do_revert() {
  [ -d "$ORIG" ] || die "没有备份，无法还原。请从官方 DMG 重装。"
  quit_alfred
  restore_original
  open "$APP"
  ok "已恢复原始 Alfred"
}

do_status() {
  echo "版本:   $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo '?')"
  echo "备份:   $([ -d "$ORIG" ] && echo "有 ($ORIG)" || echo '无')"
  echo "破解:   $([ -f "$APP/Contents/MacOS/Alfred-real" ] && echo '是' || echo '否')"
  echo "汉化:   $([ -f "$APP/Contents/Resources/libzh.dylib" ] && echo '是' || echo '否')"
  lipo -thin x86_64 "$APP/Contents/Frameworks/Alfred Framework.framework/Versions/A/Alfred Framework" -output /tmp/_a6_s.x64 2>/dev/null
  if [ -f /tmp/_a6_s.x64 ]; then
    if [ "$(xxd -p -s 0x271330 -l 3 /tmp/_a6_s.x64)" = "b001c3" ]; then echo "补丁:   已应用"; else echo "补丁:   未应用"; fi
    rm -f /tmp/_a6_s.x64
  fi
  echo "运行:   $(pgrep -f 'MacOS/Alfred-real' >/dev/null && echo '运行中' || echo '未运行')"
}

case "${1:-}" in
  --revert)      do_revert ;;
  --status)      do_status ;;
  --no-localize) do_install --no-localize ;;
  "")            do_install ;;
  -h|--help)     sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' ;;
  *)             die "未知参数 $1（用 --help 看用法）" ;;
esac
