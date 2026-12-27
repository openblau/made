import Darwin
import Foundation

enum DroneResumeSkip: String, Codable, CaseIterable, Error {
    case notTrusted = "not_trusted", settingsIncomplete = "settings_incomplete", directoryGone = "dir_gone"
    case programGone = "program_gone", programUnusable = "program_unusable", alreadyTried = "already_tried"
    case shellUnsupported = "shell_unsupported", programResumeOff = "program_resume_off", unknownSource = "unknown_source"
}

struct DroneResumeBootstrap: Codable {
    let workspace: String
    let directory: String
    let configuration: URL
    let reported: [String]
    let assessment: DroneResumeAssessment

    func checkedCommand() throws -> [String] {
        guard getuid() != 0 else { throw DroneResumeSkip.programResumeOff }
        guard DroneResumePolicy.inside(directory, workspace, allowRoot: true) else { throw DroneResumeSkip.directoryGone }
        guard let path = assessment.programPath, let args = assessment.arguments else { throw DroneResumeSkip.notTrusted }
        guard let canonical = DroneResumePolicy.canonical(path), canonical == path else { throw DroneResumeSkip.programGone }
        guard !DroneResumePolicy.inside(path, workspace, allowRoot: true), access(path, X_OK) == 0 else { throw DroneResumeSkip.programUnusable }
        let policy: DroneResumePolicy
        do { policy = try DroneResumeAssessment.policy(at: configuration) } catch { throw DroneResumeSkip.settingsIncomplete }
        guard let command = try? policy.reconstruct(argv: reported, directory: directory, workspace: workspace),
              Array(command.dropFirst()) == args else { throw DroneResumeSkip.notTrusted }
        if let node = assessment.interpreter {
            guard DroneResumePolicy.canonical(node) == node, !DroneResumePolicy.inside(node, workspace, allowRoot: true),
                  access(node, X_OK) == 0 else { throw DroneResumeSkip.programUnusable }
            return [node, path] + args
        }
        return [path] + args
    }

    /// This fixed hook runs the helper as a foreground job. Reported text never becomes shell source.
    private static let zshHook = """
    typeset -g __drone_resume_receipt="$ZDOTDIR/command.json"
    unset ZDOTDIR
    [[ -r "$HOME/.zshenv" ]] && source "$HOME/.zshenv"
    function __drone_resume_once() {
        precmd_functions=(${precmd_functions:#__drone_resume_once})
        local receipt="$__drone_resume_receipt" helper="$__DRONE_RESUME_HELPER"
        unset __drone_resume_receipt __DRONE_RESUME_HELPER
        command "$helper" --resume-bootstrap "$receipt"
        unfunction __drone_resume_once
    }
    typeset -ga precmd_functions
    precmd_functions+=(__drone_resume_once)
    """

    func stage(in catalog: URL, shell: String) throws -> [String: String] {
        guard (shell as NSString).lastPathComponent == "zsh" else { throw DroneResumeSkip.shellUnsupported }
        _ = try checkedCommand()
        guard let helper = Bundle.main.executableURL?.resolvingSymlinksInPath(), access(helper.path, X_OK) == 0 else {
            throw DroneResumeSkip.programUnusable
        }
        let root = catalog.appendingPathComponent("resume-bootstrap-" + UUID().uuidString, isDirectory: true)
        try DroneFileSystem.ensurePrivateDirectory(root)
        do {
            try DroneFileSystem.writeAtomically(try JSONEncoder().encode(self), to: root.appendingPathComponent("command.json"), mode: 0o600)
            try DroneFileSystem.writeAtomically(Data(Self.zshHook.utf8), to: root.appendingPathComponent(".zshenv"), mode: 0o600)
            return ["ZDOTDIR": root.path, "__DRONE_RESUME_HELPER": helper.path]
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    static func removeUnclaimed(environment: [String: String]) {
        guard let path = environment["ZDOTDIR"], URL(fileURLWithPath: path).lastPathComponent.hasPrefix("resume-bootstrap-") else { return }
        let directory = open(path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { return }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return }
        _ = unlinkat(directory, "command.json", 0)
        _ = unlinkat(directory, ".zshenv", 0)
        _ = rmdir(path)
    }

    static func consume(_ url: URL) throws -> Self {
        let directory = url.deletingLastPathComponent()
        guard url.lastPathComponent == "command.json", directory.lastPathComponent.hasPrefix("resume-bootstrap-"),
              try DroneFileSystem.verifyPrivateDirectoryIfPresent(directory) else { throw DroneResumeSkip.unknownSource }
        let parent = open(directory.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard parent >= 0 else { throw DroneResumeSkip.unknownSource }
        defer { close(parent) }
        let fd = openat(parent, "command.json", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw DroneResumeSkip.alreadyTried }
        defer { close(fd) }
        var info = stat(), named = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &info) == 0, info.st_uid == getuid(),
              (info.st_mode & S_IFMT) == S_IFREG, info.st_mode & 0o777 == 0o600, info.st_nlink == 1,
              (1...16384).contains(info.st_size),
              fstatat(parent, "command.json", &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == info.st_dev, named.st_ino == info.st_ino,
              unlinkat(parent, "command.json", 0) == 0 else { throw DroneResumeSkip.unknownSource }
        defer { _ = unlinkat(parent, ".zshenv", 0); _ = rmdir(directory.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: 16385), data.count == info.st_size else { throw DroneResumeSkip.unknownSource }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    static func run(_ path: String) -> Never {
        do {
            let receipt = try consume(URL(fileURLWithPath: path))
            let command = try receipt.checkedCommand()
            guard chdir(receipt.directory) == 0 else { throw DroneResumeSkip.directoryGone }
            signal(SIGPIPE, SIG_DFL)
            var arguments = command.map { strdup($0) } + [nil]
            defer { for argument in arguments { free(argument) } }
            guard arguments.dropLast().allSatisfy({ $0 != nil }) else { throw DroneResumeSkip.programUnusable }
            _ = arguments.withUnsafeMutableBufferPointer { execv(command[0], $0.baseAddress!) }
            throw DroneResumeSkip.programUnusable
        } catch {
            let reason = error as? DroneResumeSkip ?? .unknownSource
            FileHandle.standardError.write(Data(("Drone resume skipped (" + reason.rawValue + ")\n").utf8))
            exit(1)
        }
    }
}
