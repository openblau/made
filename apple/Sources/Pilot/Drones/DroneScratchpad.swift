import CryptoKit
import Foundation

/// A private, per-command copy of the referenced part of one Claude session.
/// Commands in parallel never share a writable scratch directory on a Drone.
struct DroneScratchpad: Codable, Sendable {
    let root: String
    let remote: String
    let token: UUID

    var aliases: [String] { [root, String(root.dropFirst("/private".count))] }

    enum Failure: Error { case localOnly, transfer }

    struct Plan: Sendable {
        let root: String
        let names: Set<String>

        static func select(command: String, cwd: String) throws -> Plan? {
            let input = cwd + "\n" + command
            guard input.contains("/tmp/claude-") else { return nil }
            let pattern = #/(?:\/private)?\/tmp\/claude-([0-9]+)\/s\/([a-zA-Z0-9_-]+)\/scratchpad(?=$|[\/\s'";&|)])/#
            guard let first = input.firstMatch(of: pattern), first.1 == String(getuid()) else { throw Failure.localOnly }
            let root = "/private/tmp/claude-\(getuid())/s/\(first.2)/scratchpad"
            let text = input.replacing(pattern, with: { match in
                match.1 == first.1 && match.2 == first.2 ? "@PAD@" : String(match.0)
            })
            guard !text.contains("/tmp/claude-"), !text.contains("/.."), !text.contains("localhost:"),
                  !text.contains("127.0.0.1:"), !text.contains("::1]:"), !text.contains("@PAD@/.") else { throw Failure.localOnly }
            var expanded = text
            for assignment in text.matches(of: #/(\w+)=["']?@PAD@(?=[\s'";&|\/])/#) {
                let name = String(assignment.1)
                expanded = expanded.replacingOccurrences(of: "$" + name + "/", with: "@PAD@/")
                    .replacingOccurrences(of: "$" + "{" + name + "}/", with: "@PAD@/")
            }
            let names = Set(expanded.matches(of: #/@PAD@\/([A-Za-z0-9_-][A-Za-z0-9_.-]*)/#).map { String($0.1) })
            guard !names.isEmpty, names.count <= 64,
                  !expanded.contains("@PAD@/$"), !expanded.contains("@PAD@/*") else { throw Failure.localOnly }
            return Plan(root: root, names: names)
        }

        func send(to shell: DroneShell, token: UUID, records: URL) async throws -> DroneScratchpad {
            let local = try await Task.detached { try Snapshot.read(root: root, names: names) }.value
            let name = ".pilot-scratch-" + token.uuidString
            let remote = try await shell.text("umask 077 && mkdir \(name) && cd \(name) && pwd -P")
            guard remote.hasPrefix("/"), remote.hasSuffix("/" + name), !remote.contains("\n") else { throw Failure.transfer }
            let pad = DroneScratchpad(root: root, remote: remote, token: token)
            do {
                let data = try await Task.detached {
                    try pad.upload(local, records: records)
                }.value
                let result = try await shell.output(pad.helper(Self.unpack, size: data.count), input: data)
                guard result == Data("ok".utf8) else { throw Failure.transfer }
                return pad
            } catch {
                await pad.discard(shell, records: records)
                throw error
            }
        }

        private static let unpack = #"""
        use strict; use JSON::PP; use MIME::Base64; use File::Path; use File::Basename;
        umask 077;
        my $d = ""; my $n = shift;
        while (length $d < $n) { sysread(STDIN, $d, $n-length($d), length $d) or die }
        my $s = decode_json($d);
        for (@{$s->{directories}}) { File::Path::make_path($_) }
        while (my ($path, $item) = each %{$s->{files}}) {
          File::Path::make_path(File::Basename::dirname($path));
          open my $f, ">", $path or die; print $f decode_base64($item->{data}) or die; close $f or die;
          chmod $item->{mode}, $path or die;
        }
        print "ok";
        """#
    }

    private struct Item: Codable, Sendable {
        var data: Data
        var mode: Int

        var digest: Data { Data(SHA256.hash(data: data + Data(String(mode).utf8))) }

        mutating func replace(_ paths: [(String, String)]) {
            guard !data.contains(0), paths.contains(where: { data.range(of: Data($0.0.utf8)) != nil }),
                  let text = String(data: data, encoding: .utf8) else { return }
            data = Data(PathRewriter.rewrite(text, paths).utf8)
        }
    }

    private struct Snapshot: Codable, Sendable {
        var directories: [String] = []
        var files: [String: Item] = [:]

        static func read(root: String, names: Set<String>) throws -> Self {
            let base = try DroneScratchpad.openRoot(root)
            defer { close(base) }
            var snapshot = Self(), remaining = 16 * 1_048_576
            var pending = Array(names)
            while let name = pending.popLast() {
                guard valid(name), snapshot.directories.count + snapshot.files.count + pending.count < 2_048 else { throw Failure.localOnly }
                let fd = openat(base, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
                if fd < 0, errno == ENOENT, names.contains(name) { continue }
                guard fd >= 0 else { throw Failure.localOnly }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_uid == getuid() else { throw Failure.localOnly }
                if (info.st_mode & S_IFMT) == S_IFDIR {
                    snapshot.directories.append(name)
                    let children = try FileManager.default.contentsOfDirectory(atPath: root + "/" + name)
                    guard children.count < 2_048 else { throw Failure.localOnly }
                    pending += children.map { name + "/" + $0 }
                } else {
                    let item = try item(fd, info: info, limit: remaining)
                    remaining -= item.data.count
                    // A URL recorded in a result or patch is data. Only executable
                    // inputs and scripts need a running local service.
                    let kind = (name as NSString).pathExtension.lowercased()
                    let script = item.mode & 0o111 != 0 || item.data.starts(with: "#!".utf8)
                        || ["sh", "zsh", "bash", "js", "mjs", "cjs", "ts", "py", "rb", "pl", "swift"].contains(kind)
                    if script, ["localhost:", "127.0.0.1:", "::1]:"].contains(where: { item.data.range(of: Data($0.utf8)) != nil }) {
                        throw Failure.localOnly
                    }
                    snapshot.files[name] = item
                }
            }
            return snapshot
        }

        static func item(_ fd: Int32, info: stat, limit: Int) throws -> Item {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1, info.st_size <= limit else { throw Failure.localOnly }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let data = try handle.read(upToCount: Int(info.st_size) + 1) ?? Data()
            guard data.count == info.st_size else { throw Failure.localOnly }
            return Item(data: data, mode: Int(info.st_mode & 0o777))
        }

        static func valid(_ path: String) -> Bool {
            let parts = path.components(separatedBy: "/")
            return path.utf8.count < 1_024 && parts.count < 32 && parts.allSatisfy { part in
                !part.isEmpty && !part.hasPrefix(".") && !part.contains("\0") && part != "node_modules"
                    && !["pem", "key", "p12", "pfx", "env", "lock"].contains((part as NSString).pathExtension.lowercased())
            }
        }
    }

    private static func openRoot(_ path: String) throws -> Int32 {
        guard let plan = try Plan.select(command: path + "/check", cwd: ""), plan.root == path else { throw Failure.localOnly }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.localOnly }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid() else { close(fd); throw Failure.localOnly }
        return fd
    }

    private func baseline(_ records: URL) -> URL { records.appendingPathComponent(token.uuidString + ".scratch") }

    private struct Baseline: Codable {
        let local: Data
        let sent: Data
    }

    private func upload(_ local: Snapshot, records: URL) throws -> Data {
        var upload = local
        var hashes: [String: Baseline] = [:]
        let map = aliases.map { ($0, remote) }
        for (name, original) in local.files {
            var sent = original
            sent.replace(map)
            hashes[name] = Baseline(local: original.digest, sent: sent.digest)
            upload.files[name] = sent
        }
        try JSONEncoder().encode(hashes).write(to: baseline(records), options: .atomic)
        return try JSONEncoder().encode(upload)
    }

    private func helper(_ perl: String, size: Int = 0) -> String {
        "cd \(DroneShellCommand.quoted(remote)) && exec /usr/bin/perl -e \(DroneShellCommand.quoted(perl)) \(size)"
    }

    private static let collect = #"""
    use strict; use JSON::PP; use MIME::Base64; use File::Find;
    $SIG{__WARN__} = sub { die @_ };
    my (%files, @dirs); my $left = 32*1024*1024; my $count = 2048;
    find({no_chdir=>1, wanted=>sub {
        return if $_ eq "."; my $p = substr($_,2);
        die if --$count < 0 || -l $_;
        if (-d _) { push @dirs, $p; return }
        die unless -f _ && (stat(_))[3] == 1 && -s _ <= $left;
        my $mode = (stat(_))[2] & 0777;
        open my $f, "<", $_ or die; my $data = "";
        while (1) { my $n = sysread($f, $data, 65536, length $data) // die; last unless $n; die if ($left -= $n) < 0 }
        $files{$p} = {data=>encode_base64($data,""),mode=>$mode};
    }}, ".");
    print encode_json({directories=>\@dirs, files=>\%files});
    """#

    // Two Drones finishing simultaneously must compare against the last
    // completed merge before replacing any files.
    private actor Merger {
        func merge(_ pad: DroneScratchpad, data: Data, records: URL) throws {
            try pad.apply(data, records: records)
        }
    }

    private static let merger = Merger()

    func finish(_ shell: DroneShell, records: URL) async throws {
        let data = try await shell.output(helper(Self.collect), limit: 48 * 1_048_576)
        try await Self.merger.merge(self, data: data, records: records)
        await discard(shell, records: records)
    }

    func discard(_ shell: DroneShell, records: URL) async {
        guard remote.hasSuffix("/.pilot-scratch-" + token.uuidString) else { return }
        _ = try? await shell.text("rm -rf .pilot-scratch-\(token.uuidString)")
        try? FileManager.default.removeItem(at: baseline(records))
    }

    private func apply(_ data: Data, records: URL) throws {
        let base = try Self.openRoot(root)
        defer { close(base) }
        let result = try JSONDecoder().decode(Snapshot.self, from: data)
        let old = try JSONDecoder().decode([String: Baseline].self, from: Data(contentsOf: baseline(records)))
        let names = Set(old.keys).union(result.files.keys)
        guard names.allSatisfy(Snapshot.valid), result.directories.allSatisfy(Snapshot.valid) else { throw Failure.transfer }
        for directory in result.directories.sorted() {
            let parts = directory.split(separator: "/")
            let parent = try Self.parent(of: parts, base: base)
            defer { close(parent) }
            guard mkdirat(parent, String(parts.last ?? ""), 0o700) == 0 || errno == EEXIST else { throw Failure.transfer }
        }
        var conflicts = false
        for name in names.sorted() {
            var next = result.files[name]
            guard next?.digest != old[name]?.sent else { continue }
            next?.replace([(remote, root)])
            let parts = name.split(separator: "/")
            let parent = try Self.parent(of: parts, base: base)
            defer { close(parent) }
            let leaf = String(parts.last ?? "")
            let fd = openat(parent, leaf, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_uid == getuid(),
                      try Snapshot.item(fd, info: info, limit: 16 * 1_048_576).digest == old[name]?.local else { conflicts = true; continue }
            } else if errno != ENOENT || old[name] != nil { conflicts = true; continue }
            if let next {
                try Self.write(next, to: leaf, parent: parent, isNew: old[name] == nil)
            } else if unlinkat(parent, leaf, 0) != 0 { throw Failure.transfer }
        }
        if conflicts { throw Failure.transfer }
    }

    private static func parent(of parts: [Substring], base: Int32) throws -> Int32 {
        let folder = parts.count == 1 ? "." : parts.dropLast().joined(separator: "/")
        let fd = openat(base, folder, O_DIRECTORY | O_NOFOLLOW_ANY | O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.transfer }
        return fd
    }

    private static func write(_ item: Item, to leaf: String, parent: Int32, isNew: Bool) throws {
        let name = ".pilot-" + UUID().uuidString
        let fd = openat(parent, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.transfer }
        defer { close(fd); unlinkat(parent, name, 0) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: item.data)
        guard fchmod(fd, mode_t(item.mode & 0o777)) == 0,
              renameatx_np(parent, name, parent, leaf, isNew ? UInt32(RENAME_EXCL) : 0) == 0 else { throw Failure.transfer }
    }
}
