import AppKit
import Darwin
import SwiftUI

struct LiveProcessIdentity: Equatable, Hashable, Sendable {
    let pid: pid_t
    let uid: uid_t
    let realUID: uid_t
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let executable: String
}

struct LiveMemoryProcess: Identifiable, Sendable {
    let identity: LiveProcessIdentity
    let bytes: UInt64?
    let application: Application
    var id: LiveProcessIdentity { identity }
    var name: String { application.displayName }
}

enum LiveProcessControl {
    enum Request: Equatable { case quit, forceQuit }
    enum Failure: LocalizedError, Equatable {
        case noLongerEligible, refused
        var errorDescription: String? {
            switch self {
            case .noLongerEligible: L10n.text("进程已退出、身份变化或受保护，未进行操作。")
            case .refused: L10n.text("系统或应用未接受退出请求。")
            }
        }
    }

    struct Policy: Sendable {
        let user: uid_t
        let monitor: pid_t
        let home: String
        let ownBundle: String

        private func contains(_ path: String, in root: String) -> Bool {
            !root.isEmpty && (path == root || path.hasPrefix(root + "/"))
        }

        func permits(_ process: LiveProcessIdentity) -> Bool {
            guard user > 0, process.pid > 1, process.pid != monitor, process.uid == user,
                  process.realUID == user, process.startSeconds > 0 else { return false }
            let path = process.executable
            let protected = [ownBundle, home + "/Library/Input Methods",
                             "/Library/Input Methods", "/Library/Apple", "/Library/PrivilegedHelperTools"]
            let ordinaryLocations = [home, "/Applications", "/opt/homebrew", "/usr/local"]
            return ordinaryLocations.contains { contains(path, in: $0) }
                && !protected.contains { contains(path, in: $0) }
                && !path.contains(".app/Contents/Frameworks/")
                && !path.contains(".app/Contents/Helpers/")
                && !path.contains(".app/Contents/XPCServices/")
        }
    }

    static func policy() -> Policy {
        .init(user: getuid(), monitor: getpid(),
              home: FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path,
              ownBundle: Bundle.main.bundleURL.resolvingSymlinksInPath().path)
    }

    static func identity(_ pid: pid_t) -> LiveProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              let exec = ApplicationIdentity.executablePath(for: pid) else { return nil }
        return .init(pid: pid, uid: info.pbi_uid, realUID: info.pbi_ruid, startSeconds: info.pbi_start_tvsec,
                     startMicroseconds: info.pbi_start_tvusec,
                     executable: URL(fileURLWithPath: exec).resolvingSymlinksInPath().path)
    }

    static func load(policy: Policy) -> [LiveMemoryProcess]? {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(estimated) + 256)
        var count = pids.withUnsafeMutableBytes { buffer in proc_listallpids(buffer.baseAddress, Int32(buffer.count)) }
        if count >= pids.count {
            pids = [pid_t](repeating: 0, count: pids.count * 2)
            count = pids.withUnsafeMutableBytes { buffer in proc_listallpids(buffer.baseAddress, Int32(buffer.count)) }
        }
        guard count > 0 else { return nil }
        let apps = ApplicationIdentity()
        var result: [LiveMemoryProcess] = []
        for pid in pids.prefix(Int(count)).sorted() where pid > 1 {
            if Task.isCancelled { return nil }
            guard let target = identity(pid), policy.permits(target) else { continue }
            let bytes = footprint(pid)
            guard identity(pid) == target else { continue }
            result.append(.init(identity: target, bytes: bytes, application: apps.resolve(path: target.executable, processName: nil)))
        }
        return result
    }

    static func footprint(_ pid: pid_t) -> UInt64? {
        var usage = rusage_info_v6()
        let error = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard error == 0, usage.ri_proc_exit_abstime == 0 else { return nil }
        return usage.ri_phys_footprint
    }

    // Query the actual PID a final time; do not act on a stale list row or a reused PID.
    // Tests inject both operations and never signal a system or user process.
    static func request(_ action: Request, for target: LiveProcessIdentity, under policy: Policy,
                        lookup: (pid_t) -> LiveProcessIdentity? = identity,
                        dispatch: (Request, LiveProcessIdentity) -> Bool) throws {
        guard policy.permits(target), let current = lookup(target.pid), current == target,
              policy.permits(current) else { throw Failure.noLongerEligible }
        guard dispatch(action, current) else { throw Failure.refused }
    }

    @MainActor static func send(_ action: Request, to target: LiveProcessIdentity) -> Bool {
        if target.executable.contains(".app/Contents/MacOS/") {
            guard let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated,
                  app.executableURL?.resolvingSymlinksInPath().path == target.executable,
                  identity(target.pid) == target else { return false }
            return action == .quit ? app.terminate() : app.forceTerminate()
        }
        guard identity(target.pid) == target else { return false }
        return kill(target.pid, action == .quit ? SIGTERM : SIGKILL) == 0
    }
}

