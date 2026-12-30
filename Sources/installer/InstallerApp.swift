// SteamInputMac Installer：圖形介面安裝／修復／解除安裝 SteamInputMac。
// 實際動作交給 app 內附的 patch.sh，介面只負責偵測狀態與呼叫它。
import AppKit
import Security
import SQLite3
import SwiftUI

let steamBundleID = "com.valvesoftware.steam"
let appManagementSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!
let inputMonitoringSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
let accessibilitySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
let fullDiskAccessSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
let latestReleaseAPI = URL(string: "https://api.github.com/repos/vaz1306011/SteamInputMac/releases/latest")!
let releasesPageURL = URL(string: "https://github.com/vaz1306011/SteamInputMac/releases")!
/// patch.sh 安裝時需要的檔案（安裝程式 Resources 裡的內容）
let payloadFiles = ["patch.sh", "steam_osx", "launch.sh", "libSteamInputMac.dylib"]

// MARK: - 狀態偵測

struct SteamInstall: Identifiable, Hashable {
    let url: URL
    var id: String { url.path }

    var isPatched: Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent("Contents/MacOS/steam_osx.valve").path)
    }
}

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let dataDir = home.appendingPathComponent(".local/share/steaminputmac")
    static let client = home.appendingPathComponent(
        "Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steam_osx")
    static let log = home.appendingPathComponent("Library/Logs/SteamInputMac.log")
    static let downloads = home.appendingPathComponent("Library/Caches/SteamInputMac")

    /// 系統的權限資料庫，「輸入監控」與「輔助使用」授權記在這裡；要有「完整磁碟取用權限」才讀得到
    static let systemTCC = "/Library/Application Support/com.apple.TCC/TCC.db"

    static var fixInstalled: Bool {
        FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("libSteamInputMac.dylib").path)
    }
    static var clientDownloaded: Bool { FileManager.default.isExecutableFile(atPath: client.path) }

    /// 目前安裝的修正檔版本；舊版安裝沒有記錄版本則為 nil
    static var installedVersion: String? {
        guard fixInstalled else { return nil }
        let text = try? String(contentsOf: dataDir.appendingPathComponent("VERSION"), encoding: .utf8)
        return text?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// 介面文字：原文為繁體中文，英文翻譯在 en.lproj/Localizable.strings。
/// 語言跟系統設定（可在「系統設定 → 一般 → 語言與地區 → App」個別指定）
func L(_ value: String.LocalizationValue) -> String { String(localized: value) }

/// 這個 app 實際用的語言，傳給 patch.sh 讓它的訊息也一致
let appLanguage = Bundle.main.preferredLocalizations.first ?? "en"

/// 安裝程式本身內附的版本
let bundledVersion: String = {
    if let url = Bundle.main.url(forResource: "VERSION", withExtension: nil),
       let text = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
       !text.isEmpty {
        return text
    }
    return Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
}()

// MARK: - 版本

/// 「v1.2.0」→ [1, 2, 0]；不是數字版本（例如 dev）回傳 nil
func versionComponents(_ version: String) -> [Int]? {
    let trimmed = version.hasPrefix("v") ? String(version.dropFirst()) : version
    let parts = trimmed.split(separator: ".").map { Int($0) }
    guard !parts.isEmpty, !parts.contains(nil) else { return nil }
    return parts.map { $0! }
}

/// 比較新舊用：正式版「1.1.8」→ [1, 1, 8]；本機編譯版（git describe，例如 1.1.8-5-gf1df431、1.1.8-dirty）
/// 是那個正式版之後的版本，記為 localBuild。看不懂的（例如 dev）回傳 nil
func comparableVersion(_ version: String) -> (components: [Int], localBuild: Bool)? {
    if let components = versionComponents(version) { return (components, false) }
    guard let match = version.wholeMatch(of: #/(v?[0-9.]+)(-[0-9]+-g[0-9a-f]+)?(-dirty)?/#),
          let components = versionComponents(String(match.1)) else { return nil }
    return (components, true)
}

/// a 是否比 b 新；同一個正式版號時，本機編譯版比正式版新。任一方看不懂或兩個都是同版號的本機編譯版時無法比較，回傳 false
func isNewer(_ a: String, than b: String) -> Bool {
    guard let a = comparableVersion(a), let b = comparableVersion(b) else { return false }
    let n = max(a.components.count, b.components.count)
    let x = a.components + Array(repeating: 0, count: n - a.components.count)
    let y = b.components + Array(repeating: 0, count: n - b.components.count)
    if x == y { return a.localBuild && !b.localBuild }
    return y.lexicographicallyPrecedes(x)
}

struct Release: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: URL
    }
    let tag_name: String
    let assets: [Asset]

    var version: String { tag_name.hasPrefix("v") ? String(tag_name.dropFirst()) : tag_name }
    var dmg: Asset? { assets.first { $0.name.hasSuffix(".dmg") } }
}

enum LatestState {
    case checking
    case found(Release)
    case failed(String)
}

struct CommandError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 執行指令並等待結束，失敗時丟出含輸出的錯誤
@discardableResult
func runCommand(_ path: String, _ args: [String]) async throws -> String {
    try await withCheckedThrowingContinuation { cont in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.terminationHandler = { p in
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            if p.terminationStatus == 0 {
                cont.resume(returning: output)
            } else {
                cont.resume(throwing: CommandError(message: L("\((path as NSString).lastPathComponent) 失敗：\(output)")))
            }
        }
        do { try process.run() } catch { cont.resume(throwing: error) }
    }
}

