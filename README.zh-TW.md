# SteamInputMac

[English](README.md) | **繁體中文**

讓新版 Steam Controller 在 macOS 上的 Steam 遊戲裡可以操控。

## 安裝

從 [Releases](../../releases) 下載 `SteamInputMac-版本.dmg`，打開後把安裝程式拖到「應用程式」。
安裝程式未經 Apple 公證，第一次開啟請在 Finder 按右鍵 →「打開」。

1. 安裝 Steam，**先正常開一次並登入**（讓 Steam 下載用戶端），然後結束 Steam。
2. 打開「SteamInputMac Installer.app」，選擇 Steam，按「安裝」。
3. 第一次會提示需要權限：到「系統設定 → 隱私權與安全性 → App 管理」允許安裝程式，
   重開安裝程式再按一次「安裝」。
4. 照常點 Steam 圖示開 Steam、玩遊戲。Steam 若正在執行，安裝、更新、移除時會先自動結束 Steam，完成後自己再開即可。
5. 開 Steam 後若詢問「輸入監控」與「輔助使用」權限，請都允許：沒有輸入監控，藍牙直連的手柄 Steam 偵測不到
   （logo 鍵也開不了 Big Picture）；沒有輔助使用，系統不准 Steam 建立虛擬手柄，Big Picture 能用但遊戲裡完全不能控制。
   重新簽章會讓舊的授權失效（系統設定裡看起來仍是打開的），所以每次安裝／更新都會重設這兩個權限並重新詢問；
   沒跳出詢問時，到「系統設定 → 隱私權與安全性 → 輸入監控／輔助使用」把 Steam 移除後重開 Steam。

安裝程式「狀態」頁的權限區會顯示需要的權限有沒有拿到，沒拿到時按「打開系統設定」直接跳到對應設定：
「SteamInputMac 的權限」有「App 管理」（安裝程式修改 Steam.app 用）與「完整磁碟取用」（安裝程式讀取系統權限資料庫，
檢查 Steam 的權限用）；「Steam 的權限」有 Steam 的「輸入監控」與「輔助使用」。「控制器權限 → 重設」可清除 Steam 的這兩個授權，
讓 macOS 重新詢問。執行過程在「紀錄」頁。

- **安裝 / 更新**：Steam 更新或重裝把 Steam.app 蓋回原版時，會再顯示「安裝」，按它重新修補；
  安裝程式每次啟動會自動檢查 GitHub 上的最新版，也可按「檢查更新」再查一次；
  GitHub 上有比安裝程式內附更新的版本時顯示「更新」，直接下載最新 Release 的 DMG 取出檔案安裝，
  不必重新下載安裝程式（檔案暫存在 `~/Library/Caches/SteamInputMac`）。連不上 GitHub 時改用內附的版本。
- **安裝程式本身的更新**：GitHub 有新版時會自動在背景下載，下載好才顯示「重開並更新」，按下就換成新版並重新打開。
  這時 Steam 那列先不顯示「更新」，重開後修正檔比較舊才會出現。
  Release 是 ad-hoc 簽章，每版簽章都不同，更新後要重新允許「App 管理」與「完整磁碟取用」（舊的授權會自動清掉）。
  直接從 DMG 執行或所在資料夾不能寫入時無法自動更新，請先放到「應用程式」；自行編譯的版本不會自動更新。
- **全部移除**（頁面最下方）：從備份還原原版 Steam.app（含 Valve 簽章），並移除所有安裝的檔案。
  若安裝後有其他工具（例如 NotProton）往 Steam.app 注入 dylib，則只換回 Valve 啟動器，保留它們的修改，
  原版備份留在 `~/.local/share/steaminputmac/Steam.app.orig`（其他位置的 Steam.app 為 `Steam.app.orig.<路徑雜湊>`），
  日後重新安裝會沿用。

自行編譯安裝程式（需要 Xcode）：

