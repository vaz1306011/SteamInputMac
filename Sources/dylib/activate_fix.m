// Big Picture 按「繼續」時，Steam 用 NSRunningApplication 把遊戲叫到前景，
// 但它記住的是自己 spawn 出來的程序。經過 NotProton（Wine）等相容層時，那是沒有視窗的
// /bin/sh 或 Wine 的背景程序，真正有視窗的遊戲（例：sekiro.exe）已脫離成獨立程序，
// 結果按下去什麼都沒發生，只能自己切視窗。
// → 在 Steam 用戶端裡，要叫到前景的程序不是一般 App 時，改找環境變數 SteamGameId 相同、
//   有視窗的一般 App 叫到前景。
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>
#import <dlfcn.h>
#import <ApplicationServices/ApplicationServices.h>

void fixLog(NSString *format, ...);
extern BOOL isSteamClient;

/// 讀其他程序的環境變數（同一使用者才讀得到；/bin/sh 這類系統程式讀不到）。
NSString *processEnv(pid_t pid, const char *name) {
    int argmax = 0;
    size_t size = sizeof(argmax);
    int argmaxMib[2] = { CTL_KERN, KERN_ARGMAX };
    if (sysctl(argmaxMib, 2, &argmax, &size, NULL, 0) != 0 || argmax <= 0) return nil;
    char *buffer = malloc(argmax);
    size = argmax;
    int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    NSString *result = nil;
    if (sysctl(mib, 3, buffer, &size, NULL, 0) == 0 && size > sizeof(int)) {
        // 格式：argc、執行檔路徑、補齊用的 \0、argv、環境變數，各以 \0 結尾。
        // Wine 會改寫 argv 區塊（argc 對不上、中間留下空字串），所以不照 argc 跳，直接掃到結尾。
        char *p = buffer + sizeof(int), *end = buffer + size;
        p += strnlen(p, end - p);
        size_t len = strlen(name);
        for (; p < end; p += strnlen(p, end - p) + 1) {
            if (strncmp(p, name, len) == 0 && p[len] == '=') {
                result = [[NSString alloc] initWithBytes:p + len + 1 length:strnlen(p + len + 1, end - p - len - 1)
                                                encoding:NSUTF8StringEncoding];
                break;
            }
        }
    }
    free(buffer);
    return result;
}

/// pid 的直接子程序
static NSArray<NSNumber *> *childPids(pid_t parent) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0) return @[];
    size += size / 8;
    struct kinfo_proc *procs = malloc(size);
    NSMutableArray *result = [NSMutableArray array];
    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        for (size_t i = 0; i < size / sizeof(*procs); i++) {
            if (procs[i].kp_eproc.e_ppid == parent) [result addObject:@(procs[i].kp_proc.p_pid)];
        }
    }
    free(procs);
    return result;
}

/// 程序（讀不到就往子程序找）的 SteamGameId
static NSString *gameIdOf(pid_t pid, int depth) {
    NSString *gameId = processEnv(pid, "SteamGameId");
    if (gameId.length || depth >= 3) return gameId;
    for (NSNumber *child in childPids(pid)) {
        gameId = gameIdOf(child.intValue, depth + 1);
        if (gameId.length) return gameId;
    }
    return nil;
}

/// 同一個遊戲、有視窗的一般 App；找不到回傳 nil。
static NSRunningApplication *gameWindowApp(pid_t pid) {
    if (pid == getpid()) return nil;  // Steam 自己（往下找會找到遊戲）
    NSString *gameId = gameIdOf(pid, 0);
    if (!gameId.length) return nil;
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (app.processIdentifier == pid || app.processIdentifier == getpid() || app.terminated) continue;
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        if ([processEnv(app.processIdentifier, "SteamGameId") isEqualToString:gameId]) return app;
    }
    return nil;
}

static NSRunningApplication *(*originalAppWithPid)(id, SEL, pid_t);
static NSRunningApplication *hookedAppWithPid(id self, SEL _cmd, pid_t pid) {
    NSRunningApplication *app = originalAppWithPid(self, _cmd, pid);
    if (app || pid <= 0) return app;
    // 沒有對應的 App（例：/bin/sh），Steam 拿到 nil 就什麼也不做；有同遊戲的視窗就交給它。
    // Steam 會反覆查同一個 pid，找一次要掃整個程序表，結果暫存 1 秒
    static pid_t cachedPid;
    static NSRunningApplication *cachedGame;
    static CFAbsoluteTime cachedAt;
    NSRunningApplication *game;
    @synchronized (NSRunningApplication.class) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (cachedPid == pid && now - cachedAt < 1 && !cachedGame.terminated) {
            game = cachedGame;
        } else {
            game = gameWindowApp(pid);
            cachedPid = pid;
            cachedGame = game;
            cachedAt = now;
        }
    }
    // Steam 可能反覆查同一個 pid，只在第一次記錄
    static pid_t lastLogged;
    if (game && lastLogged != pid) {
        lastLogged = pid;
        fixLog(@"pid %d 不是 App，改用同遊戲的 pid %d（%@）", pid, game.processIdentifier, game.localizedName);
    }
    return game;
}