struct LiveMemoryProcessesPanel: View {
    private enum Column: ResourceTableColumn {
        case pid, memory

        var width: CGFloat { self == .pid ? 82 : ResourceMetric.memory.width }
        var title: String { self == .pid ? "PID" : ResourceMetric.memory.title }
        var help: LocalizedStringKey { self == .pid ? "进程 ID" : "当前进程的物理内存占用（MiB）。" }

        func sortValue(_ row: LiveMemoryProcess) -> UInt64? {
            self == .pid ? UInt64(row.identity.pid) : row.bytes
        }

        func text(_ row: LiveMemoryProcess) -> String {
            if self == .pid { return String(row.identity.pid) }
            // Keep a fixed unit so even a single changed macOS memory page remains visible.
            return MetricText.decimal(row.bytes.map { Double($0) / 1_048_576 }, unit: "MiB")
        }
    }

    private struct Pending: Identifiable {
        let target: LiveMemoryProcess
        let request: LiveProcessControl.Request
        var id: LiveProcessIdentity { target.id }
    }

    let active: Bool
    var load: @Sendable () -> [LiveMemoryProcess]? = { LiveProcessControl.load(policy: LiveProcessControl.policy()) }

    @State private var rows: [LiveMemoryProcess] = []
    @State private var sampledAt: Date?
    @State private var unavailable = false
    @State private var sort = MetricOrder(Column.memory)
    @State private var search = ""
    @State private var pending: Pending?
    @State private var result: String?

    private var filtered: [LiveMemoryProcess] {
        let value = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = value.isEmpty ? rows : rows.filter {
            $0.name.localizedCaseInsensitiveContains(value)
                || URL(fileURLWithPath: $0.identity.executable).lastPathComponent.localizedCaseInsensitiveContains(value)
                || String($0.identity.pid).contains(value)
        }
        return sort.sorted(matches, app: \.application) { $1.sortValue($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("实时进程").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                TextField("搜索名称或 PID", text: $search).textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
            }
            HStack(spacing: 8) {
                Text("仅列出当前账户可操作的进程。")
                Spacer()
                if !active {
                    Text("采样已暂停")
                } else if unavailable {
                    Text("无法读取进程内存")
                } else if sampledAt == nil {
                    Text("等待采样")
                }
                if let sampledAt {
                    Text("最后采样")
                    Text(sampledAt, format: .dateTime.hour().minute().second()).monospacedDigit()
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            let visible = filtered
            if sampledAt != nil && visible.isEmpty {
                Text("没有匹配的进程").font(.callout).foregroundStyle(.secondary)
            } else {
                ResourceTable(rows: visible, metrics: [.pid, .memory], sort: $sort, nameTitle: "进程",
                              application: \.application, value: { $1.text($0) }, actionWidth: 32, menu: processMenu)
            }
            if let result { Text(verbatim: result).font(.callout).foregroundStyle(.secondary) }
        }
        .task(id: active) {
            guard active else { return }
            let read = load
            while !Task.isCancelled {
                let next = ContinuousClock.now.advanced(by: .seconds(2))
                let task = Task.detached(priority: .utility) { read() }
                let samples = await withTaskCancellationHandler(operation: { await task.value },
                                                                 onCancel: { task.cancel() })
                guard !Task.isCancelled else { return }
                unavailable = samples == nil
                if let samples {
                    rows = samples
                    sampledAt = .now
                }
                do { try await ContinuousClock().sleep(until: next) } catch { return }
            }
        }
        .alert(L10n.text(pending?.request == .forceQuit ? "强制结束进程？" : "请求退出进程？"),
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { selection in
            Button(L10n.text(selection.request == .forceQuit ? "强制结束" : "正常退出"),
                   role: selection.request == .forceQuit ? .destructive : nil) { act(selection) }
            Button("取消", role: .cancel) { }
        } message: { selection in
            Text(verbatim: "\(selection.target.name) · PID \(selection.target.identity.pid)\n" + (
                selection.request == .forceQuit ? L10n.text("未保存的内容可能丢失。") :
                    L10n.text("应用可以保存内容后退出，也可以拒绝请求。")))
        }
    }

    private func processMenu(_ item: LiveMemoryProcess) -> some View {
        Menu {
            Button("正常退出…") { pending = .init(target: item, request: .quit) }
            Button("强制结束…", role: .destructive) { pending = .init(target: item, request: .forceQuit) }
            Divider()
            Button("在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.identity.executable)])
            }
        } label: { Image(systemName: "ellipsis.circle") }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("进程操作")
        .accessibilityLabel(Text("进程操作：\(item.name)"))
    }

    @MainActor private func act(_ selection: Pending) {
        do {
            try LiveProcessControl.request(selection.request, for: selection.target.identity,
                                          under: LiveProcessControl.policy(), dispatch: LiveProcessControl.send)
            result = L10n.text("退出请求已发送。") + " PID \(selection.target.identity.pid)"
        } catch { result = error.localizedDescription }
    }
}
