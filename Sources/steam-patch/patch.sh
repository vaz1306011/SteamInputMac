#!/bin/bash
# 安裝／解除安裝 SteamInputMac，讓 Steam 開的所有遊戲自動套用 SteamInputMac。
#   patch.sh install    安裝修正檔並修補 Steam.app（第一次會完整備份原版；已安裝則更新）
#   patch.sh uninstall  從備份還原 Steam.app，並移除安裝的檔案
#                       （其他工具如 NotProton 改過 Steam.app 時只換回 Valve 啟動器並保留備份）
#   patch.sh status     查看狀態
# 這個腳本旁邊要有 steam_osx（wrapper）、libSteamInputMac.dylib、launch.sh。
# STEAM_APP 可指定要修補的 Steam.app（預設 /Applications/Steam.app）。
# SIM_VERSION 可指定這次安裝的版本號；沒給就讀腳本旁的 VERSION 檔。
# SIM_LANG 可指定訊息語言（zh 開頭為中文，其他為英文）；沒給就跟系統語言。
# 需要「系統設定 → 隱私權與安全性 → App 管理」授權給執行這個腳本的 app。
set -euo pipefail

lang="${SIM_LANG:-$(defaults read -g AppleLanguages 2>/dev/null | sed -n '2p' | tr -d ' ",' || true)}"
if [[ "$lang" == zh* ]]; then ZH=1; else ZH=0; fi
# t 中文 英文：依語言輸出其中一句
t() { if (( ZH )); then printf '%s\n' "$1"; else printf '%s\n' "$2"; fi; }

STEAM_APP="${STEAM_APP:-/Applications/Steam.app}"
STEAM_APP="${STEAM_APP%/}"
DATA_DIR="$HOME/.local/share/steaminputmac"
DEFAULT_APP="/Applications/Steam.app"
LEGACY_BACKUP="$DATA_DIR/Steam.app.orig"
# 每個 Steam.app 位置各自一份備份；預設位置沿用舊路徑，其他位置用路徑雜湊區分
if [[ "$STEAM_APP" == "$DEFAULT_APP" ]]; then
    BACKUP="$LEGACY_BACKUP"
else
    BACKUP="$DATA_DIR/Steam.app.orig.$(printf '%s' "$STEAM_APP" | shasum | cut -c1-12)"
fi
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
MACOS="$STEAM_APP/Contents/MacOS"
CLIENT="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steam_osx"

is_patched() { [[ -f "$MACOS/steam_osx.valve" ]]; }
# 啟動器不是 Valve 簽章（被重簽成 ad-hoc），代表 Steam.app 已被改過，這時舊備份是唯一的原版。
# 先存輸出再比對：pipefail 下 grep -q 提早結束會讓 codesign 收到 SIGPIPE 而誤判。
launcher_is_adhoc() { local info; info="$(codesign -dv "$MACOS/steam_osx" 2>&1 || true)"; [[ "$info" == *Signature=adhoc* ]]; }
bundle_version() { plutil -extract CFBundleVersion raw -o - "$1/Contents/Info.plist" 2>/dev/null || true; }

# 安裝後有其他工具（例如 NotProton）往 Steam.app 注入 dylib：Info.plist 的 LSEnvironment 多了
# DYLD_INSERT_LIBRARIES，或 MacOS 裡多了備份沒有的檔案。這時整包還原會把它們的修改一起洗掉。
# 只比對注入相關的部分，Steam 自己更新造成的其他差異仍照常從備份還原。
plist_inserts() { plutil -extract LSEnvironment.DYLD_INSERT_LIBRARIES raw -o - "$1/Contents/Info.plist" 2>/dev/null || true; }
modified_by_others() {
    [[ -d "$BACKUP" ]] || return 1
    local current; current="$(plist_inserts "$STEAM_APP")"
    [[ -n "$current" && "$current" != "$(plist_inserts "$BACKUP")" ]] && return 0
    local file
    for file in "$MACOS"/*; do
        [[ "${file##*/}" == steam_osx.valve || "${file##*/}" == *.tmp.* || -e "$BACKUP/Contents/MacOS/${file##*/}" ]] || return 0
    done
    return 1
}
kept_backup=0
steam_running() { pgrep -x steam_osx >/dev/null; }

# 已安裝的啟動器與這次要裝的是否相同。重簽 bundle 時簽章會寫進 steam_osx 本身，所以去掉兩邊的簽章再比
launcher_unchanged() {
    [[ -f "$MACOS/steam_osx" ]] || return 1
    local tmp result=1
    tmp="$(mktemp -d)"
    cp "$SRC_DIR/steam_osx" "$tmp/new" && cp "$MACOS/steam_osx" "$tmp/old" \
        && codesign --remove-signature "$tmp/new" 2>/dev/null && codesign --remove-signature "$tmp/old" 2>/dev/null \
        && cmp -s "$tmp/new" "$tmp/old" && result=0
    rm -rf "$tmp"
    return $result
}

