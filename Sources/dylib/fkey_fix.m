// Steam Input 把手柄按鍵對應成鍵盤時，Steam 用戶端用 CGEventPost 送出按鍵事件。
// 這些事件會先經過 WindowServer 的系統快速鍵：F11 預設是「顯示桌面」（Mission Control），
// 被系統吃掉後遊戲收不到；使用者自訂在 F 鍵上的快速鍵也一樣。
// → 在 Steam 用戶端裡把 F 鍵改用 CGEventPostToPid 直接送給最前面的 App，不經過系統快速鍵。
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

void fixLog(NSString *format, ...);
extern BOOL isSteamClient;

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

/// 按下時送給哪個 App，放開時送給同一個，避免中途切換 App 讓按鍵卡住。
static pid_t keyDownTarget[128];

static pid_t frontmostPid(void) {
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    pid_t pid = app ? app.processIdentifier : 0;
    // Steam 自己在前面（例如 Big Picture）就照原本的方式送
    return pid == getpid() ? 0 : pid;
}

static void fix_CGEventPost(CGEventTapLocation tap, CGEventRef event) {
    if (isSteamClient && event) {
        CGEventType type = CGEventGetType(event);
        int64_t code = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if ((type == kCGEventKeyDown || type == kCGEventKeyUp) && isFunctionKey(code)) {
            pid_t pid;
            if (type == kCGEventKeyDown) {
                pid = frontmostPid();
                // -1：按下時照原本方式送出，放開也要走同一條路，否則系統那邊按鍵會卡住
                keyDownTarget[code] = pid > 0 ? pid : -1;
            } else {
                pid = keyDownTarget[code] ? keyDownTarget[code] : frontmostPid();
                keyDownTarget[code] = 0;
            }
            if (pid > 0) {
                // 實體鍵盤的 F 鍵事件都帶 fn 旗標，照樣補上
                CGEventSetFlags(event, CGEventGetFlags(event) | kCGEventFlagMaskSecondaryFn);
                CGEventPostToPid(pid, event);
                if (type == kCGEventKeyDown) fixLog(@"F 鍵 0x%llx 直接送給 pid %d（避開系統快速鍵）", code, pid);
                return;
            }
        }
    }
    CGEventPost(tap, event);
}

typedef struct { const void *replacement; const void *original; } Interpose;
__attribute__((used, section("__DATA,__interpose")))
static const Interpose fkeyInterposers[] = {
    { (const void *)fix_CGEventPost, (const void *)CGEventPost },
};
