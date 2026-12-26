import DroneCore
import DroneSupport
import DroneWorker
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

umask(0o077)
signal(SIGPIPE, SIG_IGN)

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--version"] {
    print(DroneVersion.report)
    exit(0)
}
#if os(Linux)
if arguments.first == "--job-supervisor" {
    do { exit(try DroneLinuxJobSupervisor.run()) } catch { exit(125) }
}
#endif
guard arguments.isEmpty || arguments == ["--foreground"] else {
    FileHandle.standardError.write(Data("usage: droned [--foreground | --version]\n".utf8))
    exit(64)
}
guard getuid() != 0, getuid() == geteuid() else {
    FileHandle.standardError.write(Data("droned: refusing to run as root or setuid\n".utf8))
    exit(1)
}

do {
    let paths = DronePaths()
    try paths.prepareWorkerDirectories()

    var worker: DronePortableWorker?
    if let workspace = paths.workspace {
        let bindHost = ProcessInfo.processInfo.environment["BLAU_DRONE_BIND_HOST"] ?? "0.0.0.0"
        let requestedPort = paths.listenPort ?? 9_443
        let instance = DronePortableWorker(paths: paths, workspace: workspace, host: bindHost, port: requestedPort)
        do {
            _ = try instance.start()
        } catch {
            // Fall back to an ephemeral port if the default 9443 port is busy.
            let fallback = DronePortableWorker(paths: paths, workspace: workspace, host: bindHost, port: 0)
            _ = try fallback.start()
            worker = fallback
        }
        if worker == nil { worker = instance }
    }

    #if os(Linux)
    let activeWorker = worker
    try DroneLinuxControl.serve(
        paths: paths,
        listeningPortProvider: { activeWorker?.listeningPort },
        onShutdown: { activeWorker?.stop() }
    )
    #else
    if let activeWorker = worker {
        print("droned listening on port \(activeWorker.listeningPort ?? 0)")
        activeWorker.stop()
    } else {
        print(DroneVersion.report)
    }
    #endif
} catch {
    FileHandle.standardError.write(Data("droned: \(error)\n".utf8))
    exit(1)
}
