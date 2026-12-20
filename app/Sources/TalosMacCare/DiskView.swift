import AppKit
import SwiftUI

struct DiskView: View {
    @ObservedObject var state: AppState
    @State private var hoveredSliceId: String?

    private var readOnly: Bool { state.isExecutingMutation || state.gateStatus?.locked == true }

    var body: some View {
        let t = state.theme
        VStack(alignment: .leading, spacing: 16) {
            switch state.diskMode {
            case .sunburst: disk(t)
            case .artifacts: artifacts(t)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .onChange(of: state.diskMode, initial: true) { _, mode in
            if mode == .artifacts && state.artifactsPlan == nil && !state.isScanningArtifacts {
                state.scanBuildArtifacts()
            } else if mode == .sunburst && state.diskResult == nil && !state.isScanningDisk {
                state.loadCachedDiskIfAvailable()
            }
        }
        .onChange(of: state.diskScanJobId) { hoveredSliceId = nil }
        .toolbar {
            if state.diskMode == .artifacts {
                ToolbarItem(placement: .primaryAction) {
                    Button { state.openInsight(.projects) } label: {
                        Label("项目状态", systemImage: "point.3.connected.trianglepath.dotted")
                    }.help("检查 Git 项目状态")
                }
            }
        }
    }

    @ViewBuilder
    private func artifacts(_ t: TalosTheme) -> some View {
        if state.artifactsPlan == nil && !state.isScanningArtifacts {
            Button("扫描构建产物") { state.scanBuildArtifacts() }.buttonStyle(OrbitPrimaryButton(theme: t))
                .disabled(state.isExecutingMutation)
        }
        if state.isScanningArtifacts {
            StoragePlaceholder(title: "正在扫描开发目录中的构建产物…", scanning: true, theme: t)
        } else if let plan = state.artifactsPlan {
            StoragePlanView(plan: plan, selection: $state.selectedArtifactIds, filter: .constant(.all), theme: t,
                            readOnly: readOnly, scanningDisabled: state.isExecutingMutation,
                            onScan: state.scanBuildArtifacts, onConfirm: state.openArtifactsConfirm)
        } else {
            StoragePlaceholder(title: "点击「扫描构建产物」查看项目占用", theme: t)
        }
    }

    private func diskSubtitle(_ result: DiskScanResult) -> String {
        let base = "已统计 \(result.totalFiles) 个文件"
        if let ts = result.scannedAt, let formatted = Self.formatSnapshotTime(ts) {
            return "\(base) · 快照 \(formatted) · 点按目录或扇区快速切换"
        }
        return "\(base) · 点按目录或对应扇区进入下一级"
    }

    private static let isoParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoFallback = ISO8601DateFormatter()
    private static let displayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private static func formatSnapshotTime(_ raw: String) -> String? {
        guard let date = isoParser.date(from: raw) ?? isoFallback.date(from: raw) else { return nil }
        return displayTimeFormatter.string(from: date)
    }

    @ViewBuilder
    private func disk(_ t: TalosTheme) -> some View {
        let subtitle = state.diskResult.map(diskSubtitle)
        OrbitPageHeader(title: DiskSubMode.sunburst.title, subtitle: subtitle ?? "选择目录，按实际占用查看文件和文件夹。", theme: t) {
            Button("查重") { state.openInsight(.copies, path: state.diskPath) }
            Button { state.chooseDiskDirectory() } label: {
                Label("选择目录", systemImage: "folder")
            }
            .disabled(state.isScanningDisk)
            if state.isScanningDisk {
                Button("停止扫描") { state.cancelDiskScan() }
            } else if state.diskResult != nil {
                Button { state.scanDisk(forceRefresh: true) } label: { Label("重新扫描", systemImage: "arrow.clockwise") }
            } else {
                Button("扫描目录") { state.scanDisk(forceRefresh: true) }.buttonStyle(OrbitPrimaryButton(theme: t))
            }
        }
        VStack(spacing: 0) {
            breadcrumb(t)
            Divider()
            if state.isScanningDisk {
                StoragePlaceholder(title: state.diskProgress?.message ?? "正在统计文件和目录占用…", scanning: true, theme: t)
            } else if let result = state.diskResult, !result.cancelled, matchesDirectory(result.rootPath) {
                if result.missingOnDisk == true {
                    Label("该目录在磁盘上已不存在（当前显示历史快照），点击「重新扫描」可同步最新状态。", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 13)).foregroundStyle(t.attention)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(t.attentionSurface)
                }
                if result.permissionGaps > 0 {
                    Label("\(result.permissionGaps) 处无法读取，统计可能不完整。请检查目录访问权限。", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 13)).foregroundStyle(t.attention)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(t.attentionSurface)
                }
                if result.entries.isEmpty {
                    StoragePlaceholder(title: result.permissionGaps == 0 ? "这个目录是空的" : "没有可读取的项目", theme: t)
                } else {
                    diskContents(result, t)
                }
            } else {
                StoragePlaceholder(title: "点击「扫描目录」查看当前目录的空间分布", theme: t)
            }
        }
        .talosCard(t, padding: 0)
    }

