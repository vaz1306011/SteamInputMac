// 快速點一下 logo（例如剛放開方向鍵就急著按）時，Steam 常把它當成 logo 組合鍵的開頭
// （controller_ui.txt 記「Guide button skipped due to chording」），不開介面，要再按一次。
// 從 Steam 收到的 report 看，按住期間其他按鍵、搖桿、觸碰都是靜止的，差別只在按住多久：
// Steam 按下 logo 時要先切到組合鍵設定（每次載入 200ms 以上），還沒切完就放開會判斷錯。
// Valve 原版不注入也一樣，是 Steam 自己的問題。
// → 在 Steam 用戶端收到 Steam Controller 2 的 report 前，logo 按住太短、期間也沒有其他輸入就放開時，
//   讓 Steam 看到的 logo 繼續按著再放開。拉長期間一有其他輸入就立刻放開，不會變成組合鍵。
// 拉長的長度依前景而定。Steam 切換組合鍵設定的時間會浮動，實測：Big Picture、Steam 視窗 160ms 約兩成失敗，
// 設定寫入約在按下後 210–240ms → kMinHoldMs；前景是 Steam 遊戲時 Steam 還要載入遊戲自己的設定，
// 240ms 有四成失敗、280ms 全部成功，但切換最慢看過 302ms → kMinHoldInGameMs。
// ~/.local/share/steaminputmac/disable-guide 存在時停用。
//
// report 格式參考 SDL3 src/joystick/hidapi/SDL_hidapi_steam_triton.c：0x42（有線）／0x45（BLE）／0x47
// 之後接 { u8 seq; u32 buttons; s16 LT, RT, LX, LY, RX, RY; … }，logo 是 buttons 的 0x00010000。
#import <Foundation/Foundation.h>
#import <IOKit/hid/IOHIDLib.h>
#import <mach/mach_time.h>
#import <os/lock.h>
#import "guide_fix.h"

void fixLog(NSString *format, ...);
BOOL processHasSteamGameId(pid_t pid);
pid_t frontPid(void);

static const uint32_t kLogoMask = 0x00010000;
// 觸碰感應（搖桿、觸控板、握把被手指碰到）不算輸入：按 logo 時手指常常碰著
static const uint32_t kTouchMask = 0x00100000 | 0x00200000 | 0x01000000 | 0x02000000 | 0x10000000 | 0x20000000;
static const int kStickDeadzone = 4000;     // 靜止時雜訊約 ±1000，彈回中心的過衝約 2500
static const double kMinHoldMs = 250;          // Big Picture、Steam 視窗
static const double kMinHoldInGameMs = 320;    // 前景是 Steam 開的遊戲
static const double kStallMs = 100;            // 拉長到期後這麼久都沒有新 report，就自己補送放開
enum { kMaxReport = 64 };

static double nowMs(void) {
    static mach_timebase_info_data_t timebase;
    if (!timebase.denom) mach_timebase_info(&timebase);
    return (double)mach_absolute_time() * timebase.numer / timebase.denom / 1e6;
}

/// 每支手柄一份。report callback 與補送計時器都在 hidapi 讀取執行緒的 run loop 上，
/// 其餘欄位只有那條執行緒讀寫；callback、context 會在重新註冊時被換掉，用鎖保護。
typedef struct {
    os_unfair_lock lock;
    IOHIDReportCallback callback;
    void *context;
    enum { kIdle, kHeld, kStretching } state;
    BOOL lastLogoDown;          // 上一個 report 實際的 logo
    double pressedAt;
    double minHoldMs;           // 這次按下要拉長到多久（按下 logo 時依前景決定）
    uint32_t buttonsAtPress;    // 按下 logo 時其他按鍵的狀態
    BOOL otherInput;            // 按住 logo 期間有沒有其他輸入（有就是使用者的組合鍵，不拉長）
    double heldMs;              // 實際按住多久（紀錄用）
    // 拉長中手柄不再送 report（斷線、休眠）時，用最後一個 report 補送放開，免得 Steam 一直以為 logo 按著
    uint8_t lastReport[kMaxReport];
    CFIndex lastLength;
    void *lastSender;
    IOHIDReportType lastType;
    uint32_t lastReportID;
    double lastReportAt;
    CFRunLoopTimerRef stallTimer;
    CFRunLoopRef stallRunLoop;  // 計時器所在的 run loop（Steam 重開裝置換了讀取執行緒就重建）
} GuideState;