/// 要叫到前景的不是一般 App 時，換成同遊戲有視窗的 App。
static NSRunningApplication *activationTarget(NSRunningApplication *app) {
    if (app.activationPolicy == NSApplicationActivationPolicyRegular) return app;
    NSRunningApplication *game = gameWindowApp(app.processIdentifier);
    if (!game) return app;
    fixLog(@"pid %d 沒有視窗，改把同遊戲的 pid %d（%@）叫到前景", app.processIdentifier, game.processIdentifier, game.localizedName);
    return game;
}

/// macOS 14 起是協作式啟用：只有前景的 App 讓出，對方才會到前景。但 Big Picture 時在前景的是
/// Steam Helper（CEF），不是 steam_osx，steam_osx 的 activateWithOptions: 一律失敗（還會卡約 1 秒）。
/// → 改用 SkyLight 的 _SLPSSetFrontProcessWithOptions（AltTab 等切換工具用的方式）直接指定前景程序。
static BOOL setFrontProcess(pid_t pid) {
    static int (*setFront)(ProcessSerialNumber *, uint32_t, uint32_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (skyLight) setFront = dlsym(skyLight, "_SLPSSetFrontProcessWithOptions");
        if (!setFront) fixLog(@"找不到 _SLPSSetFrontProcessWithOptions");
    });
    ProcessSerialNumber psn = { 0, 0 };
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (!setFront || GetProcessForPID(pid, &psn) != noErr) return NO;
#pragma clang diagnostic pop
    return setFront(&psn, 0, 0x200 /* kCPSUserGenerated */) == 0;
}

/// 叫其他 App 到前景：成功回傳 YES，失敗時呼叫端改走原本的實作。
static BOOL bringToFront(NSRunningApplication *target, pid_t requested) {
    BOOL ok = setFrontProcess(target.processIdentifier);
    fixLog(@"叫 pid %d（%@，原本 %d）到前景 → %@", target.processIdentifier, target.localizedName, requested, ok ? @"成功" : @"失敗");
    return ok;
}

static BOOL (*originalActivate)(id, SEL, NSApplicationActivationOptions);
static BOOL hookedActivate(NSRunningApplication *self, SEL _cmd, NSApplicationActivationOptions options) {
    NSRunningApplication *target = activationTarget(self);
    if (target.processIdentifier != getpid() && bringToFront(target, self.processIdentifier)) return YES;
    return originalActivate(target, _cmd, options);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static BOOL (*originalActivateIgnoring)(id, SEL, BOOL);
static BOOL hookedActivateIgnoring(NSRunningApplication *self, SEL _cmd, BOOL ignoring) {
    NSRunningApplication *target = activationTarget(self);
    if (target.processIdentifier != getpid() && bringToFront(target, self.processIdentifier)) return YES;
    return originalActivateIgnoring(target, _cmd, ignoring);
}
#pragma clang diagnostic pop

/// Steam 自己（含畫 Big Picture 的 Steam Helper）在前景
static BOOL steamIsFrontmost(NSRunningApplication *front) {
    if (!front) return NO;
    if (front.processIdentifier == getpid()) return YES;
    // 原生遊戲也是 steam_osx 的子程序，不能用父程序判斷，只認 Steam 自己的 bundle（含 Steam Helper）
    return [front.bundleIdentifier hasPrefix:@"com.valvesoftware.steam"]
        || [front.localizedName isEqualToString:@"Steam Helper"];
}

// 遊戲剛開時：Wine 遊戲是從背景程序開出來的，macOS 14 起不准它自己搶前景，
// 由 Steam 用 setFrontProcess 交出前景。啟動後持續找同遊戲有視窗的 App，出現時 Steam 還在前景就把前景交給它。
pid_t frontPid(void);
static NSString *pendingGameId;
static NSDate *pendingDeadline;
static NSDate *pendingSince;  // 這次啟動的時間，比它早開的同遊戲程序（前一次還沒關完的）不算

static void pollGameWindow(void) {
    if (!pendingGameId) return;
    if ([NSDate.date compare:pendingDeadline] == NSOrderedDescending) {
        fixLog(@"遊戲 %@ 啟動後 2 分鐘內沒找到視窗，不再等", pendingGameId);
        pendingGameId = nil;
        return;
    }
    // NSWorkspace 的啟用通知在 Steam 裡收不到，frontmostApplication 可能是舊的，改問 GetFrontProcess
    pid_t frontPidNow = frontPid();
    NSRunningApplication *front = frontPidNow > 0 ? [NSRunningApplication runningApplicationWithProcessIdentifier:frontPidNow] : nil;
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (app.processIdentifier == getpid() || app.terminated) continue;
        if (app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
        if (app.launchDate && [app.launchDate compare:pendingSince] == NSOrderedAscending) continue;
        if (![processEnv(app.processIdentifier, "SteamGameId") isEqualToString:pendingGameId]) continue;
        pendingGameId = nil;
        if (frontPidNow == app.processIdentifier) return;  // 已經在前景
        if (!steamIsFrontmost(front)) {
            fixLog(@"遊戲視窗 pid %d 出現時前景是 %@，不搶", app.processIdentifier, front.localizedName);
            return;
        }
        fixLog(@"遊戲視窗 pid %d（%@）出現", app.processIdentifier, app.localizedName);
        bringToFront(app, app.processIdentifier);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ pollGameWindow(); });
}

