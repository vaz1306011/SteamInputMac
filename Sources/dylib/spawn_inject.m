// 在 Steam 用戶端（steam_osx）裡攔截啟動遊戲的呼叫，自動把 SteamInputMac 加進遊戲的
// DYLD_INSERT_LIBRARIES（與 Steam 自己的內嵌介面 gameoverlayrenderer.dylib 並存）。
// 這樣所有 Steam 遊戲都不用個別設啟動選項。
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <spawn.h>
#import <unistd.h>

void fixLog(NSString *format, ...);
void watchGameWindow(const char *gameId);

static const char *const kInsertKey = "DYLD_INSERT_LIBRARIES=";
static char fixDylibPath[PATH_MAX];
/// 加給遊戲的路徑：同一個檔案，但寫成 <目錄>/./<檔名>。NotProton 會從子程序剝掉 steam_osx 自己帶的
/// insert（比對完整路徑字串），換個寫法才不會被一起剝掉。
static char gameDylibPath[PATH_MAX];
extern BOOL isSteamClient;

static BOOL envHas(char *const envp[], const char *prefix) {
    for (size_t i = 0; envp && envp[i]; i++) {
        if (strncmp(envp[i], prefix, strlen(prefix)) == 0) return YES;
    }
    return NO;
}

/// 判斷這次 spawn 是不是 Steam 在啟動遊戲：Steam 會帶 SteamGameId / SteamAppId，
/// 或在 DYLD_INSERT_LIBRARIES 放內嵌介面。
static BOOL isGameLaunch(char *const envp[]) {
    if (envHas(envp, "SteamGameId=") || envHas(envp, "SteamAppId=")) return YES;
    for (size_t i = 0; envp && envp[i]; i++) {
        if (strncmp(envp[i], kInsertKey, strlen(kInsertKey)) == 0
            && strstr(envp[i], "gameoverlayrenderer")) return YES;
    }
    return NO;
}

/// list（: 分隔）裡是否有完全等於 lib 的項目；不能用子字串比對，否則路徑互相包含時會誤判。
static BOOL listHas(const char *list, const char *lib) {
    size_t len = strlen(lib);
    for (const char *p = list; p; p = strchr(p, ':') ? strchr(p, ':') + 1 : NULL) {
        if (strncmp(p, lib, len) == 0 && (p[len] == ':' || p[len] == '\0')) return YES;
    }
    return NO;
}

static BOOL hasSystemPrefix(const char *path) {
    static const char *const prefixes[] = { "/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/System/" };
    for (size_t i = 0; i < sizeof(prefixes) / sizeof(*prefixes); i++) {
        if (strncmp(path, prefixes[i], strlen(prefixes[i])) == 0) return YES;
    }
    return NO;
}

/// 系統程式（/bin/sh 等）帶著 DYLD_INSERT_LIBRARIES 啟動會被以 Launch Constraint Violation 砍掉。
/// posix_spawnp 給的可能只是檔名（例如 "sh"），照 PATH 找出實際會執行的檔案再判斷。
static BOOL isSystemBinary(const char *path) {
    if (!path || !*path) return NO;
    if (strchr(path, '/')) return hasSystemPrefix(path);
    const char *search = getenv("PATH");
    char *dirs = strdup(search && *search ? search : "/usr/bin:/bin:/usr/sbin:/sbin"), *rest = dirs, *dir;
    BOOL result = NO;
    while ((dir = strsep(&rest, ":"))) {
        char full[PATH_MAX];
        snprintf(full, sizeof(full), "%s/%s", *dir ? dir : ".", path);
        if (access(full, X_OK) == 0) { result = hasSystemPrefix(full); break; }
    }
    free(dirs);
    return result;
}

/// dylib 還在才注入：解除安裝後若 Steam 仍在修正模式執行，DYLD_INSERT_LIBRARIES 指向不存在的檔案會讓遊戲無法啟動。
static BOOL fixAvailable(void) {
    return fixDylibPath[0] && access(fixDylibPath, R_OK) == 0;
}