```bash
make installer   # 產生 build/SteamInputMac Installer.app
make dmg         # 打包成 build/SteamInputMac-<版本>.dmg
make install     # 指令列安裝（同安裝程式的「安裝」）；需要重新簽章 Steam.app 時要先結束 Steam
make uninstall   # 指令列解除安裝
make status
```

發佈新版：推送 `v*` tag（例如 `git tag v1.0.0 && git push origin v1.0.0`），
GitHub Actions 會自動打包 DMG 並建立 Release。

紀錄檔：`~/Library/Logs/SteamInputMac.log`

## 原理

### Steam 遊戲裡不能操控

Steam 手柄一定走 Steam Input（無法停用）。Steam 在 Mac 上會建立虛擬 Xbox 360 手柄
`GamePad-1`（045e:028e），格式與 360Controller 驅動相同，但很多遊戲認不得它：

- Unity 遊戲把它命名為「Microsoft GamePad-1」，InControl 用名稱比對設定檔，對不上就忽略
  （例：Hollow Knight: Silksong）。
- `GCController.supportsHIDDevice` 說它歸 GameController 管，但 GameController 不接虛擬的 Xbox 360 手柄。
- Steam 給遊戲的 `SDL_GAMECONTROLLER_IGNORE_DEVICES` 含有 045e:028e。新版 SDL 會先認出虛擬手柄，
  但 SDL 2.0.14 等舊版不會，連虛擬手柄一起忽略（例：Celeste，以前要自己換新版 libSDL2 才能玩）。
- 同一批舊版 SDL 在忽略裝置時有 bug：虛擬手柄已加入後，再看到被忽略的實體手柄（例：藍牙 Xbox 手柄）就會崩潰。

`libSteamInputMac.dylib` 注入遊戲後，把虛擬手柄的名稱改報成「Xbox 360 Wired Controller」（只給 Unity 等原生程式庫；Rewired 用 P/Invoke 自己讀 HID，
認得原本的名稱，改了反而不能操控，例：Cuphead），
讓 `supportsHIDDevice` 對它回傳 NO，並在沒有實體 Xbox 360 手柄時把 045e:028e 從 SDL 忽略清單拿掉；
忽略清單裡的實體手柄則直接不讓遊戲的 IOHIDManager 看到。不改系統，也不改遊戲檔案。

### 震動傳不到手柄

Steam 的虛擬手柄沒有輸出 report（`MaxOutputReportSize = 0`），遊戲的震動送不到手柄。
dylib 直接對 Steam Controller 送震動（output report `0x80`，協定參考 SDL3 的
`SDL_hidapi_steam_triton.c`，每 40ms 重送）與藍牙 Xbox 手柄（output report `0x03`，協定參考 SDL 的
`SDL_hidapi_xboxone.c`，持續時間上限 2.55 秒，每秒重送），並從三個地方接收遊戲的震動：

| 來源 | 做法 | 適用 |
| --- | --- | --- |
| HID | 虛擬手柄改報 8 bytes 輸出，攔截送給它的 Xbox 360 震動 report（`00 08 00 左 右 …`、hidapi 的 `08 00 左 右 …`、SDL 2.0.x 的 `00 04 左 右`） | 直接對 HID 送震動的遊戲、SDL 遊戲（例：Celeste） |
| Unity Input System | 攔截 `NativeInputSystem::IOCTL` 的 `'RMBL'` 指令，原生層不支援時改送給手柄 | 用 Unity 新版 Input System 的遊戲（例：Silksong） |
| InControl 舊式輸入 | Mono profiler 在 JIT 後把空的 `InputDevice.Vibrate` 換成 hook | InControl + Unity 舊式搖桿輸入的遊戲 |

`make build/rumbletest && ./build/rumbletest` 可直接讓手柄震動，確認協定可用。

### 對應到 F 鍵的按鍵沒反應

