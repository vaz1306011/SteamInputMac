// SteamInputMac：注入遊戲的 dylib，讓遊戲讀得到 Steam Input 建立的虛擬 Xbox 360 手柄。
//
// Steam 在 macOS 上用虛擬 HID 裝置 GamePad-1（045e:028e，Transport=Virtual）輸出手柄訊號，
// 回報格式與 360Controller 驅動相同，但遊戲常常認不得它：
//
// 1. 名稱：Unity 用「Manufacturer Product」當搖桿名稱 → "Microsoft GamePad-1"，
//    InControl 等函式庫靠名稱比對設定檔，對不上就忽略。→ 把 Product 改報成 Xbox 360 有線手柄。
//    （Hollow Knight: Silksong 就是這種情況。）只改給原生呼叫者：Rewired 用 P/Invoke 自己讀 HID，
//    認得原本的名稱，改成 Xbox 360 反而不能操控（例：Cuphead）。
// 2. GameController：+[GCController supportsHIDDevice:] 對它回傳 YES，用這個 API 分流的函式庫會跳過它，
//    但 macOS 的 Xbox 360 personality 沒有 GCIOMatchVirtual，GameController 不會接手。→ 改回傳 NO。
//
// 設 STEAMINPUTMAC_TRACE=1 可把遊戲對 IOHID 的呼叫記到 ~/Library/Logs/SteamInputMac.log。
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#import <IOKit/hid/IOHIDLib.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <sys/time.h>
#import "rumble.h"
#import "guide_fix.h"

void installSpawnInjection(void);
void installActivateFix(void);
extern BOOL isSteamClient;  // 在 Steam 用戶端裡只負責把修正帶給遊戲，不改 HID

static BOOL (*originalSupportsHIDDevice)(id, SEL, IOHIDDeviceRef);
static FILE *logFile;

void fixLog(NSString *format, ...) {
    if (!logFile) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    // 時間戳：跟 Steam 自己的紀錄（~/Library/Application Support/Steam/logs）對時間用
    struct timeval now;
    gettimeofday(&now, NULL);
    struct tm local;
    localtime_r(&now.tv_sec, &local);
    char stamp[32];
    strftime(stamp, sizeof(stamp), "%Y-%m-%d %H:%M:%S", &local);
    fprintf(logFile, "%s.%03d [%s] %s\n", stamp, (int)(now.tv_usec / 1000), getprogname(), message.UTF8String);
    fflush(logFile);
}

static int intProperty(IOHIDDeviceRef device, CFStringRef key) {
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    int result = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        CFNumberGetValue(value, kCFNumberIntType, &result);
    }
    return result;
}

static BOOL checkSteamVirtualGamepad(IOHIDDeviceRef device) {
    CFTypeRef transport = IOHIDDeviceGetProperty(device, CFSTR(kIOHIDTransportKey));
    BOOL isVirtual = transport && CFGetTypeID(transport) == CFStringGetTypeID()
        && CFStringCompare(transport, CFSTR("Virtual"), 0) == kCFCompareEqualTo;
    return isVirtual
        && intProperty(device, CFSTR(kIOHIDVendorIDKey)) == 0x045E
        && intProperty(device, CFSTR(kIOHIDProductIDKey)) == 0x028E;
}

// 每次 SetReport／SetValue／GetProperty 都要判斷，快取結果省下 3 次屬性查詢。
// 快取會 retain 裝置，指標不會被其他裝置重用而誤判；手柄數量很少，留著不釋放。
static CFMutableDictionaryRef virtualGamepadCache;
static os_unfair_lock virtualGamepadLock = OS_UNFAIR_LOCK_INIT;

static BOOL isSteamVirtualGamepad(IOHIDDeviceRef device) {
    if (!device) return NO;
    os_unfair_lock_lock(&virtualGamepadLock);
    if (!virtualGamepadCache) {
        virtualGamepadCache = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, NULL);
    }
    const void *cached = NULL;
    BOOL hit = CFDictionaryGetValueIfPresent(virtualGamepadCache, device, &cached);
    os_unfair_lock_unlock(&virtualGamepadLock);
    if (hit) return cached != NULL;

    BOOL result = checkSteamVirtualGamepad(device);   // 不在鎖內查屬性，避免卡住其他執行緒
    os_unfair_lock_lock(&virtualGamepadLock);
    CFDictionarySetValue(virtualGamepadCache, device, result ? (const void *)1 : NULL);
    os_unfair_lock_unlock(&virtualGamepadLock);
    return result;
}

