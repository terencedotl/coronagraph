import AppKit
import Darwin
import SwiftUI

enum StoragePathInspection {
    struct Footprint: Identifiable, Equatable, Sendable {
        let url: URL
        let allocatedBytes: Int64
        let isPartial: Bool
        let isAvailable: Bool
        var id: URL { url }
    }

    // Count allocated file blocks (not an estimate of reclaimable APFS space).
    // Never descend into symbolic links or mount points inside the chosen root.
    static func measure(_ url: URL, entryLimit: Int = 50_000) -> Footprint {
        var used: Int64 = 0, visited = 0
        var partial = false
        func info(_ url: URL) -> stat? {
            var value = stat()
            return url.withUnsafeFileSystemRepresentation { path in
                guard let path, lstat(path, &value) == 0 else { return nil }
                return value
            }
        }
        guard let root = info(url) else {
            return .init(url: url, allocatedBytes: 0, isPartial: false, isAvailable: false)
        }
        let rootKind = root.st_mode & S_IFMT
        guard rootKind == S_IFDIR || rootKind == S_IFREG else {
            return .init(url: url, allocatedBytes: 0, isPartial: true, isAvailable: true)
        }
        var seenLinks: Set<ino_t> = []
        func add(_ value: stat) {
            guard value.st_mode & S_IFMT == S_IFREG,
                  value.st_nlink <= 1 || seenLinks.insert(value.st_ino).inserted else { return }
            let (blocks, overflow) = Int64(clamping: value.st_blocks).multipliedReportingOverflow(by: 512)
            let (total, sumOverflow) = used.addingReportingOverflow(max(0, blocks))
            used = overflow || sumOverflow ? .max : total
        }
        if rootKind == S_IFREG { add(root) }
        else if let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [],
                                                             errorHandler: { _, _ in partial = true; return true }) {
            for case let child as URL in entries {
                if Task.isCancelled || visited >= max(1, entryLimit) { partial = true; break }
                visited += 1
                guard let value = info(child) else { partial = true; continue }
                if value.st_dev != root.st_dev || value.st_mode & S_IFMT == S_IFLNK {
                    partial = true
                    entries.skipDescendants()
                    continue
                }
                add(value)
            }
        } else { partial = true }
        return .init(url: url, allocatedBytes: used, isPartial: partial, isAvailable: true)
    }
}

/// An old-format database backup retained next to the active history database.
struct StorageUpgradeBackup: Identifiable, Equatable, Sendable {
    let url: URL
    let allocatedBytes: Int64
    let isPartial: Bool
    let modifiedAt: Date?
    var id: URL { url }
}

enum StorageInventory {
    /// Finds old-format history upgrades beside the active database without following links.
    ///
    /// - Parameters:
    ///   - directory: Directory containing the active history database.
    ///   - databaseName: Active database filename.
    /// - Returns: Newest first backups whose exact filename is an upgrade backup.
    static func upgradeBackups(in directory: URL, databaseName: String) -> [StorageUpgradeBackup] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let prefix = databaseName + ".resource-upgrade-"
        var result: [StorageUpgradeBackup] = []
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".sqlite3") {
            let url = directory.appending(path: name)
            var info = stat()
            let regular = url.withUnsafeFileSystemRepresentation { path -> Bool in
                guard let path else { return false }
                return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            }
            guard regular else { continue }
            let footprint = StoragePathInspection.measure(url, entryLimit: 1)
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            result.append(.init(url: url, allocatedBytes: footprint.allocatedBytes,
                                isPartial: footprint.isPartial, modifiedAt: modified))
        }
        return result.sorted {
            let lhs = $0.modifiedAt ?? .distantPast
            let rhs = $1.modifiedAt ?? .distantPast
            return lhs == rhs ? $0.url.path > $1.url.path : lhs > rhs
        }
    }
}

struct StorageSpacePanel: View {
    let database: HistoryDatabase?
    @State private var space: HistoryDatabase.Space?
    @State private var internalPaths: [StoragePathInspection.Footprint] = []
    @State private var externalPaths: [StoragePathInspection.Footprint] = []
    @State private var backups: [StorageUpgradeBackup] = []
    @State private var selection: [URL] = []
    @State private var cacheBytes = 0
    @State private var cacheSelected = false
    @State private var databaseSelected = false
    @State private var backupSelected = false
    @State private var confirm = false
    @State private var busy = false
    @State private var scanned = false
    @State private var result: String?
    @State private var diskFree: Int64?
    private let systemStorage = URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!