/// 從自己的 DYLD_INSERT_LIBRARIES 拿掉 SteamInputMac，保留其他人的（例如 NotProton）。
static void removeFixFromEnv(void) {
    const char *value = getenv("DYLD_INSERT_LIBRARIES");
    if (!value) return;
    NSMutableArray *libs = [[@(value) componentsSeparatedByString:@":"] mutableCopy];
    [libs removeObject:@(fixDylibPath)];
    if (libs.count) setenv("DYLD_INSERT_LIBRARIES", [libs componentsJoinedByString:@":"].UTF8String, 1);
    else unsetenv("DYLD_INSERT_LIBRARIES");
}

/// 回傳拿掉 DYLD_INSERT_LIBRARIES 的新 envp（呼叫端負責 free），沒有這個變數時回傳 NULL。
static char **envWithoutInserts(char *const envp[]) {
    if (!envHas(envp, kInsertKey)) return NULL;
    size_t count = 0;
    while (envp[count]) count++;
    char **result = calloc(count + 1, sizeof(char *));
    for (size_t i = 0, j = 0; i < count; i++) {
        if (strncmp(envp[i], kInsertKey, strlen(kInsertKey)) != 0) result[j++] = strdup(envp[i]);
    }
    return result;
}

/// 遊戲的 DYLD_INSERT_LIBRARIES 清單（: 分隔）換成帶 gameDylibPath 的版本：已有就不動，
/// 有原本寫法的路徑（NotProton 會剝掉）就換成 gameDylibPath，都沒有就加在最後。
static NSString *gameInsertList(NSString *existing) {
    NSString *fix = @(gameDylibPath);
    if (!existing.length) return fix;
    NSMutableArray *libs = [[existing componentsSeparatedByString:@":"] mutableCopy];
    if ([libs containsObject:fix]) return existing;
    NSUInteger plain = [libs indexOfObject:@(fixDylibPath)];
    if (plain != NSNotFound) libs[plain] = fix;
    else [libs addObject:fix];
    return [libs componentsJoinedByString:@":"];
}

/// 回傳加上 SteamInputMac 的新 envp（呼叫端負責 free），不需要時回傳 NULL。
/// Steam 用戶端啟動系統程式時則拿掉 DYLD_INSERT_LIBRARIES（可能還留著其他工具的 dylib，例如 NotProton）。
static char **envWithFix(const char *path, char *const envp[]) {
    if (!envp) return NULL;
    if (!isGameLaunch(envp)) return isSteamClient && isSystemBinary(path) ? envWithoutInserts(envp) : NULL;
    if (isSteamClient) {
        for (size_t i = 0; envp[i]; i++) {
            if (strncmp(envp[i], "SteamGameId=", 12) == 0) { watchGameWindow(envp[i] + 12); break; }
        }
    }
    if (!fixAvailable()) return NULL;

    size_t count = 0;
    while (envp[count]) count++;
    char **result = calloc(count + 2, sizeof(char *));
    BOOL found = NO;
    for (size_t i = 0; i < count; i++) {
        if (strncmp(envp[i], kInsertKey, strlen(kInsertKey)) == 0) {
            found = YES;
            NSString *libs = gameInsertList(@(envp[i] + strlen(kInsertKey)));
            asprintf(&result[i], "%s%s", kInsertKey, libs.UTF8String);
        } else {
            result[i] = strdup(envp[i]);
        }
    }
    if (!found) asprintf(&result[count], "%s%s", kInsertKey, gameDylibPath);
    fixLog(@"Steam 啟動遊戲：%s，已加入 SteamInputMac", path);
    return result;
}

static void freeEnv(char **env) {
    if (!env) return;
    for (size_t i = 0; env[i]; i++) free(env[i]);
    free(env);
}

static int fix_posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                           const posix_spawnattr_t *attr, char *const argv[], char *const envp[]) {
    char **env = envWithFix(path, envp);
    int result = posix_spawn(pid, path, actions, attr, argv, env ? env : envp);
    freeEnv(env);
    return result;
}

static int fix_posix_spawnp(pid_t *pid, const char *file, const posix_spawn_file_actions_t *actions,
                            const posix_spawnattr_t *attr, char *const argv[], char *const envp[]) {
    char **env = envWithFix(file, envp);
    int result = posix_spawnp(pid, file, actions, attr, argv, env ? env : envp);
    freeEnv(env);
    return result;
}

static int fix_execve(const char *path, char *const argv[], char *const envp[]) {
    char **env = envWithFix(path, envp);
    int result = execve(path, argv, env ? env : envp);
    freeEnv(env);  // 只有 execve 失敗才會走到這裡
    return result;
}

