import DroneSupport
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

umask(0o077)
let arguments = Array(CommandLine.arguments.dropFirst())
let paths = DronePaths()

private func printUsage() {
    let usage = """
    usage: drone status [--json]
           drone doctor
           drone run -- PROGRAM [ARGS...]
           drone wait JOB
           drone secrets <add <name> [value] | list | remove <name> | verify [name]>
           drone service <start | stop | restart | status>
           drone version
    """
    FileHandle.standardError.write(Data((usage + "\n").utf8))
}

do {
    if arguments.isEmpty || arguments == ["help"] || arguments == ["--help"] || arguments == ["-h"] {
        printUsage()
        exit(0)
    }
    if arguments == ["version"] || arguments == ["--version"] {
        print(DroneVersion.report)
        exit(0)
    }

    if arguments.first == "secrets" {
        let store = DroneLinuxSecretStore(paths: paths)
        let tail = Array(arguments.dropFirst())
        switch tail.first {
        case "list" where tail.count == 1:
            for name in try store.listSecretNames() { print(name) }
        case "add" where tail.count == 2 || tail.count == 3:
            let name = tail[1]
            let value: String
            if tail.count == 3 {
                value = tail[2]
            } else {
                let raw = FileHandle.standardInput.readDataToEndOfFile()
                value = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .newlines)
            }
            try store.setSecret(name: name, value: value)
            print("stored \(name)")
        case "remove" where tail.count == 2:
            try store.deleteSecret(name: tail[1])
            print("removed \(tail[1])")
        case "verify" where tail.count == 1 || tail.count == 2:
            let names = tail.count == 2 ? [tail[1]] : try store.listSecretNames()
            for name in names {
                _ = try store.readSecret(name: name)
                print("secret_\(name)=ok")
            }
        default:
            printUsage()
            exit(64)
        }
        exit(0)
    }

    if arguments.first == "service", arguments.count == 2 {
        let manager = DroneSystemdServiceManager()
        switch arguments[1] {
        case "start": try manager.start(); print("service=started")
        case "stop": try manager.stop(); print("service=stopped")
        case "restart": try manager.restart(); print("service=restarted")
        case "status": print("service=" + ((try? manager.isLoaded) == true ? "active" : "inactive"))
        default: printUsage(); exit(64)
        }
        exit(0)
    }

    #if os(Linux)
    if arguments.first == "run" {
        let values = arguments.dropFirst()
        guard values.first == "--", values.count > 1 else { exit(64) }
        print(try DroneLinuxControl.run(arguments: Array(values.dropFirst()), paths: paths))
        exit(0)
    }
    if arguments.first == "wait", arguments.count == 2 {
        let result = try DroneLinuxControl.wait(target: arguments[1], paths: paths)
        FileHandle.standardOutput.write(result.data + Data([10]))
        exit(result.exitCode)
    }
    switch arguments {
    case ["status"], ["status", "--json"]:
        FileHandle.standardOutput.write(try DroneLinuxControl.status(paths: paths) + Data([10]))
    case ["doctor"]:
        if let status = try? DroneLinuxControl.status(paths: paths) {
            FileHandle.standardOutput.write(status + Data([10]))
        } else {
            print("daemon=stopped")
        }
        let serviceManager = DroneSystemdServiceManager()
        print(serviceManager.checkLingerStatus().renderedLine)
        print("cgroup_scope=" + (DroneLinuxCgroupScope.isDelegatedScopeAvailable() ? "delegated" : "unavailable"))
        let harnesses = DroneBootstrapManifest.discoverHarnesses()
        for harness in DroneKnownHarness.allCases {
            if let resolved = harnesses[harness.rawValue] {
                print("harness_\(harness.rawValue)=ok (\(resolved))")
            } else {
                print("harness_\(harness.rawValue)=missing")
            }
        }
    default:
        printUsage()
        exit(64)
    }
    #else
    switch arguments {
    case ["doctor"]:
        print("platform=darwin-portable")
        let harnesses = DroneBootstrapManifest.discoverHarnesses()
        for harness in DroneKnownHarness.allCases {
            if let resolved = harnesses[harness.rawValue] {
                print("harness_\(harness.rawValue)=ok (\(resolved))")
            } else {
                print("harness_\(harness.rawValue)=missing")
            }
        }
    default:
        printUsage()
        exit(64)
    }
    #endif
} catch {
    FileHandle.standardError.write(Data("drone: \(error)\n".utf8))
    exit(1)
}
