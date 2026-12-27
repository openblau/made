import Darwin
import Foundation

@main
enum DroneCLIMain {
    static func main() {
        umask(0o077)
        DroneCLISignalGuard.installSIGINTHandler()
        let arguments = Array(CommandLine.arguments.dropFirst())
        let exitCode = DroneCLI().execute(arguments: arguments)
        if exitCode != 0 {
            exit(exitCode)
        }
    }
}
