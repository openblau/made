import DroneSupport
import Foundation
import Glibc

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    if arguments.first == "run" {
        let values = arguments.dropFirst()
        guard values.first == "--", values.count > 1 else { exit(64) }
        print(try DroneLinuxControl.run(arguments: Array(values.dropFirst())))
        exit(0)
    }
    if arguments.first == "wait", arguments.count == 2 {
        let result = try DroneLinuxControl.wait(target: arguments[1])
        FileHandle.standardOutput.write(result.data + Data([10]))
        exit(result.exitCode)
    }
    switch arguments {
    case ["status"], ["status", "--json"]:
        FileHandle.standardOutput.write(try DroneLinuxControl.status() + Data([10]))
    case ["doctor"]:
        FileHandle.standardOutput.write(try DroneLinuxControl.status() + Data([10]))
        let linger = Process()
        linger.executableURL = URL(fileURLWithPath: "/usr/bin/loginctl")
        linger.arguments = ["show-user", String(getuid()), "--property=Linger", "--value"]
        let output = Pipe()
        linger.standardOutput = output
        linger.standardError = FileHandle.nullDevice
        do {
            try linger.run()
            let value = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            linger.waitUntilExit()
            print("linger=" + (linger.terminationStatus == 0 && ["yes", "no"].contains(value) ? value : "unavailable"))
        } catch { print("linger=unavailable") }
    default:
        FileHandle.standardError.write(Data("usage: drone status [--json] | doctor | run -- PROGRAM [ARGS...] | wait JOB\n".utf8))
        exit(64)
    }
} catch {
    FileHandle.standardError.write(Data("drone: \(error)\n".utf8))
    exit(1)
}
