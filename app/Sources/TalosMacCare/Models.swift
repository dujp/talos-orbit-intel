import Foundation

// 侧栏、驾驶舱快捷入口与菜单栏共用同一个目的地。
enum SidebarPage: Hashable {
    case cockpit, monitor, clean, ai, insights, disk(DiskSubMode), apps(AppsSubTab), settings

    var sidebarItem: SidebarPage {
        switch self {
        case .apps(.orphans), .apps(.startup): .apps(.uninstall)
        case .apps(.updates): .apps(.devTools)
        default: self
        }
    }

    var title: String {
        switch self {
        case .cockpit: "概览"
        case .monitor: "系统监测"
        case .insights: "存储体检"
        case .ai: "AI 生态管家"
        case .clean: "缓存清理"
        case .disk(let mode): mode.title
        case .apps(let tab): tab.title
        case .settings: "设置"
        }
    }

    var symbolName: String {
        switch self {
        case .cockpit: "macbook"
        case .monitor: "waveform.path.ecg"
        case .insights: "chart.xyaxis.line"
        case .ai: "sparkles.rectangle.stack"
        case .clean: "sparkles"
        case .disk(.sunburst): "internaldrive"
        case .disk(.artifacts): "shippingbox"
        case .apps(.uninstall): "square.grid.2x2"
        case .apps(.orphans): "archivebox"
        case .apps(.devTools): "hammer"
        case .apps(.ports): "network"
        case .apps(.startup): "power"
        case .apps(.updates): "arrow.down.circle"
        case .settings: "gearshape"
        }
    }
}

enum MonitorMetric: String, CaseIterable, Identifiable {
    case cpu = "CPU", memory = "内存", network = "网络"
    var id: String { rawValue }
}

enum DiskSubMode: String, CaseIterable, Identifiable {
    case sunburst, artifacts
    var id: String { rawValue }
    var title: String { self == .sunburst ? "磁盘地图" : "构建产物" }
}

enum AppsSubTab: String, CaseIterable, Identifiable {
    case uninstall, orphans, devTools, ports, startup, updates
    var id: String { rawValue }
    var title: String { switch self { case .uninstall: "应用管理"; case .orphans: "孤立残留"; case .devTools: "开发工具"; case .ports: "端口管理"; case .startup: "启动项"; case .updates: "更新中心" } }
}

struct EngineErrorBody: Decodable { let code, message: String; let retryable: Bool? }
struct EngineResponse<T: Decodable>: Decodable { let ok: Bool; let protocolVersion: Int; let operation: String; let jobId: String?; let generatedAt: String; let data: T?; let error: EngineErrorBody? }
struct ProgressEvent: Decodable { let type, jobId, phase, timestamp: String; let sequence, completed, total: UInt64; let currentTitle, message: String? }
struct GateStatus: Decodable { let locked, staleFromPreviousBoot: Bool; let planId, jobId, reason: String? }

struct SystemStatusSnapshot: Decodable {
    let sampledAt, hostName, osVersion: String
    let cpu: CpuMetric; let gpu: GpuMetric; let memory: MemoryMetric; let battery: BatteryMetric
    let disk: DiskMetric; let network: NetworkMetric; let thermal: ThermalMetric
    let topCpuProcesses, topMemoryProcesses: [ProcessEntry]
    let highCpuAlert: Bool; let warnings: [String]
}
struct CpuMetric: Decodable { let brand: String; let usagePercent, loadAvg1m, loadAvg5m, loadAvg15m: Double; let logicalCores: Int; let physicalCores: Int? }
struct GpuMetric: Decodable { let model: String?; let utilizationPercent, rendererPercent: Double? }
struct MemoryMetric: Decodable { let totalBytes, usedBytes, availableBytes, swapTotalBytes, swapUsedBytes: UInt64; let usagePercent: Double }
struct BatteryMetric: Decodable { let present: Bool; let levelPercent, healthPercent, temperatureCelsius: Double?; let isCharging, externalConnected: Bool?; let cycleCount, designCapacityMah, maxCapacityMah, timeRemainingMins: Int? }
struct DiskMetric: Decodable { let mountPoint: String; let totalBytes, availableBytes, usedBytes: UInt64; let usagePercent: Double }
struct NetworkMetric: Decodable { let rxBytesPerSec, txBytesPerSec: UInt64; let activeInterface: String? }
struct ThermalMetric: Decodable { let cpuTempCelsius, batteryTempCelsius: Double?; let fanRpm: Int?; let note: String? }
struct ProcessEntry: Decodable, Identifiable { let pid: UInt32; let name: String; let cpuPercent: Double; let memoryBytes: UInt64; let exePath: String?; var id: UInt32 { pid } }