// 高頻路徑（遊戲可能每幀呼叫）上的訊息：沒開追蹤時同一種訊息只記第一次，避免每幀寫檔。
// key 用小整數的 NSNumber（tagged pointer，不配置記憶體）。
enum { kLogProduct = 1, kLogSetValue, kLogSetReport, kLogSetReportWithCallback };
static NSMutableSet<NSNumber *> *loggedOnce;
static os_unfair_lock loggedOnceLock = OS_UNFAIR_LOCK_INIT;

static BOOL firstTime(uint64_t kind, uint64_t detail) {
    NSNumber *key = @((kind << 48) | (detail & 0xFFFFFFFFFFFFULL));
    os_unfair_lock_lock(&loggedOnceLock);
    if (!loggedOnce) loggedOnce = [NSMutableSet set];
    BOOL first = ![loggedOnce containsObject:key];
    if (first) [loggedOnce addObject:key];
    os_unfair_lock_unlock(&loggedOnceLock);
    return first;
}

// MARK: - 追蹤遊戲對 IOHID 的呼叫（設 STEAMINPUTMAC_TRACE=1 開啟）

static BOOL traceEnabled;

static NSString *describeDevice(IOHIDDeviceRef device) {
    return [NSString stringWithFormat:@"%04x:%04x",
            intProperty(device, CFSTR(kIOHIDVendorIDKey)), intProperty(device, CFSTR(kIOHIDProductIDKey))];
}

// Unity 用「Manufacturer Product」當搖桿名稱，InControl 再用名稱比對設定檔。
// Steam 給的是 "Microsoft GamePad-1"，沒有任何設定檔認得；改報成 Xbox 360 有線手柄的名稱。
static CFStringRef const spoofedProductName = CFSTR("Xbox 360 Wired Controller");

// 虛擬手柄沒有輸出 report，很多函式庫看到 MaxOutputReportSize=0 就不送震動；
// 報成 360Controller 驅動的 8 bytes，讓遊戲照常送出，再由 SetReport 攔下來轉給手柄。
static CFNumberRef spoofedOutputSize(void) {
    static CFNumberRef value;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ int size = 8; value = CFNumberCreate(NULL, kCFNumberIntType, &size); });
    return value;
}

// 所有裝置的屬性查詢都會經過這裡：用常數比對，不配置任何物件
static BOOL keyIs(CFStringRef key, CFStringRef name) {
    return key && CFEqual(key, name);
}

// Rewired 是 managed 程式庫，經 Mono 的 P/Invoke 從 JIT 產生的程式碼直接呼叫 IOKit，
// 呼叫位置不屬於任何映像檔；Unity 等原生程式庫都在映像檔裡。
static BOOL isManagedCaller(const void *caller) {
    Dl_info info;
    return caller && dladdr(caller, &info) == 0;
}

static CFTypeRef fix_IOHIDDeviceGetProperty(IOHIDDeviceRef device, CFStringRef key) {
    // 名稱只改給原生呼叫者（Unity 的搖桿名稱，InControl 靠它比對設定檔）。
    // Rewired 自己用 P/Invoke 讀 HID，認得原本的 GamePad-1；改報成 Xbox 360 反而套上
    // 360 手柄的對應而不能操控（例：Cuphead），所以 managed 呼叫者照原樣回報。
    if (!isSteamClient && keyIs(key, CFSTR(kIOHIDProductKey)) && isSteamVirtualGamepad(device)
        && !isManagedCaller(__builtin_return_address(0))) {
        if (traceEnabled || firstTime(kLogProduct, 0)) fixLog(@"Product：Steam 虛擬手柄 → %@", spoofedProductName);
        return spoofedProductName;
    }
    if (!isSteamClient && keyIs(key, CFSTR(kIOHIDMaxOutputReportSizeKey)) && isSteamVirtualGamepad(device)) {
        return spoofedOutputSize();
    }
    CFTypeRef value = IOHIDDeviceGetProperty(device, key);
    if (traceEnabled) fixLog(@"GetProperty %@ %@ = %@", describeDevice(device), key, value);
    return value;
}