# 重新簽章會重設 Steam 的權限；Steam 開著時重設，它的主動式鍵盤 event tap（F 鍵修正）會失去權限卡住，
# 全系統的鍵盤與滑鼠點擊都沒反應，直到 Steam 重新拿到權限。所以要重簽時 Steam 必須先結束。
require_steam_quit() {
    if steam_running; then
        t "Steam 正在執行。這次要重新簽章 Steam.app 並重設權限，Steam 開著時重設會讓鍵盤與點擊卡住，請先結束 Steam 再執行一次。" \
          "Steam is running. This step re-signs Steam.app and resets its permissions, which freezes the keyboard and clicks while Steam is open. Quit Steam and run again." >&2
        exit 6
    fi
}

# 先複製到暫存檔再 rename：直接覆寫正在被 Steam／遊戲載入的 dylib 會讓它們當掉
install_file() {
    local src="$1" dest="$2"
    cp "$src" "$dest.tmp.$$"
    chmod +x "$dest.tmp.$$"
    mv -f "$dest.tmp.$$" "$dest"
}

check_writable() {
    if ! touch "$STEAM_APP/Contents/.steaminputmac-test" 2>/dev/null; then
        t "沒有權限修改 $STEAM_APP。" "No permission to modify $STEAM_APP." >&2
        t "請到「系統設定 → 隱私權與安全性 → App 管理」允許這個 app，再試一次。" \
          "Allow this app in System Settings → Privacy & Security → App Management, then try again." >&2
        exit 3
    fi
    rm -f "$STEAM_APP/Contents/.steaminputmac-test"
}

# 重新簽章後簽章雜湊變了，之前授權給 Steam 的權限都對不上新簽章而被拒，也不會再詢問：
# - 輸入監控（ListenEvent）：Steam 開不了藍牙直連的手柄（它帶鍵盤介面，開啟需要輸入監控）。
# - 輔助使用（PostEvent／Accessibility）：系統不准 Steam 建立虛擬手柄 GamePad-1
#   （IOHIDResourceDeviceUserClient 被 System Policy 擋下），遊戲裡完全不能控制。
# 重設後 Steam 下次開啟時 macOS 會重新詢問。
reset_steam_permissions() {
    local bundle_id service
    bundle_id="$(plutil -extract CFBundleIdentifier raw -o - "$STEAM_APP/Contents/Info.plist" 2>/dev/null || true)"
    [[ -n "$bundle_id" ]] || return 0
    for service in ListenEvent PostEvent Accessibility; do
        tccutil reset "$service" "$bundle_id" >/dev/null 2>&1 || true
    done
}

resign() {
    # 內容變了，Valve 的簽章失效；改用 ad-hoc 簽章（不含 hardened runtime）。
    # Valve 啟動器的簽章綁定原 bundle，也要重簽，否則整個 bundle 驗證不過。
    local target error
    for target in "$MACOS/steam_osx.valve" "$STEAM_APP"; do
        if ! error="$(codesign -f -s - "$target" 2>&1)"; then
            t "重新簽章 $target 失敗：$error" "Failed to re-sign $target: $error" >&2
            t "Steam.app 可能無法開啟，請按「解除安裝」還原，或重新安裝 Steam。" \
              "Steam.app may not open. Uninstall to restore it, or reinstall Steam." >&2
            exit 5
        fi
    done
    reset_steam_permissions
}

# 解除安裝時重簽整個 bundle；失敗（例如其他工具放了沒簽章的檔案）時只警告，仍把解除安裝做完
resign_bundle() {
    local error
    if ! error="$(codesign -f -s - "$STEAM_APP" 2>&1)"; then
        t "警告：重新簽章 Steam.app 失敗，Steam 可能無法開啟，可重新安裝 Steam 修復：$error" \
          "Warning: failed to re-sign Steam.app. Steam may not open; reinstalling Steam fixes it: $error" >&2
    fi
    reset_steam_permissions
}

# 舊版（steamac-controller）裝在別的路徑，搬過來，原版 Steam.app 備份才不會遺失
migrate_old_install() {
    local old="$HOME/.local/share/steamac-controller"
    [[ -d "$old" ]] || return 0
    if [[ -d "$DATA_DIR" ]]; then
        if [[ -d "$old/Steam.app.orig" && ! -d "$LEGACY_BACKUP" ]]; then mv "$old/Steam.app.orig" "$LEGACY_BACKUP"; fi
        rm -rf "$old"
    else
        mkdir -p "$(dirname "$DATA_DIR")"
        mv "$old" "$DATA_DIR"
    fi
    rm -f "$DATA_DIR/libsteaminput-fix.dylib"
    t "已將舊版安裝搬移到 $DATA_DIR" "Moved the old installation to $DATA_DIR"
}
migrate_old_install