Steam Input 把按鍵對應成鍵盤時，按鍵事件會先經過系統快速鍵：
F11 預設是「顯示桌面」，按下去畫面跑掉、遊戲收不到；自訂在 F 鍵上的快速鍵也一樣。
藍牙 Steam 控制器的按鍵是從手柄自己的 HID 鍵盤介面送出，系統看起來跟實體鍵盤一樣，攔 `CGEventPost` 沒用。
dylib 在 Steam 用戶端裡裝主動式 event tap（HID 層，在系統快速鍵之前），前景是 Steam 開的遊戲
（環境變數有 `SteamGameId`，Wine 遊戲也有）時，把 F1–F20 攔下來改用 `CGEventPostToPid` 直接送給遊戲，
並補上 fn 旗標；放開時送給按下時的同一個 App，避免按鍵卡住。
分不出按鍵來自手柄還是實體鍵盤，所以遊戲在前景時實體鍵盤的 F 鍵也會直接送給遊戲；其他 App 在前景時照舊。
需要 Steam 有「輔助使用」權限，沒有時 tap 建不起來，F 鍵照原本方式送出。

### 輸入法停在中文時遊戲按鍵沒反應

有些遊戲（例：NotProton 跑的千戀＊萬花）把按鍵交給輸入法處理，輸入法停在注音、拼音等中文輸入法時按鍵被拿去組字，
連空白鍵都沒反應，要切到英文才能玩。Wine 遊戲的程序裡沒有 dylib，所以由 Steam 用戶端處理：
前景切到 Steam 開的遊戲（環境變數有 `SteamGameId`）時，輸入法不是英文類（ASCII）就切到英文；
離開遊戲時若輸入法還是被切過去的那個，就切回原本的。在遊戲裡自己切回中文則不再干涉（要在遊戲裡打中文時可以這樣用）。

### logo 鍵偶爾要按兩下

快速點一下 logo（例如剛放開方向鍵就急著按）時，Steam 常把它當成 logo 組合鍵的開頭，不開介面
（`controller_ui.txt` 記「Guide button skipped due to chording」）；Valve 原版不注入也一樣。
Steam 按下 logo 時要先切到組合鍵設定，看到放開時才判斷是單按還是組合鍵；還沒切完就放開會判斷錯。
比對 Steam 收到的 report，按住期間其他輸入都是靜止的，差別只在按住多久。
dylib 在 Steam 用戶端收到 Steam Controller 2 的 report 前，logo 按住太短、期間沒有其他輸入就放開時，
讓 Steam 看到的 logo 繼續按著再放開：Big Picture、Steam 視窗拉長到 250ms，前景是 Steam 遊戲時拉長到 320ms
（遊戲裡 Steam 還要載入遊戲自己的設定）。Steam 切換的時間會浮動，比實測切換時間多留一點餘裕。連點兩下時兩下各自交給 Steam；
拉長中手柄沒再送資料（斷線、休眠）時，會自己補送放開，logo 不會卡著。
拉長期間一有其他輸入就立刻放開，按住 logo 再操作的組合鍵照常運作。
代價是快速點擊時介面晚一點出現。建立 `~/.local/share/steaminputmac/disable-guide` 後重開 Steam 可停用。

### Big Picture 開遊戲、按「繼續」不會切到遊戲

Steam 用 `NSRunningApplication` 把它自己 spawn 出來的程序叫到前景。遊戲經過 NotProton（Wine）等相容層時，
那是沒有視窗的 `/bin/sh` 或 Wine 背景程序，真正有視窗的遊戲（例：`sekiro.exe`）已脫離成獨立程序，按了沒反應。
dylib 在 Steam 用戶端裡遇到這種情況時，改找環境變數 `SteamGameId` 相同、有視窗的 App 叫到前景。
macOS 14 起是協作式啟用，而 Big Picture 時在前景的是 Steam Helper，`steam_osx` 的 `activateWithOptions:` 一律失敗，
所以改用 SkyLight 的 `_SLPSSetFrontProcessWithOptions`（AltTab 等視窗切換工具用的方式）直接把遊戲設為前景。
遊戲剛開時也一樣：Steam 啟動遊戲後持續找同遊戲的視窗，出現時 Steam（含 Steam Helper）還在前景就切過去；
已經切到其他 App 則不搶。
Cmd-Tab 切回 Steam 時，被叫到前景的是 `steam_osx`，但 Big Picture 的視窗屬於 Steam Helper（不在 Cmd-Tab 清單裡），
手柄要等滑鼠點一下才能操作；dylib 在 `steam_osx` 變成前景時，把前景交給有視窗的 Steam Helper。