static CFArrayRef fix_IOHIDDeviceCopyMatchingElements(IOHIDDeviceRef device, CFDictionaryRef matching, IOOptionBits options) {
    if (traceEnabled) fixLog(@"CopyMatchingElements %@（遊戲接受了這個裝置）", describeDevice(device));
    return IOHIDDeviceCopyMatchingElements(device, matching, options);
}

static void fix_IOHIDManagerSetDeviceMatchingMultiple(IOHIDManagerRef manager, CFArrayRef multiple) {
    if (traceEnabled) fixLog(@"SetDeviceMatchingMultiple %@", multiple);
    IOHIDManagerSetDeviceMatchingMultiple(manager, multiple);
}

// 遊戲送給 Steam 虛擬手柄的輸出（震動等）：虛擬手柄沒有輸出 report，攔下來轉給手柄
static NSString *hexString(const uint8_t *bytes, CFIndex length) {
    NSMutableString *hex = [NSMutableString string];
    if (!bytes) return hex;
    for (CFIndex i = 0; i < length; i++) [hex appendFormat:@"%02x", bytes[i]];
    return hex;
}

/// 解析 Xbox 360（360Controller 驅動格式）的震動 report：00 08 00 左 右 00 00 00。
/// hidapi（SDL 內建）在 report ID 為 0 時會拿掉第一個 byte，送出 08 00 左 右 00 00 00。
/// SDL 2.0.x 在 macOS 給 360Controller 驅動用的短格式：00 04 左 右（例：Celeste）。
/// 是震動就轉給 Steam Controller 並回傳 YES；LED 指令（01 03 xx）等直接吞掉。
static BOOL forwardXbox360Rumble(IOHIDReportType type, const uint8_t *report, CFIndex length) {
    if (type != kIOHIDReportTypeOutput || !report) return NO;
    if (length >= 5 && report[0] == 0x00 && report[1] == 0x08) {
        steamRumbleSet(report[3] * 257, report[4] * 257, "HID");
        return YES;
    }
    if (length >= 4 && report[0] == 0x08 && report[1] == 0x00) {
        steamRumbleSet(report[2] * 257, report[3] * 257, "HID");
        return YES;
    }
    if (length == 4 && report[0] == 0x00 && report[1] == 0x04) {
        steamRumbleSet(report[2] * 257, report[3] * 257, "HID");
        return YES;
    }
    // 360Controller 的 LED 指令：虛擬手柄沒有燈，回報成功即可
    if (length == 3 && report[0] == 0x01 && report[1] == 0x03) return YES;
    return NO;
}

/// 未支援的格式：同樣 type、report ID、前兩個 byte 的只記第一次（開追蹤時上面已逐筆記錄）
static void logUnsupportedReport(uint64_t kind, IOHIDReportType type, CFIndex reportID,
                                 const uint8_t *report, CFIndex length) {
    if (traceEnabled) return;
    uint64_t detail = ((uint64_t)(type & 0xFF) << 24) | ((uint64_t)(reportID & 0xFF) << 16)
        | (report && length > 0 ? (uint64_t)report[0] << 8 : 0) | (report && length > 1 ? report[1] : 0);
    if (!firstTime(kind, detail)) return;
    fixLog(@"%s 虛擬手柄（未支援的格式，之後同類只記這次）type=%d id=%ld %@",
           kind == kLogSetReport ? "SetReport" : "SetReportWithCallback", type, (long)reportID, hexString(report, length));
}

static IOReturn fix_IOHIDDeviceSetReport(IOHIDDeviceRef device, IOHIDReportType type, CFIndex reportID,
                                         const uint8_t *report, CFIndex length) {
    if (isSteamClient) guideFixSawSetReport(device, type, report, length);
    if (!isSteamClient && isSteamVirtualGamepad(device)) {
        if (traceEnabled) fixLog(@"SetReport 虛擬手柄 type=%d id=%ld %@", type, (long)reportID, hexString(report, length));
        if (forwardXbox360Rumble(type, report, length)) return kIOReturnSuccess;
        logUnsupportedReport(kLogSetReport, type, reportID, report, length);
    }
    return IOHIDDeviceSetReport(device, type, reportID, report, length);
}

