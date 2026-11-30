// SteamInputMac Installer：圖形介面安裝／修復／解除安裝 SteamInputMac。
// 實際動作交給 app 內附的 patch.sh，介面只負責偵測狀態與呼叫它。
import AppKit
import SwiftUI

let steamBundleID = "com.valvesoftware.steam"
let appManagementSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!
let inputMonitoringSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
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

    /// Steam 用戶端裡的 dylib 回報的「輸入監控」狀態：granted / denied / unknown
    static let inputMonitoring = dataDir.appendingPathComponent("input-monitoring")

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

/// a 是否比 b 新；任一方不是數字版本時，只要不同就視為較新
func isNewer(_ a: String, than b: String) -> Bool {
    guard var x = versionComponents(a), var y = versionComponents(b) else { return a != b }
    let n = max(x.count, y.count)
    x += Array(repeating: 0, count: n - x.count)
    y += Array(repeating: 0, count: n - y.count)
    return x.lexicographicallyPrecedes(y) == false && x != y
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
                cont.resume(throwing: CommandError(message: "\((path as NSString).lastPathComponent) 失敗：\(output)"))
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
        await log("使用已下載的 \(release.version)")
        return dir
    }
    guard let asset = release.dmg else { throw CommandError(message: "這個版本沒有 DMG 可下載") }

    await log("下載 \(asset.name)…")
    let (tmp, response) = try await URLSession.shared.download(from: asset.browser_download_url)
    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
        throw CommandError(message: "下載失敗（HTTP \(http.statusCode)）")
    }
    try fm.createDirectory(at: Paths.downloads, withIntermediateDirectories: true)
    let dmg = Paths.downloads.appendingPathComponent(asset.name)
    try? fm.removeItem(at: dmg)
    try fm.moveItem(at: tmp, to: dmg)
    defer { try? fm.removeItem(at: dmg) }

    let mount = fm.temporaryDirectory.appendingPathComponent("SteamInputMac-\(UUID().uuidString)")
    try fm.createDirectory(at: mount, withIntermediateDirectories: true)
    await log("掛載 DMG…")
    try await runCommand("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen",
                                              "-mountpoint", mount.path])
    do {
        try copyPayload(from: mount, to: dir, version: release.version)
    } catch {
        _ = try? await runCommand("/usr/bin/hdiutil", ["detach", mount.path])
        throw error
    }
    _ = try? await runCommand("/usr/bin/hdiutil", ["detach", mount.path])
    try? fm.removeItem(at: mount)
    return dir
}

/// 從掛載的 DMG 取出安裝程式內附的檔案到 dir
func copyPayload(from mount: URL, to dir: URL, version: String) throws {
    let fm = FileManager.default
    let apps = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil).filter { $0.pathExtension == "app" }
    guard let resources = apps.map({ $0.appendingPathComponent("Contents/Resources") })
        .first(where: { fm.fileExists(atPath: $0.appendingPathComponent("patch.sh").path) }) else {
        throw CommandError(message: "DMG 裡找不到安裝檔案")
    }

    // 先放到暫存資料夾，全部複製成功再換上，避免留下不完整的快取
    let staging = Paths.downloads.appendingPathComponent(".\(version).partial")
    try? fm.removeItem(at: staging)
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    for name in payloadFiles + ["VERSION"] {
        let src = resources.appendingPathComponent(name)
        if fm.fileExists(atPath: src.path) {
            try fm.copyItem(at: src, to: staging.appendingPathComponent(name))
        } else if payloadFiles.contains(name) {
            throw CommandError(message: "DMG 裡缺少 \(name)")
        }
    }
    try? fm.removeItem(at: dir)
    try fm.moveItem(at: staging, to: dir)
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

enum InputMonitoringAccess: String {
    case granted, denied, unknown

    static var current: InputMonitoringAccess? {
        guard let text = try? String(contentsOf: Paths.inputMonitoring, encoding: .utf8) else { return nil }
        return InputMonitoringAccess(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// 重新開啟安裝程式：「App 管理」的授權要重開才生效
func relaunchInstaller() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$0\"", Bundle.main.bundlePath]
    try? process.run()
    NSApp.terminate(nil)
}

var steamIsRunning: Bool {
    NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == steamBundleID }
}

// MARK: - 動作

enum Action: String {
    case install, uninstall

    var title: String { self == .install ? "安裝" : "解除安裝" }
}

@MainActor
final class InstallerModel: ObservableObject {
    @Published var installs: [SteamInstall] = []
    @Published var selected: SteamInstall?
    @Published var log = ""
    @Published var busy = false
    @Published var steamRunning = false
    @Published var fixInstalled = false
    @Published var clientDownloaded = false
    @Published var appManagement: AppManagementAccess = .unknown
    @Published var inputMonitoring: InputMonitoringAccess?
    @Published var installedVersion: String?
    @Published var latest: LatestState = .checking
    /// 最近一次操作的結果，顯示在狀態頁最上面
    @Published var notice: Notice?

    struct Notice {
        let ok: Bool
        let detail: String
        var title: String { ok ? "已完成" : "操作失敗" }
        /// 失敗原因是「App 管理」沒允許
        var needsAppManagement = false
    }

