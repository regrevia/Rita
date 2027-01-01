import Foundation
import Darwin
import RitaProtocol
import RitaRuntime

@main
struct RitaRuntimeMain {
    static func main() async {
        let args = CommandLine.arguments
        let watchStdin = args.contains("--watch-stdin")

        do {
            let config = RuntimeConfig.fromEnvironment()
            let core = try RitaRuntimeCore(config: config)
            try await core.recoverOrphanRuns()
            _ = try await core.probeEngines()

            let server = LocalServer(core: core, config: config)
            let handshake = try server.start()

            let handshakeData = try RitaJSON.makeEncoder().encode(handshake)
            if let line = String(data: handshakeData, encoding: .utf8) {
                FileHandle.standardOutput.write(Data((line + "\n").utf8))
                fflush(stdout)
            }

            // Graceful shutdown on SIGINT / SIGTERM
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())

            let shutdown: @Sendable () -> Void = {
                server.stop()
                Darwin.exit(0)
            }
            sigintSource.setEventHandler(handler: shutdown)
            sigtermSource.setEventHandler(handler: shutdown)
            sigintSource.resume()
            sigtermSource.resume()

            if watchStdin {
                DispatchQueue.global(qos: .utility).async {
                    var buf = [UInt8](repeating: 0, count: 64)
                    while Darwin.read(STDIN_FILENO, &buf, buf.count) > 0 {}
                    shutdown()
                }
            }

            // Keep alive until signal or stdin EOF
            try await Task.sleep(for: .seconds(60 * 60 * 24 * 365))
        } catch {
            let msg = "rita-runtime fatal error: \(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(msg.utf8))
            Darwin.exit(1)
        }
    }
}
