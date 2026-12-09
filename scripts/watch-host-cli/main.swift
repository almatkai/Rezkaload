import Foundation
import Darwin
@_spi(Testing) import RezkaloadCore

// Local-only interop harness. --tailscale exercises the production constructor and
// discovery, never accepts an arbitrary binding address. Exit on stdin EOF or SIGTERM.
let host: WatchHost
if CommandLine.arguments.contains("--tailscale") { host = WatchHost() }
else {
    let port = CommandLine.arguments.dropFirst().first.flatMap(UInt16.init) ?? 0
    host = WatchHost(loopbackPort: port, simulateBackpressure: CommandLine.arguments.contains("--backpressure"))
}
host.onFailure = { message in fputs(message + "\n", stderr) }
signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
func stop() {
    host.stop()
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { exit(0) }
}
term.setEventHandler(handler: stop); interrupt.setEventHandler(handler: stop)
term.resume(); interrupt.resume()
Task {
    do {
        let url = try await host.start()
        print(url.absoluteString); fflush(stdout)
        DispatchQueue.global().async { while readLine() != nil {}; stop() }
    } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
}
dispatchMain()
