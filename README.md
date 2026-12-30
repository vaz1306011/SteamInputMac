# SteamInputMac

**English** | [繁體中文](README.zh-TW.md)

Makes the new Steam Controller work in Steam games on macOS.

## Installation

Download `SteamInputMac-<version>.dmg` from [Releases](../../releases), open it, and drag the installer into Applications.
The installer is not notarized by Apple, so the first time you open it, right-click it in Finder → Open.

> The installer's UI is in Traditional Chinese; button labels are given below as 中文 (English).

1. Install Steam, **open it once normally and sign in** (so Steam downloads its client), then quit Steam.
2. Open "SteamInputMac Installer.app", choose Steam, and press 安裝 (Install).
3. The first time, it will ask for permission: go to System Settings → Privacy & Security → App Management, allow the installer,
   reopen the installer and press 安裝 (Install) again.
4. Open Steam from its icon and play games as usual. If Steam is running, it is quit automatically before installing, updating or uninstalling; just reopen it afterwards.
5. When Steam asks for Input Monitoring and Accessibility permissions, allow both: without Input Monitoring, Steam can't see a controller connected directly over Bluetooth
   (and the logo button can't open Big Picture); without Accessibility, macOS won't let Steam create the virtual controller, so Big Picture works but games can't be controlled at all.
   Re-signing invalidates old grants (System Settings still shows them as on), so every install/update resets these two permissions and asks again.
   If you aren't prompted, go to System Settings → Privacy & Security → Input Monitoring / Accessibility, remove Steam, and reopen Steam.

The permissions section on the installer's 狀態 (Status) page shows whether the required permissions are granted; if not, 打開系統設定 (Open System Settings) jumps straight to the right pane.
"SteamInputMac 的權限" (SteamInputMac's permissions) covers App Management (so the installer can modify Steam.app) and Full Disk Access (so the installer can read the system permission database
to check Steam's permissions); "Steam 的權限" (Steam's permissions) covers Steam's Input Monitoring and Accessibility. 控制器權限 → 重設 (Controller permissions → Reset) clears these two grants for Steam
so macOS asks again. Progress is shown on the 紀錄 (Log) page.

- **安裝 / 更新 (Install / Update)**: when a Steam update or reinstall puts the original Steam.app back, 安裝 (Install) shows up again; press it to re-patch.
  The installer checks GitHub for the latest version every time it starts, and 檢查更新 (Check for updates) checks again.
  When GitHub has a newer version than the one bundled with the installer, 更新 (Update) is shown; it downloads the latest Release's DMG and installs the files from it,
  so you don't need to download the installer again (files are cached in `~/Library/Caches/SteamInputMac`). If GitHub can't be reached, the bundled version is used.
- **Updating the installer itself**: when GitHub has a newer version, it is downloaded automatically in the background and 重開並更新 (Relaunch to Update) appears once it is ready; press it to switch to the new version and reopen.
  更新 (Update) for the fix itself is hidden until then, and shows up after reopening if the installed fix is older.
  Releases are ad-hoc signed and every version has a different signature, so App Management and Full Disk Access must be allowed again after updating (the old grants are cleared automatically).
  It can't update itself when run from the DMG or from a folder it can't write to; move it to Applications first. Builds you compile yourself don't update themselves.
- **全部移除 (Remove all)** (at the bottom of the page): restores the original Steam.app (with Valve's signature) from the backup and removes everything that was installed.
  If another tool (e.g. NotProton) injected a dylib into Steam.app after installation, only the Valve launcher is swapped back and their changes are kept;
  the original backup stays at `~/.local/share/steaminputmac/Steam.app.orig` (`Steam.app.orig.<path hash>` for a Steam.app in another location)
  and is reused on the next install.

Building the installer yourself (requires Xcode):

```bash
make installer   # builds build/SteamInputMac Installer.app
make dmg         # packages build/SteamInputMac-<version>.dmg
make install     # command-line install (same as the installer's Install); quit Steam first if Steam.app needs re-signing
make uninstall   # command-line uninstall
make status
```

Releasing a new version: push a `v*` tag (e.g. `git tag v1.0.0 && git push origin v1.0.0`)
and GitHub Actions builds the DMG and creates the Release.

Log file: `~/Library/Logs/SteamInputMac.log`

## How it works

### Steam games can't be controlled

The Steam Controller always goes through Steam Input (it can't be disabled). On the Mac, Steam creates a virtual Xbox 360 controller
`GamePad-1` (045e:028e) in the same format as the 360Controller driver, but many games don't recognize it:

- Unity games name it "Microsoft GamePad-1"; InControl matches profiles by name and ignores it when nothing matches
  (e.g. Hollow Knight: Silksong).
- `GCController.supportsHIDDevice` says GameController owns it, but GameController doesn't pick up the virtual Xbox 360 controller.
- The `SDL_GAMECONTROLLER_IGNORE_DEVICES` Steam passes to games includes 045e:028e. Newer SDL recognizes the virtual controller first,
  but older versions such as SDL 2.0.14 don't and ignore the virtual controller too (e.g. Celeste, which used to need a newer libSDL2 swapped in by hand).
- The same older SDL versions have a bug when ignoring devices: once the virtual controller is added, seeing an ignored physical controller (e.g. a Bluetooth Xbox controller) crashes it.

`libSteamInputMac.dylib`, injected into the game, reports the virtual controller's name as "Xbox 360 Wired Controller" (only to native libraries such as Unity; Rewired reads HID itself via P/Invoke,
recognizes the original name, and breaks if it's changed, e.g. Cuphead),
makes `supportsHIDDevice` return NO for it, and removes 045e:028e from SDL's ignore list when there's no physical Xbox 360 controller;
physical controllers on the ignore list are simply hidden from the game's IOHIDManager. Neither the system nor the game files are modified.

### Rumble doesn't reach the controller

Steam's virtual controller has no output report (`MaxOutputReportSize = 0`), so the game's rumble can't reach the controller.
The dylib sends rumble directly to the Steam Controller (output report `0x80`, protocol based on SDL3's
`SDL_hidapi_steam_triton.c`, resent every 40ms) and to Bluetooth Xbox controllers (output report `0x03`, protocol based on SDL's
`SDL_hidapi_xboxone.c`, max duration 2.55 seconds, resent every second), and picks up the game's rumble from three places:

| Source | How | Applies to |
| --- | --- | --- |
| HID | The virtual controller reports an 8-byte output instead, and Xbox 360 rumble reports sent to it are intercepted (`00 08 00 left right …`, hidapi's `08 00 left right …`, SDL 2.0.x's `00 04 left right`) | Games that send rumble straight to HID, SDL games (e.g. Celeste) |
| Unity Input System | Intercepts the `'RMBL'` command in `NativeInputSystem::IOCTL` and sends it to the controller when the native layer doesn't support it | Games using Unity's new Input System (e.g. Silksong) |
| InControl legacy input | A Mono profiler replaces the empty `InputDevice.Vibrate` with a hook after JIT | Games using InControl + Unity's legacy joystick input |

`make build/rumbletest && ./build/rumbletest` rumbles the controller directly to confirm the protocol works.

### Buttons mapped to F keys do nothing

When Steam Input maps a button to the keyboard, the key event goes through system shortcuts first:
F11 defaults to "Show Desktop", so pressing it moves the screen away and the game never gets it; custom shortcuts on F keys behave the same.
A Bluetooth Steam Controller sends keys from its own HID keyboard interface, which looks just like a physical keyboard to the system, so hooking `CGEventPost` doesn't help.
The dylib installs an active event tap in the Steam client (at the HID level, before system shortcuts). When the frontmost app is a game launched by Steam
(it has `SteamGameId` in its environment, Wine games included), F1–F20 are captured and sent straight to the game with `CGEventPostToPid`,
with the fn flag added; key-ups go to the same app as the key-down, so keys don't get stuck.
It can't tell whether a key came from the controller or a physical keyboard, so while a game is frontmost, the physical keyboard's F keys also go straight to the game; other apps are unaffected.
Steam needs the Accessibility permission; without it the tap can't be created and F keys are sent as before.

### Game keys do nothing while a Chinese input method is active

Some games (e.g. Senren＊Banka running under NotProton) hand keys to the input method, so with a Chinese input method such as Zhuyin or Pinyin active, keys are consumed for composing text
and even Space does nothing until you switch to English. Wine games don't have the dylib in their process, so the Steam client handles this:
when a game launched by Steam (with `SteamGameId` in its environment) becomes frontmost and the input source isn't an English-like (ASCII) one, it switches to English;
when you leave the game, if the input source is still the one it switched to, it switches back. If you switch back to Chinese yourself inside the game, it stays out of the way (useful when you need to type Chinese in a game).

### The logo button sometimes needs two presses

On a quick tap of the logo button (e.g. right after releasing the D-pad), Steam often treats it as the start of a logo chord and doesn't open the UI
(`controller_ui.txt` logs "Guide button skipped due to chording"); stock Valve without injection does the same.
When the logo is pressed, Steam first switches to the chord configuration and only decides between a single press and a chord once it sees the release; releasing before the switch finishes gets it wrong.
Comparing the reports Steam receives, all other input is idle while the button is held; the only difference is how long it's held.
Before the Steam client receives a Steam Controller 2 report, if the logo was held too briefly with no other input before release,
the dylib makes Steam see the logo held a bit longer before releasing: 250ms in Big Picture and the Steam window, 320ms when a Steam game is frontmost
(in games Steam also has to load the game's own configuration). Steam's switch time varies, so this leaves some margin above the measured switch time. Double taps are each passed to Steam separately;
if the controller stops sending data while extended (disconnect, sleep), the release is sent automatically so the logo doesn't get stuck.
Any other input during the extension releases it immediately, so chords made by holding the logo work as usual.
The cost is that the UI appears slightly later on a quick tap. Create `~/.local/share/steaminputmac/disable-guide` and restart Steam to disable this.

### Launching a game or pressing "Resume" in Big Picture doesn't switch to the game

Steam brings the process it spawned to the front with `NSRunningApplication`. When a game goes through a compatibility layer such as NotProton (Wine),
that's a windowless `/bin/sh` or Wine background process, while the real game with a window (e.g. `sekiro.exe`) has detached as its own process, so nothing happens.
In that case the dylib in the Steam client looks for an app with a window and the same `SteamGameId` in its environment and brings that to the front instead.
Since macOS 14 activation is cooperative, and in Big Picture the frontmost process is Steam Helper, so `steam_osx`'s `activateWithOptions:` always fails;
it uses SkyLight's `_SLPSSetFrontProcessWithOptions` (the approach window switchers like AltTab use) to make the game frontmost directly.
The same applies when a game first launches: after Steam starts the game it keeps looking for that game's window, and when it appears, switches to it if Steam (including Steam Helper) is still frontmost;
if you've already switched to another app, it doesn't steal focus.
When you Cmd-Tab back to Steam, `steam_osx` is brought to the front, but the Big Picture window belongs to Steam Helper (which isn't in the Cmd-Tab list),
so the controller doesn't work until you click with the mouse; when `steam_osx` becomes frontmost, the dylib hands focus to the Steam Helper that owns the window.

### How it applies to every game automatically

Installation makes a full backup of Steam.app at `~/.local/share/steaminputmac/Steam.app.orig`,
replaces the main executable with a wrapper (the Valve launcher is renamed to `steam_osx.valve`), and re-signs it ad-hoc.

- The Valve launcher has hardened runtime, which strips `DYLD_*`; the wrapper instead `exec`s the Steam client, which doesn't have hardened runtime
  (`Steam.AppBundle/.../steam_osx`), with the dylib attached; no extra background process.
- Works alongside NotProton: the wrapper is a native executable (a shell script gets killed by the system once NotProton adds `DYLD_INSERT_LIBRARIES`,
  so Steam won't open), and it keeps any existing `DYLD_INSERT_LIBRARIES`.
  Since NotProton 1.2.9, inserts the Steam client brought along itself are stripped from processes Steam launches (matched by full path),
  so the path added for games is written as `<dir>/./libSteamInputMac.dylib` (the same file, spelled differently).
- Inside the Steam client the dylib only hands things off: it intercepts NSWorkspace game launches and adds the dylib to the game's
  `DYLD_INSERT_LIBRARIES` (alongside Steam's in-game overlay); it doesn't change Steam's own HID.
- If Steam is already running, or the client hasn't been downloaded yet, the wrapper hands off to the Valve launcher.
- Once the dylib is removed it's no longer injected, so games don't fail to launch because the dylib is missing.
- After Steam updates itself and restarts, it may come back in normal mode; quit Steam and open it from the icon again.
- Only works for games without hardened runtime (most Steam Mac games are ad-hoc signed).

### Single game (launch options, advanced)

If you'd rather not patch Steam.app, go to Steam → right-click the game → Properties → General → Launch Options and enter
(full path, no spaces; Steam for Mac doesn't support the `VAR=value %command%` form):

```
/Users/<you>/.local/share/steaminputmac/launch.sh %command%
```

`launch.sh` adds back the dylib for Steam's in-game overlay (SIP strips the `DYLD_INSERT_LIBRARIES` Steam passes in).

## Non-Steam games: direct Bluetooth isn't a controller

macOS 27.2's `AppleGameControllerPersonality.kext` has built-in support for the new Steam Controller, but only matches these PIDs:

| PID | Connection | GameController support |
| --- | --- | --- |
| `28de:1302` | USB | ✅ |
| `28de:1303` | Direct Bluetooth | ❌ (not on the list) |
| `28de:1304` | Puck receiver (Proteus) | ✅ |
| `28de:1305` | Puck receiver (Nereid) | ✅ |

Over direct Bluetooth the system only sees its "keyboard + mouse" mode. System files are protected by SIP and can't be modified; building a virtual controller yourself requires
Apple's restricted `com.apple.developer.hid.virtual.device` entitlement.
**For games that don't go through Steam, use the Puck receiver or a USB cable.** (Steam games go through Steam Input, so Bluetooth works too.)

### gcprobe

Watches Valve HID devices and GameController controllers connecting/disconnecting, and warns about direct Bluetooth connections.

```bash
make run        # also shows button input
./build/gcprobe # connections only
```