static IOReturn fix_IOHIDDeviceSetReportWithCallback(IOHIDDeviceRef device, IOHIDReportType type, CFIndex reportID,
                                                     const uint8_t *report, CFIndex length, CFTimeInterval timeout,
                                                     IOHIDReportCallback callback, void *context) {
    if (isSteamClient) guideFixSawSetReport(device, type, report, length);
    if (!isSteamClient && isSteamVirtualGamepad(device)) {
        if (traceEnabled) fixLog(@"SetReportWithCallback 虛擬手柄 type=%d id=%ld %@", type, (long)reportID, hexString(report, length));
        if (forwardXbox360Rumble(type, report, length)) {
            if (callback) callback(context, kIOReturnSuccess, device, type, (uint32_t)reportID, (uint8_t *)report, length);
            return kIOReturnSuccess;
        }
        logUnsupportedReport(kLogSetReportWithCallback, type, reportID, report, length);
    }
    return IOHIDDeviceSetReportWithCallback(device, type, reportID, report, length, timeout, callback, context);
}

static IOReturn fix_IOHIDDeviceSetValue(IOHIDDeviceRef device, IOHIDElementRef element, IOHIDValueRef value) {
    if (isSteamVirtualGamepad(device)) {
        uint32_t page = IOHIDElementGetUsagePage(element), usage = IOHIDElementGetUsage(element);
        if (traceEnabled || firstTime(kLogSetValue, ((uint64_t)page << 16) | (usage & 0xFFFF))) {
            fixLog(@"SetValue 虛擬手柄 usage=%x:%x value=%ld", page, usage, (long)IOHIDValueGetIntegerValue(value));
        }
    }
    return IOHIDDeviceSetValue(device, element, value);
}

// MARK: - 藏起 Steam 要遊戲忽略的實體手柄
//
// Steam 用 SDL_GAMECONTROLLER_IGNORE_DEVICES 告訴遊戲別讀實體手柄（改讀虛擬手柄）。
// 舊版 SDL（例：Celeste 的 2.0.x）在 JoystickDeviceWasAddedCallback 忽略裝置時會呼叫 FreeDevice，
// 但裝置還沒加進清單，FreeDevice 在清單裡找不到它就讀到 NULL 而崩潰——
// 只要虛擬手柄已在清單中、又接著看到藍牙 Xbox 手柄等被忽略的實體手柄就會發生。
// → 遊戲的 IOHIDManager 直接看不到這些手柄。（dylib 自己的震動輸出不經過 interpose，不受影響。）

static NSSet<NSNumber *> *steamIgnoredDevices;   // (vendor << 16) | product

static void loadSteamIgnoredDevices(void) {
    const char *ignored = getenv("SDL_GAMECONTROLLER_IGNORE_DEVICES");
    if (!ignored) return;
    NSMutableSet *set = [NSMutableSet set];
    for (NSString *entry in [@(ignored) componentsSeparatedByString:@","]) {
        NSArray<NSString *> *parts = [entry componentsSeparatedByString:@"/"];
        if (parts.count != 2) continue;
        unsigned vendor = 0, product = 0;
        if (![[NSScanner scannerWithString:parts[0]] scanHexInt:&vendor]
            || ![[NSScanner scannerWithString:parts[1]] scanHexInt:&product]) continue;
        [set addObject:@((vendor << 16) | product)];
    }
    steamIgnoredDevices = set;
}

static BOOL shouldHideFromGame(IOHIDDeviceRef device) {
    if (isSteamClient || steamIgnoredDevices.count == 0 || isSteamVirtualGamepad(device)) return NO;
    int key = (intProperty(device, CFSTR(kIOHIDVendorIDKey)) << 16) | intProperty(device, CFSTR(kIOHIDProductIDKey));
    return [steamIgnoredDevices containsObject:@(key)];
}

typedef struct { IOHIDDeviceCallback callback; void *context; } MatchingCallback;

static void filteredDeviceMatching(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    MatchingCallback *original = context;
    if (shouldHideFromGame(device)) {
        fixLog(@"藏起 Steam 要遊戲忽略的實體手柄 %@", describeDevice(device));
        return;
    }
    original->callback(original->context, result, sender, device);
}

static void fix_IOHIDManagerRegisterDeviceMatchingCallback(IOHIDManagerRef manager, IOHIDDeviceCallback callback, void *context) {
    if (!callback || isSteamClient) {
        IOHIDManagerRegisterDeviceMatchingCallback(manager, callback, context);
        return;
    }
    MatchingCallback *original = malloc(sizeof(MatchingCallback));   // 與 manager 同生命週期，不釋放
    *original = (MatchingCallback){ callback, context };
    IOHIDManagerRegisterDeviceMatchingCallback(manager, filteredDeviceMatching, original);
}