static void callSteam(GuideState *st, IOReturn result, void *sender, IOHIDReportType type,
                      uint32_t reportID, uint8_t *report, CFIndex length) {
    os_unfair_lock_lock(&st->lock);
    IOHIDReportCallback callback = st->callback;
    void *context = st->context;
    os_unfair_lock_unlock(&st->lock);
    if (callback) callback(context, result, sender, type, reportID, report, length);
}

static void logStretch(double heldMs, double stretchedMs, NSString *how) {
    fixLog(@"logo 鍵：只按住 %.0f ms，拉長到 %.0f ms 才放開（%@），免得 Steam 當成組合鍵", heldMs, stretchedMs, how);
}

static void stallTimerFired(CFRunLoopTimerRef timer, void *info);

/// report 含 report ID（第一個 byte）；只處理狀態 report，就地改寫 logo 的 bit。
static void applyGuideFix(GuideState *st, uint8_t *report, CFIndex length) {
    if (!report || length < 1 + 1 + 4 + 12) return;
    uint8_t id = report[0];
    if (id != 0x42 && id != 0x45 && id != 0x47) return;
    uint8_t *buttonsField = report + 2;
    uint32_t buttons;
    int16_t axes[6];
    memcpy(&buttons, buttonsField, 4);
    memcpy(axes, report + 6, 12);

    double now = nowMs();
    uint32_t others = buttons & ~(kLogoMask | kTouchMask);
    BOOL logoDown = (buttons & kLogoMask) != 0;
    BOOL pressed = logoDown && !st->lastLogoDown;
    st->lastLogoDown = logoDown;
    BOOL active = NO;
    for (int i = 0; i < 6; i++) if (axes[i] > kStickDeadzone || axes[i] < -kStickDeadzone) active = YES;

    BOOL emit = logoDown;
    double stretchedMs = 0;
    NSString *how = nil;
    switch (st->state) {
    case kIdle:
        if (pressed) {
            // 只在按下 logo 時查一次前景
            pid_t front = frontPid();
            BOOL inGame = front > 0 && front != getpid() && processHasSteamGameId(front);
            st->state = kHeld;
            st->minHoldMs = inGame ? kMinHoldInGameMs : kMinHoldMs;
            st->pressedAt = now;
            st->buttonsAtPress = others;
            st->otherInput = NO;
        }
        break;
    case kHeld:
        if (others != st->buttonsAtPress || active) st->otherInput = YES;
        if (logoDown) break;
        if (!st->otherInput && now - st->pressedAt < st->minHoldMs) {
            st->state = kStretching;
            st->heldMs = now - st->pressedAt;
            emit = YES;
            // 到期後若一直沒有新 report，由計時器補送放開（計時器建在這條執行緒目前的 run loop mode 上）
            CFRunLoopRef runLoop = CFRunLoopGetCurrent();
            if (st->stallTimer && st->stallRunLoop != runLoop) {
                CFRunLoopTimerInvalidate(st->stallTimer);
                CFRelease(st->stallTimer);
                st->stallTimer = NULL;
            }
            if (!st->stallTimer) {
                CFRunLoopTimerContext timerContext = { 0, st, NULL, NULL, NULL };
                st->stallTimer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 1e9, 1e9, 0, 0,
                                                      stallTimerFired, &timerContext);
                st->stallRunLoop = runLoop;
                CFStringRef mode = CFRunLoopCopyCurrentMode(runLoop);
                CFRunLoopAddTimer(runLoop, st->stallTimer, mode ?: kCFRunLoopDefaultMode);
                if (mode) CFRelease(mode);
            }
            CFRunLoopTimerSetNextFireDate(st->stallTimer,
                CFAbsoluteTimeGetCurrent() + (st->minHoldMs - st->heldMs + kStallMs) / 1000);
        } else {
            st->state = kIdle;
        }
        break;
    case kStretching:
        if (pressed) {
            // 拉長中又按下（連點兩下）：這個 report 先讓 Steam 看到放開，下一個 report 再當成新的按下
            st->state = kIdle;
            st->lastLogoDown = NO;
            emit = NO;
            stretchedMs = now - st->pressedAt;
            how = @"又按了一次";
        } else if (others != st->buttonsAtPress || active) {
            st->state = kIdle;
            stretchedMs = now - st->pressedAt;
            how = @"有其他輸入";
        } else if (now - st->pressedAt >= st->minHoldMs) {
            st->state = kIdle;
            stretchedMs = now - st->pressedAt;
            how = @"到時間";
        } else {
            emit = YES;
        }
        break;
    }

    if (how) logStretch(st->heldMs, stretchedMs, how);
    if (emit != logoDown) {
        buttons = emit ? buttons | kLogoMask : buttons & ~kLogoMask;
        memcpy(buttonsField, &buttons, 4);
    }
}