/// 下載指定 release 的 DMG，取出安裝程式內附的檔案放到快取資料夾，回傳該資料夾。
/// 已經下載過的版本直接沿用。
func preparePayload(for release: Release, log: @MainActor (String) -> Void) async throws -> URL {
    let fm = FileManager.default
    let dir = Paths.downloads.appendingPathComponent(release.version)
    if payloadFiles.allSatisfy({ fm.fileExists(atPath: dir.appendingPathComponent($0).path) }) {
        await log(L("使用已下載的 \(release.version)"))
        return dir
    }
    try await withMountedDMG(of: release, log: log) { mount in
        try copyPayload(from: mount, to: dir, version: release.version)
    }
    return dir
}

/// 下載 release 的 DMG 並掛載，body 執行完後卸載並刪除 DMG
func withMountedDMG(of release: Release, log: @MainActor (String) -> Void,
                    _ body: (URL) async throws -> Void) async throws {
    let fm = FileManager.default
    guard let asset = release.dmg else { throw CommandError(message: L("這個版本沒有 DMG 可下載")) }

    await log(L("正在下載 \(asset.name)…"))
    let (tmp, response) = try await URLSession.shared.download(from: asset.browser_download_url)
    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
        throw CommandError(message: L("下載失敗（HTTP \(http.statusCode)）"))
    }
    try fm.createDirectory(at: Paths.downloads, withIntermediateDirectories: true)
    // 修正檔與安裝程式的更新可能同時下載，檔名不能相同
    let dmg = Paths.downloads.appendingPathComponent("\(UUID().uuidString).dmg")
    try fm.moveItem(at: tmp, to: dmg)
    defer { try? fm.removeItem(at: dmg) }

    let mount = fm.temporaryDirectory.appendingPathComponent("SteamInputMac-\(UUID().uuidString)")
    try fm.createDirectory(at: mount, withIntermediateDirectories: true)
    await log(L("正在掛載 DMG…"))
    try await runCommand("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen",
                                              "-mountpoint", mount.path])
    do {
        try await body(mount)
    } catch {
        _ = try? await runCommand("/usr/bin/hdiutil", ["detach", mount.path])
        throw error
    }
    _ = try? await runCommand("/usr/bin/hdiutil", ["detach", mount.path])
    try? fm.removeItem(at: mount)
}

/// 掛載的 DMG 裡的安裝程式
func findInstallerApp(in mount: URL) throws -> URL {
    let fm = FileManager.default
    let apps = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil).filter { $0.pathExtension == "app" }
    guard let app = apps.first(where: {
        fm.fileExists(atPath: $0.appendingPathComponent("Contents/Resources/patch.sh").path)
    }) else {
        throw CommandError(message: L("DMG 裡找不到安裝檔案"))
    }
    return app
}

/// 從掛載的 DMG 取出安裝程式內附的檔案到 dir
func copyPayload(from mount: URL, to dir: URL, version: String) throws {
    let fm = FileManager.default
    let resources = try findInstallerApp(in: mount).appendingPathComponent("Contents/Resources")

    // 先放到暫存資料夾，全部複製成功再換上，避免留下不完整的快取
    let staging = Paths.downloads.appendingPathComponent(".\(version).partial")
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    for name in payloadFiles + ["VERSION"] {
        let src = resources.appendingPathComponent(name)
        if fm.fileExists(atPath: src.path) {
            try fm.copyItem(at: src, to: staging.appendingPathComponent(name))
        } else if payloadFiles.contains(name) {
            throw CommandError(message: L("DMG 裡缺少 \(name)"))
        }
    }
    try? fm.removeItem(at: dir)
    try fm.moveItem(at: staging, to: dir)
}

// MARK: - 安裝程式自我更新

enum SelfUpdate {
    case idle
    /// 自動下載時不顯示，使用者按「重試」才顯示進度
    case downloading(version: String, visible: Bool)
    /// 新版 app 已下載並檢查過，重新啟動時換上
    case ready(version: String, app: URL)
    /// 沒辦法換掉自己（從 DMG 執行、沒有寫入權限），要使用者自行下載
    case manual(String)
    case failed(version: String, message: String)
}

let selfUpdatedArgument = "--self-updated"
let permissionsResetArgument = "--permissions-reset"

/// 能不能換掉正在執行的這個 app：從 DMG 執行，或被系統搬到唯讀的暫時位置（App Translocation）時不行
var canReplaceSelf: Bool {
    let app = Bundle.main.bundleURL
    let fm = FileManager.default
    return !app.path.contains("/AppTranslocation/")
        && fm.isWritableFile(atPath: app.path)
        && fm.isWritableFile(atPath: app.deletingLastPathComponent().path)
}

/// 下載新版安裝程式到快取資料夾，確認是同一個 app、版本正確且簽章完整
func prepareSelfUpdate(for release: Release, log: @MainActor (String) -> Void) async throws -> URL {
    let fm = FileManager.default
    let dir = Paths.downloads.appendingPathComponent("installer")
    let app = dir.appendingPathComponent("\(release.version).app")
    if (try? await verifyInstaller(app, version: release.version)) != nil { return app }
    try? fm.removeItem(at: dir)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try await withMountedDMG(of: release, log: log) { mount in
        try fm.copyItem(at: findInstallerApp(in: mount), to: app)
    }
    do {
        try await verifyInstaller(app, version: release.version)
    } catch {
        try? fm.removeItem(at: dir)
        throw error
    }
    return app
}