void watchGameWindow(const char *gameId) {
    NSString *value = @(gameId);
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL polling = pendingGameId != nil;
        pendingGameId = value;
        pendingSince = [NSDate dateWithTimeIntervalSinceNow:-1];
        pendingDeadline = [NSDate dateWithTimeIntervalSinceNow:120];
        if (!polling) pollGameWindow();
    });
}

// Cmd-Tab 切回 Steam 時被叫到前景的是 steam_osx，但 Big Picture 的視窗屬於 Steam Helper（UIElement，
// 不在 Cmd-Tab 清單裡），手把輸入要等滑鼠點一下 Steam Helper 才會到。
// → steam_osx 變成前景時，若自己的 Steam Helper 子程序有顯示中的視窗，就把前景交給它。
static pid_t parentOf(pid_t pid) {
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    return sysctl(mib, 4, &info, &size, NULL, 0) == 0 && size ? info.kp_eproc.e_ppid : 0;
}

static pid_t helperWithWindow(void) {
    CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    pid_t result = 0;
    for (NSDictionary *window in (__bridge NSArray *)windows) {
        if ([window[(id)kCGWindowLayer] intValue] != 0) continue;
        pid_t owner = [window[(id)kCGWindowOwnerPID] intValue];
        // 原生遊戲也是 steam_osx 直接開的子程序，要用名稱認出 Steam Helper，否則按 logo 鍵叫出的介面會被切回遊戲
        if (![window[(id)kCGWindowOwnerName] isEqualToString:@"Steam Helper"]) continue;
        if (owner == getpid() || parentOf(owner) != getpid()) continue;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(id)kCGWindowBounds], &bounds)) continue;
        if (bounds.size.width < 200 || bounds.size.height < 200) continue;
        result = owner;
        break;
    }
    if (windows) CFRelease(windows);
    return result;
}

pid_t frontPid(void) {
    ProcessSerialNumber psn;
    pid_t pid = 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (GetFrontProcess(&psn) == noErr) GetProcessPID(&psn, &pid);
#pragma clang diagnostic pop
    return pid;
}

static void handOffToHelper(void) {
    pid_t helper = helperWithWindow();
    if (!helper) return;
    BOOL ok = setFrontProcess(helper);
    fixLog(@"Steam 被切到前景，交給有視窗的 Steam Helper pid %d → %@", helper, ok ? @"成功" : @"失敗");
}

void installActivateFix(void) {
    if (!isSteamClient) return;
    Class cls = NSRunningApplication.class;
    Method m = class_getClassMethod(cls, @selector(runningApplicationWithProcessIdentifier:));
    if (m) originalAppWithPid = (void *)method_setImplementation(m, (IMP)hookedAppWithPid);
    m = class_getInstanceMethod(cls, @selector(activateWithOptions:));
    if (m) originalActivate = (void *)method_setImplementation(m, (IMP)hookedActivate);
    m = class_getInstanceMethod(cls, NSSelectorFromString(@"activateIgnoringOtherApps:"));
    if (m) originalActivateIgnoring = (void *)method_setImplementation(m, (IMP)hookedActivateIgnoring);

    // NSWorkspace 的啟用通知在 Steam 裡收不到（dylib 載入時 NSApplication 還沒建立），改成輪詢前景程序
    static pid_t lastFront;
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC * 3 / 10, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(timer, ^{
        pid_t front = frontPid();
        if (front == getpid() && lastFront != getpid()) handOffToHelper();
        lastFront = front;
    });
    dispatch_resume(timer);
}