// MARK: - 追蹤遊戲怎麼讀輸入（只在追蹤模式記錄，同一裝置同一函式只記一次）

enum { kTraceOpen, kTraceInputReport, kTraceInputValue, kTraceGetValue, kTraceSchedule, kTraceKindCount };

// GetValue 等可能每幀對每個 element 呼叫：用不 retain 的 CFSet 存裝置指標，不配置物件
static CFMutableSetRef tracedDevices[kTraceKindCount];
static os_unfair_lock tracedDevicesLock = OS_UNFAIR_LOCK_INIT;

static BOOL traceOnce(int kind, IOHIDDeviceRef device) {
    if (!traceEnabled || isSteamClient || !device) return NO;
    os_unfair_lock_lock(&tracedDevicesLock);
    if (!tracedDevices[kind]) tracedDevices[kind] = CFSetCreateMutable(NULL, 0, NULL);
    BOOL first = !CFSetContainsValue(tracedDevices[kind], device);
    if (first) CFSetAddValue(tracedDevices[kind], device);
    os_unfair_lock_unlock(&tracedDevicesLock);
    return first;
}

static IOReturn fix_IOHIDDeviceOpen(IOHIDDeviceRef device, IOOptionBits options) {
    IOReturn result = IOHIDDeviceOpen(device, options);
    if (traceOnce(kTraceOpen, device)) fixLog(@"DeviceOpen %@ options=%u → 0x%x", describeDevice(device), options, result);
    return result;
}

typedef struct { IOHIDReportCallback callback; void *context; IOHIDDeviceRef device; } ReportCallback;

static void tracedInputReport(void *context, IOReturn result, void *sender, IOHIDReportType type,
                              uint32_t reportID, uint8_t *report, CFIndex length) {
    ReportCallback *original = context;
    static _Atomic int count;
    if (count < 20 && isSteamVirtualGamepad(original->device) && atomic_fetch_add(&count, 1) < 20) {
        fixLog(@"InputReport 虛擬手柄 id=%u len=%ld %@", reportID, (long)length, hexString(report, length));
    }
    original->callback(original->context, result, sender, type, reportID, report, length);
}

static void fix_IOHIDDeviceRegisterInputReportCallback(IOHIDDeviceRef device, uint8_t *report, CFIndex length,
                                                       IOHIDReportCallback callback, void *context) {
    if (isSteamClient) guideFixWrap(device, &callback, &context);   // Steam 用 hidapi 讀手柄，走這裡
    if (traceOnce(kTraceInputReport, device)) {
        fixLog(@"RegisterInputReportCallback %@ buffer=%ld", describeDevice(device), (long)length);
        if (callback && isSteamVirtualGamepad(device)) {
            ReportCallback *original = malloc(sizeof(ReportCallback));
            *original = (ReportCallback){ callback, context, device };
            IOHIDDeviceRegisterInputReportCallback(device, report, length, tracedInputReport, original);
            return;
        }
    }
    IOHIDDeviceRegisterInputReportCallback(device, report, length, callback, context);
}

static void fix_IOHIDDeviceRegisterInputValueCallback(IOHIDDeviceRef device, IOHIDValueCallback callback, void *context) {
    if (traceOnce(kTraceInputValue, device)) fixLog(@"RegisterInputValueCallback %@", describeDevice(device));
    IOHIDDeviceRegisterInputValueCallback(device, callback, context);
}

static IOReturn fix_IOHIDDeviceGetValue(IOHIDDeviceRef device, IOHIDElementRef element, IOHIDValueRef *value) {
    IOReturn result = IOHIDDeviceGetValue(device, element, value);
    if (traceOnce(kTraceGetValue, device)) fixLog(@"GetValue %@ → 0x%x", describeDevice(device), result);
    return result;
}

static void fix_IOHIDDeviceScheduleWithRunLoop(IOHIDDeviceRef device, CFRunLoopRef runLoop, CFStringRef mode) {
    if (traceOnce(kTraceSchedule, device)) {
        fixLog(@"ScheduleWithRunLoop %@ %@ main=%d", describeDevice(device), mode, runLoop == CFRunLoopGetMain());
    }
    IOHIDDeviceScheduleWithRunLoop(device, runLoop, mode);
}