    private var timer: Timer?
    private var activeObserver: NSObjectProtocol?
    /// 上次檢查「App 管理」時選的 Steam.app
    private var checkedTarget: String?

    init() {
        refresh()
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
        checkedTarget = selected?.id
        appManagement = selected.map(checkAppManagement) ?? .unknown
        inputMonitoring = InputMonitoringAccess.current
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
        steamRunning = steamIsRunning
        fixInstalled = Paths.fixInstalled
        clientDownloaded = Paths.clientDownloaded
        installedVersion = Paths.installedVersion
        inputMonitoring = InputMonitoringAccess.current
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

    /// 安裝／重新安裝：GitHub 有較新版本就下載它，否則（或下載失敗時）用安裝程式內附的檔案
    func install() {
        if releaseToDownload != nil { installLatest() } else { run(.install) }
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
            } catch {
                latest = .failed(error.localizedDescription)
            }
        }
    }

    /// 下載最新版並安裝，不需要重新下載安裝程式
    private func installLatest() {
        guard let release = latestRelease else { return }
        busy = true
        append("▶︎ 取得最新版 \(release.version)")
        Task {
            do {
                let dir = try await preparePayload(for: release) { self.append($0) }
                busy = false
                run(.install, from: dir, version: release.version)
            } catch {
                append("⚠️ 取得最新版失敗：\(error.localizedDescription)，改用安裝程式內附的 \(bundledVersion)")
                busy = false
                run(.install)
            }
        }
    }

    func addCustomLocation() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.message = "選擇 Steam.app"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Bundle(url: url)?.bundleIdentifier == steamBundleID else {
            append("⚠️ \(url.lastPathComponent) 不是 Steam。")
            return
        }
        let install = SteamInstall(url: url)
        if !installs.contains(install) { installs.append(install) }
        selected = install
    }

    /// dir 為 nil 時用安裝程式內附的檔案；version 會記錄成安裝的版本
    func run(_ action: Action, from dir: URL? = nil, version: String? = nil) {
        let script = dir?.appendingPathComponent("patch.sh") ?? Bundle.main.url(forResource: "patch", withExtension: "sh")
        guard let target = selected, let script, FileManager.default.fileExists(atPath: script.path) else {
            append("⚠️ 找不到安裝腳本，請重新下載安裝程式。")
            return
        }
        busy = true
        notice = nil
        append("▶︎ \(action.title)\(version.map { " \($0)" } ?? "")：\(target.url.path)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, action.rawValue]
        var env = ProcessInfo.processInfo.environment
        env["STEAM_APP"] = target.url.path
        if let version { env["SIM_VERSION"] = version }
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
                    self.append("✅ \(action.title)完成")
                    self.notice = Notice(ok: true, detail: action == .install ? "SteamInputMac 安裝成功。" : "SteamInputMac 已移除。")
                } else {
                    self.append("❌ \(action.title)失敗（代碼 \(status)）")
                    if status == 3 { self.appManagement = .denied }
                    // patch.sh 失敗時把原因印在最後一行
                    let reason = output.split(separator: "\n").last.map(String.init) ?? "\(action.title)失敗（代碼 \(status)）。"
                    self.notice = status == 3
                        ? Notice(ok: false, detail: "無法寫入檔案。SteamInputMac 需要「App 管理」權限。", needsAppManagement: true)
                        : Notice(ok: false, detail: reason)
                }
                self.busy = false
                self.refresh()
            }
        }
        do {
            try process.run()
        } catch {
            append("❌ 無法執行安裝腳本：\(error.localizedDescription)")
            notice = Notice(ok: false, detail: "無法執行安裝腳本。")
            busy = false
        }
    }

    func restartSteam() {
        guard let target = selected else { return }
        busy = true
        append("▶︎ 重新啟動 Steam")
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == steamBundleID {
            app.terminate()
        }
        Task {
            for _ in 0..<60 where steamIsRunning {
                try? await Task.sleep(for: .milliseconds(500))
            }
            if steamIsRunning {
                append("❌ Steam 沒有結束，請手動結束後再開。")
                notice = Notice(ok: false, detail: "Steam 沒有結束，請手動結束後再開。")
            } else {
                _ = try? await NSWorkspace.shared.openApplication(at: target.url, configuration: .init())
                append("✅ 已重新開啟 Steam")
                notice = Notice(ok: true, detail: "Steam 已重新啟動。")
            }
            busy = false
            refresh()
        }
    }

    /// 清除 Steam 的「輸入監控」授權，讓 macOS 下次 Steam 開手柄時重新詢問
    func resetInputMonitoring() {
        let bundleID = selected.flatMap { Bundle(url: $0.url)?.bundleIdentifier } ?? steamBundleID
        append("▶︎ 重設 Steam 的輸入監控權限")
        Task {
            do {
                try await runCommand("/usr/bin/tccutil", ["reset", "ListenEvent", bundleID])
                try? FileManager.default.removeItem(at: Paths.inputMonitoring)
                append("✅ 已重設輸入監控權限")
                notice = Notice(ok: true, detail: "控制器權限已重設。")
            } catch {
                append("❌ 重設輸入監控權限失敗：\(error.localizedDescription)")
                notice = Notice(ok: false, detail: "無法重設控制器權限。")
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

    var color: Color? {
        switch self {
        case .ok: return .green
        case .warning: return .orange
        case .error: return .red
        case .inactive, .none: return nil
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
                } else if dot == .inactive {
                    Circle().strokeBorder(.secondary, lineWidth: 1).frame(width: 9, height: 9)
                } else {
                    Color.clear
                }
            }
            .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold)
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
    var title: String { self == .status ? "狀態" : "紀錄" }
    var icon: String { self == .status ? "checklist" : "doc.text" }
}

struct StatusPage: View {
    @ObservedObject var model: InstallerModel

    var body: some View {
        Form {
            if let notice = model.notice {
                Section {
                    ItemRow(dot: notice.ok ? .ok : .error, title: notice.title, detail: notice.detail) {
                        if notice.needsAppManagement {
                            Button("打開系統設定") { NSWorkspace.shared.open(appManagementSettingsURL) }
                        }
                    }
                }
            }

            steamSection
            permissionsSection
            uninstallSection
        }
        .formStyle(.grouped)
    }

    // MARK: Steam

    func steamInputMacDetail(patched: Bool) -> String {
        if !model.fixInstalled { return "尚未安裝。" }
        let version = model.installedVersion ?? "版本不明"
        if !patched { return "Steam 已還原，需要重新安裝。" }
        if model.installIsUpdate { return "已安裝 (\(version))，可更新到 \(model.installVersion)。" }
        return "已安裝 (\(version))"
    }

    var steamSection: some View {
        Section("Steam") {
            ItemRow(title: "位置", detail: model.selected?.url.path ?? "找不到 Steam。") {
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
                if model.busy { ProgressView().controlSize(.small) }
                // Steam 更新蓋掉 Steam.app 後會變回未修補，按「安裝」就是重新修補，不需要另外的重新安裝按鈕
                if !patched {
                    Button("安裝") { model.install() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canAct)
                } else if model.installIsUpdate {
                    Button("更新") { model.install() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canAct)
                }
            }

            if !model.clientDownloaded {
                ItemRow(dot: .warning, title: "Steam 用戶端", detail: "尚未下載，請先開啟 Steam 並登入一次。")
            }

            // 只有 Steam 執行中才需要提醒重開
            if model.steamRunning {
                ItemRow(title: "重新啟動 Steam", detail: "Steam 正在執行，重新啟動後才會套用變更。") {
                    Button("重新啟動") { model.restartSteam() }
                        .disabled(model.busy || model.selected == nil)
                }
            }
        }
    }

    // MARK: 解除安裝

    @ViewBuilder var uninstallSection: some View {
        let patched = model.selected?.isPatched ?? false
        if patched || model.fixInstalled {
            Section {
                ItemRow(title: "全部移除",
                        detail: "移除 SteamInputMac 並將 Steam 恢復原狀。") {
                    Button("移除") { model.run(.uninstall) }
                        .disabled(model.selected == nil || model.busy)
                }
            }
        }
    }

    // MARK: 權限

    var appManagementDetail: String {
        switch model.appManagement {
        case .granted: return "已允許。"
        case .denied: return "未允許，無法修改 Steam。允許後請重新開啟。"
        case .noFilePermission: return "沒有寫入 Steam 的檔案權限。"
        case .unknown: return "無法確認。"
        }
    }

    var inputMonitoringDetail: String {
        switch model.inputMonitoring {
        case .granted: return "已允許。"
        case .denied: return "未允許，Steam 偵測不到藍牙手柄。"
        case .unknown: return "尚未詢問，Steam 連上手柄時會詢問。"
        case nil: return model.fixInstalled ? "尚未取得，開啟 Steam 後顯示。" : "安裝後才會檢查。"
        }
    }

    var permissionsSection: some View {
        Section("權限") {
            ItemRow(dot: model.appManagement == .granted ? .ok : .error, title: "App 管理",
                    detail: appManagementDetail) {
                if model.appManagement != .granted && model.appManagement != .noFilePermission {
                    Button("打開系統設定") { NSWorkspace.shared.open(appManagementSettingsURL) }
                }
                if model.appManagement == .denied {
                    Button("重新開啟") { relaunchInstaller() }
                }
            }

            ItemRow(dot: model.inputMonitoring == .granted ? .ok : model.inputMonitoring == .denied ? .error
                        : model.fixInstalled ? .warning : .inactive,
                    title: "Steam 輸入監控", detail: inputMonitoringDetail) {
                if model.inputMonitoring != .granted {
                    Button("打開系統設定") { NSWorkspace.shared.open(inputMonitoringSettingsURL) }
                }
            }

            ItemRow(title: "控制器權限", detail: "清除 Steam 的控制器權限，讓 macOS 重新詢問授權。") {
                Button("重設") { model.resetInputMonitoring() }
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
                Text(model.log.isEmpty ? "執行紀錄會顯示在這裡。" : model.log)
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