func verifyInstaller(_ app: URL, version: String) async throws {
    // 不用 Bundle(url:)：它會快取同一路徑先前的內容
    let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    guard info?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
          info?["CFBundleShortVersionString"] as? String == version else {
        throw CommandError(message: L("下載的安裝程式不正確"))
    }
    try await runCommand("/usr/bin/codesign", ["--verify", "--deep", app.path])
}

/// 把 current 換成 new；失敗時還原舊版。執行中的 app 可以改名，已載入的內容不受影響
func replaceApp(_ current: URL, with new: URL) throws {
    let fm = FileManager.default
    let parent = current.deletingLastPathComponent()
    let id = UUID().uuidString
    let staged = parent.appendingPathComponent(".SteamInputMac-\(id).new")
    let backup = parent.appendingPathComponent(".SteamInputMac-\(id).old")
    defer { try? fm.removeItem(at: staged) }
    // 先複製到同一個資料夾，之後只剩改名，不會換到一半
    try fm.copyItem(at: new, to: staged)
    try fm.moveItem(at: current, to: backup)
    do {
        try fm.moveItem(at: staged, to: current)
    } catch {
        try fm.moveItem(at: backup, to: current)
        throw error
    }
    try? fm.removeItem(at: backup)
}

/// 目前這個 app 的簽章需求；系統權限就是綁定它
func ownRequirement() -> Data? {
    var code: SecStaticCode?
    var requirement: SecRequirement?
    var data: CFData?
    guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess, let code,
          SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
          SecRequirementCopyData(requirement, [], &data) == errSecSuccess else { return nil }
    return data as Data?
}

/// 等這個程序結束後再打開 app
func relaunchAfterExit(_ app: URL, arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; shift; exec /usr/bin/open "$@""#,
                         "sh", String(ProcessInfo.processInfo.processIdentifier), app.path, "--args"] + arguments
    try process.run()
}

func findSteamInstalls() -> [SteamInstall] {
    let candidates = [
        URL(fileURLWithPath: "/Applications/Steam.app"),
        Paths.home.appendingPathComponent("Applications/Steam.app"),
    ]
    let byLaunchServices = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: steamBundleID)
        // Steam.AppBundle 裡的用戶端也是同一個 bundle ID，排除它
        .filter { !$0.path.contains("Steam.AppBundle") }
    var seen = Set<String>()
    return (candidates + byLaunchServices)
        .map { $0.standardizedFileURL }
        .filter { FileManager.default.fileExists(atPath: $0.path) && seen.insert($0.path).inserted }
        .map(SteamInstall.init)
}

// MARK: - 權限

enum AppManagementAccess {
    case unknown
    case granted
    /// 被「App 管理」擋下（EPERM）
    case denied
    /// 一般的檔案權限不足（EACCES），例如 Steam.app 屬於其他使用者
    case noFilePermission
}

/// 實際在 Steam.app 裡建立再刪除測試檔，判斷安裝程式能否修改它（patch.sh 也是這樣檢查）。
/// 被擋時系統可能跳通知，所以只在必要時呼叫，不放進定時更新。
func checkAppManagement(_ install: SteamInstall) -> AppManagementAccess {
    let path = install.url.appendingPathComponent("Contents/.steaminputmac-test").path
    let fd = open(path, O_WRONLY | O_CREAT, 0o644)
    if fd >= 0 {
        close(fd)
        unlink(path)
        return .granted
    }
    switch errno {
    case EPERM: return .denied
    case EACCES, EROFS: return .noFilePermission
    default: return .unknown
    }
}

/// 沒有「完整磁碟取用權限」時打開系統 TCC.db 會得到 EPERM
var hasFullDiskAccess: Bool {
    let fd = open(Paths.systemTCC, O_RDONLY)
    guard fd >= 0 else { return false }
    close(fd)
    return true
}

enum SteamAccess {
    case granted, denied, unknown
}

/// Steam 需要的系統權限
enum SteamPermission {
    /// 輸入監控：開啟藍牙直連的手柄（它帶鍵盤介面）
    case inputMonitoring
    /// 輔助使用：建立虛擬手柄 GamePad-1，沒有時遊戲裡完全不能控制
    case accessibility

    /// 記在 TCC.db 的服務名稱。系統查的是「送出事件」（PostEvent），
    /// 但在「輔助使用」列表手動加入時記成 Accessibility，兩者有一個允許就能用。
    var services: [String] {
        switch self {
        case .inputMonitoring: return ["kTCCServiceListenEvent"]
        case .accessibility: return ["kTCCServicePostEvent", "kTCCServiceAccessibility"]
        }
    }
}

/// 直接讀系統 TCC.db 裡 Steam 的授權，Steam 沒開也查得到。
/// 讀不到（沒有完整磁碟取用權限）時回傳 nil。
func readSteamAccess(_ install: SteamInstall?, _ permission: SteamPermission) -> SteamAccess? {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open_v2(Paths.systemTCC, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
    var results: [SteamAccess] = []
    for service in permission.services {
        guard let access = readTCCAccess(db, install: install, service: service) else { return nil }
        results.append(access)
    }
    if results.contains(.granted) { return .granted }
    return results.contains(.denied) ? .denied : .unknown
}

private func readTCCAccess(_ db: OpaquePointer?, install: SteamInstall?, service: String) -> SteamAccess? {
    let bundleID = install.flatMap { Bundle(url: $0.url)?.bundleIdentifier } ?? steamBundleID
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    let sql = "SELECT auth_value, csreq FROM access WHERE service = ? AND client = ? AND client_type = 0"
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    sqlite3_bind_text(stmt, 1, service, -1, transient)
    sqlite3_bind_text(stmt, 2, bundleID, -1, transient)
    switch sqlite3_step(stmt) {
    case SQLITE_ROW: break
    case SQLITE_DONE: return .unknown  // 沒有紀錄：還沒詢問過
    default: return nil
    }
    // auth_value：0 拒絕、1 未知、2 允許、3 有限度
    switch sqlite3_column_int(stmt, 0) {
    case 2:
        // 授權綁定當時的簽章；重新簽章後對不上，系統會當成拒絕
        if let install, let blob = sqlite3_column_blob(stmt, 1) {
            let csreq = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 1)))
            if !codeSatisfies(install.url, requirement: csreq) { return .denied }
        }
        return .granted
    case 1: return .unknown
    default: return .denied
    }
}

