import AppKit
import SwiftUI

/// 仅缩写显示文本。访达定位、选择和执行始终使用引擎返回的原始路径。
func displayPath(_ path: String) -> String {
    let home = NSHomeDirectory()
    if path == home { return "~" }
    return path.replacingOccurrences(of: home + "/", with: "~/")
}

private struct OrbitWindowStyle: ViewModifier {
    @ObservedObject var state: AppState
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .preferredColorScheme(state.appearance.scheme)
            .onChange(of: state.appearance == .system ? scheme : nil, initial: true) { _, value in
                if let value, state.systemScheme != value { state.systemScheme = value }
            }
    }
}

struct MainWindowView: View {
    @ObservedObject var state: AppState
    @State private var showFinder = false
    @State private var showHUD = false

    var body: some View {
        let t = state.theme
        NavigationSplitView {
            OrbitSidebar(state: state)
                .navigationSplitViewColumnWidth(min: 180, ideal: 204, max: 240)
        } detail: {
            VStack(spacing: 0) {
                if let gate = state.gateStatus, gate.locked {
                    banner("lock.fill", gate.reason ?? "修改通道占用中。待当前操作结束后可重新检查。", t.attention, t.attentionSurface, "重新检查") {
                        state.refreshGateStatus()
                    }
                }
                if let error = state.bannerError {
                    banner("exclamationmark.square.fill", error, t.danger, t.dangerSurface, "关闭") {
                        state.bannerError = nil
                    }
                }
                if let message = state.toastMessage {
                    banner("checkmark.circle", message, t.success, t.successSurface, "好") {
                        state.toastMessage = nil
                    }
                }
                Group {
                    switch state.selectedPage {
                    case .cockpit: OverviewView(state: state)
                    case .ai: AiEcosystemView(state: state, store: state.aiEcosystem)
                    case .insights: InsightsView(state: state)
                    case .monitor: MonitorView(state: state)
                    case .clean: CleanView(state: state)
                    case .disk: DiskView(state: state)
                    case .apps: AppsView(state: state)
                    case .settings: SettingsView(state: state)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if state.isExecutingMutation {
                    progressBar(t)
                }
            }
            .navigationTitle(state.selectedPage.sidebarItem.title)
            .background(Color(nsColor: .controlBackgroundColor).ignoresSafeArea())
            .toolbar {
                if state.selectedPage == .cockpit {
                    ToolbarItem(placement: .primaryAction) {
                        Button { state.runSmartCheckup() } label: {
                            Label("重新体检", systemImage: "arrow.clockwise")
                        }
                        .disabled(state.isScanningClean || state.isScanningArtifacts || state.isLoadingPorts || state.isExecutingMutation)
                        .help("重新扫描缓存、构建产物和监听端口")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker("外观", selection: $state.appearance) {
                            ForEach(OrbitAppearance.allCases) { Text($0.label).tag($0) }
                        }.pickerStyle(.inline)
                        Divider()
                        Button("菜单栏速览") { showHUD = true }
                        Button("设置…") { state.selectedPage = .settings }
                    } label: {
                        Label("外观与设置", systemImage: "ellipsis.circle")
                    }
                    .menuIndicator(.hidden)
                    .popover(isPresented: $showHUD) { MenuBarHUDView(state: state, embedded: true) }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showFinder.toggle() } label: {
                        Label("搜索功能", systemImage: "magnifyingglass")
                    }
                    .keyboardShortcut("f", modifiers: .command)
                    .popover(isPresented: $showFinder) { PageFinder(state: state, visible: $showFinder) }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(item: $state.pendingConfirmPlan, onDismiss: {
            if state.pendingConfirmPlan == nil { state.pendingConfirmIds = [] }
        }) { plan in
            PlanConfirmationSheet(
                plan: plan, selectedIds: state.pendingConfirmIds, theme: t,
                blocked: state.gateStatus?.locked == true || state.isExecutingMutation,
                onCancel: { state.pendingConfirmPlan = nil },
                onConfirm: { state.confirmAndExecutePendingPlan() }
            )
        }
        .sheet(item: $state.latestExecutionSummary) { summary in
            ExecutionResultSheet(summary: summary, theme: t, onClose: { state.latestExecutionSummary = nil })
        }
        .modifier(OrbitWindowStyle(state: state))
    }

    private func banner(_ symbol: String, _ message: String, _ color: Color, _ surface: Color, _ button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(displayPath(message)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
            Button(button, action: action).buttonStyle(.borderless).foregroundStyle(color)
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
        .background(surface)
    }

    private func progressBar(_ t: TalosTheme) -> some View {
        HStack(spacing: 14) {
            TalosBallWebView(isDark: state.isDarkMode, emotion: "40", active: true)
                .frame(width: 38, height: 38)
                .allowsHitTesting(false)
            Text("清理中").font(.callout.weight(.semibold)).foregroundStyle(t.accent)
            if let progress = state.activeProgress, progress.total > 0 {
                Text(displayPath(progress.currentTitle ?? progress.message ?? "正在处理"))
                    .lineLimit(1).truncationMode(.middle)
                ProgressView(value: Double(min(progress.completed, progress.total)), total: Double(progress.total))
                    .frame(maxWidth: 240)
                Text("\(progress.completed) / \(progress.total)").monospacedDigit()
            } else {
                ProgressView().controlSize(.small)
                Text("正在准备…")
            }
            Spacer()
            Button("停止") { state.cancelActiveMutation() }
        }
        .padding(.horizontal, 20).padding(.vertical, 8)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Rectangle().fill(t.borderSubtle).frame(height: 1) }
    }
}

/// 获准的 TALOS「环」v5 明暗原件。保持与 Dock 自选图标分离。
private struct OrbitBrand: View {
    let dark: Bool
    var size: CGFloat = 32
    private static let lightMark = mark("TALOS-A-symbol.svg")
    private static let darkMark = mark("TALOS-A-symbol-reverse.svg")

    private static func mark(_ file: String) -> NSImage? {
        AppIconVariant.locateIconURL(fileName: file).flatMap { NSImage(contentsOf: $0) }
    }

    var body: some View {
        HStack(spacing: 10) {
            if let image = dark ? Self.darkMark : Self.lightMark {
                Image(nsImage: image).resizable().interpolation(.high)
                    .scaledToFit().frame(width: size, height: size)
            }
            Text("Orbit").font(.system(size: size * 0.75, weight: .semibold))
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("TALOS Orbit")
    }
}

private struct OrbitSidebar: View {
    @ObservedObject var state: AppState

    private var selection: Binding<SidebarPage?> {
        Binding(get: { state.selectedPage.sidebarItem }, set: { value in
            if let value { state.selectedPage = value }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            OrbitBrand(dark: state.isDarkMode, size: 26)
                .padding(.leading, 19).padding(.top, 12).padding(.bottom, 16)
            List(selection: selection) {
                row(.cockpit)
                row(.ai)
                Section("空间与清理") {
                    row(.clean)
                    row(.insights)
                    row(.disk(.sunburst))
                }
                Section("开发者工具") {
                    row(.disk(.artifacts))
                    row(.apps(.uninstall))
                    row(.apps(.devTools))
                    row(.apps(.ports))
                }
                Section("系统") {
                    row(.monitor)
                }
            }
            .listStyle(.sidebar)

            Button { state.selectedPage = .settings } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape")
                    Text("设置")
                    Spacer()
                    Text("⌘,").font(.callout).foregroundStyle(.secondary)
                }.padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
                    .background(state.selectedPage == .settings ? Color.accentColor.opacity(0.14) : .clear,
                                in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain).keyboardShortcut(",", modifiers: .command)
            .padding(10)
        }
    }

    private func row(_ page: SidebarPage) -> some View {
        Label { Text(page.title) } icon: {
            Image(systemName: page.symbolName).symbolRenderingMode(.hierarchical)
        }
        .tag(page)
    }
}

private struct PageFinder: View {
    @ObservedObject var state: AppState
    @Binding var visible: Bool
    @State private var text = ""
    @FocusState private var focused: Bool
    private let pages: [SidebarPage] = [.cockpit, .monitor, .clean, .disk(.sunburst), .insights, .ai, .disk(.artifacts)]
        + AppsSubTab.allCases.map(SidebarPage.apps) + [.settings]

    private var results: [SidebarPage] {
        pages.filter { text.isEmpty || $0.title.localizedCaseInsensitiveContains(text) ||
            ($0 == .monitor && ["CPU", "GPU", "内存", "网络", "电池"].contains { $0.localizedCaseInsensitiveContains(text) }) }
    }

    var body: some View {
        VStack(spacing: 8) {
            TextField("搜索功能", text: $text).textFieldStyle(.roundedBorder).focused($focused)
                .onSubmit { if let page = results.first { open(page) } }
            if results.isEmpty {
                Text("没有匹配的功能").foregroundStyle(.secondary).padding()
            } else {
                ForEach(results, id: \.self) { page in
                    Button { open(page) } label: {
                        Label(page.title, systemImage: page.symbolName).frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
        .padding(14).frame(width: 248).onAppear { focused = true }
    }

    private func open(_ page: SidebarPage) {
        if page == .monitor {
            if text == "内存" { state.monitorMetric = .memory }
            else if text == "网络" { state.monitorMetric = .network }
            else if text.lowercased() == "cpu" { state.monitorMetric = .cpu }
        }
        state.selectedPage = page
        visible = false
    }
}

private struct AppearanceSample: View {
    let style: OrbitAppearance

    var body: some View {
        ZStack {
            miniature(dark: style == .dark)
            if style == .system {
                miniature(dark: true).mask(alignment: .trailing) { Rectangle().frame(width: 50) }
            }
        }
        .frame(width: 100,height: 62)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }

    private func miniature(dark: Bool) -> some View {
        HStack(spacing: 0) {
            VStack(spacing: 5) {
                HStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { _ in Circle().fill(.gray.opacity(0.58)).frame(width: 3,height: 3) }
                }
                RoundedRectangle(cornerRadius: 2).fill(Color.blue).frame(width: 17, height: 5)
                Spacer(minLength: 2)
            }
            .padding(.top, 9).frame(width: 27)
            .background(dark ? Color(white: 0.23) : Color(white: 0.91))
            OrbitMiniRing(segments: [(.blue,5),(.mint,3),(.purple,2)], size: 32)
                .frame(maxWidth: .infinity)
        }
        .background(dark ? Color(white: 0.13) : .white)
    }
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    @State private var clearGrowth = false
    @State private var shorterPeriod: Int?
    private var t: TalosTheme { state.theme }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                section("外观", icon: "circle.lefthalf.filled") {
                    HStack(spacing: 26) {
                        ForEach(OrbitAppearance.allCases) { style in
                            Button { state.appearance = style } label: {
                                VStack(spacing: 6) {
                                    AppearanceSample(style: style)
                                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(state.appearance == style ? t.primaryBg : t.borderDefault,
                                                          lineWidth: state.appearance == style ? 2.5 : 1))
                                    Text(style.label).font(.callout)
                                        .fontWeight(state.appearance == style ? .semibold : .regular)
                                }
                            }.buttonStyle(.plain).accessibilityLabel(style.label)
                                .accessibilityAddTraits(state.appearance == style ? .isSelected : [])
                        }
                    }.frame(maxWidth: .infinity).accessibilityElement(children: .contain).accessibilityLabel("界面主题")
                    Divider()
                    row("应用图标", "用于 Dock，侧栏始终显示 T 形主标。") {
                        Toggle("同步到菜单栏", isOn: $state.useTalosBallMenuBarIcon)
                            .toggleStyle(.switch)
                    }
                    iconPicker
                }
                section("实时监测", icon: "waveform.path.ecg") {
                    row("后台监测", "暂停后，概览保留最近一次采样。") {
                        Toggle("后台监测", isOn: Binding(
                            get: { state.isWatchingStatus },
                            set: { $0 ? state.startLiveMonitor() : state.stopLiveMonitor() }
                        )).toggleStyle(.switch).labelsHidden()
                    }
                    Divider()
                    row("采样间隔", "采样越频繁，后台能耗越高。") {
                        Picker("采样间隔", selection: Binding(
                            get: { state.monitorIntervalMs }, set: state.updateMonitorInterval
                        )) {
                            Text("1 秒").tag(1000)
                            Text("2.5 秒").tag(2500)
                            Text("5 秒").tag(5000)
                        }.labelsHidden().pickerStyle(.segmented).frame(width: 240)
                    }
                    Divider()
                    row("重新扫描", "刷新缓存、应用、开发工具和监听端口。") {
                        let busy = state.isLoadingApps || state.isLoadingDevTools || state.isLoadingPorts || state.isScanningClean
                        Button(busy ? "刷新中…" : "立即刷新") {
                            state.loadInstalledApps()
                            state.loadDevTools()
                            state.loadDevPorts()
                            state.scanClean()
                        }.disabled(busy || state.isExecutingMutation)
                    }
                }
                safetySection
                DisclosureGroup {
                    Text("通过 Homebrew 安装后，可在终端使用 orbit。").padding(.top, 8)
                    Text("brew tap Hanhan758/talos-orbit https://github.com/Hanhan758/talos-orbit && brew install --cask talos-orbit")
                        .font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(t.sunken, in: RoundedRectangle(cornerRadius: TalosTheme.radiusControl))
                    Text("orbit status  ·  orbit clean --dry-run  ·  orbit orphans --dry-run  ·  orbit ai-audit  ·  orbit ports")
                        .font(.system(size: 13, design: .monospaced)).foregroundStyle(t.textSecondary).textSelection(.enabled)
                } label: {
                    Label("终端命令",systemImage: "terminal").font(.headline)
                }.talosCard(t, padding: 20)
                HStack(spacing: 12) {
                    OrbitBrand(dark: state.isDarkMode, size: 24)
                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                        Text(version).foregroundStyle(t.textSecondary)
                    }
                    Spacer()
                    #if arch(x86_64)
                    Text("SwiftUI  ·  Rust  ·  Intel x86_64").foregroundStyle(t.textSecondary)
                    #elseif arch(arm64)
                    Text("SwiftUI  ·  Rust  ·  Apple Silicon").foregroundStyle(t.textSecondary)
                    #else
                    Text("SwiftUI  ·  Rust  ·  macOS").foregroundStyle(t.textSecondary)
                    #endif
                }
            }
            .padding(24).frame(maxWidth: 1040)
        }
    }

    private var iconPicker: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
            ForEach(AppIconVariant.allCases) { variant in
                let selected = state.selectedIconVariant == variant
                Button {
                    state.selectedIconVariant = variant
                } label: {
                    VStack(spacing: 4) {
                        if let img = variant.appIconImage {
                            Image(nsImage: img).resizable().interpolation(.high).frame(width: 56, height: 56)
                        }
                        Text(variant.title).font(.system(size: 13, weight: selected ? .semibold : .regular))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                    .background(selected ? t.subtle : .clear, in: RoundedRectangle(cornerRadius: TalosTheme.radiusControl))
                    .overlay(alignment: .topTrailing) {
                        if selected {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(t.accent).padding(4)
                        }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(variant.subtitle)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private var safetySection: some View {
        section("保护与操作记录", icon: "lock.shield") {
            row("修改权限", "每份操作计划都需要签名校验，30 分钟内有效。") {
                if let gate = state.gateStatus {
                    Label(gate.locked ? "只读" : "空闲", systemImage: gate.locked ? "lock.fill" : "checkmark.circle")
                        .foregroundStyle(gate.locked ? t.attention : t.success)
                } else {
                    Button("检查状态") { state.refreshGateStatus() }
                }
            }
            Divider()
            if let prefs = state.growthPreferences {
                row("容量历史", prefs.recording ? "自选目录的项目名用本机密钥生成代号。按自然日保留，过期记录在维护时清除。" : "自动记录已暂停，手动采样不保存。") {
                    HStack(spacing: 10) {
                        Toggle("记录容量", isOn: Binding(get: { prefs.recording }, set: { state.changeGrowth(recording: $0) }))
                            .labelsHidden().toggleStyle(.switch)
                        Picker("保留期限",selection: Binding(get: { prefs.keepDays }, set: { days in
                            if days < prefs.keepDays { shorterPeriod = days } else { state.changeGrowth(keepDays: days) }
                        })) {
                            ForEach([7,30,91],id: \.self) { days in Text("\(days) 天").tag(days) }
                        }.labelsHidden().frame(width: 92)
                        Button("清除历史…") { clearGrowth = true }
                    }.disabled(state.isUpdatingHistory || state.isExecutingMutation || state.insights.activeTab == .growth)
                }
                .alert("清除 Orbit 容量历史？", isPresented: $clearGrowth) {
                    Button("取消",role:.cancel) {}
                    Button("清除历史",role:.destructive) { state.changeGrowth(clear:true) }
                } message: { Text("清除所有范围的容量采样，不会移除源文件或会话。此操作无法撤销。") }
                .alert("缩短历史保留时间？",isPresented:Binding(get:{shorterPeriod != nil},set:{if !$0 {shorterPeriod=nil}}),presenting:shorterPeriod) { days in
                    Button("取消", role:.cancel) {}
                    Button("保留最近 \(days) 天", role:.destructive) { state.changeGrowth(keepDays:days) }
                } message: { _ in Text("较早的容量采样将清除，原文件不受影响。") }
                Divider()
            }
            row("保护目录", "跳过记忆库、对话、配置、凭据和模型权重。最近 7 天活跃的项目默认不勾选。") {
                Button("添加目录") { state.addCustomProtectedPath() }
            }
            ForEach(state.customProtectedPaths, id: \.self) { path in
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.gearshape").foregroundStyle(t.accent)
                    Text(displayPath(path)).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                    Spacer()
                    Button("移除保护") { state.removeCustomProtectedPath(path) }
                        .help("此目录将不再受自定义保护，文件仍保留在原处。")
                }
            }
            Divider()
            row("审计日志", "在访达中查看每次操作的记录。") {
                Button("打开日志目录") {
                    let url = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("Library/Application Support/TALOS Orbit/private/journals")
                    do {
                        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        if !NSWorkspace.shared.open(url) { state.bannerError = "访达未能打开日志目录。" }
                    } catch { state.bannerError = error.localizedDescription }
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(title, systemImage: icon).font(.system(size: 16, weight: .semibold))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .talosCard(t, padding: 20)
    }

    private func row<Control: View>(_ title: String, _ detail: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.system(size: 13)).foregroundStyle(t.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            control().fixedSize()
        }
    }
}

struct MenuBarHUDView: View {
    @ObservedObject var state: AppState
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let t = state.theme
        VStack(spacing: 16) {
            HStack {
                OrbitBrand(dark: state.isDarkMode, size: 24)
                Spacer()
                if !state.isWatchingStatus {
                    Button("恢复监测") { state.startLiveMonitor() }
                } else if let snap = state.status {
                    Label(formatRate(snap.network.rxBytesPerSec), systemImage: "arrow.down")
                        .monospacedDigit().foregroundStyle(t.textSecondary)
                }
            }
            if let snap = state.status {
                HStack {
                    meter("CPU", snap.cpu.usagePercent, .blue)
                    meter("内存", snap.memory.usagePercent, .purple)
                    meter("磁盘", snap.disk.usagePercent, t.viz(4))
                }
                if !state.isWatchingStatus {
                    Label("监测已暂停，显示上次采样", systemImage: "pause.circle").foregroundStyle(t.textSecondary)
                }
            } else if state.isWatchingStatus {
                ProgressView("正在连接…").controlSize(.small)
            } else {
                Text("暂时没有监测数据").foregroundStyle(t.textSecondary)
            }
            Divider()
            MenuBarAiCompactSection(state: state, store: state.aiEcosystem, showMain: showMain)
            Divider()
            HStack(spacing: 8) {
                Button(embedded ? "系统监测" : "打开主窗口") {
                    if embedded { state.selectedPage = .monitor }
                    showMain()
                }.buttonStyle(.borderedProminent)
                Button("查端口") {
                    if state.selectedPage == .apps(.ports) { state.loadDevPorts() }
                    state.selectedPage = .apps(.ports)
                    showMain()
                }
                Spacer()
                if embedded {
                    Button("关闭") { dismiss() }.buttonStyle(.borderless)
                } else {
                    Button("退出") { state.shutdown(); NSApp.terminate(nil) }.buttonStyle(.borderless)
                }
            }
        }
        .padding(18).frame(width: 316).orbitGlass(t, radius: 22)
        .modifier(OrbitWindowStyle(state: state))
    }

    private func meter(_ name: String, _ value: Double, _ color: Color) -> some View {
        VStack(spacing: 8) {
            CircularGaugeRing(value: value / 100, primaryColor: color, lineWidth: 4,
                              centerTitle: String(format: "%.0f%%", value), theme: state.theme)
                .frame(width: 56, height: 56)
            Text(name).foregroundStyle(state.theme.textSecondary)
        }.frame(maxWidth: .infinity).accessibilityElement(children: .combine)
    }

    private func showMain() {
        if embedded { dismiss(); return }
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "main-window")
    }
}

/// 单独观察嵌套的 AiEcosystemStore，确保菜单栏 HUD 随 AI 扫描结果实时刷新。
private struct MenuBarAiCompactSection: View {
    @ObservedObject var state: AppState
    @ObservedObject var store: AiEcosystemStore
    let showMain: () -> Void

    var body: some View {
        let t = state.theme
        let summary = store.summary
        let topCleanable = store.allProfiles.filter { $0.safeCacheBytes > 0 }.prefix(3)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(summary.safeCacheBytes > 0 ? t.success : t.textTertiary)
                        .frame(width: 6.5, height: 6.5)
                    Text("AI 生态缓存").font(.callout.weight(.semibold))
                }
                Spacer()
                if case .loaded = store.phase {
                    Text(formatBytes(summary.safeCacheBytes))
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                } else {
                    Text("扫描中…").font(.caption).foregroundStyle(t.textSecondary)
                }
            }
            if !topCleanable.isEmpty {
                VStack(spacing: 5) {
                    ForEach(Array(topCleanable)) { profile in
                        Button {
                            store.selectedAppId = profile.id
                            state.selectedPage = .ai
                            showMain()
                        } label: {
                            HStack(spacing: 8) {
                                AiAppIconView(profile: profile, dark: state.isDarkMode, size: 18)
                                Text(profile.displayName)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                                Text(formatBytes(profile.safeCacheBytes))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(t.textSecondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            HStack(spacing: 8) {
                Button("AI 生态管家") {
                    state.selectedPage = .ai
                    showMain()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                if summary.safeCacheBytes > 0 {
                    Button("一键减负…") {
                        state.selectedPage = .ai
                        showMain()
                        state.openSafeAiCleanupConfirm()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(state.isExecutingMutation || state.gateStatus?.locked == true)
                }
            }
        }
    }
}

private struct PlanConfirmationSheet: View {
    let plan: PlanPayload
    let selectedIds: [String]
    let theme: TalosTheme
    let blocked: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    private var action: String {
        switch plan.effect {
        case "deduplicate": "无损去重"
        case "trash": "移入废纸篓"
        case "update": "开始更新"
        case "enable-startup": "启用启动项"
        case "disable-startup": "停用启动项"
        default: "确认执行"
        }
    }

    var body: some View {
        let selected = Set(selectedIds)
        let items = plan.items.filter { selected.contains($0.id) && !$0.protected }
        let bytes = items.reduce(UInt64(0)) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 16) {
            Text(action == "确认执行" ? "确认执行" : "确认\(action)").font(.system(size: 20, weight: .semibold))
            Text(plan.effectSummary).foregroundStyle(theme.textSecondary)
            HStack {
                Text("共 \(items.count) 项\(bytes > 0 ? " · \(formatBytes(bytes))" : "")").fontWeight(.semibold)
                Spacer()
                Text("计划 \(plan.planId.prefix(12))").font(.system(size: 13, design: .monospaced))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(plan.warnings, id: \.self) { warning in
                        Label(displayPath(warning), systemImage: "exclamationmark.triangle").foregroundStyle(theme.attention)
                    }
                    ForEach(items) { item in
                        Divider()
                        HStack {
                            Text(displayPath(item.title))
                            Spacer()
                            if plan.kind == "clean" || plan.kind == "build-artifacts" {
                                Text(CleanupImpact(item).rawValue).font(.callout).foregroundStyle(.secondary)
                            }
                            if item.requiresAdmin { Label("需要授权", systemImage: "lock") }
                            if item.bytes > 0 { Text(formatBytes(item.bytes)).monospacedDigit() }
                        }
                        if plan.kind == "deduplicate", let source = item.metadata?.sourcePath {
                            Text("保留来源  " + displayPath(source)).font(.callout).foregroundStyle(theme.textSecondary).textSelection(.enabled)
                        }
                        if let path = item.path {
                            Text(displayPath(path)).font(.system(size: 13)).foregroundStyle(theme.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }.frame(height: 224)
            if blocked {
                Label("当前只读。请先关闭此窗口，待其他操作结束后重新检查。", systemImage: "lock.fill")
                    .foregroundStyle(theme.attention)
            }
            HStack {
                Spacer()
                Button("取消", action: onCancel).keyboardShortcut(.cancelAction)
                Button(action, action: onConfirm).buttonStyle(.borderedProminent)
                    .tint(plan.effect == "trash" ? theme.danger : theme.primaryBg)
                    .disabled(blocked || items.isEmpty || items.count != selected.count)
            }
        }
        .padding(24).frame(width: 540).foregroundStyle(theme.textPrimary).background(.regularMaterial)
    }
}

private struct ExecutionResultSheet: View {
    let summary: ExecutionSummary
    let theme: TalosTheme
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("执行结果").font(.system(size: 20, weight: .semibold))
            HStack(spacing: 12) {
                Text("完成 \(summary.succeeded)")
                Text("跳过 \(summary.skipped)")
                Text("失败 \(summary.failed)")
                if summary.partial > 0 { Text("部分完成 \(summary.partial)") }
                if summary.cancelled > 0 { Text("已停止 \(summary.cancelled)") }
            }
            if summary.reclaimedBytes > 0 { Text("已处理 \(formatBytes(summary.reclaimedBytes))").fontWeight(.semibold) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(summary.results) { item in
                        Divider()
                        HStack {
                            Text(displayPath(item.title)).fontWeight(.semibold)
                            Spacer()
                            Label(item.statusLabel, systemImage: item.status == "success" ? "checkmark.circle" : "exclamationmark.square")
                                .foregroundStyle(item.status == "success" ? theme.success : item.status == "failed" ? theme.danger : theme.attention)
                        }
                        Text(displayPath(item.message)).font(.system(size: 13)).foregroundStyle(theme.textSecondary)
                            .textSelection(.enabled)
                    }
                }
            }.frame(height: 240)
            HStack {
                Text("审计日志  \(displayPath(summary.journalPath))").font(.system(size: 13))
                    .foregroundStyle(theme.textSecondary).textSelection(.enabled)
                Spacer()
                Button("完成", action: onClose).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 560).foregroundStyle(theme.textPrimary).background(.regularMaterial)
    }
}
