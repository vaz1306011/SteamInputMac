// Steam Input 把手柄按鍵對應成 F 鍵時，按鍵會先經過 WindowServer 的系統快速鍵：
// F11 預設是「顯示桌面」（Mission Control），被系統吃掉後遊戲收不到；使用者自訂在 F 鍵上的快速鍵也一樣。
// 藍牙 Steam 控制器的按鍵是從手柄自己的 HID 鍵盤介面送出，跟實體鍵盤一樣，攔 CGEventPost 沒用。
// → 在 Steam 用戶端裡裝主動式 event tap（HID 層，比系統快速鍵早），前景是 Steam 開的遊戲時，
//   把 F 鍵攔下來改用 CGEventPostToPid 直接送給遊戲，不經過系統快速鍵。
//   分不出按鍵來自手柄還是實體鍵盤，所以遊戲在前景時實體鍵盤的 F 鍵也一樣直接送給遊戲。
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

void fixLog(NSString *format, ...);

static BOOL isFunctionKey(int64_t code) {
    switch (code) {
        case 0x7A: case 0x78: case 0x63: case 0x76: case 0x60: case 0x61:   // F1–F6
        case 0x62: case 0x64: case 0x65: case 0x6D: case 0x67: case 0x6F:   // F7–F12
        case 0x69: case 0x6B: case 0x71: case 0x6A: case 0x40: case 0x4F:   // F13–F18
        case 0x50: case 0x5A:                                               // F19–F20
            return YES;
        default:
            return NO;
    }
}

NSString *processEnv(pid_t pid, const char *name);

/// 程序的環境變數裡有沒有 SteamGameId（Steam 開的遊戲都有，Wine 遊戲的視窗程序也有）。
BOOL processHasSteamGameId(pid_t pid) {
    return processEnv(pid, "SteamGameId").length > 0;
}

/// 前景是 Steam 開的遊戲就回傳它的 pid，否則 0。結果依 pid 快取（只在 tap 執行緒用）。
static pid_t frontmostGamePid(void) {
    static NSMutableDictionary<NSString *, NSNumber *> *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    pid_t pid = app ? app.processIdentifier : 0;
    if (pid <= 0 || pid == getpid()) return 0;
    // pid 會被重複使用，所以連啟動時間一起當 key
    NSString *key = [NSString stringWithFormat:@"%d@%f", pid, app.launchDate.timeIntervalSinceReferenceDate];
    NSNumber *isGame = cache[key];
    if (!isGame) {
        isGame = @(processHasSteamGameId(pid));
        cache[key] = isGame;
        fixLog(@"前景 pid %d（%@）%@", pid, app.localizedName, isGame.boolValue ? @"是 Steam 遊戲，F 鍵直接送給它" : @"不是 Steam 遊戲");
    }
    return isGame.boolValue ? pid : 0;
}

/// 按下時送給哪個 App，放開時送給同一個，避免中途切換 App 讓按鍵卡住。0：照原本方式送出
static pid_t keyDownTarget[128];
static CFMachPortRef fkeyTap;

static CGEventRef handleFKeyEvent(CGEventType type, CGEventRef event);

static CGEventRef fkeyTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info) {
    // tap 執行緒一直待在 CFRunLoopRun 裡，每次回呼自己開 pool，暫存物件才會釋放
    @autoreleasepool {
        return handleFKeyEvent(type, event);
    }
}

static CGEventRef handleFKeyEvent(CGEventType type, CGEventRef event) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        fixLog(@"F 鍵 event tap 被系統停用（%d），重新啟用", type);
        CGEventTapEnable(fkeyTap, true);
        return event;
    }
    if (type != kCGEventKeyDown && type != kCGEventKeyUp) return event;
    int64_t code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (!isFunctionKey(code)) return event;

    pid_t pid;
    if (type == kCGEventKeyDown && !CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) {
        pid = keyDownTarget[code] = frontmostGamePid();
    } else {
        pid = keyDownTarget[code];
        if (type == kCGEventKeyUp) keyDownTarget[code] = 0;
    }
    if (pid <= 0) return event;

    CGEventRef copy = CGEventCreateCopy(event);
    // 實體鍵盤的 F 鍵事件都帶 fn 旗標，照樣補上
    CGEventSetFlags(copy, CGEventGetFlags(copy) | kCGEventFlagMaskSecondaryFn);
    CGEventPostToPid(pid, copy);
    CFRelease(copy);
    if (type == kCGEventKeyDown) fixLog(@"F 鍵 0x%llx 直接送給 pid %d（避開系統快速鍵）", code, pid);
    return NULL;
}

static void runFKeyTap(void) {
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
    fkeyTap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, fkeyTapCallback, NULL);
    if (!fkeyTap) {
        fixLog(@"F 鍵 event tap 建立失敗（Steam 沒有「輔助使用」權限？），F 鍵照原本方式送出");
        return;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, fkeyTap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
    CFRelease(source);
    fixLog(@"F 鍵 event tap 已安裝");
    CFRunLoopRun();
}

__attribute__((constructor))
static void installFKeyFix(void) {
    if (strcmp(getprogname(), "steam_osx") != 0) return;
    // 等 dylib 初始化完、主程式跑起來後再開；tap 放在自己的執行緒，Steam 主執行緒忙時才不會拖慢全系統的按鍵
    dispatch_async(dispatch_get_main_queue(), ^{
        NSThread *thread = [[NSThread alloc] initWithBlock:^{ runFKeyTap(); }];
        thread.name = @"SteamInputMac F 鍵";
        thread.qualityOfService = NSQualityOfServiceUserInteractive;
        [thread start];
    });
}