/// 檢查 app 目前的簽章符不符合 TCC 記下的簽章需求（只看簽章，不驗整個 bundle 的內容）
func codeSatisfies(_ app: URL, requirement data: Data) -> Bool {
    var requirement: SecRequirement?
    var code: SecStaticCode?
    guard SecRequirementCreateWithData(data as CFData, [], &requirement) == errSecSuccess, let requirement,
          SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code
    else { return true }
    let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources | kSecCSDoNotValidateExecutable)
    return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
}

var steamIsRunning: Bool {
    NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == steamBundleID }
}

// MARK: - 動作

enum Action: String {
    case install, uninstall

    var title: String { self == .install ? L("安裝") : L("解除安裝") }
    var doneMessage: String { self == .install ? L("安裝完成") : L("解除安裝完成") }
    func failedMessage(_ status: Int32) -> String {
        let code = String(status)
        return self == .install ? L("安裝失敗（代碼 \(code)）") : L("解除安裝失敗（代碼 \(code)）")
    }
}

@MainActor
final class InstallerModel: ObservableObject {
    @Published var installs: [SteamInstall] = []
    @Published var selected: SteamInstall?
    @Published var log = ""
    @Published var busy = false {
        didSet { if !busy { progress = nil } }
    }
    /// 正在進行的步驟，忙碌時顯示在狀態頁最上面
    @Published var progress: String?
    @Published var fixInstalled = false
    @Published var clientDownloaded = false
    @Published var appManagement: AppManagementAccess = .unknown
    @Published var fullDiskAccess = false
    @Published var inputMonitoring: SteamAccess?
    @Published var accessibility: SteamAccess?
    @Published var installedVersion: String?
    @Published var latest: LatestState = .checking
    /// 安裝程式本身的更新
    @Published var selfUpdate: SelfUpdate = .idle
    /// 最近一次操作的結果，顯示在狀態頁最上面
    @Published var notice: Notice?

    struct Notice {
        let ok: Bool
        let detail: String
        var title: String { ok ? L("已完成") : L("操作失敗") }
        /// 失敗原因是「App 管理」沒允許
        var needsAppManagement = false
    }

    private var timer: Timer?
    private var activeObserver: NSObjectProtocol?
    /// 上次檢查「App 管理」時選的 Steam.app
    private var checkedTarget: String?

