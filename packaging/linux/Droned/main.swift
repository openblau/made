import DroneSupport
import Foundation
import Glibc

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--job-supervisor" {
    do { exit(try DroneLinuxJobSupervisor.run()) } catch { exit(125) }
}
guard arguments.isEmpty || arguments == ["--foreground"] else {
    FileHandle.standardError.write(Data("usage: droned [--foreground]\n".utf8))
    exit(64)
}
do {
    try DroneLinuxControl.serve()
} catch {
    FileHandle.standardError.write(Data("droned: \(error)\n".utf8))
    exit(1)
}
