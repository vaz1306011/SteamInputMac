// 輸入法停在中文（注音、拼音等）時，有些遊戲按鍵全部失效，連空白鍵都沒反應（例：NotProton 跑的千戀＊萬花）：
// 遊戲把按鍵交給輸入法（interpretKeyEvents），輸入法拿去組字，遊戲就收不到。Wine 遊戲的程序裡沒有這個 dylib，
// 所以在 Steam 用戶端裡處理：前景切到 Steam 開的遊戲時，輸入法不是英文類（ASCII）就切到英文，
// 離開遊戲時若輸入法還是我們切的那個，就切回原本的。玩的時候自己切回中文則不再干涉。
#import <Foundation/Foundation.h>
#import <Carbon/Carbon.h>

void fixLog(NSString *format, ...);
BOOL processHasSteamGameId(pid_t pid);
pid_t frontPid(void);

static TISInputSourceRef savedSource;   // 切到英文前的輸入法
static TISInputSourceRef forcedSource;  // 我們切過去的英文輸入法

static NSString *sourceId(TISInputSourceRef source) {
    return source ? (__bridge NSString *)TISGetInputSourceProperty(source, kTISPropertyInputSourceID) : nil;
}

static BOOL isASCIICapable(TISInputSourceRef source) {
    CFBooleanRef value = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable);
    return value && CFBooleanGetValue(value);
}

static void enterGame(pid_t pid) {
    TISInputSourceRef current = TISCopyCurrentKeyboardInputSource();
    if (!current) return;
    if (isASCIICapable(current)) { CFRelease(current); return; }
    TISInputSourceRef ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
    if (!ascii) { CFRelease(current); return; }
    OSStatus status = TISSelectInputSource(ascii);
    fixLog(@"前景 pid %d 是 Steam 遊戲，輸入法 %@ 切到 %@ → %d", pid, sourceId(current), sourceId(ascii), status);
    if (status != noErr) { CFRelease(current); CFRelease(ascii); return; }
    // 遊戲之間互切時保留最早的原輸入法
    if (savedSource) CFRelease(current); else savedSource = current;
    if (forcedSource) CFRelease(forcedSource);
    forcedSource = ascii;
}

static void leaveGame(void) {
    if (!savedSource) return;
    TISInputSourceRef current = TISCopyCurrentKeyboardInputSource();
    // 玩的時候自己換過輸入法就尊重使用者的選擇
    if (current && [sourceId(current) isEqualToString:sourceId(forcedSource)]) {
        OSStatus status = TISSelectInputSource(savedSource);
        fixLog(@"離開遊戲，輸入法切回 %@ → %d", sourceId(savedSource), status);
    }
    if (current) CFRelease(current);
    CFRelease(savedSource);
    CFRelease(forcedSource);
    savedSource = forcedSource = NULL;
}

static void checkFront(void) {
    static pid_t lastFront;
    pid_t front = frontPid();
    if (front <= 0 || front == lastFront) return;
    lastFront = front;
    // 只在前景換人時查一次，不必快取（pid 會被重複使用，快取久了會判斷錯）
    if (front != getpid() && processHasSteamGameId(front)) enterGame(front);
    else leaveGame();
}

__attribute__((constructor))
static void installIMEFix(void) {
    if (strcmp(getprogname(), "steam_osx") != 0) return;
    // NSWorkspace 的啟用通知在 Steam 裡收不到，改成輪詢前景程序；TIS 要在主執行緒呼叫
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 5, NSEC_PER_SEC / 20);
    dispatch_source_set_event_handler(timer, ^{ checkFront(); });
    dispatch_resume(timer);
}