    init() {
        refresh()
        if CommandLine.arguments.contains(selfUpdatedArgument) {
            let reset = CommandLine.arguments.contains(permissionsResetArgument)
            notice = Notice(ok: true, detail: reset
                ? L("安裝程式已更新到 \(bundledVersion)。新版的簽章不同，請重新允許「App 管理」與「完整磁碟取用」。")
                : L("安裝程式已更新到 \(bundledVersion)。"))
        }
        checkLatest()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // 從系統設定切回來時重新檢查權限
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkPermissions() }
        }
    }

    func checkPermissions() {
        // 寫入測試會在 Steam.app 裡建立檔案，安裝／移除進行中做會干擾 patch.sh 的重新簽章
        guard !busy else { return checkSteamAccess() }
        checkedTarget = selected?.id
        appManagement = selected.map(checkAppManagement) ?? .unknown
        checkSteamAccess()
    }

    func checkSteamAccess() {
        fullDiskAccess = hasFullDiskAccess
        inputMonitoring = fullDiskAccess ? readSteamAccess(selected, .inputMonitoring) : nil
        accessibility = fullDiskAccess ? readSteamAccess(selected, .accessibility) : nil
    }

    func refresh() {
        let found = findSteamInstalls()
        // 保留使用者手動加入的位置
        let extra = installs.filter { i in !found.contains { $0.id == i.id } && FileManager.default.fileExists(atPath: i.url.path) }
        installs = found + extra
        if let s = selected, let updated = installs.first(where: { $0.id == s.id }) {
            selected = updated
        } else {
            selected = installs.first
        }
        fixInstalled = Paths.fixInstalled
        clientDownloaded = Paths.clientDownloaded
        installedVersion = Paths.installedVersion
        checkSteamAccess()
        if !busy, selected?.id != checkedTarget { checkPermissions() }
    }

    var latestRelease: Release? {
        if case .found(let r) = latest { return r }
        return nil
    }

    /// 安裝時要下載的版本：GitHub 上有比內附更新的就用它；自己編譯的版本（例如 dev）一律用內附
    var releaseToDownload: Release? {
        guard versionComponents(bundledVersion) != nil, let r = latestRelease,
              isNewer(r.version, than: bundledVersion) else { return nil }
        return r
    }

    /// 按「安裝」會裝的版本
    var installVersion: String { releaseToDownload?.version ?? bundledVersion }

    /// 會裝的版本比目前安裝的新
    var installIsUpdate: Bool {
        guard fixInstalled, versionComponents(installVersion) != nil else { return false }
        guard let installed = installedVersion else { return true }
        return isNewer(installVersion, than: installed)
    }

    /// GitHub 最新版比目前安裝的新：本機編譯的安裝程式也能直接更新到它
    var updateRelease: Release? {
        guard fixInstalled, let r = latestRelease, versionComponents(r.version) != nil else { return nil }
        guard let installed = installedVersion else { return r }
        return isNewer(r.version, than: installed) ? r : nil
    }

    /// 按「更新」會裝的版本，nil 表示沒有可更新的版本
    var updateVersion: String? { updateRelease?.version ?? (installIsUpdate ? installVersion : nil) }

    func update() {
        // 安裝程式內附的已經是最新版（例如剛自我更新完）就直接用，不必再下載
        // 內附的是本機編譯版時，畫面上提示的是 GitHub 的版本，一律下載它
        if let r = updateRelease, versionComponents(bundledVersion) == nil || isNewer(r.version, than: bundledVersion) {
            installLatest(r)
        } else {
            install()
        }
    }

    /// 安裝程式本身的新版正在下載或等著重開：先更新安裝程式，重開後才提示更新修正檔，避免同時出現兩個更新。
    /// 不能自我更新或下載失敗時為 false，修正檔照常可更新
    var selfUpdateFirst: Bool {
        switch selfUpdate {
        case .downloading, .ready: return true
        case .idle, .manual, .failed: return false
        }
    }

    /// 安裝／重新安裝：GitHub 有較新版本就下載它，否則（或下載失敗時）用安裝程式內附的檔案
    func install() {
        if let r = releaseToDownload { installLatest(r) } else { run(.install) }
    }

    var isCheckingLatest: Bool {
        if case .checking = latest { return true }
        // 安裝程式新版還在背景下載，下載好才知道要先更新哪個
        if case .downloading = selfUpdate { return true }
        return false
    }

    func checkLatest() {
        latest = .checking
        Task {
            do {
                var request = URLRequest(url: latestReleaseAPI)
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    throw CommandError(message: "HTTP \(http.statusCode)")
                }
                latest = .found(try JSONDecoder().decode(Release.self, from: data))
                downloadSelfUpdate()
            } catch {
                latest = .failed(error.localizedDescription)
            }
        }
    }

    /// GitHub 有比安裝程式本身新的版本時在背景下載，下載好後才顯示「重開並更新」
    func downloadSelfUpdate(showProgress: Bool = false) {
        guard let release = releaseToDownload else { return }
        switch selfUpdate {
        case .downloading: return
        case .ready(let version, _) where version == release.version: return
        default: break
        }
        guard canReplaceSelf else {
            selfUpdate = .manual(release.version)
            return
        }
        selfUpdate = .downloading(version: release.version, visible: showProgress)
        append(L("▶︎ 下載安裝程式 \(release.version)"))
        Task {
            do {
                let app = try await prepareSelfUpdate(for: release) { self.append($0) }
                selfUpdate = .ready(version: release.version, app: app)
                append(L("✅ 安裝程式 \(release.version) 已下載，重開後更新"))
            } catch {
                selfUpdate = .failed(version: release.version, message: error.localizedDescription)
                append(L("❌ 下載安裝程式失敗：\(error.localizedDescription)"))
            }
        }
    }

    /// 換上下載好的新版安裝程式並重新啟動
    func restartToUpdate() {
        guard !busy, case .ready(let version, let new) = selfUpdate else { return }
        busy = true
        notice = nil
        progress = L("正在更新安裝程式…")
        Task {
            let current = Bundle.main.bundleURL
            let requirement = ownRequirement()
            do {
                // 下載後可能過了很久，換上前再確認一次
                try await verifyInstaller(new, version: version)
                try replaceApp(current, with: new)
            } catch {
                append(L("❌ 更新安裝程式失敗：\(error.localizedDescription)"))
                selfUpdate = .failed(version: version, message: error.localizedDescription)
                busy = false
                return
            }
            try? FileManager.default.removeItem(at: new.deletingLastPathComponent())
            var arguments = [selfUpdatedArgument]
            // ad-hoc 簽章每版都不同，舊授權對不上新版，但系統設定裡看起來仍是打開的；清掉讓使用者重新允許
            if let requirement, !codeSatisfies(current, requirement: requirement), let id = Bundle.main.bundleIdentifier {
                for service in ["SystemPolicyAppBundles", "SystemPolicyAllFiles"] {
                    _ = try? await runCommand("/usr/bin/tccutil", ["reset", service, id])
                }
                arguments.append(permissionsResetArgument)
            }
            do {
                try relaunchAfterExit(current, arguments: arguments)
                NSApp.terminate(nil)
            } catch {
                selfUpdate = .idle
                notice = Notice(ok: true, detail: L("安裝程式已更新，請結束後重新打開。"))
                busy = false
            }
        }
    }

    /// 下載最新版並安裝，不需要重新下載安裝程式
    private func installLatest(_ release: Release) {
        busy = true
        notice = nil
        append(L("▶︎ 取得最新版 \(release.version)"))
        progress = L("正在取得最新版 \(release.version)…")
        Task {
            do {
                let dir = try await preparePayload(for: release) {
                    self.append($0)
                    self.progress = $0
                }
                busy = false
                run(.install, from: dir, version: release.version)
            } catch {
                append(L("⚠️ 取得最新版失敗：\(error.localizedDescription)，改用安裝程式內附的 \(bundledVersion)"))
                busy = false
                run(.install)
            }
        }
    }

    func addCustomLocation() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.message = L("選擇 Steam.app")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Bundle(url: url)?.bundleIdentifier == steamBundleID else {
            append(L("⚠️ \(url.lastPathComponent) 不是 Steam。"))
            return
        }
        let install = SteamInstall(url: url)
        if !installs.contains(install) { installs.append(install) }
        selected = install
    }

    /// dir 為 nil 時用安裝程式內附的檔案；version 會記錄成安裝的版本
    /// 修改 Steam.app 要重開 Steam 才會套用，所以先結束 Steam 再執行（不自動重開）
    func run(_ action: Action, from dir: URL? = nil, version: String? = nil) {
        busy = true
        notice = nil
        Task {
            let quit = await quitSteam()
            busy = false
            if quit { startPatch(action, from: dir, version: version) }
        }
    }

    private func startPatch(_ action: Action, from dir: URL?, version: String?) {
        let script = dir?.appendingPathComponent("patch.sh") ?? Bundle.main.url(forResource: "patch", withExtension: "sh")
        guard let target = selected, let script, FileManager.default.fileExists(atPath: script.path) else {
            append("⚠️ " + L("找不到安裝腳本，請重新下載安裝程式。"))
            notice = Notice(ok: false, detail: L("找不到安裝腳本，請重新下載安裝程式。"))
            return
        }
        busy = true
        notice = nil
        let label = version.map { "\(action.title) \($0)" } ?? action.title
        append(L("▶︎ \(label)：\(target.url.path)"))
        progress = action == .uninstall ? L("正在移除 SteamInputMac 並還原 Steam…")
            : version.map { L("正在安裝 SteamInputMac \($0)…") } ?? L("正在安裝 SteamInputMac…")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, action.rawValue]
        var env = ProcessInfo.processInfo.environment
        env["STEAM_APP"] = target.url.path
        if let version { env["SIM_VERSION"] = version }
        env["SIM_LANG"] = appLanguage
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        process.terminationHandler = { p in
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let status = p.terminationStatus
            Task { @MainActor in
                self.append(output.trimmingCharacters(in: .whitespacesAndNewlines))
                if status == 0 {
                    self.append("✅ " + action.doneMessage)
                    self.notice = Notice(ok: true, detail: action == .install ? L("SteamInputMac 安裝成功。") : L("SteamInputMac 已移除。"))
                } else {
                    self.append("❌ " + action.failedMessage(status))
                    if status == 3 { self.appManagement = .denied }
                    // patch.sh 失敗時把原因印在最後一行
                    let reason = output.split(separator: "\n").last.map(String.init) ?? action.failedMessage(status)
                    self.notice = status == 3
                        ? Notice(ok: false, detail: L("無法寫入檔案。SteamInputMac 需要「App 管理」權限。"), needsAppManagement: true)
                        : Notice(ok: false, detail: reason)
                }
                self.busy = false
                self.refresh()
            }
        }
        do {
            try process.run()
        } catch {
            append(L("❌ 無法執行安裝腳本：\(error.localizedDescription)"))
            notice = Notice(ok: false, detail: L("無法執行安裝腳本。"))
            busy = false
        }
    }

    /// 結束 Steam；沒在執行就直接回傳。結束不了時顯示失敗並回傳 false
    private func quitSteam() async -> Bool {
        guard steamIsRunning else { return true }
        append(L("▶︎ 結束 Steam"))
        progress = L("正在結束 Steam…")
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == steamBundleID {
            app.terminate()
        }
        for _ in 0..<60 where steamIsRunning {
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard !steamIsRunning else {
            append(L("❌ Steam 沒有結束"))
            notice = Notice(ok: false, detail: L("Steam 沒有結束，請手動結束後再試。"))
            return false
        }
        return true
    }

    /// 清除 Steam 的「輸入監控」與「輔助使用」授權，讓 macOS 下次 Steam 開啟時重新詢問
    func resetSteamPermissions() {
        let bundleID = selected.flatMap { Bundle(url: $0.url)?.bundleIdentifier } ?? steamBundleID
        busy = true
        notice = nil
        Task {
            defer { busy = false }
            // 授權在 Steam 下次開啟時才會重新詢問
            guard await quitSteam() else { return }
            append(L("▶︎ 重設 Steam 的輸入監控與輔助使用權限"))
            progress = L("正在重設控制器權限…")
            do {
                for service in ["ListenEvent", "PostEvent", "Accessibility"] {
                    try await runCommand("/usr/bin/tccutil", ["reset", service, bundleID])
                }
                append(L("✅ 已重設輸入監控與輔助使用權限"))
                notice = Notice(ok: true, detail: L("控制器權限已重設，開 Steam 後請允許「輸入監控」與「輔助使用」。"))
            } catch {
                append(L("❌ 重設控制器權限失敗：\(error.localizedDescription)"))
                notice = Notice(ok: false, detail: L("無法重設控制器權限。"))
            }
            refresh()
        }
    }

    func append(_ text: String) {
        guard !text.isEmpty else { return }
        log += (log.isEmpty ? "" : "\n") + text
    }
}