static IOReturn fix_IOHIDManagerOpen(IOHIDManagerRef manager, IOOptionBits options) {
    IOReturn result = IOHIDManagerOpen(manager, options);
    if (traceEnabled && !isSteamClient) fixLog(@"ManagerOpen options=%u → 0x%x", options, result);
    return result;
}

static void fix_IOHIDManagerRegisterInputValueCallback(IOHIDManagerRef manager, IOHIDValueCallback callback, void *context) {
    if (traceEnabled && !isSteamClient) fixLog(@"ManagerRegisterInputValueCallback");
    IOHIDManagerRegisterInputValueCallback(manager, callback, context);
}

static void fix_IOHIDManagerRegisterInputReportCallback(IOHIDManagerRef manager, IOHIDReportCallback callback, void *context) {
    if (traceEnabled && !isSteamClient) fixLog(@"ManagerRegisterInputReportCallback");
    IOHIDManagerRegisterInputReportCallback(manager, callback, context);
}

static CFSetRef fix_IOHIDManagerCopyDevices(IOHIDManagerRef manager) {
    CFSetRef devices = IOHIDManagerCopyDevices(manager);
    if (traceEnabled && !isSteamClient) fixLog(@"ManagerCopyDevices → %ld 個", devices ? (long)CFSetGetCount(devices) : -1L);
    return devices;
}

typedef struct { const void *replacement; const void *original; } Interpose;
__attribute__((used, section("__DATA,__interpose")))
static const Interpose interposers[] = {
    { (const void *)fix_IOHIDManagerOpen, (const void *)IOHIDManagerOpen },
    { (const void *)fix_IOHIDManagerRegisterInputValueCallback, (const void *)IOHIDManagerRegisterInputValueCallback },
    { (const void *)fix_IOHIDManagerRegisterInputReportCallback, (const void *)IOHIDManagerRegisterInputReportCallback },
    { (const void *)fix_IOHIDManagerCopyDevices, (const void *)IOHIDManagerCopyDevices },
    { (const void *)fix_IOHIDDeviceOpen, (const void *)IOHIDDeviceOpen },
    { (const void *)fix_IOHIDDeviceRegisterInputReportCallback, (const void *)IOHIDDeviceRegisterInputReportCallback },
    { (const void *)fix_IOHIDDeviceRegisterInputValueCallback, (const void *)IOHIDDeviceRegisterInputValueCallback },
    { (const void *)fix_IOHIDDeviceGetValue, (const void *)IOHIDDeviceGetValue },
    { (const void *)fix_IOHIDDeviceScheduleWithRunLoop, (const void *)IOHIDDeviceScheduleWithRunLoop },
    { (const void *)fix_IOHIDDeviceGetProperty, (const void *)IOHIDDeviceGetProperty },
    { (const void *)fix_IOHIDDeviceCopyMatchingElements, (const void *)IOHIDDeviceCopyMatchingElements },
    { (const void *)fix_IOHIDManagerSetDeviceMatchingMultiple, (const void *)IOHIDManagerSetDeviceMatchingMultiple },
    { (const void *)fix_IOHIDDeviceSetReport, (const void *)IOHIDDeviceSetReport },
    { (const void *)fix_IOHIDDeviceSetReportWithCallback, (const void *)IOHIDDeviceSetReportWithCallback },
    { (const void *)fix_IOHIDDeviceSetValue, (const void *)IOHIDDeviceSetValue },
    { (const void *)fix_IOHIDManagerRegisterDeviceMatchingCallback, (const void *)IOHIDManagerRegisterDeviceMatchingCallback },
};

static BOOL hookedSupportsHIDDevice(id self, SEL _cmd, IOHIDDeviceRef device) {
    if (traceEnabled) fixLog(@"supportsHIDDevice %@", describeDevice(device));
    if (device && isSteamVirtualGamepad(device)) {
        fixLog(@"supportsHIDDevice: Steam 虛擬手柄 → NO（交給遊戲自己讀）");
        return NO;
    }
    return originalSupportsHIDDevice(self, _cmd, device);
}