# 舊版不分位置，其他位置的備份也放在 Steam.app.orig。預設位置沒有被修補時，那份備份只可能屬於其他位置，搬過去。
migrate_shared_backup() {
    [[ "$BACKUP" != "$LEGACY_BACKUP" && ! -d "$BACKUP" && -d "$LEGACY_BACKUP" && -f "$MACOS/steam_osx.valve" ]] || return 0
    [[ -f "$DEFAULT_APP/Contents/MacOS/steam_osx.valve" ]] && return 0
    # 預設位置被其他工具改過（ad-hoc）時，那份可能是它保留下來的備份，不能搬走
    local info; info="$(codesign -dv "$DEFAULT_APP/Contents/MacOS/steam_osx" 2>&1 || true)"
    [[ "$info" == *Signature=adhoc* ]] && return 0
    mv "$LEGACY_BACKUP" "$BACKUP"
}
migrate_shared_backup

# 移除修正檔與這個位置的備份（kept_backup 時保留）；其他位置的備份不動，沒有剩下東西才刪掉整個資料夾
remove_data() {
    [[ -d "$DATA_DIR" ]] || return 0
    local entry
    for entry in "$DATA_DIR"/* "$DATA_DIR"/.[!.]*; do
        [[ -e "$entry" ]] || continue
        case "${entry##*/}" in
            Steam.app.orig*)
                if [[ "$entry" == "$BACKUP" ]] && (( ! kept_backup )); then rm -rf "$entry"; fi ;;
            *) rm -rf "$entry" ;;
        esac
    done
    rmdir "$DATA_DIR" 2>/dev/null || true
}

case "${1:-status}" in
install)
    [[ -d "$STEAM_APP" ]] || { t "找不到 $STEAM_APP，請先安裝 Steam。" "$STEAM_APP not found. Install Steam first." >&2; exit 4; }
    check_writable
    # 要重新簽章（第一次修補，或啟動器有變）時 Steam 必須先結束；只更新 dylib 則 Steam 開著也可以
    if ! is_patched || ! launcher_unchanged; then require_steam_quit; fi
    mkdir -p "$DATA_DIR"
    install_file "$SRC_DIR/libSteamInputMac.dylib" "$DATA_DIR/libSteamInputMac.dylib"
    install_file "$SRC_DIR/launch.sh" "$DATA_DIR/launch.sh"
    version="${SIM_VERSION:-$(cat "$SRC_DIR/VERSION" 2>/dev/null || true)}"
    if [[ -n "$version" ]]; then echo "$version" > "$DATA_DIR/VERSION"; else rm -f "$DATA_DIR/VERSION"; fi
    t "已安裝修正檔 ${version:-（版本不明）} 到 $DATA_DIR" "Installed the fix ${version:-(unknown version)} to $DATA_DIR"

    resigned=1
    if is_patched && launcher_unchanged; then
        resigned=0
        t "Steam.app 已是修補狀態，啟動器沒有變，不用重新簽章。" "Steam.app is already patched and the launcher is unchanged; no re-signing needed."
    elif is_patched; then
        install_file "$SRC_DIR/steam_osx" "$MACOS/steam_osx"
        resign
        t "Steam.app 已是修補狀態，已更新啟動器。" "Steam.app is already patched; updated the launcher."
    else
        if [[ -d "$BACKUP" ]] && launcher_is_adhoc; then
            # 目前的 Steam.app 已不是 Valve 簽章（例如之前保留了 NotProton 的修改），沿用舊備份
            t "沿用既有的原版 Steam.app 備份 $BACKUP" "Reusing the existing original Steam.app backup $BACKUP"
        else
            rm -rf "$BACKUP"
            ditto "$STEAM_APP" "$BACKUP"
            t "已備份原版 Steam.app 到 $BACKUP" "Backed up the original Steam.app to $BACKUP"
        fi
        mv "$MACOS/steam_osx" "$MACOS/steam_osx.valve"
        install_file "$SRC_DIR/steam_osx" "$MACOS/steam_osx"
        resign
        t "已修補 Steam.app。" "Patched Steam.app."
    fi
    if (( resigned )); then
        t "已重設 Steam 的「輸入監控」與「輔助使用」權限；開 Steam 後若詢問，請都允許，否則藍牙手柄偵測不到、遊戲裡也不能控制。" \
          "Reset Steam's Input Monitoring and Accessibility permissions. Allow both when Steam asks, or Bluetooth controllers won't be detected and games can't be controlled."
    fi
    [[ -x "$CLIENT" ]] || t "注意：Steam 還沒下載過用戶端，請先開一次 Steam 並登入，結束後再開才會生效。" \
        "Note: the Steam client hasn't been downloaded yet. Open Steam and sign in once; it takes effect after Steam is reopened."
    if steam_running; then t "Steam 正在執行，重開 Steam 後才會生效。" "Steam is running; restart Steam for the change to take effect."; fi
    ;;