// MARK: - 介面

/// 狀態燈
enum Dot {
    /// 空心圓：未安裝、未執行
    case ok, warning, error, inactive, none
    /// 轉圈：進行中
    case progress

    var color: Color? {
        switch self {
        case .ok: return .green
        case .warning: return .orange
        case .error: return .red
        case .inactive, .none, .progress: return nil
        }
    }
}

/// 分組列表裡的一列：左邊狀態燈、標題與說明，右邊放按鈕
struct ItemRow<Trailing: View>: View {
    var dot: Dot = .none
    let title: String
    var detail: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            // 沒有狀態燈也保留同寬的位置，讓每列標題對齊
            Group {
                if let color = dot.color {
                    Circle().fill(color).frame(width: 8, height: 8)
                } else if dot == .progress {
                    ProgressView().controlSize(.mini)
                } else if dot == .inactive {
                    Circle().strokeBorder(.secondary, lineWidth: 1).frame(width: 9, height: 9)
                } else {
                    Color.clear
                }
            }
            .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(dot == .progress ? .regular : .semibold)
                if let detail {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.vertical, 4)
    }
}

extension ItemRow where Trailing == EmptyView {
    init(dot: Dot = .none, title: String, detail: String? = nil) {
        self.init(dot: dot, title: title, detail: detail) { EmptyView() }
    }
}

