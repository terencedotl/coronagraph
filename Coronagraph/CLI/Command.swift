import Darwin
import Foundation

@main
enum CoronagraphCommand {
    static let help = """
    Usage:
      coronagraph <group> <command> [options]
      coronagraph serve [--socket PATH]
      coronagraph optimize-history [--plan | --apply]

    Queries (JSON output):
      traffic summary        Physical interface totals
      traffic applications   Merged application traffic (or --source processes|mihomo)
      traffic destinations   Application destinations and unattributed bytes [--app-id ID]
      traffic trend          Minute totals [--source interfaces|applications|processes|mihomo]
      resources cpu          CPU time, average CPU usage, and CPU energy per application
      resources memory       Average and peak memory per application
      resources gpu          Observable GPU activity per application
      resources energy       CPU energy per application [--only-battery true|false]
      resources battery      Recorded battery samples
      resources utilization Recorded system utilization samples
      metrics latest         Latest persisted utilization, battery, and traffic samples

    Time range:
      --range today|yesterday|month|last-24h (default: today; latest: last-24h)
      --from ISO8601 --to ISO8601 (minute-aligned, end exclusive)

    The running Coronagraph app provides the HTTP API automatically.
    Use serve only for standalone access. The API uses a same-user Unix socket.
    optimize-history requires the app to be quit and temporary disk space. It
    preserves the old database at the backup path printed after verification.
    """

    static func options(_ arguments: ArraySlice<String>) throws -> [String: String] {
        var remaining = arguments
        var result: [String: String] = [:]
        while let flag = remaining.popFirst() {
            guard flag.hasPrefix("--"), flag.count > 2,
                  let value = remaining.popFirst(), !value.hasPrefix("--") else {
                throw QueryError(message: "Expected --option VALUE.")
            }
            let key = String(flag.dropFirst(2))
            guard result[key] == nil else { throw QueryError(message: "Duplicate option: \(flag)") }
            result[key] = value
        }
        return result
    }

    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.isEmpty || arguments == ["--help"] || arguments == ["help"] {
            print(help)
            return
        }
        do {
            if arguments.first == "optimize-history" {
                let service = try QueryService.local()
                let file = URL(fileURLWithPath: service.path)
                let json: Data
                if arguments == ["optimize-history", "--plan"] {
                    json = try JSONEncoder().encode(ResourceHistoryStorage.plan(for: file))
                } else if arguments == ["optimize-history", "--apply"] {
                    json = try JSONEncoder().encode(ResourceHistoryStorage.optimizeExisting(file))
                } else {
                    throw QueryError(message: "Use --plan to check storage. Quit Coronagraph normally before using --apply.")
                }
                FileHandle.standardOutput.write(json + Data([0x0A]))
            } else if arguments.first == "serve" {
                let options = try options(arguments.dropFirst())
                guard options.keys.allSatisfy({ $0 == "socket" }) else {
                    throw QueryError(message: "serve accepts only --socket PATH.")
                }
                try await serve(path: options["socket"] ?? LocalAPI.defaultPath)
            } else {
                guard arguments.count >= 2,
                      let endpoint = QueryEndpoint(rawValue: arguments.prefix(2).joined(separator: "/")) else {
                    throw QueryError(message: "Unknown command. Run coronagraph --help.")
                }
                let options = try options(arguments.dropFirst(2))
                let data = try await QueryService.local().query(endpoint: endpoint, options: options)
                FileHandle.standardOutput.write(data + Data([0x0A]))
            }
        } catch {
            FileHandle.standardError.write(Data("coronagraph: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func serve(path: String) async throws {
        let server = try LocalAPI.Server(path: path, service: QueryService.local())
        defer { server.stop() }
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let signals = [SIGINT, SIGTERM].map { value in
            signal(value, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: value, queue: .global())
            source.setEventHandler { continuation.yield(()) }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        let ready = try QueryService.encode(["socket": path, "protocol": "http", "api_version": "v1"])
        FileHandle.standardOutput.write(ready + Data([0x0A]))
        for await _ in stream { break }
    }
}
