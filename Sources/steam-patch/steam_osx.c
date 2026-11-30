// 取代 /Applications/Steam.app 的主程式（原本的 Valve 啟動器改名為 steam_osx.valve）。
//
// Valve 啟動器有 hardened runtime，會清掉 DYLD_* 變數，所以這裡模仿它，直接帶著 SteamInputMac
// 執行 Steam.AppBundle 裡的 Steam 用戶端（沒有 hardened runtime）。之後 Steam 開的遊戲都會自動套用修正。
// 其他情況（Steam 已在執行、用戶端還沒安裝、修正不見了）交回 Valve 啟動器處理。
//
// 必須是原生執行檔，不能是 shell 腳本：其他工具（NotProton）會在 Info.plist 的 LSEnvironment 放
// DYLD_INSERT_LIBRARIES，帶著它啟動 /bin/bash 會被系統以 Launch Constraint Violation 砍掉。
#include <CoreFoundation/CoreFoundation.h>
#include <libproc.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static void logLine(const char *home, const char *message) {
    char path[PATH_MAX], stamp[32];
    snprintf(path, sizeof(path), "%s/Library/Logs/SteamInputMac.log", home);
    FILE *file = fopen(path, "a");
    if (!file) return;
    time_t now = time(NULL);
    strftime(stamp, sizeof(stamp), "%F %T", localtime(&now));
    fprintf(file, "[Steam.app] %s %s\n", stamp, message);
    fclose(file);
}

static int isRunning(const char *executable) {
    char target[PATH_MAX], path[PROC_PIDPATHINFO_MAXSIZE];
    if (!realpath(executable, target)) return 0;
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) return 0;
    pid_t *pids = calloc((size_t)count * 2, sizeof(pid_t));
    count = proc_listallpids(pids, count * 2 * (int)sizeof(pid_t));
    int found = 0;
    for (int i = 0; i < count && !found; i++) {
        found = proc_pidpath(pids[i], path, sizeof(path)) > 0 && strcmp(path, target) == 0;
    }
    free(pids);
    return found;
}

/// Info.plist 的 LSEnvironment 裡的 DYLD_INSERT_LIBRARIES。
/// NotProton 一載入就把自己從環境變數拿掉（它也會載進這個啟動器），所以不能只靠繼承來的值。
static void plistInserts(const char *here, char *out, size_t size) {
    out[0] = '\0';
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/../..", here);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), true);
    CFDictionaryRef info = url ? CFBundleCopyInfoDictionaryInDirectory(url) : NULL;
    CFTypeRef env = info ? CFDictionaryGetValue(info, CFSTR("LSEnvironment")) : NULL;
    if (env && CFGetTypeID(env) == CFDictionaryGetTypeID()) {
        CFTypeRef value = CFDictionaryGetValue(env, CFSTR("DYLD_INSERT_LIBRARIES"));
        if (value && CFGetTypeID(value) == CFStringGetTypeID()
            && !CFStringGetFileSystemRepresentation(value, out, (CFIndex)size)) out[0] = '\0';
    }
    if (info) CFRelease(info);
    if (url) CFRelease(url);
}

/// list（: 分隔）裡是否有完全等於 lib 的項目。
static int listHas(const char *list, const char *lib) {
    size_t len = strlen(lib);
    for (const char *p = list; p; p = strchr(p, ':') ? strchr(p, ':') + 1 : NULL) {
        if (strncmp(p, lib, len) == 0 && (p[len] == ':' || p[len] == '\0')) return 1;
    }
    return 0;
}

/// 把 libs（: 分隔）裡還存在、尚未列入的 dylib 接到 list 後面。
static void appendInserts(char *list, size_t size, const char *libs) {
    if (!libs) return;
    char *copy = strdup(libs), *rest = copy, *lib;
    while ((lib = strsep(&rest, ":"))) {
        if (!*lib || access(lib, R_OK) != 0 || listHas(list, lib)) continue;
        size_t used = strlen(list);
        snprintf(list + used, size - used, "%s%s", used ? ":" : "", lib);
    }
    free(copy);
}

int main(int argc, char *argv[]) {
    (void)argc;
    char self[PATH_MAX], here[PATH_MAX];
    uint32_t size = sizeof(self);
    if (_NSGetExecutablePath(self, &size) != 0 || !realpath(self, here)) {
        fprintf(stderr, "SteamInputMac：找不到自己的路徑\n");
        return 1;
    }
    *strrchr(here, '/') = '\0';  // .../Steam.app/Contents/MacOS

    const char *home = getenv("HOME");
    if (!home) home = "";
    char valve[PATH_MAX], fix[PATH_MAX], clientDir[PATH_MAX], client[PATH_MAX];
    snprintf(valve, sizeof(valve), "%s/steam_osx.valve", here);
    snprintf(fix, sizeof(fix), "%s/.local/share/steaminputmac/libSteamInputMac.dylib", home);
    snprintf(clientDir, sizeof(clientDir),
             "%s/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS", home);
    snprintf(client, sizeof(client), "%s/steam_osx", clientDir);

    if (isRunning(client) || access(client, X_OK) != 0 || access(fix, R_OK) != 0 || chdir(clientDir) != 0) {
        logLine(home, "交給 Valve 啟動器（Steam 執行中或缺少檔案）");
        execv(valve, argv);
        perror(valve);
        return 1;
    }

    logLine(home, "以修正模式啟動 Steam");
    char config[PATH_MAX], bundle[PATH_MAX];
    snprintf(config, sizeof(config), "%s/steam.cfg", clientDir);
    snprintf(bundle, sizeof(bundle), "%s/../..", here);
    setenv("STEAM_CLIENT_CONFIG_FILE", config, 1);
    char resolved[PATH_MAX];
    setenv("STEAM_APP_BUNDLE_PATH", realpath(bundle, resolved) ? resolved : bundle, 1);
    setenv("LC_ALL", "en_US.UTF-8", 1);

    // 保留別人放的 dylib（例如 NotProton），把自己接在後面
    char fromPlist[PATH_MAX * 2], inserts[PATH_MAX * 4] = "";
    plistInserts(here, fromPlist, sizeof(fromPlist));
    appendInserts(inserts, sizeof(inserts), fromPlist);
    appendInserts(inserts, sizeof(inserts), getenv("DYLD_INSERT_LIBRARIES"));
    appendInserts(inserts, sizeof(inserts), fix);
    setenv("DYLD_INSERT_LIBRARIES", inserts, 1);

    char *launcher = argv[0];
    argv[0] = client;
    execv(client, argv);
    perror(client);
    argv[0] = launcher;
    execv(valve, argv);
    return 1;
}