/// 仅保留回看用的数值和进程名。记录不包含主机名、路径，也不写入磁盘。
struct MonitorSample: Identifiable {
    static let capacity = 40

    struct Process: Identifiable {
        let id: UInt32
        let name: String
        let cpuPercent: Double
        let memoryBytes: UInt64

        init(_ entry: ProcessEntry) {
            id = entry.pid
            name = entry.name
            cpuPercent = entry.cpuPercent
            memoryBytes = entry.memoryBytes
        }
    }

    // 不能用数组下标或格式化后的时分秒标识采样，滚动窗口会移位，重连也可能同秒采样。
    let id = UUID()
    let time: Date?
    let cpuPercent, load1m, load5m: Double
    let memory: MemoryMetric
    let network: NetworkMetric
    private let byCPU, byMemory: [Process]

    init(_ snapshot: SystemStatusSnapshot) {
        time = (try? Date(snapshot.sampledAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(snapshot.sampledAt, strategy: .iso8601))
        cpuPercent = snapshot.cpu.usagePercent
        load1m = snapshot.cpu.loadAvg1m
        load5m = snapshot.cpu.loadAvg5m
        memory = snapshot.memory
        network = snapshot.network
        byCPU = snapshot.topCpuProcesses.prefix(10).map(Process.init)
        byMemory = snapshot.topMemoryProcesses.prefix(10).map(Process.init)
    }

    func reading(_ metric: MonitorMetric) -> Double {
        switch metric {
        case .cpu: cpuPercent
        case .memory: memory.usagePercent
        case .network: Double(network.rxBytesPerSec)
        }
    }

    func processes(_ metric: MonitorMetric) -> [Process] {
        switch metric {
        case .cpu: byCPU
        case .memory: byMemory
        case .network: []  // 引擎提供整机吞吐量，不能归因于单个进程。
        }
    }
}

struct DiskEntry: Decodable, Identifiable { let id, name, path: String; let isDir, protected: Bool; let bytes, fileCount, permissionGaps: UInt64; let percentOfParent: Double; let protectedReason: String?; var exclusiveBytes, sharedBytes, allocatedBytes, logicalBytes, unknownBytes, hardLinkDuplicates: UInt64? }
struct DiskScanResult: Decodable { let rootPath, accountingNote: String; let totalBytes, totalFiles, permissionGaps: UInt64; let gapSamples: [String]; let entries: [DiskEntry]; let cancelled: Bool; var totalExclusiveBytes, totalSharedBytes, totalAllocatedBytes, totalLogicalBytes, totalUnknownBytes, hardLinkDuplicates: UInt64?; var scannedAt: String?; var fromCache, cacheMiss, missingOnDisk: Bool? }

struct InstalledApp: Decodable, Identifiable { let id, name, bundleId, version, path: String; let bytes: UInt64; let running, protected: Bool; let protectedReason: String? }
struct AppsListPayload: Decodable { let apps: [InstalledApp] }
struct DevToolEntry: Decodable, Identifiable { let id, name, category, version, path, manager: String; var latestVersion: String?; let brewFormula: String?; var hasUpdate: Bool }
struct DevToolsPayload: Decodable { let tools: [DevToolEntry] }
struct StartupEntry: Decodable, Identifiable { let id, label, path, domain, reason: String; let program: String?; let enabled, manageable, programExists: Bool }
struct StartupListPayload: Decodable { let items: [StartupEntry] }
struct DevPortEntry: Decodable, Identifiable { let id, processName, address, category, reason: String; let pid: UInt32; let port: UInt16; let memoryBytes: UInt64; let cpuPercent: Double; let manageable: Bool; let stopToken: String?; var family: String? }
struct DevPortsPayload: Decodable { let ports: [DevPortEntry] }
struct StopProcessResult: Decodable { let pid: UInt32; let ok: Bool; let message: String }

struct AiAssetEntry: Decodable, Identifiable {
    let id, name, category, path, note: String
    let bytes: UInt64
    let protected: Bool
    var appId: String? = nil
    var safetyTier: SafetyTier? = nil
    var aiCategory: AiCategory? = nil
}

struct AiAssetAuditReport: Decodable {
    let protectedBytes, cleanableBytes, totalBytes: UInt64
    var safeCacheBytes: UInt64? = nil
    var reviewSlimBytes: UInt64? = nil
    let items: [AiAssetEntry]
    var profiles: [AiAppProfile]? = nil

