import Darwin
import Foundation

#if !DRONE_PROOF
@main
enum DroneDaemonMain {
    static func main() {
        umask(0o077)
        if CommandLine.arguments.dropFirst().first == "--version" {
            print(DroneVersion.report)
            return
        }
        guard CommandLine.arguments.count == 1 else {
            FileHandle.standardError.write(Data("usage: droned [--version]\n".utf8))
            exit(64)
        }
        do {
            let daemon = try DroneDaemon()
            try daemon.run()
        } catch {
            FileHandle.standardError.write(Data("droned: startup failed\n".utf8))
            exit(1)
        }
    }
}
#endif
