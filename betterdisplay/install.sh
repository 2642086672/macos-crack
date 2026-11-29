#!/bin/bash
# BetterDisplay 4.3.7 Pro 解锁
# 打 6 处二进制补丁（主程序 4 + Paddle 2），幂等，可回滚
set -euo pipefail

APP="/Applications/BetterDisplay.app"
BACKUP="$HOME/.betterdisplay-crack/backup/BetterDisplay.app"
MAIN_REL="Contents/MacOS/BetterDisplay"
PADDLE_REL="Contents/Frameworks/Paddle.framework/Versions/A/Paddle"

C_OK=$'\033[32m'; C_ERR=$'\033[31m'; C_DIM=$'\033[2m'; C_0=$'\033[0m'
ok()  { echo "${C_OK}✓${C_0} $*"; }
err() { echo "${C_ERR}✗${C_0} $*" >&2; }
dim() { echo "${C_DIM}  $*${C_0}"; }
die() { err "$*"; exit 1; }

# ---------------------------------------------------------------- 状态

show_status() {
    echo "BetterDisplay 状态"
    echo "─────────────────────────────────────"
    if [ ! -d "/Applications/BetterDisplay.app" ]; then
        echo "  未安装"
        return
    fi
    [ -d "$BACKUP" ] && echo "  备份: 已存在 ($BACKUP)" || echo "  备份: 无"
    local v
    v=$(defaults read /Applications/BetterDisplay.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo "?")
    echo "  版本: $v"
    local patched=0
    if [ -f "$APP/$MAIN_REL" ]; then
        patched=$(patch_count "$APP/$MAIN_REL" "main") || true
    fi
    local ppatched=0
    if [ -f "$APP/$PADDLE_REL" ]; then
        ppatched=$(patch_count "$APP/$PADDLE_REL" "paddle") || true
    fi
    echo "  主程序补丁: $patched/4"
    echo "  Paddle 补丁: $ppatched/2"
    if [ "$patched" -eq 4 ] && [ "$ppatched" -ge 1 ]; then
        echo "  状态: ${C_OK}已破解${C_0}"
    else
        echo "  状态: 未破解"
    fi
}

# ---------------------------------------------------------------- 补丁定义

# 主程序：4 处 Pro 拦截点，全部 nop
MAIN_PATCHES=(
    "0x32dc2e:5:e9bea20100"
    "0x32e028:6:0f85c39e0100"
    "0x32e1af:6:0f853c9d0100"
    "0x32e1bc:6:0f842f9d0100"
)
# Paddle：activated 恒真 + verify 短路
PADDLE_PATCHES=(
    "0xd2ee:3:554889"
    "0xa9fb:1:55"
)

patch_count() {
    local bin="$1" kind="$2"
    local tmp; tmp=$(mktemp -d)
    if ! lipo "$bin" -thin x86_64 -output "$tmp/x" 2>/dev/null; then
        rm -rf "$tmp"; echo 0; return
    fi
    local -a list
    if [ "$kind" = "main" ]; then list=("${MAIN_PATCHES[@]}"); else list=("${PADDLE_PATCHES[@]}"); fi
    local n=0
    for spec in "${list[@]}"; do
        IFS=':' read -r off len expect <<< "$spec"
        local got
        got=$(xxd -p -s $((off)) -l "$len" "$tmp/x" 2>/dev/null || echo "")
        if [ "$kind" = "main" ]; then
            local want; want=$(printf '90%.0s' $(seq 1 "$len"))
            [ "$got" = "$want" ] && n=$((n+1))
        else
            if [ "$got" = "b001c3" ] || [ "$got" = "c3" ]; then n=$((n+1)); fi
        fi
    done
    rm -rf "$tmp"
    echo "$n"
}

# ---------------------------------------------------------------- 应用