    /// 优先使用 Rust 引擎聚合好的 `profiles`，兼容旧协议或测试夹具时自动回退聚合。
    var resolvedProfiles: [AiAppProfile] {
        if let profiles, !profiles.isEmpty { return profiles }
        guard !items.isEmpty else { return [] }
        let grouped = Dictionary(grouping: items) { $0.appId ?? $0.category }
        return grouped.map { key, list in
            let storageItems = list.map { entry in
                let tier = entry.safetyTier ?? (entry.protected ? .protectedAsset : .safeCache)
                return AiStorageItem(
                    id: entry.id, ruleId: entry.id, title: entry.name,
                    plainHint: entry.note.isEmpty ? tier.plainDescription : entry.note,
                    path: entry.path, bytes: entry.bytes, tier: tier, protected: entry.protected
                )
            }
            let safe = storageItems.filter { $0.tier == .safeCache }.reduce(0) { $0 + $1.bytes }
            let review = storageItems.filter { $0.tier == .reviewSlim }.reduce(0) { $0 + $1.bytes }
            let locked = storageItems.filter { $0.tier == .protectedAsset }.reduce(0) { $0 + $1.bytes }
            return AiAppProfile(
                id: key, displayName: key, vendor: "本机 AI 资产",
                category: list.first?.aiCategory ?? .localHarness,
                iconSymbol: "sparkles", isHeuristic: false,
                safeCacheBytes: safe, reviewSlimBytes: review, protectedBytes: locked,
                totalBytes: safe + review + locked, items: storageItems
            )
        }.sorted { $0.totalBytes > $1.totalBytes }
    }
}
struct UserSettingsPayload: Decodable { let customProtectedPaths: [String] }

struct PlanItemMetadata: Decodable {
    let targetVersion, currentVersion, token, provider: String?
    var ruleId: String? = nil
    var sourcePath, sha256: String?
    var fileBytes: UInt64? = nil
    var appId: String? = nil
    var safetyTier: String? = nil
    var aiCategory: String? = nil
    var plainHint: String? = nil
}
struct PlanItem: Decodable, Identifiable {
    let id, title, category: String; let group, path, reason: String?; let bytes: UInt64
    let protected, selectedByDefault, requiresAdmin: Bool
    let metadata: PlanItemMetadata?
}
struct PlanPayload: Decodable, Identifiable {
    let planId, kind, effect: String; let expiresInSecs, totalBytes: UInt64; let items: [PlanItem]; let warnings: [String]
    var id: String { planId }
    var effectSummary: String {
        switch effect {
        case "deduplicate": "使用 APFS 写时复制保留两个独立路径。将再次核对内容与权限，修改任一文件不会改动另一份。"
        case "trash": "所选项目会安全移入废纸篓，可在 Finder 随时恢复。"
        case "update": "由本机 Homebrew 执行版本绑定更新；更新前请退出对应应用。"
        case "enable-startup": "仅启用所选的当前用户域启动项，并核实持久状态。"
        case "disable-startup": "仅停用所选的当前用户域启动项（不删除 plist），并核实持久状态。"
        default: "仅执行你已勾选确认的项目。"
        }
    }
}
struct ExecutionItemResult: Decodable, Identifiable {
    let id, title, status, message: String; let bytes: UInt64
    var statusLabel: String { switch status { case "success": "已完成"; case "skipped": "已跳过"; case "cancelled": "已停止"; case "partial": "部分完成"; default: "失败" } }
}
struct ExecutionSummary: Decodable, Identifiable {
    let planId, kind, journalPath: String; let results: [ExecutionItemResult]
    let succeeded, skipped, failed, cancelled, partial: Int; let reclaimedBytes: UInt64; let replayAllowed: Bool
    var id: String { planId }
}
