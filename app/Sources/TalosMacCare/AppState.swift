import AppKit
import Foundation
import SwiftUI

enum AppIconVariant: String, CaseIterable, Identifiable {
    case ring
    case orbit
    case classic
    case happy
    case radar
    case gem
    case wedge

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ring: return "TALOS 环"
        case .orbit: return "经典星轨"
        case .classic: return "纯净待机"
        case .happy: return "微笑守护"
        case .radar: return "扫描巡检"
        case .gem: return "菱形晶核"
        case .wedge: return "三角先锋"
        }
    }

    var subtitle: String {
        switch self {
        case .ring: return "正式标志 · 单色"
        case .orbit: return "Orbit 星环 · 奶油白球"
        case .classic: return "原版极简炭黑"
        case .happy: return "笑眼 · 暖光微腮"
        case .radar: return "圆睁 · 科技青环"
        case .gem: return "Gem 晶核 · 紫电环"
        case .wedge: return "Wedge 轮廓 · 琥珀光"
        }
    }

    private static var appImageCache: [AppIconVariant: NSImage] = [:]
    private static var menuBarImageCache: [AppIconVariant: NSImage] = [:]

    var appIconImage: NSImage? {
        if let cached = Self.appImageCache[self] { return cached }
        guard let url = Self.locateIconURL(fileName: "icon-\(rawValue).png"),
              let img = NSImage(contentsOf: url) else { return nil }
        Self.appImageCache[self] = img
        return img
    }

    var menuBarIconImage: NSImage? {
        if let cached = Self.menuBarImageCache[self] { return cached }
        guard let url = Self.locateIconURL(fileName: "menubar-\(rawValue).png"),
              let img = NSImage(contentsOf: url) else { return nil }
        img.isTemplate = true
        img.size = NSSize(width: 18, height: 18)
        Self.menuBarImageCache[self] = img
        return img
    }

    static func locateIconURL(fileName: String) -> URL? {
        if let res = Bundle.main.resourceURL {
            let bundled = res.appendingPathComponent("AppIcons/\(fileName)")
            if FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        }
        let devPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Resources/AppIcons/\(fileName)")
        if FileManager.default.fileExists(atPath: devPath.path) { return devPath }
        return nil
    }
}

enum OrbitAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    static var saved: Self {
        let defaults = UserDefaults.standard
        return resolve(preference: defaults.string(forKey: "orbit.appearance"),
                       legacyDark: defaults.object(forKey: "orbit.isDarkMode") as? Bool)
    }

    static func resolve(preference: String?, legacyDark: Bool?) -> Self {
        if let preference, let choice = Self(rawValue: preference) { return choice }
        if let legacyDark { return legacyDark ? .dark : .light }
        return .light
    }
}

@MainActor
final class AppState: ObservableObject {
    let engine = EngineClient()
    @Published var insights = InsightState()
    @Published var aiEcosystem = AiEcosystemStore()
    var samplingTask: Task<Void, Never>?