apply_patches() {
    local bin="$1" kind="$2" label="$3"
    local tmp; tmp=$(mktemp -d)
    local -a arches=() orig=()

    for arch in x86_64 arm64; do
        if lipo "$bin" -thin "$arch" -output "$tmp/$arch" 2>/dev/null; then
            arches+=("$arch")
            dim "  提取 $arch slice"
        fi
    done
    [ ${#arches[@]} -gt 0 ] || die "$label: 无法提取任何架构"

    local -a list
    if [ "$kind" = "main" ]; then list=("${MAIN_PATCHES[@]}"); else list=("${PADDLE_PATCHES[@]}"); fi

    local applied=0 skipped=0
    for arch in "${arches[@]}"; do
        local f="$tmp/$arch"
        for spec in "${list[@]}"; do
            IFS=':' read -r off len expect <<< "$spec"
            local offd=$((off))
            local got
            got=$(xxd -p -s "$offd" -l "$len" "$f")
            if [ "$got" = "$(printf '90%.0s' $(seq 1 "$len"))" ]; then
                skipped=$((skipped+1)); continue
            fi
            if [ "$kind" = "paddle" ] && { [ "$got" = "b001c3" ] || [ "$got" = "c3" ]; }; then
                skipped=$((skipped+1)); continue
            fi
            if [ "$got" != "$expect" ]; then
                dim "  $arch @$off 字节不符 (got=$got want=$expect)，跳过"
                skipped=$((skipped+1)); continue
            fi
            if [ "$kind" = "main" ]; then
                printf '90%.0s' $(seq 1 "$len") | xxd -r -p | dd of="$f" bs=1 seek=$((offd)) conv=notrunc 2>/dev/null
            else
                if [ "$len" = "3" ]; then printf '\xb0\x01\xc3' > "$tmp/p.bin"
                else printf '\xc3' > "$tmp/p.bin"; fi
                dd if="$tmp/p.bin" of="$f" bs=1 seek=$((offd)) conv=notrunc 2>/dev/null
            fi
            applied=$((applied+1))
        done
    done

    if [ ${#arches[@]} -eq 1 ]; then
        cp "$tmp/${arches[0]}" "$tmp/out"
    else
        lipo -create "$tmp/x86_64" "$tmp/arm64" -output "$tmp/out"
    fi
    cp "$tmp/out" "$bin"
    rm -rf "$tmp"
    ok "$label: 应用 $applied 处，跳过 $skipped 处"
}

# ---------------------------------------------------------------- 主流程

main() {
    case "${1:-}" in
        --status) show_status; exit 0 ;;
        --revert)
            [ -d "$BACKUP" ] || die "没有备份，无法回滚"
            pkill -f "BetterDisplay.app/Contents/MacOS/BetterDisplay" 2>/dev/null || true
            sleep 1
            rm -rf "$APP"; cp -R "$BACKUP" "$APP"; xattr -cr "$APP"
            ok "已还原官方原版"
            exit 0 ;;
        --help|-h)
            echo "用法: $0 [--status|--revert|--help]"; exit 0 ;;
    esac

    [ -d "$APP" ] || die "未找到 $APP，请先安装 BetterDisplay"
    local ver
    ver=$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "?")
    [ "$ver" = "4.3.7" ] || dim "警告: 版本 $ver (脚本针对 4.3.7，字节可能不匹配)"

    # 备份（只做一次）
    if [ ! -d "$BACKUP" ]; then
        mkdir -p "$(dirname "$BACKUP")"
        cp -R "$APP" "$BACKUP"
        ok "已备份原始 App → $BACKUP"
    else
        dim "备份已存在，跳过"
    fi

    # 从备份重建，保证幂等
    pkill -f "BetterDisplay.app/Contents/MacOS/BetterDisplay" 2>/dev/null || true
    sleep 1
    rm -rf "$APP"
    cp -R "$BACKUP" "$APP"
    xattr -cr "$APP"
    dim "已从备份重建"

    echo
    echo "打补丁"
    apply_patches "$APP/$MAIN_REL"   main   "主程序"
    apply_patches "$APP/$PADDLE_REL" paddle "Paddle"

    echo
    echo "重签名"
    codesign --force --sign - --timestamp=none "$APP/Contents/Frameworks/Paddle.framework" 2>/dev/null || true
    codesign --force --deep --sign - --timestamp=none "$APP" 2>/dev/null || true
    xattr -cr "$APP"
    ok "ad-hoc 重签完成"

    echo
    open "$APP" 2>/dev/null || true
    sleep 3
    if pgrep -f "BetterDisplay.app/Contents/MacOS/BetterDisplay" >/dev/null; then
        ok "BetterDisplay 已启动"
    else
        err "启动失败，用 --revert 回滚"
    fi

    echo
    echo "验证（需 betterdisplaycli）:"
    dim "  betterdisplaycli set -tagID=2 -protectResolution=on"
    dim "  betterdisplaycli get -tagID=2 -inputSourceList"
    echo
    dim "回滚: $0 --revert"
}

main "$@"