static void wrappedReport(void *context, IOReturn result, void *sender, IOHIDReportType type,
                          uint32_t reportID, uint8_t *report, CFIndex length) {
    GuideState *st = context;
    applyGuideFix(st, report, length);
    // 記下交給 Steam 的最後一個狀態 report（含改寫），補送放開時用；電池等其他 report 的格式不同，不記
    if (report && length >= 1 + 1 + 4 && length <= kMaxReport
        && (report[0] == 0x42 || report[0] == 0x45 || report[0] == 0x47)) {
        memcpy(st->lastReport, report, length);
        st->lastLength = length;
        st->lastSender = sender;
        st->lastType = type;
        st->lastReportID = reportID;
        st->lastReportAt = nowMs();
    }
    callSteam(st, result, sender, type, reportID, report, length);
}

/// 拉長到期後手柄都沒再送 report：用最後一個 report 去掉 logo 補送一次
static void stallTimerFired(CFRunLoopTimerRef timer, void *info) {
    GuideState *st = info;
    if (st->state != kStretching || nowMs() - st->lastReportAt < kStallMs || st->lastLength < 1 + 1 + 4) return;
    st->state = kIdle;
    uint8_t report[kMaxReport];
    memcpy(report, st->lastReport, st->lastLength);
    uint32_t buttons;
    memcpy(&buttons, report + 2, 4);
    buttons &= ~kLogoMask;
    memcpy(report + 2, &buttons, 4);
    logStretch(st->heldMs, nowMs() - st->pressedAt, @"手柄沒再送資料，補送放開");
    callSteam(st, kIOReturnSuccess, st->lastSender, st->lastType, st->lastReportID, report, st->lastLength);
}

static int intProperty(IOHIDDeviceRef device, CFStringRef key) {
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    int result = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) CFNumberGetValue(value, kCFNumberIntType, &result);
    return result;
}

static BOOL guideFixDisabled(void) {
    static BOOL disabled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "%s/.local/share/steaminputmac/disable-guide", getenv("HOME") ?: "");
        disabled = access(path, F_OK) == 0;
        if (disabled) fixLog(@"logo 鍵修正已停用（disable-guide 存在）");
    });
    return disabled;
}

void guideFixWrap(IOHIDDeviceRef device, IOHIDReportCallback *callback, void **context) {
    if (!device || !*callback || intProperty(device, CFSTR(kIOHIDVendorIDKey)) != 0x28DE) return;
    int product = intProperty(device, CFSTR(kIOHIDProductIDKey));
    if (product < 0x1302 || product > 0x1305 || guideFixDisabled()) return;   // Steam Controller 2

    // 每個裝置只配置一次，重新註冊時沿用（只換 Steam 的 callback）。字典 retain 裝置，指標不會被別的裝置重用
    static CFMutableDictionaryRef states;
    static os_unfair_lock statesLock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&statesLock);
    if (!states) states = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, NULL);
    GuideState *st = (GuideState *)CFDictionaryGetValue(states, device);
    BOOL created = st == NULL;
    if (created) {
        st = calloc(1, sizeof(*st));
        st->lock = OS_UNFAIR_LOCK_INIT;
        CFDictionarySetValue(states, device, st);
    }
    os_unfair_lock_unlock(&statesLock);

    os_unfair_lock_lock(&st->lock);
    st->callback = *callback;
    st->context = *context;
    os_unfair_lock_unlock(&st->lock);

    *callback = wrappedReport;
    *context = st;
    if (created) fixLog(@"logo 鍵修正：已接上 Steam Controller 2（28de:%04x）的 input report", product);
}