typedef struct { const void *replacement; const void *original; } Interpose;
__attribute__((used, section("__DATA,__interpose")))
static const Interpose spawnInterposers[] = {
    { (const void *)fix_posix_spawn, (const void *)posix_spawn },
    { (const void *)fix_posix_spawnp, (const void *)posix_spawnp },
    { (const void *)fix_execve, (const void *)execve },
};

// Steam 開 .app 遊戲是透過 NSWorkspace（LaunchServices），環境變數放在 configuration 裡。

/// 遊戲的環境變數補上 SteamInputMac；不是遊戲就回傳 nil。
static NSDictionary *gameEnvWithFix(NSDictionary *env, NSURL *url) {
    if (!(env[@"SteamGameId"] || env[@"SteamAppId"]) || !fixAvailable()) return nil;
    NSString *existing = env[@"DYLD_INSERT_LIBRARIES"];
    NSString *libs = gameInsertList(existing);
    if ([libs isEqualToString:existing]) return nil;
    NSMutableDictionary *newEnv = [env mutableCopy];
    newEnv[@"DYLD_INSERT_LIBRARIES"] = libs;
    fixLog(@"Steam 啟動遊戲：%@，已加入 SteamInputMac", url.path);
    return newEnv;
}

// 舊 API：Steam 目前用的是這個（已棄用，但得 hook 它）
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static id (*originalLaunchApp)(id, SEL, NSURL *, NSWorkspaceLaunchOptions, NSDictionary *, NSError **);
static id hookedLaunchApp(id self, SEL _cmd, NSURL *url, NSWorkspaceLaunchOptions options,
                          NSDictionary *config, NSError **error) {
    NSDictionary *newEnv = gameEnvWithFix(config[NSWorkspaceLaunchConfigurationEnvironment], url);
    if (newEnv) {
        NSMutableDictionary *newConfig = [config mutableCopy];
        newConfig[NSWorkspaceLaunchConfigurationEnvironment] = newEnv;
        config = newConfig;
    }
    return originalLaunchApp(self, _cmd, url, options, config, error);
}
#pragma clang diagnostic pop

// 新 API：以防 Steam 之後改用
static void (*originalOpenApp)(id, SEL, NSURL *, NSWorkspaceOpenConfiguration *, id);
static void hookedOpenApp(id self, SEL _cmd, NSURL *url, NSWorkspaceOpenConfiguration *config, id handler) {
    NSDictionary *newEnv = gameEnvWithFix(config.environment, url);
    if (newEnv) config.environment = newEnv;
    originalOpenApp(self, _cmd, url, config, handler);
}

static void swizzle(SEL selector, IMP replacement, IMP *original) {
    Method m = class_getInstanceMethod(NSClassFromString(@"NSWorkspace"), selector);
    if (m) *original = method_setImplementation(m, replacement);
    else fixLog(@"找不到 NSWorkspace %@", NSStringFromSelector(selector));
}

BOOL isSteamClient;

void installSpawnInjection(void) {
    Dl_info info;
    if (dladdr((const void *)installSpawnInjection, &info) && info.dli_fname) {
        strlcpy(fixDylibPath, info.dli_fname, sizeof(fixDylibPath));
        const char *slash = strrchr(fixDylibPath, '/');
        if (slash && !(slash - fixDylibPath >= 2 && strncmp(slash - 2, "/.", 2) == 0)) {
            snprintf(gameDylibPath, sizeof(gameDylibPath), "%.*s/.%s", (int)(slash - fixDylibPath), fixDylibPath, slash);
        } else {
            strlcpy(gameDylibPath, fixDylibPath, sizeof(gameDylibPath));
        }
    }
    isSteamClient = strcmp(getprogname(), "steam_osx") == 0;
    if (!isSteamClient) return;

    // Steam 自己的子程序（Steam Helper 等）不需要這個 dylib；遊戲由上面的 hook 另外加。
    removeFixFromEnv();
    swizzle(@selector(launchApplicationAtURL:options:configuration:error:), (IMP)hookedLaunchApp, (IMP *)&originalLaunchApp);
    swizzle(@selector(openApplicationAtURL:configuration:completionHandler:), (IMP)hookedOpenApp, (IMP *)&originalOpenApp);
    fixLog(@"已注入 Steam 用戶端，之後啟動的遊戲都會自動套用");
}