// MARK: - SDL 的忽略清單
//
// Steam 會把 SDL_GAMECONTROLLER_IGNORE_DEVICES 設成實體手柄清單（讓遊戲只讀虛擬手柄），
// 裡面包含 045e:028e，而 Mac 上的虛擬手柄正好也是 045e:028e。
// 新版 SDL 會先認出 Steam 虛擬手柄再套用清單；SDL 2.0.14 等舊版只認 Linux/Windows 的 28de:11ff，
// 於是把虛擬手柄也忽略掉，遊戲完全讀不到手柄（例：Celeste）。
// → 沒有實體 045e:028e 時，把它從清單拿掉。

static BOOL hasPhysicalXbox360Controller(void) {
    NSDictionary *matching = @{ @kIOProviderClassKey: @kIOHIDDeviceKey,
                                @kIOHIDVendorIDKey: @0x045E, @kIOHIDProductIDKey: @0x028E };
    io_iterator_t iterator;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, (__bridge_retained CFDictionaryRef)matching, &iterator) != KERN_SUCCESS) {
        return NO;
    }
    BOOL found = NO;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        CFTypeRef transport = IORegistryEntryCreateCFProperty(service, CFSTR(kIOHIDTransportKey), kCFAllocatorDefault, 0);
        BOOL isVirtual = transport && CFGetTypeID(transport) == CFStringGetTypeID()
            && CFStringCompare(transport, CFSTR("Virtual"), 0) == kCFCompareEqualTo;
        if (transport) CFRelease(transport);
        IOObjectRelease(service);
        if (!isVirtual) found = YES;
    }
    IOObjectRelease(iterator);
    return found;
}

static void allowSteamVirtualGamepadInSDL(void) {
    const char *allow = getenv("SDL_GAMECONTROLLER_ALLOW_STEAM_VIRTUAL_GAMEPAD");
    const char *ignored = getenv("SDL_GAMECONTROLLER_IGNORE_DEVICES");
    if (!allow || strcmp(allow, "1") != 0 || !ignored) return;

    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    BOOL removed = NO;
    for (NSString *entry in [@(ignored) componentsSeparatedByString:@","]) {
        if ([entry caseInsensitiveCompare:@"0x045e/0x028e"] == NSOrderedSame) {
            removed = YES;
        } else {
            [kept addObject:entry];
        }
    }
    if (!removed) return;
    if (hasPhysicalXbox360Controller()) {
        fixLog(@"有實體 045e:028e 手柄，不更動 SDL 忽略清單");
        return;
    }
    setenv("SDL_GAMECONTROLLER_IGNORE_DEVICES", [kept componentsJoinedByString:@","].UTF8String, 1);
    fixLog(@"SDL 忽略清單：拿掉 045e:028e（Steam 虛擬手柄）");
}

__attribute__((constructor))
static void installHook(void) {
    NSString *logPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/SteamInputMac.log"];
    logFile = fopen(logPath.fileSystemRepresentation, "a");
    // 環境變數或開關檔案都能開追蹤（從 Steam 開的遊戲不方便設環境變數）
    NSString *traceFlag = [NSHomeDirectory() stringByAppendingPathComponent:@".local/share/steaminputmac/trace"];
    traceEnabled = getenv("STEAMINPUTMAC_TRACE") != NULL
        || [[NSFileManager defaultManager] fileExistsAtPath:traceFlag];
    installSpawnInjection();
    installActivateFix();
    if (isSteamClient) return;

    loadSteamIgnoredDevices();   // 要在拿掉 045e:028e 之前讀，虛擬手柄另外由 isSteamVirtualGamepad 排除
    allowSteamVirtualGamepadInSDL();

    // 遊戲的輸入外掛可能比我們晚載入 GameController，先主動載入以便 hook。
    dlopen("/System/Library/Frameworks/GameController.framework/GameController", RTLD_LAZY);
    Class gcController = NSClassFromString(@"GCController");
    Method method = gcController ? class_getClassMethod(gcController, @selector(supportsHIDDevice:)) : NULL;
    if (!method) {
        fixLog(@"找不到 +[GCController supportsHIDDevice:]，未安裝 hook");
        return;
    }
    originalSupportsHIDDevice = (BOOL (*)(id, SEL, IOHIDDeviceRef))method_setImplementation(method, (IMP)hookedSupportsHIDDevice);
    fixLog(@"hook 已安裝");
}