    @Published var selectedPage: SidebarPage = .cockpit {
        didSet { if selectedPage != oldValue { confirmationTicket = nil } }
    }
    @Published var appearance = OrbitAppearance.saved {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: "orbit.appearance") }
    }
    @Published var systemScheme: ColorScheme = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    var isDarkMode: Bool { (appearance.scheme ?? systemScheme) == .dark }

    @Published var selectedIconVariant: AppIconVariant = {
        let raw = UserDefaults.standard.string(forKey: "orbit.iconVariant") ?? AppIconVariant.ring.rawValue
        return AppIconVariant(rawValue: raw) ?? .ring
    }() {
        didSet {
            UserDefaults.standard.set(selectedIconVariant.rawValue, forKey: "orbit.iconVariant")
            applyAppIcon()
        }
    }
    @Published var useTalosBallMenuBarIcon: Bool = UserDefaults.standard.object(forKey: "orbit.useTalosBallMenuBarIcon") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useTalosBallMenuBarIcon, forKey: "orbit.useTalosBallMenuBarIcon") }
    }
    var theme: TalosTheme { TalosTheme.load(isDark: isDarkMode) }

    func applyAppIcon() {
        // 默认主题使用包内 ICNS，让 Dock 和 Finder 采用相同的系统外观。
        if selectedIconVariant == .ring {
            NSApplication.shared.applicationIconImage = nil
        } else if let img = selectedIconVariant.appIconImage {
            NSApplication.shared.applicationIconImage = img
        }
    }

    @Published var gateStatus: GateStatus?
    @Published var bannerError: String?
    @Published var toastMessage: String?

    @Published var status: SystemStatusSnapshot?
    @Published private(set) var monitorSamples: [MonitorSample] = []
    var cpuHistory: [Double] { monitorSamples.map(\.cpuPercent) }
    var memHistory: [Double] { monitorSamples.map(\.memory.usagePercent) }
    var rxHistory: [Double] { monitorSamples.map { Double($0.network.rxBytesPerSec) / 1024 } }
    var txHistory: [Double] { monitorSamples.map { Double($0.network.txBytesPerSec) / 1024 } }
    @Published var isWatchingStatus = false
    private var monitorSession: UUID?
    @Published var isRefreshingStatus = false
    @Published var monitorIntervalMs: Int = {
        let saved = UserDefaults.standard.integer(forKey: "orbit.monitorIntervalMs")
        return (1000...15000).contains(saved) ? saved : 2500
    }() {
        didSet { UserDefaults.standard.set(monitorIntervalMs, forKey: "orbit.monitorIntervalMs") }
    }
    @Published var monitorMetric: MonitorMetric = .cpu

    @Published var cleanPlan: PlanPayload?
    @Published var selectedCleanIds: Set<String> = []
    @Published var isScanningClean = false
    // 单一状态所有者：aiAudit 从 AiEcosystemStore 派生，避免双状态源漂移。
    var aiAudit: AiAssetAuditReport? { aiEcosystem.report }
    @Published var isAuditingAi = false
    @Published var customProtectedPaths: [String] = []
    @Published private(set) var savingProtection = false
    @Published var growthPreferences: GrowthPreferences?
    @Published var isUpdatingHistory = false

    var diskMode: DiskSubMode {
        if case .disk(let mode) = selectedPage { return mode }
        return .sunburst
    }
    @Published var diskPath = NSHomeDirectory()
    @Published var diskTrail = [NSHomeDirectory()]
    @Published var diskResult: DiskScanResult?
    @Published var isScanningDisk = false
    @Published var diskScanJobId: String?
    @Published var selectedDiskPaths: Set<String> = [] {
        didSet { if selectedDiskPaths != oldValue { confirmationTicket = nil } }
    }

    @Published var artifactsPlan: PlanPayload?
    @Published var selectedArtifactIds: Set<String> = []
    @Published var isScanningArtifacts = false

    var appsSubTab: AppsSubTab {
        get {
            if case .apps(let tab) = selectedPage { return tab }
            return .uninstall
        }
        set { selectedPage = .apps(newValue) }
    }
    @Published var appsBubbleMode = false
    @Published var installedApps: [InstalledApp] = []
    @Published var selectedAppPaths: Set<String> = [] {
        didSet { if selectedAppPaths != oldValue { confirmationTicket = nil } }
    }
    @Published var isLoadingApps = false
    @Published var appSearchText = ""
    @Published var orphansPlan: PlanPayload?
    @Published var selectedOrphanIds: Set<String> = []
    @Published var isScanningOrphans = false

    @Published var devTools: [DevToolEntry] = []
    @Published var isLoadingDevTools = false
    @Published var devPorts: [DevPortEntry] = []
    @Published var isLoadingPorts = false
    @Published var startupEntries: [StartupEntry] = []
    @Published var isLoadingStartup = false
    @Published var updatesPlan: PlanPayload?
    @Published var selectedUpdateIds: Set<String> = []
    @Published var isScanningUpdates = false

    private var confirmationTicket: UUID?
    @Published var pendingConfirmPlan: PlanPayload?
    @Published var pendingConfirmIds: [String] = []
    @Published var isExecutingMutation = false
    @Published var activeMutationJobId: String?
    @Published var activeProgress: ProgressEvent?
    @Published var latestExecutionSummary: ExecutionSummary?

    private var didBootstrap = false

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true
        applyAppIcon()
        refreshGateStatus()
        startLiveMonitor()
        scheduleGrowth()
        // 优先获取首页的缓存统计，再预加载其余只读列表。
        Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            loadUserSettings()
            scanClean()
            auditAiAssets()
            loadInstalledApps()
            loadDevPorts()
            loadGrowthPreferences()
        }
    }

    func shutdown() { samplingTask?.cancel(); engine.terminateAll() }
    func refreshGateStatus() { Task { if let gs: GateStatus = try? await engine.run(operation: "gate-status") { gateStatus = gs } } }
    func runSmartCheckup() { scanClean(); auditAiAssets(); scanBuildArtifacts(); loadDevPorts() }

    private func fetch<T: Decodable>(_ op: String, payload: [String: Any] = [:], flag: ReferenceWritableKeyPath<AppState, Bool>, onSuccess: @escaping (T) -> Void) {
        guard !self[keyPath: flag] else { return }
        self[keyPath: flag] = true; bannerError = nil
        Task {
            defer { self[keyPath: flag] = false }
            do { onSuccess(try await engine.run(operation: op, payload: payload)) }
            catch { bannerError = error.localizedDescription }
        }
    }

    private var canPresentConfirmation: Bool {
        pendingConfirmPlan == nil && latestExecutionSummary == nil && !savingProtection && !isExecutingMutation && gateStatus?.locked != true
    }

    func presentConfirmation(_ plan: PlanPayload, selection: Set<String>? = nil) {
        guard canPresentConfirmation else { return }
        confirmationTicket = nil
        let ids = plan.items.filter { !$0.protected && (selection?.contains($0.id) ?? true) }.map(\.id)
        guard !ids.isEmpty else {
            bannerError = "没有可操作的项目，请刷新列表后重新选择。"
            return
        }
        pendingConfirmIds = ids
        pendingConfirmPlan = plan
    }

    private func prepareConfirm(_ op: String, payload: [String: Any]) {
        guard canPresentConfirmation else { return }
        // 仅接受最后一次请求。切页或修改勾选后，即使恢复原选择也不重用旧回包。
        let ticket = UUID()
        confirmationTicket = ticket
        bannerError = nil
        Task {
            guard confirmationTicket == ticket else { return }
            defer { if confirmationTicket == ticket { confirmationTicket = nil } }
            do {
                let plan: PlanPayload = try await engine.run(operation: op, payload: payload)
                guard confirmationTicket == ticket else { return }
                presentConfirmation(plan)
            } catch {
                if confirmationTicket == ticket { bannerError = error.localizedDescription }
            }
        }
    }

    // 1. 遥测
    func refreshStatusOnce() { fetch("status", flag: \.isRefreshingStatus) { self.recordStatus($0) } }
    func startLiveMonitor() {
        guard !isWatchingStatus else { return }
        // 切换采样间隔时，上一条监测流可能稍后才发出停止通知。
        let session = UUID()
        monitorSession = session
        isWatchingStatus = true
        engine.startStatusWatch(intervalMs: monitorIntervalMs, onSnapshot: { [weak self] snapshot in
            Task { @MainActor in
                guard let self, self.monitorSession == session else { return }
                self.recordStatus(snapshot)
            }
        }, onStop: { [weak self] in
            Task { @MainActor in
                guard let self, self.monitorSession == session else { return }
                self.monitorSession = nil
                self.isWatchingStatus = false
                self.bannerError = EngineClient.cachedEngineBinary == nil
                    ? "未找到监测引擎，请检查应用是否完整。"
                    : "实时监测已中断，请重新连接。"
            }
        })
    }
    func updateMonitorInterval(_ ms: Int) {
        monitorIntervalMs = ms
        if isWatchingStatus {
            stopLiveMonitor()
            startLiveMonitor()
        }
    }
    func stopLiveMonitor() {
        monitorSession = nil
        engine.stopStatusWatch()
        isWatchingStatus = false
    }
    func recordStatus(_ s: SystemStatusSnapshot) {
        var samples = monitorSamples
        if samples.count == MonitorSample.capacity { samples.removeFirst() }
        samples.append(MonitorSample(s))
        monitorSamples = samples
        status = s
    }

    // 2. 空间气泡
    func scanClean() {
        guard !isScanningClean else { return }
        cleanPlan = nil
        selectedCleanIds.removeAll()
        fetch("clean-plan", flag: \.isScanningClean) { (p: PlanPayload) in
            self.cleanPlan = p
            self.selectedCleanIds = Set(p.items.filter { $0.selectedByDefault && !$0.protected }.map(\.id))
        }
    }
    func openCleanConfirm() {
        guard let p = cleanPlan else { return }
        presentConfirmation(p, selection: selectedCleanIds)
    }
    func auditAiAssets() {
        guard !isAuditingAi else { return }
        aiEcosystem.markScanning()
        isAuditingAi = true
        bannerError = nil
        Task {
            defer { isAuditingAi = false }
            do {
                let r: AiAssetAuditReport = try await engine.run(operation: "ai-assets-audit")
                self.aiEcosystem.apply(report: r)
            } catch {
                self.bannerError = error.localizedDescription
                self.aiEcosystem.markFailed(error.localizedDescription)
            }
        }
    }

    /// 一键 AI 减负：仅选中整机「🟢 放心清」的 AI 缓存，经由统一确认门禁执行
    func openSafeAiCleanupConfirm() {
        guard let plan = cleanPlan else {
            scanClean()
            toastMessage = "正在刷新可清理缓存清单，请稍候片刻后再点「一键 AI 减负」。"
            return
        }
        let ids = AiCleanupPolicy.safeAiCleanIds(in: plan)
        guard !ids.isEmpty else {
            toastMessage = "当前没有可一键清理的 AI 缓存，所有 AI 记忆与模型均已锁定保护。"
            return
        }
        presentConfirmation(plan, selection: ids)
    }

    /// 按用户在 AI 生态管家中勾选的规则项发起清理确认（经由单一权威门禁）
    func openSelectedAiCleanupConfirm() {
        guard let plan = cleanPlan else {
            scanClean()
            toastMessage = "正在刷新可清理缓存清单，请稍候片刻后再点「清理」。"
            return
        }
        let wantedRules = aiEcosystem.selectedRuleIds
        let ids = Set(plan.items.compactMap { item -> String? in
            guard !item.protected, let ruleId = item.metadata?.ruleId, wantedRules.contains(ruleId) else { return nil }
            return item.id
        })
        guard !ids.isEmpty else {
            toastMessage = "请先勾选至少一项可清理缓存，受保护的记忆与模型不会参与清理。"
            return
        }
        presentConfirmation(plan, selection: ids)
    }

    /// 针对单个 AI 应用（或单条规则）发起安全清理确认，不绕过全局门禁
    func openAiAppCleanConfirm(appId: String, ruleId: String? = nil, tier: SafetyTier? = nil) {
        guard let plan = cleanPlan else {
            scanClean()
            toastMessage = "正在准备清理计划，请稍候重试。"
            return
        }
        let ids = AiCleanupPolicy.matchingCleanIds(in: plan, appId: appId, ruleId: ruleId, tier: tier)
        guard !ids.isEmpty else {
            toastMessage = "该项目当前无可清理的缓存文件，或已受保护锁定。"
            return
        }
        presentConfirmation(plan, selection: ids)
    }
    func loadUserSettings() {
        Task {
            do {
                let cfg: UserSettingsPayload = try await engine.run(operation: "settings-get")
                customProtectedPaths = cfg.customProtectedPaths
            } catch { bannerError = error.localizedDescription }
        }
    }
    func addCustomProtectedPath() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.allowsMultipleSelection = false
        p.prompt = "加入保护目录"
        if p.runModal() == .OK, let u = p.url {
            var updated = customProtectedPaths
            if !updated.contains(u.path) { updated.append(u.path) }
            saveCustomProtectedPaths(updated)
        }
    }
    func removeCustomProtectedPath(_ path: String) {
        saveCustomProtectedPaths(customProtectedPaths.filter { $0 != path })
    }
    private func saveCustomProtectedPaths(_ paths: [String]) {
        guard !savingProtection, !isExecutingMutation else { return }
        let previous = customProtectedPaths
        savingProtection = true
        Task {
            defer { savingProtection = false }
            do {
                let saved: UserSettingsPayload = try await engine.run(operation: "settings-save", payload: [
                    "customProtectedPaths": paths, "expectedPaths": previous, "confirmEmpty": paths.isEmpty
                ])
                customProtectedPaths = saved.customProtectedPaths
                let expected = paths.map { previous.contains($0) ? $0 : URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
                guard Set(saved.customProtectedPaths) == Set(expected) else {
                    bannerError = "保护范围与提交不一致，请复核。"
                    return
                }
                confirmationTicket = nil
                pendingConfirmPlan = nil
                pendingConfirmIds.removeAll()
                selectedDiskPaths.removeAll()
                selectedArtifactIds.removeAll()
                selectedOrphanIds.removeAll()
                selectedAppPaths.removeAll()
                artifactsPlan = nil; diskCache.removeAll(); diskResult = nil
                aiEcosystem.reset()
                insights.invalidateCopies()
                if insights.job != nil { stopInsight() }
                toastMessage = "已更新自定义保护路径，正在重新扫描安全白名单。"
                scanClean()
                auditAiAssets()
            } catch {
                bannerError = error.localizedDescription
                loadUserSettings()
            }
        }
    }

    // 3. 磁盘旭日轮盘 & 构建产物
    @Published var diskProgress: ProgressEvent?
    private var diskCache: [String: DiskScanResult] = [:]

    func loadCachedDiskIfAvailable() {
        guard diskResult == nil, !isScanningDisk else { return }
        let target = diskPath
        let jobId = "disk-cache-\(UUID().uuidString.prefix(8))"
        diskScanJobId = jobId
        Task {
            defer { if diskScanJobId == jobId { diskScanJobId = nil } }
            do {
                let res: DiskScanResult = try await engine.run(
                    operation: "disk-scan",
                    jobId: jobId,
                    payload: ["path": target, "cacheOnly": true, "forceRefresh": false]
                )
                if diskScanJobId == jobId, !res.cancelled, res.cacheMiss != true {
                    diskCache[target] = res
                    diskResult = res
                }
            } catch {}
        }
    }

    func navigateDisk(to path: String) {
        if let old = diskScanJobId { engine.cancelJob(id: old); diskScanJobId = nil; isScanningDisk = false }
        diskPath = path
        selectedDiskPaths.removeAll()
        bannerError = nil
        if diskTrail.last != path {
            if let idx = diskTrail.firstIndex(of: path) {
                diskTrail = Array(diskTrail.prefix(through: idx))
            } else {
                diskTrail.append(path)
            }
        }
        if let cached = diskCache[path] {
            diskResult = cached
            return
        }
        runDiskScan(target: path, forceRefresh: false)
    }

    func scanDisk(path: String? = nil, forceRefresh: Bool = true) {
        let target = path ?? diskPath
        if forceRefresh {
            let prefix = target == "/" ? "/" : target + "/"
            diskCache = diskCache.filter { k, _ in k != target && !k.hasPrefix(prefix) }
        }
        if diskTrail.last != target {
            if let idx = diskTrail.firstIndex(of: target) { diskTrail = Array(diskTrail.prefix(through: idx)) } else { diskTrail.append(target) }
        }
        runDiskScan(target: target, forceRefresh: forceRefresh)
    }

    private func runDiskScan(target: String, forceRefresh: Bool) {
        if let old = diskScanJobId { engine.cancelJob(id: old) }
        let jobId = "disk-\(UUID().uuidString.prefix(8))"
        diskResult = nil
        diskProgress = nil
        diskScanJobId = jobId; diskPath = target; selectedDiskPaths.removeAll(); isScanningDisk = true; bannerError = nil
        Task {
            defer { if diskScanJobId == jobId { isScanningDisk = false; diskScanJobId = nil; diskProgress = nil } }
            do {
                let res: DiskScanResult = try await engine.run(
                    operation: "disk-scan",
                    jobId: jobId,
                    payload: ["path": target, "forceRefresh": forceRefresh, "cacheOnly": false],
                    onProgress: { [weak self] ev in Task { @MainActor in self?.diskProgress = ev } }
                )
                if diskScanJobId == jobId && !res.cancelled {
                    if res.missingOnDisk == true {
                        diskCache.removeValue(forKey: target)
                    } else {
                        diskCache[target] = res
                    }
                    diskResult = res
                }
            } catch EngineClientError.cancelled { return }
            catch { if diskScanJobId == jobId { bannerError = error.localizedDescription } }
        }
    }
    func goUpDiskDirectory() { guard diskTrail.count > 1 else { return }; diskTrail.removeLast(); if let p = diskTrail.last { navigateDisk(to: p) } }
    func cancelDiskScan() { if let j = diskScanJobId { engine.cancelJob(id: j); diskResult = nil; isScanningDisk = false; diskScanJobId = nil } }
    func chooseDiskDirectory() {
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.prompt = "分析此目录"
        if p.runModal() == .OK, let u = p.url { diskTrail = [u.path]; navigateDisk(to: u.path) }
    }
    func prepareDiskTrashConfirm() {
        guard !isScanningDisk, let result = diskResult, !result.cancelled else { return }
        let paths = result.entries.filter { !$0.protected && selectedDiskPaths.contains($0.path) }.map(\.path)
        guard !paths.isEmpty else { return }
        prepareConfirm("disk-trash-plan", payload: ["root": diskPath, "paths": paths])
    }
    func scanBuildArtifacts() {
        guard !isScanningArtifacts else { return }
        artifactsPlan = nil
        selectedArtifactIds.removeAll()
        fetch("artifacts-plan", flag: \.isScanningArtifacts) { (p: PlanPayload) in
            self.artifactsPlan = p
            self.selectedArtifactIds = Set(p.items.filter { $0.selectedByDefault && !$0.protected }.map(\.id))
        }
    }
    func openArtifactsConfirm() {
        guard let p = artifactsPlan else { return }
        presentConfirmation(p, selection: selectedArtifactIds)
    }

    // 4. 应用、开发工具、端口、启动项、更新
    func loadInstalledApps() {
        if selectedPage == .apps(.uninstall) { confirmationTicket = nil }
        fetch("apps-list", flag: \.isLoadingApps) { (r: AppsListPayload) in self.installedApps = r.apps }
    }
    func prepareUninstallConfirm() {
        guard !isLoadingApps else { return }
        let paths = installedApps.filter {
            !$0.protected && !$0.running && selectedAppPaths.contains($0.path)
        }.map(\.path)
        guard !paths.isEmpty else { return }
        prepareConfirm("uninstall-plan", payload: ["paths": paths])
    }
    func scanOrphans() {
        guard !isScanningOrphans else { return }
        orphansPlan = nil
        selectedOrphanIds.removeAll()
        fetch("orphans-plan", flag: \.isScanningOrphans) { (p: PlanPayload) in
            self.orphansPlan = p
            self.selectedOrphanIds = Set(p.items.filter { $0.selectedByDefault && !$0.protected }.map(\.id))
        }
    }
    func openOrphansConfirm() {
        guard let p = orphansPlan else { return }
        presentConfirmation(p, selection: selectedOrphanIds)
    }
    func loadDevTools() { fetch("dev-tools", flag: \.isLoadingDevTools) { (r: DevToolsPayload) in self.devTools = r.tools; self.mergeUpdatesIntoDevTools() } }
    func loadDevPorts() { fetch("dev-ports", flag: \.isLoadingPorts) { (r: DevPortsPayload) in self.devPorts = r.ports } }
    func loadStartupItems() {
        if selectedPage == .apps(.startup) { confirmationTicket = nil }
        fetch("startup-list", flag: \.isLoadingStartup) { (r: StartupListPayload) in self.startupEntries = r.items }
    }
    func prepareStartupToggle(entry: StartupEntry, enable: Bool) {
        guard !isLoadingStartup, startupEntries.contains(where: {
            $0.id == entry.id && $0.label == entry.label && $0.manageable && $0.enabled != enable
        }) else { return }
        prepareConfirm("startup-plan", payload: ["labels": [entry.label], "enable": enable])
    }
    func stopDevProcess(pid: UInt32, stopToken: String) {
        bannerError = nil
        Task {
            do {
                let res: StopProcessResult = try await engine.run(operation: "stop-dev-process", payload: ["pid": Int(pid), "stopToken": stopToken])
                toastMessage = res.message
                try? await Task.sleep(nanoseconds: 350_000_000)
                loadDevPorts()
            } catch { bannerError = error.localizedDescription }
        }
    }
    func scanAppUpdates() {
        guard !isScanningUpdates else { return }
        updatesPlan = nil
        selectedUpdateIds.removeAll()
        mergeUpdatesIntoDevTools()
        fetch("updates-plan", flag: \.isScanningUpdates) { (p: PlanPayload) in
            self.updatesPlan = p
            self.selectedUpdateIds = Set(p.items.filter { $0.selectedByDefault && !$0.protected }.map(\.id))
            self.mergeUpdatesIntoDevTools()
        }
    }
    func openUpdatesConfirm() {
        guard let p = updatesPlan else { return }
        presentConfirmation(p, selection: selectedUpdateIds)
    }
    private func mergeUpdatesIntoDevTools() {
        var map: [String: String] = [:]
        for item in updatesPlan?.items ?? [] where item.id.hasPrefix("brew-formula-") {
            let name = item.metadata?.token ?? String(item.id.dropFirst("brew-formula-".count))
            if let ver = item.metadata?.targetVersion, !ver.isEmpty {
                map[name] = ver
            } else if let arrow = item.title.range(of: "→ ") {
                map[name] = item.title[arrow.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ") "))
            }
        }
        for i in devTools.indices {
            let latest = devTools[i].brewFormula.flatMap { map[$0] }
            devTools[i].latestVersion = latest
            devTools[i].hasUpdate = latest != nil
        }
    }

    private func isCurrentPlanSnapshot(planId: String, kind: String) -> Bool {
        let current: PlanPayload?
        switch kind {
        case "clean": current = cleanPlan
        case "build-artifacts": current = artifactsPlan
        case "orphans": current = orphansPlan
        case "app-update": current = updatesPlan
        case "deduplicate": current = insights.duplicatePlan
        default: return true
        }
        return current?.planId == planId
    }

    // 5. 统一签名计划执行
    func confirmAndExecutePendingPlan() {
        guard !isExecutingMutation, gateStatus?.locked != true, let plan = pendingConfirmPlan, !pendingConfirmIds.isEmpty else { return }
        let allowed = Set(plan.items.filter { !$0.protected }.map(\.id))
        guard Set(pendingConfirmIds).isSubset(of: allowed) else { return }
        let (planId, kind, ids) = (plan.planId, plan.kind, pendingConfirmIds)
        guard isCurrentPlanSnapshot(planId: planId, kind: kind) else {
            pendingConfirmPlan = nil
            pendingConfirmIds = []
            bannerError = "计划已过期或已重新扫描，请重新核对后再执行。"
            return
        }
        pendingConfirmPlan = nil; pendingConfirmIds = []
        let jobId = "exec-\(UUID().uuidString.prefix(8))"
        isExecutingMutation = true; activeMutationJobId = jobId; activeProgress = nil; bannerError = nil
        Task {
            defer { isExecutingMutation = false; activeMutationJobId = nil; activeProgress = nil; refreshGateStatus() }
            do {
                latestExecutionSummary = try await engine.run(
                    operation: "execute", jobId: jobId, payload: ["planId": planId, "selectedIds": ids],
                    onProgress: { [weak self] ev in Task { @MainActor in self?.activeProgress = ev } }
                )
                switch kind {
                case "deduplicate":
                    insights.invalidateCopies()
                    if selectedPage == .insights && insights.tab == .copies { runInsight() }
                case "clean": scanClean()
                case "build-artifacts": scanBuildArtifacts()
                case "disk-trash": selectedDiskPaths.removeAll(); scanDisk(path: diskPath, forceRefresh: true)
                case "uninstall": selectedAppPaths.removeAll(); loadInstalledApps()
                case "orphans": selectedOrphanIds.removeAll(); scanOrphans()
                case "app-update": scanAppUpdates(); loadDevTools()
                case "startup-enable", "startup-disable": loadStartupItems()
                default: break
                }
            } catch { bannerError = error.localizedDescription }
        }
    }
    func cancelActiveMutation() { if let j = activeMutationJobId { engine.cancelJob(id: j) } }
}