enum Page: String, CaseIterable, Identifiable {
    case status, log
    var id: String { rawValue }
    var title: String { self == .status ? L("狀態") : L("紀錄") }
    var icon: String { self == .status ? "checklist" : "doc.text" }
}

struct StatusPage: View {
    @ObservedObject var model: InstallerModel

    var body: some View {
        Form {
            if model.busy, let progress = model.progress {
                Section {
                    ItemRow(dot: .progress, title: progress)
                }
            } else if let notice = model.notice {
                Section {
                    ItemRow(dot: notice.ok ? .ok : .error, title: notice.title, detail: notice.detail) {
                        if notice.needsAppManagement {
                            Button("打開系統設定") { NSWorkspace.shared.open(appManagementSettingsURL) }
                        }
                    }
                }
            }

            selfUpdateSection
            steamSection
            permissionsSection
            uninstallSection
        }
        .formStyle(.grouped)
    }

    // MARK: 安裝程式更新

    @ViewBuilder var selfUpdateSection: some View {
        switch model.selfUpdate {
        case .idle, .downloading(_, visible: false):
            EmptyView()
        case .downloading(let version, visible: true):
            Section {
                ItemRow(dot: .progress, title: L("正在下載安裝程式 \(version)…"))
            }
        case .ready(let version, _):
            Section {
                ItemRow(title: L("新版本已準備好"), detail: L("安裝程式 \(version) 已下載完成，重開後就會換成新版。")) {
                    Button("重開並更新") { model.restartToUpdate() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy)
                }
            }
        case .manual(let version):
            Section {
                ItemRow(title: L("安裝程式有新版本"),
                        detail: L("目前的位置無法自動更新到 \(version)。請把安裝程式放到「應用程式」再打開，或自行下載新版。")) {
                    Button("前往下載") { NSWorkspace.shared.open(releasesPageURL) }
                }
            }
        case .failed(let version, let message):
            Section {
                ItemRow(dot: .warning, title: L("無法更新安裝程式到 \(version)"), detail: message) {
                    Button("重試") { model.downloadSelfUpdate(showProgress: true) }
                        .disabled(model.busy)
                    Button("前往下載") { NSWorkspace.shared.open(releasesPageURL) }
                }
            }
        }
    }

    // MARK: Steam

    func steamInputMacDetail(patched: Bool) -> String {
        if !model.fixInstalled { return L("尚未安裝。") }
        let version = model.installedVersion ?? L("版本不明")
        if !patched { return L("Steam 已還原，需要重新安裝。") }
        if model.isCheckingLatest { return L("已安裝 (\(version))，正在檢查更新…") }
        if let new = model.updateVersion, model.selfUpdateFirst {
            return L("已安裝 (\(version))，重開安裝程式後可更新到 \(new)。")
        }
        if let new = model.updateVersion { return L("已安裝 (\(version))，可更新到 \(new)。") }
        // 啟動時會自動檢查一次，結果直接顯示；「檢查更新」按鈕可再查一次
        switch model.latest {
        case .checking: return L("已安裝 (\(version))，正在檢查更新…")
        case .found(let r) where versionComponents(version) == nil:
            // 裝的是本機編譯版，GitHub 沒有更新的版本，只告知最新版是哪個
            return L("已安裝 (\(version))，GitHub 最新版為 \(r.version)。")
        case .found: return L("已安裝 (\(version))，已是最新版。")
        case .failed(let message): return L("已安裝 (\(version))，檢查更新失敗：\(message)")
        }
    }

    var steamSection: some View {
        Section("Steam") {
            ItemRow(title: L("位置"), detail: model.selected?.url.path ?? L("找不到 Steam。")) {
                Menu("選擇…") {
                    ForEach(model.installs) { install in
                        Button {
                            model.selected = install
                        } label: {
                            if model.selected == install {
                                Label(install.url.path, systemImage: "checkmark")
                            } else {
                                Text(install.url.path)
                            }
                        }
                    }
                    if !model.installs.isEmpty { Divider() }
                    Button("其他位置…") { model.addCustomLocation() }
                }
                .fixedSize()
            }

            let patched = model.selected?.isPatched ?? false
            let canAct = model.selected != nil && !model.busy
            ItemRow(dot: !model.fixInstalled ? .inactive : patched ? .ok : .warning, title: "SteamInputMac",
                    detail: steamInputMacDetail(patched: patched)) {
                // Steam 更新蓋掉 Steam.app 後會變回未修補，按「安裝」就是重新修補，不需要另外的重新安裝按鈕
                if !patched {
                    Button("安裝") { model.install() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canAct)
                } else if model.updateVersion != nil && !model.selfUpdateFirst {
                    Button("更新") { model.update() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canAct)
                } else {
                    Button(model.isCheckingLatest ? L("檢查中…") : L("檢查更新")) { model.checkLatest() }
                        .disabled(model.isCheckingLatest || model.busy)
                }
            }

            if !model.clientDownloaded {
                ItemRow(dot: .warning, title: L("Steam 用戶端"), detail: L("尚未下載，請先開啟 Steam 並登入一次。"))
            }
        }
    }