### 怎麼讓所有遊戲自動套用

安裝時會把 Steam.app 完整備份到 `~/.local/share/steaminputmac/Steam.app.orig`，
把主程式換成 wrapper（Valve 啟動器改名為 `steam_osx.valve`），再以 ad-hoc 重新簽章。

- Valve 啟動器有 hardened runtime 會清掉 `DYLD_*`，wrapper 改為直接 `exec` 沒有 hardened runtime
  的 Steam 用戶端（`Steam.AppBundle/.../steam_osx`），並帶上 dylib；不會多出背景程序。
- 可與 NotProton 並存：wrapper 是原生執行檔（shell 腳本在 NotProton 加上 `DYLD_INSERT_LIBRARIES` 後
  會被系統砍掉，Steam 打不開），並保留既有的 `DYLD_INSERT_LIBRARIES`。
  NotProton 1.2.9 起會從 Steam 啟動的程序剝掉 Steam 用戶端自己帶的 insert（比對完整路徑），
  所以加給遊戲的路徑寫成 `<目錄>/./libSteamInputMac.dylib`（同一個檔案，換個寫法）。
- dylib 在 Steam 用戶端內只負責轉交：攔截 NSWorkspace 啟動遊戲，把 dylib 加進遊戲的
  `DYLD_INSERT_LIBRARIES`（與 Steam 內嵌介面並存）；不改 Steam 自己的 HID。
- Steam 已在執行、或用戶端尚未下載時，wrapper 交回 Valve 啟動器處理。
- dylib 被移除後就不再注入，避免遊戲因找不到 dylib 而無法啟動。
- Steam 自我更新後重新啟動時，可能會回到一般模式；結束 Steam 再從圖示開一次就好。
- 只對沒開 hardened runtime 的遊戲有效（多數 Steam Mac 遊戲是 ad-hoc 簽章）。

### 單一遊戲（啟動選項，進階）

不想修補 Steam.app 時，可在 Steam → 遊戲右鍵 → 內容 → 一般 → 啟動選項填入
（完整路徑、不能有空格；Steam for Mac 不支援 `VAR=值 %command%` 的寫法）：

```
/Users/<你>/.local/share/steaminputmac/launch.sh %command%
```

`launch.sh` 會補回 Steam 內嵌介面的 dylib（SIP 會清掉 Steam 傳進來的 `DYLD_INSERT_LIBRARIES`）。

## 非 Steam 遊戲：藍牙直連不是手柄

macOS 27.2 的 `AppleGameControllerPersonality.kext` 內建支援新版 Steam Controller，但只比對以下 PID：

| PID | 連線方式 | GameController 支援 |
| --- | --- | --- |
| `28de:1302` | USB 有線 | ✅ |
| `28de:1303` | 藍牙直連 | ❌（不在名單內） |
| `28de:1304` | Puck 接收器 (Proteus) | ✅ |
| `28de:1305` | Puck 接收器 (Nereid) | ✅ |

藍牙直連時系統只看到它的「鍵盤＋滑鼠」模式。系統檔受 SIP 保護無法修改；自己做虛擬手柄需要
Apple 限制級的 `com.apple.developer.hid.virtual.device` entitlement。
**不經過 Steam 的遊戲請改用 Puck 接收器或 USB 線。**（Steam 遊戲走 Steam Input，藍牙也可以。）

### gcprobe

監聽 Valve HID 裝置與 GameController 手柄的接上/拔除，藍牙直連時會提示。

```bash
make run        # 會順便顯示按鍵輸入
./build/gcprobe # 只看連線
```