    private func matchesDirectory(_ path: String) -> Bool {
        path == state.diskPath || path == URL(fileURLWithPath: state.diskPath).resolvingSymlinksInPath().path
    }

    private func directoryName(_ path: String) -> String {
        if path == NSHomeDirectory() { return "个人目录" }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? "/" : name
    }

    private func breadcrumb(_ t: TalosTheme) -> some View {
        HStack(spacing: 12) {
            if state.diskTrail.count > 1 {
                Button { state.goUpDiskDirectory() } label: {
                    storageIcon("arrow.left", t.accent)
                }
                .buttonStyle(.plain).disabled(state.isScanningDisk)
                .help("返回上一级").accessibilityLabel("返回上一级")
            } else {
                storageIcon("internaldrive", t.viz(3))
            }
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(state.diskTrail, id: \.self) { path in
                            if path != state.diskTrail.first {
                                Image(systemName: "chevron.right").foregroundStyle(t.textTertiary)
                            }
                            if path == state.diskPath {
                                Text(directoryName(path)).fontWeight(.semibold).foregroundStyle(t.textPrimary)
                                    .id(path)
                            } else {
                                Button(directoryName(path)) { state.navigateDisk(to: path) }
                                    .buttonStyle(.plain).foregroundStyle(t.accent)
                                    .disabled(state.isScanningDisk)
                            }
                        }
                    }
                }
                .onChange(of: state.diskPath, initial: true) { _, path in
                    reader.scrollTo(path, anchor: .trailing)
                }
            }
            if let disk = state.status?.disk {
                HStack(spacing: 8) {
                    Text("系统盘")
                    Text(formatBytes(disk.totalBytes)).fontWeight(.semibold).foregroundStyle(t.textPrimary)
                    Divider().frame(height: 12)
                    Text("可用")
                    Text(formatBytes(disk.availableBytes)).fontWeight(.semibold).foregroundStyle(t.textPrimary)
                }
                .fixedSize().monospacedDigit().font(.system(size: 13)).foregroundStyle(t.textSecondary)
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    @ViewBuilder
    private func diskContents(_ result: DiskScanResult, _ t: TalosTheme) -> some View {
        let chosen = result.entries.filter { !$0.protected && state.selectedDiskPaths.contains($0.path) }
        let slices = buildSlices(result, t)
        if let exclusive = result.totalExclusiveBytes, let shared = result.totalSharedBytes {
            HStack(spacing: 16) {
                Label("独占 " + formatBytes(exclusive), systemImage: "internaldrive")
                Label("涉及共享 " + formatBytes(shared), systemImage: "square.on.square")
                if let unknown = result.totalUnknownBytes, unknown > 0 { Text("未判定 " + formatBytes(unknown)) }
                Spacer()
                Text("共享部分不能逐项相加").foregroundStyle(t.textTertiary)
            }.font(.callout).monospacedDigit().foregroundStyle(t.textSecondary)
             .padding(.horizontal, 18).padding(.top, 10).help(result.accountingNote)
        }
        GeometryReader { geo in
            HStack(spacing: 0) {
                SunburstWheelView(
                    centerTitle: directoryName(result.rootPath), centerBytes: formatBytes(result.totalBytes),
                    canGoUp: state.diskTrail.count > 1, slices: slices, hoveredId: $hoveredSliceId,
                    onCenterTap: state.goUpDiskDirectory,
                    onSliceTap: { if $0.isDir { state.navigateDisk(to: $0.path) } }, theme: t
                )
                .padding(12)
                VStack(spacing: 4) {
                    HStack {
                        Text("目录与文件")
                        Spacer()
                        Text("占用空间").help(result.accountingNote)
                    }
                    .font(.system(size: 13)).foregroundStyle(t.textSecondary)
                    .padding(.leading, 20).padding(.trailing, 52)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(result.entries) { entry in
                                diskRow(entry, slices.first { $0.id == entry.id }?.color ?? t.borderStrong, t)
                            }
                        }
                        .padding(.horizontal, 8).padding(.bottom, 8)
                    }
                }
                .padding(.top, 16)
                .frame(width: max(332, geo.size.width * 0.44))
            }
        }
        if !chosen.isEmpty {
            Divider()
            StorageSelectionBar(count: chosen.count, bytes: chosen.reduce(0) { $0 + ($1.exclusiveBytes ?? 0) },
                                readOnly: readOnly, theme: t, onClear: { state.selectedDiskPaths.removeAll() },
                                onConfirm: state.prepareDiskTrashConfirm)
        }
    }

    private func diskRow(_ entry: DiskEntry, _ color: Color, _ t: TalosTheme) -> some View {
        HStack(spacing: 8) {
            if entry.protected {
                Image(systemName: "lock.fill").foregroundStyle(t.textSecondary)
                    .help(entry.protectedReason ?? "受保护").accessibilityLabel("受保护")
                    .frame(width: 20)
            } else {
                Toggle("选择 \(entry.name)", isOn: Binding(
                    get: { state.selectedDiskPaths.contains(entry.path) },
                    set: { selected in
                        if selected { state.selectedDiskPaths.insert(entry.path) }
                        else { state.selectedDiskPaths.remove(entry.path) }
                    }
                ))
                .toggleStyle(.checkbox).labelsHidden().frame(width: 20).tint(t.accent).disabled(readOnly)
            }
            Circle()
                .stroke(color.opacity(0.22), lineWidth: 3)
                .overlay {
                    Circle().trim(from: 0, to: min(1, max(0, entry.percentOfParent / 100)))
                        .stroke(color.gradient, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            Group {
                if entry.isDir {
                    Button { state.navigateDisk(to: entry.path) } label: {
                        HStack(spacing: 4) {
                            Text(entry.name).lineLimit(1).truncationMode(.middle)
                            Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(t.textTertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help("打开 \(entry.name)")
                } else {
                    Text(entry.name).lineLimit(1).truncationMode(.middle).help(entry.name)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(t.textPrimary)
            VStack(alignment: .trailing, spacing: 4) {
                Text(formatBytes(entry.bytes)).fontWeight(.semibold).foregroundStyle(t.textPrimary)
                    .help("逻辑 " + formatBytes(entry.logicalBytes ?? entry.bytes) + " · 独占 " + formatBytes(entry.exclusiveBytes ?? 0) + " · 涉及共享 " + formatBytes(entry.sharedBytes ?? 0))
                Text(entry.bytes > 0 && entry.percentOfParent == 0 ? "<0.1%" : String(format: "%.1f%%", entry.percentOfParent))
                    .font(.system(size: 12)).foregroundStyle(t.textSecondary)
            }
            .monospacedDigit().fixedSize()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            } label: {
                Image(systemName: "magnifyingglass").frame(width: 28, height: 32)
            }
            .buttonStyle(.borderless).accessibilityLabel("在访达中显示 \(entry.name)").help("在访达中显示")
        }
        .font(.system(size: 14))
        .padding(.horizontal, 8).frame(minHeight: 48)
        .background(hoveredSliceId == entry.id ? color.opacity(0.13) : .clear,
                    in: RoundedRectangle(cornerRadius: TalosTheme.radiusControl))
        .onHover { inside in
            if inside { hoveredSliceId = entry.id }
            else if hoveredSliceId == entry.id { hoveredSliceId = nil }
        }
    }

    private func buildSlices(_ result: DiskScanResult, _ t: TalosTheme) -> [SunburstSlice] {
        guard result.totalBytes > 0 else { return [] }
        let total = Double(result.totalBytes)
        var included: UInt64 = 0
        var slices: [SunburstSlice] = []
        let palette = [3, 1, 2, 4, 5]
        for entry in result.entries.prefix(16) where Double(entry.bytes) / total * 360 >= 2.2 {
            let start = Double(included) / total * 360
            included += entry.bytes
            let color = t.viz(palette[slices.count % palette.count])
            slices.append(SunburstSlice(id: entry.id, name: entry.name, path: entry.path, bytes: entry.bytes,
                                       isDir: entry.isDir, percent: entry.percentOfParent, color: color,
                                       startAngle: start, endAngle: Double(included) / total * 360))
        }
        if included < result.totalBytes {
            let rest = result.totalBytes - included
            slices.append(SunburstSlice(id: "__others__", name: "其他项目", path: "", bytes: rest, isDir: false,
                                       percent: Double(rest) / total * 100, color: t.borderStrong,
                                       startAngle: Double(included) / total * 360, endAngle: 360))
        }
        return slices
    }
}
