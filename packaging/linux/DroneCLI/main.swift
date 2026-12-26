import DroneSupport
import Foundation
import Glibc

let arguments = Array(CommandLine.arguments.dropFirst())
do {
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
        FileHandle.standardError.write(Data("usage: drone status [--json] | doctor\n".utf8))
        exit(64)
    }
} catch {
    FileHandle.standardError.write(Data("drone: \(error)\n".utf8))
    exit(1)
}