uninstall)
    if is_patched; then
        check_writable
        require_steam_quit
        rm -f "$MACOS"/*.tmp.*  # 安裝中斷留下的暫存檔
        if modified_by_others; then
            # 只換回 Valve 啟動器，保留其他工具的修改；維持 ad-hoc 簽章（不含 hardened runtime），
            # 它們放在 LSEnvironment 的 DYLD_INSERT_LIBRARIES 才不會被清掉
            mv -f "$MACOS/steam_osx.valve" "$MACOS/steam_osx"
            resign_bundle
            kept_backup=1
            t "偵測到其他工具（例如 NotProton）修改過 Steam.app，已只換回 Valve 啟動器並保留這些修改。" \
              "Steam.app was modified by another tool (e.g. NotProton); restored only the Valve launcher and kept those changes."
        elif [[ -d "$BACKUP" ]]; then
            current_version="$(bundle_version "$STEAM_APP")" backup_version="$(bundle_version "$BACKUP")"
            if [[ "$current_version" != "$backup_version" ]]; then
                t "注意：備份的 Steam.app 版本（$backup_version）與目前的（$current_version）不同，會還原成安裝時備份的版本。" \
                  "Note: the backed-up Steam.app version ($backup_version) differs from the current one ($current_version); restoring the version backed up at install time."
            fi
            rm -rf "$STEAM_APP"
            ditto "$BACKUP" "$STEAM_APP"
            reset_steam_permissions
            t "已從備份還原原版 Steam.app（含 Valve 簽章）。" "Restored the original Steam.app from backup (with Valve signature)."
        else
            # 沒有備份：手動換回 Valve 啟動器，只能用 ad-hoc 簽章
            mv -f "$MACOS/steam_osx.valve" "$MACOS/steam_osx"
            resign_bundle
            t "找不到備份，已手動還原 Steam.app（簽章為 ad-hoc，重新安裝 Steam 可恢復 Valve 簽章）。" \
              "No backup found; restored Steam.app manually (ad-hoc signed; reinstall Steam to get the Valve signature back)."
        fi
    else
        t "Steam.app 沒有被修補。" "Steam.app is not patched."
        # 之前保留下來的原版備份（Steam.app 仍是被改過的 ad-hoc 版本）不能刪
        if [[ -d "$BACKUP" ]] && launcher_is_adhoc; then kept_backup=1; fi
    fi
    # 保留的備份是唯一能拿回 Valve 簽章原版的來源，留給使用者之後移除其他工具時用
    remove_data
    if (( kept_backup )); then
        t "已移除修正檔，原版 Steam.app 備份保留在 $BACKUP（不需要可自行刪除）" \
          "Removed the fix. The original Steam.app backup is kept at $BACKUP (delete it if you don't need it)."
    elif [[ -d "$DATA_DIR" ]]; then
        t "已移除修正檔，其他位置 Steam.app 的備份仍保留在 $DATA_DIR（其他位置需重新安裝才會套用修正）" \
          "Removed the fix. Backups for Steam.app at other locations remain in $DATA_DIR (reinstall for those locations to apply the fix)."
    else
        t "已移除 $DATA_DIR" "Removed $DATA_DIR"
    fi
    if steam_running; then t "Steam 正在執行，重開 Steam 後才會完全停用修正。" "Steam is running; restart Steam to fully disable the fix."; fi
    ;;
status)
    if is_patched; then t "Steam.app：已修補" "Steam.app: patched"; else t "Steam.app：原版" "Steam.app: original"; fi
    if [[ -f "$DATA_DIR/libSteamInputMac.dylib" ]]; then
        installed="$(cat "$DATA_DIR/VERSION" 2>/dev/null || true)"
        t "修正檔：已安裝（版本 ${installed:-不明}）" "Fix: installed (version ${installed:-unknown})"
    else
        t "修正檔：未安裝" "Fix: not installed"
    fi
    if [[ -x "$CLIENT" ]]; then t "Steam 用戶端：已下載" "Steam client: downloaded"; else t "Steam 用戶端：尚未下載" "Steam client: not downloaded"; fi
    ;;
*)
    t "用法：$0 install|uninstall|status" "Usage: $0 install|uninstall|status" >&2; exit 2 ;;
esac
