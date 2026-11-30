// 快速點一下 logo（例如剛放開方向鍵就急著按）時，Steam 常把它當成 logo 組合鍵的開頭
// （controller_ui.txt 記「Guide button skipped due to chording」），不開介面，要再按一次。
// 從 Steam 收到的 report 看，按住期間其他按鍵、搖桿、觸碰都是靜止的，差別只在按住多久：
// Big Picture 裡被跳過的大多不到 120ms，成功的 120ms 以上。Steam 按下 logo 時要先切到組合鍵設定
// （每次載入 200ms 以上），還沒切完就放開會判斷錯。Valve 原版不注入也一樣，是 Steam 自己的問題。
// → 在 Steam 用戶端收到 Steam Controller 2 的 report 前，logo 按住不到 kMinHoldMs、期間也沒有其他輸入就放開時，
//   讓 Steam 看到的 logo 繼續按著到 kMinHoldMs 才放開。拉長期間一有其他輸入就立刻放開，不會變成組合鍵。
// 拉長的長度依前景而定，實測找出的最小值：Big Picture、Steam 視窗 kMinHoldMs（130ms 偶爾失敗、160ms 只有
// Steam 剛開的第一下失敗），前景是 Steam 遊戲 kMinHoldInGameMs（Steam 還要載入遊戲自己的設定：240ms 有四成失敗、280ms 全部成功）。
// Steam 切到組合鍵設定時會寫設定給手柄（feature report 01 87 03 2d …），比上限早看到就提早放開。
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
static const double kMinHoldMs = 160;          // Big Picture、Steam 視窗
static const double kMinHoldInGameMs = 280;    // 前景是 Steam 開的遊戲

static double nowMs(void) {
    static mach_timebase_info_data_t timebase;
    if (!timebase.denom) mach_timebase_info(&timebase);
    return (double)mach_absolute_time() * timebase.numer / timebase.denom / 1e6;
}

static int intProperty(IOHIDDeviceRef device, CFStringRef key);

static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static enum { kIdle, kHeld, kStretching } logoState;
static double pressedAt;
static double minHoldMs;          // 這次按下要拉長到多久（按下 logo 時依前景決定）
static uint32_t buttonsAtPress;   // 按下 logo 時其他按鍵的狀態
static BOOL otherInput;           // 按住 logo 期間有沒有其他輸入（有就是使用者的組合鍵，不拉長）
static BOOL steamSwitched;        // 按下 logo 後 Steam 已寫入組合鍵設定（切換完成）
static double heldMsAtRelease;    // 實際按住多久（紀錄用）

void guideFixSawSetReport(IOHIDDeviceRef device, IOHIDReportType type, const uint8_t *report, CFIndex length) {
    if (type != kIOHIDReportTypeFeature || !report || length < 4) return;
    if (report[0] != 0x01 || report[1] != 0x87 || report[2] != 0x03 || report[3] != 0x2D) return;
    if (intProperty(device, CFSTR(kIOHIDVendorIDKey)) != 0x28DE) return;
    os_unfair_lock_lock(&lock);
    if (logoState != kIdle) steamSwitched = YES;
    os_unfair_lock_unlock(&lock);
}

/// report 含 report ID（第一個 byte）；只處理狀態 report，就地改寫 logo 的 bit。
static void applyGuideFix(uint8_t *report, CFIndex length) {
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
    BOOL active = NO;
    for (int i = 0; i < 6; i++) if (axes[i] > kStickDeadzone || axes[i] < -kStickDeadzone) active = YES;

    BOOL emit = logoDown;
    double heldMs = 0, stretchedMs = 0;
    BOOL bySignal = NO;
    os_unfair_lock_lock(&lock);
    switch (logoState) {
    case kIdle:
        if (logoDown) {
            // 只在按下 logo 時查一次前景
            pid_t front = frontPid();
            BOOL inGame = front > 0 && front != getpid() && processHasSteamGameId(front);
            minHoldMs = inGame ? kMinHoldInGameMs : kMinHoldMs;
            logoState = kHeld;
            pressedAt = now;
            buttonsAtPress = others;
            otherInput = NO;
            steamSwitched = NO;
        }
        break;
    case kHeld:
        if (others != buttonsAtPress || active) otherInput = YES;
        if (logoDown) break;
        if (!otherInput && !steamSwitched && now - pressedAt < minHoldMs) {
            logoState = kStretching;
            emit = YES;
            heldMsAtRelease = now - pressedAt;
        } else {
            logoState = kIdle;
        }
        break;
    case kStretching:
        if (logoDown) { logoState = kHeld; break; }   // 拉長中又按下：當成繼續按著
        if (others != buttonsAtPress || active || steamSwitched || now - pressedAt >= minHoldMs) {
            logoState = kIdle;
            heldMs = heldMsAtRelease;
            stretchedMs = now - pressedAt;
            bySignal = steamSwitched;
        } else {
            emit = YES;
        }
        break;
    }
    os_unfair_lock_unlock(&lock);

    if (stretchedMs > 0) {
        fixLog(@"logo 鍵：只按住 %.0f ms，拉長到 %.0f ms 才放開（%@），免得 Steam 當成組合鍵",
               heldMs, stretchedMs, bySignal ? @"Steam 已切到組合鍵設定" : @"等到上限");
    }
    if (emit != logoDown) {
        buttons = emit ? buttons | kLogoMask : buttons & ~kLogoMask;
        memcpy(buttonsField, &buttons, 4);
    }
}

typedef struct { IOHIDReportCallback callback; void *context; } WrappedReport;

static void wrappedReport(void *context, IOReturn result, void *sender, IOHIDReportType type,
                          uint32_t reportID, uint8_t *report, CFIndex length) {
    WrappedReport *original = context;
    applyGuideFix(report, length);
    original->callback(original->context, result, sender, type, reportID, report, length);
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
    WrappedReport *original = malloc(sizeof(*original));   // 與裝置同生命週期，不釋放
    *original = (WrappedReport){ *callback, *context };
    *callback = wrappedReport;
    *context = original;
    fixLog(@"logo 鍵修正：已接上 Steam Controller 2（28de:%04x）的 input report", product);
}