    // MARK: 解除安裝

    @ViewBuilder var uninstallSection: some View {
        let patched = model.selected?.isPatched ?? false
        if patched || model.fixInstalled {
            Section {
                ItemRow(title: L("全部移除"),
                        detail: L("移除 SteamInputMac 並將 Steam 恢復原狀。")) {
                    Button("移除") { model.run(.uninstall) }
                        .disabled(model.selected == nil || model.busy)
                }
            }
        }
    }

    // MARK: 權限

    var appManagementDetail: String {
        switch model.appManagement {
        case .granted: return L("已允許。")
        case .denied: return L("未允許，無法修改 Steam。")
        case .noFilePermission: return L("沒有寫入 Steam 的檔案權限。")
        case .unknown: return L("無法確認。")
        }
    }

    var accessibilityDetail: String {
        switch model.accessibility {
        case .granted: return L("已允許。")
        case .denied: return L("Steam 未允許，無法建立虛擬手柄，遊戲裡不能控制。請在系統設定中打開 Steam。")
        case .unknown: return L("尚未詢問，Steam 開啟時會詢問。")
        case nil: return model.fullDiskAccess ? L("無法讀取權限資料。") : L("需要完整磁碟取用權限才能檢查。")
        }
    }

    var inputMonitoringDetail: String {
        switch model.inputMonitoring {
        case .granted: return L("已允許。")
        case .denied: return L("Steam 未允許，偵測不到藍牙手柄。請在系統設定中打開 Steam。")
        case .unknown: return L("尚未詢問，Steam 連上手柄時會詢問。")
        case nil: return model.fullDiskAccess ? L("無法讀取權限資料。") : L("需要完整磁碟取用權限才能檢查。")
        }
    }

    @ViewBuilder var permissionsSection: some View {
        Section("SteamInputMac 的權限") {
            ItemRow(dot: model.appManagement == .granted ? .ok : .error, title: L("App 管理"),
                    detail: appManagementDetail) {
                if model.appManagement != .granted && model.appManagement != .noFilePermission {
                    Button("打開系統設定") { NSWorkspace.shared.open(appManagementSettingsURL) }
                }
            }

            ItemRow(dot: model.fullDiskAccess ? .ok : .error, title: L("完整磁碟取用"),
                    detail: model.fullDiskAccess ? L("已允許。") : L("未允許，無法檢查 Steam 的權限。")) {
                if !model.fullDiskAccess {
                    Button("打開系統設定") { NSWorkspace.shared.open(fullDiskAccessSettingsURL) }
                }
            }
        }

        // 輸入監控與輔助使用是給 Steam 本體的，分開一區，避免使用者把它也給了 SteamInputMac
        Section("Steam 的權限") {
            ItemRow(dot: model.inputMonitoring == .granted ? .ok : model.inputMonitoring == .denied ? .error
                        : model.inputMonitoring == .unknown ? .warning : .inactive,
                    title: L("輸入監控"), detail: inputMonitoringDetail) {
                if model.inputMonitoring == .denied || model.inputMonitoring == .unknown {
                    Button("打開系統設定") { NSWorkspace.shared.open(inputMonitoringSettingsURL) }
                }
            }

            ItemRow(dot: model.accessibility == .granted ? .ok : model.accessibility == .denied ? .error
                        : model.accessibility == .unknown ? .warning : .inactive,
                    title: L("輔助使用"), detail: accessibilityDetail) {
                if model.accessibility == .denied || model.accessibility == .unknown {
                    Button("打開系統設定") { NSWorkspace.shared.open(accessibilitySettingsURL) }
                }
            }

            ItemRow(title: L("控制器權限"), detail: L("清除 Steam 的控制器權限，讓 macOS 重新詢問授權。")) {
                Button("重設") { model.resetSteamPermissions() }
                    .disabled(model.busy)
            }
        }
    }
}

struct LogPage: View {
    @ObservedObject var model: InstallerModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(model.log.isEmpty ? L("執行紀錄會顯示在這裡。") : model.log)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(model.log.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(16)
                Color.clear.frame(height: 1).id("bottom")
            }
            .onChange(of: model.log) { proxy.scrollTo("bottom") }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([Paths.log])
                } label: {
                    Label("顯示紀錄檔", systemImage: "folder")
                }
                .help("在 Finder 顯示 \(Paths.log.lastPathComponent)")
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var model = InstallerModel()
    @State private var page: Page? = .status

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $page) { p in
                Label(p.title, systemImage: p.icon).tag(p)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
        } detail: {
            Group {
                switch page ?? .status {
                case .status: StatusPage(model: model)
                case .log: LogPage(model: model)
                }
            }
            .navigationTitle((page ?? .status).title)
            .toolbar {
                ToolbarItem {
                    Button {
                        model.refresh()
                        model.checkPermissions()
                        model.checkLatest()
                    } label: {
                        Label("重新整理", systemImage: "arrow.clockwise")
                    }
                    .help("重新檢查狀態與權限")
                }
            }
        }
        .frame(minWidth: 820, minHeight: 640)
    }
}

@main
struct InstallerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("SteamInputMac") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