    // A path display only. The cache API owns and clears the data; never unlink database files.
    private var cacheDirectory: URL? {
        guard Bundle.main.bundleIdentifier == "com.yoonshi.PulseAtlas" else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appending(path: "com.yoonshi.PulseAtlas", directoryHint: .isDirectory)
    }

    private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            summary
            applicationStorage
            if !backups.isEmpty { upgradeBackups }
            selectedPaths
            cleanup
            if let result { resultView(result) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await scan() }
        .confirmationDialog("清理选定的可回收空间？", isPresented: $confirm) {
            Button("确认清理", role: .destructive) { Task { await clean() } }
            Button("取消", role: .cancel) { }
        } message: {
            Text("预计最多 \(bytes(cleanupEstimate))；实际结果将列出。")
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("存储空间").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Button {
                if !NSWorkspace.shared.open(systemStorage) {
                    result = L10n.text("请在系统设置中打开「通用 → 储存空间」。")
                }
            } label: {
                Label("打开 macOS 储存空间", systemImage: "externaldrive")
            }
        }
    }

    private var summary: some View {
        HStack(spacing: 0) {
            summaryMetric("磁盘可用空间", value: diskFree.map(bytes) ?? "—", systemImage: "externaldrive")
            Divider().frame(height: 34).padding(.horizontal, 12)
            summaryMetric("本应用占用", value: appFootprintBytes.map(bytes) ?? "—", systemImage: "internaldrive")
            Divider().frame(height: 34).padding(.horizontal, 12)
            summaryMetric("可清理空间", value: scanned ? bytes(cleanableBytes) : "—", systemImage: "trash")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
    }

    private func summaryMetric(_ title: LocalizedStringKey, value: String, systemImage: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text(verbatim: value)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var applicationStorage: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本应用存储").font(.headline).accessibilityAddTraits(.isHeader)
            if internalPaths.isEmpty && !scanned {
                card {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在扫描存储…").foregroundStyle(.secondary)
                    }
                    .padding(12)
                }
            } else if internalPaths.isEmpty {
                card {
                    Text("没有可显示的本应用存储。").foregroundStyle(.secondary).padding(12)
                }
            } else {
                card {
                    ForEach(Array(internalPaths.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider().padding(.leading, 42) }
                        pathRow(row, role: role(for: row.url))
                    }
                }
            }
        }
    }

    private var upgradeBackups: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("升级备份").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(verbatim: bytes(backupBytes)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            card {
                ForEach(Array(backups.enumerated()), id: \.element.id) { index, backup in
                    if index > 0 { Divider().padding(.leading, 42) }
                    backupRow(backup)
                }
            }
            Text("升级格式迁移保留的旧数据库文件。确认当前历史数据库可正常使用后，可移到废纸篓；清空废纸篓前仍可恢复。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var selectedPaths: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("自选路径（只读）").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button("选择路径…", action: choosePaths).disabled(busy)
                if !selection.isEmpty {
                    Button("清空列表") { selection = []; externalPaths = [] }.disabled(busy)
                }
            }
            if externalPaths.isEmpty {
                card {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "folder").foregroundStyle(.secondary)
                        Text("选择文件或文件夹后，这里会显示各自分配的磁盘空间。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(12)
                }
            } else {
                card {
                    ForEach(Array(externalPaths.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider().padding(.leading, 42) }
                        pathRow(row, role: "只读")
                    }
                }
                Text("显示已分配的空间；不会跟随符号链接，也不等于删除后释放的空间。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var cleanup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("可清理项目").font(.headline).accessibilityAddTraits(.isHeader)
            card {
                cleanupRow(title: "本应用网络缓存",
                           detail: "移除本应用 HTTP 缓存，不影响历史数据库。",
                           value: bytes(Int64(cacheBytes)),
                           isOn: $cacheSelected, disabled: cacheBytes <= 0 || busy)
                Divider().padding(.leading, 42)
                cleanupRow(title: "数据库未用页（保留全部历史）",
                           detail: databaseCleanupDetail,
                           value: space.map { bytes($0.reclaimableBytes) } ?? "—",
                           isOn: $databaseSelected, disabled: !canCompactDatabase || busy)
                if !backups.isEmpty {
                    Divider().padding(.leading, 42)
                    cleanupRow(title: "将升级备份移到废纸篓",
                               detail: "旧格式升级备份可在清空废纸篓前恢复。",
                               value: bytes(backupBytes),
                               isOn: $backupSelected, disabled: busy)
                }
            }
            Text("只处理所选项目。不会扫描个人文件，不会清理其他应用。压缩数据库不会删除监控记录。")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button { Task { await scan() } } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                }
                .disabled(busy)
                Button("清理所选…") { confirm = true }
                    .disabled(busy || cleanupEstimate == 0)
                if busy { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
            }
        }
    }

    private func cleanupRow(title: LocalizedStringKey, detail: LocalizedStringKey, value: String,
                            isOn: Binding<Bool>, disabled: Bool) -> some View {
        Toggle(isOn: isOn) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Text(verbatim: value).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(disabled)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func resultView(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(verbatim: text).font(.callout).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.035)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }

    private var appFootprintBytes: Int64? {
        guard scanned else { return nil }
        return internalPaths.reduce(Int64(0)) { $0 + $1.allocatedBytes }
    }

    private var backupBytes: Int64 {
        backups.reduce(Int64(0)) { $0 + $1.allocatedBytes }
    }

    private var cleanableBytes: Int64 {
        Int64(max(0, cacheBytes)) + (space?.reclaimableBytes ?? 0) + backupBytes
    }

    private var cleanupEstimate: Int64 {
        (cacheSelected ? Int64(max(0, cacheBytes)) : 0) +
            (databaseSelected ? space?.reclaimableBytes ?? 0 : 0) +
            (backupSelected ? backupBytes : 0)
    }

    private var canCompactDatabase: Bool {
        guard let space, space.reclaimableBytes > 0, let diskFree else { return false }
        let reserve: Int64 = 16 * 1024 * 1024
        guard space.databaseBytes <= (Int64.max - reserve) / 2 else { return false }
        return diskFree > space.databaseBytes * 2 + reserve
    }

    private var databaseCleanupDetail: LocalizedStringKey {
        if let space, space.reclaimableBytes > 0, !canCompactDatabase {
            return "可用空间不足，暂时无法压缩数据库。"
        }
        return "压缩数据库会保留全部历史记录，需要约 2 倍数据库大小的临时空间。"
    }

    private func pathRow(_ row: StoragePathInspection.Footprint, role: LocalizedStringKey? = nil,
                         detail: String? = nil) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol(for: row.url))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: row.url.lastPathComponent)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    if role != nil || detail != nil {
                        HStack(spacing: 4) {
                            if let role { Text(role) }
                            if role != nil && detail != nil { Text(verbatim: "·") }
                            if let detail { Text(verbatim: detail) }
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }
                Text(verbatim: row.url.path).font(.caption)
                    .foregroundStyle(.secondary).textSelection(.enabled).lineLimit(2)
            }
            Spacer(minLength: 8)
            Text(verbatim: row.isAvailable
                 ? bytes(row.allocatedBytes) + (row.isPartial ? " · " + L10n.text("部分统计") : "")
                 : L10n.text("路径不可读"))
                .font(.callout.monospacedDigit())
                .foregroundStyle(row.isAvailable ? .primary : .secondary)
                .multilineTextAlignment(.trailing)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([row.url])
            } label: {
                Image(systemName: "folder").frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .disabled(!row.isAvailable)
            .help("在 Finder 中显示")
            .accessibilityLabel("在 Finder 中显示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func backupRow(_ backup: StorageUpgradeBackup) -> some View {
        let footprint = StoragePathInspection.Footprint(
            url: backup.url, allocatedBytes: backup.allocatedBytes,
            isPartial: backup.isPartial, isAvailable: true)
        let date = backup.modifiedAt.map {
            $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.locale))
        }
        return pathRow(footprint, role: "升级备份", detail: date)
    }

    private func symbol(for url: URL) -> String {
        if url == space?.location { return "externaldrive" }
        if backups.contains(where: { $0.url == url }) { return "clock.arrow.circlepath" }
        if url.path == cacheDirectory?.path { return "network" }
        if url.path.hasSuffix("-wal") { return "doc.text" }
        if url.path.hasSuffix("-shm") { return "memorychip" }
        return "folder"
    }

    private func role(for url: URL) -> LocalizedStringKey? {
        if url == space?.location { return "历史数据库" }
        if let location = space?.location {
            if url.path == location.path + "-wal" { return "预写日志（WAL）" }
            if url.path == location.path + "-shm" { return "共享内存（SHM）" }
        }
        if url.path == cacheDirectory?.path { return "网络缓存" }
        return nil
    }

    @MainActor private func choosePaths() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        selection = Array(panel.urls.prefix(6))
        Task { await scan() }
    }

    @MainActor private func scan() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        await refresh()
    }

    @MainActor private func refresh() async {
        cacheBytes = URLCache.shared.currentDiskUsage
        diskFree = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        do { space = try await database?.storageSpace() } catch { space = nil; result = error.localizedDescription }
        var managed: [URL] = []
        if let location = space?.location {
            managed.append(location)
            managed.append(contentsOf: ["-wal", "-shm"].map { URL(fileURLWithPath: location.path + $0) }
                .filter { FileManager.default.fileExists(atPath: $0.path) })
        }
        if let url = cacheDirectory, FileManager.default.fileExists(atPath: url.path) { managed.append(url) }
        let chosen = selection, builtIn = managed
        let databaseURL = space?.location
        let task = Task.detached(priority: .utility) {
            let builtInFootprints = builtIn.map { StoragePathInspection.measure($0) }
            let externalFootprints = chosen.map { StoragePathInspection.measure($0) }
            let backups = databaseURL.map { url in
                StorageInventory.upgradeBackups(in: url.deletingLastPathComponent(),
                                                databaseName: url.lastPathComponent)
            } ?? []
            return (builtInFootprints, externalFootprints, backups)
        }
        let measured = await withTaskCancellationHandler(operation: { await task.value },
                                                         onCancel: { task.cancel() })
        guard !Task.isCancelled else { return }
        internalPaths = measured.0
        externalPaths = measured.1
        backups = measured.2
        scanned = true
        if cacheBytes == 0 { cacheSelected = false }
        if (space?.reclaimableBytes ?? 0) == 0 { databaseSelected = false }
        if backups.isEmpty { backupSelected = false }
    }

    @MainActor private func clean() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        var lines: [String] = []
        if cacheSelected {
            let before = URLCache.shared.currentDiskUsage
            URLCache.shared.removeAllCachedResponses()
            lines.append(L10n.text("网络缓存释放") + ": " + bytes(Int64(max(0, before - URLCache.shared.currentDiskUsage))))
        }
        if databaseSelected, let database {
            do {
                let diff = try await database.reclaimUnusedPages()
                lines.append(L10n.text("数据库逻辑大小减少") + ": " + bytes(diff))
            } catch { lines.append(L10n.text("数据库未整理") + ": " + error.localizedDescription) }
        }
        if backupSelected, !backups.isEmpty {
            var moved = 0
            var movedBytes: Int64 = 0
            var failed: [String] = []
            for backup in backups {
                do {
                    try FileManager.default.trashItem(at: backup.url, resultingItemURL: nil)
                    moved += 1
                    movedBytes += backup.allocatedBytes
                } catch {
                    failed.append(backup.url.lastPathComponent)
                }
            }
            if moved > 0 {
                lines.append(String(format: L10n.text("升级备份已移到废纸篓：%lld 个，%@。"),
                                    Int64(moved), bytes(movedBytes)))
            }
            if !failed.isEmpty {
                lines.append(String(format: L10n.text("未处理：%@"), failed.joined(separator: ", ")))
            }
        }
        await refresh()
        result = lines.joined(separator: "\n")
        cacheSelected = false
        databaseSelected = false
        backupSelected = false
    }
}
