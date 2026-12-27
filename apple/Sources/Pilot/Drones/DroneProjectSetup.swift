import Foundation
import os

/// Run only for jobs, after checkout and before any user command. Both the
/// terminal pipe and the jobs API use the same worker-side setup program.
enum DroneProjectSetup {
    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { "Dependency setup failed. " + reason }
    }

    struct Environment: Sendable {
        var paths: [String] = []
        var installed: [String] = []

        func apply(to fields: inout [Data]) {
            guard !paths.isEmpty else { return }
            let path = fields.last(where: { $0.starts(with: "PATH=".utf8) })
            let existing = path.map { String(decoding: $0.dropFirst(5), as: UTF8.self) } ?? DroneEnvironmentPolicy.defaultPath
            fields.append(Data(("PATH=" + (paths + [existing]).joined(separator: ":")).utf8))
        }

        var export: String {
            paths.isEmpty ? "" : "export PATH=" + DroneShellCommand.quoted(paths.joined(separator: ":")) + ":\"$PATH\"\n"
        }
    }

    private struct Receipt: Decodable {
        let paths: [String]
        let installed: [String]
    }

    private static let manifests = ["package.json", "requirements.txt", "uv.lock"]
    static func needsSetup(at directory: URL, relative: String = "") -> Bool {
        var folder = directory
        for part in [""] + relative.split(separator: "/").map(String.init) {
            folder = folder.appendingPathComponent(part)
            if manifests.contains(where: { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) { return true }
        }
        return false
    }

    static func needsNode(_ command: String) -> Bool {
        command.contains(#/(?:^|[\s;|&'"/])(?:node|npm|npx|pnpm|yarn|bun)(?:$|[\s;|&'"])/#)
    }

    /// A Claude command can name the controller's nvm installation explicitly.
    /// Resolve that tool through the prepared PATH instead of copying binaries.
    static func portableCommand(_ command: String, home: String?) -> String {
        guard let home, !home.isEmpty, command.contains(home + "/.nvm/versions/node/") else { return command }
        return command.replacing(#/\/Users\/[^\/\s]+\/\.nvm\/versions\/node\/v[0-9.]+\/bin\/(node|npm|npx)(?=$|[\s;|&'"])/#) {
            $0.0.hasPrefix(home + "/") ? String($0.1) : String($0.0)
        }
    }

    static func prepare(
        shell: DroneShell, folder: String, relative: String = "", requireNode: Bool = false
    ) async throws -> Environment {
        let args = [folder, relative, requireNode ? "1" : "0"].map(DroneShellCommand.quoted).joined(separator: " ")
        let script = "exec /usr/bin/perl -e " + DroneShellCommand.quoted(program) + " -- " + args
        let output = try await shell.output(AgentChatDroneRun.Script.inLoginEnvironment(script),
                                            limit: 16_384, timeout: .seconds(900))
        return try receipt(output)
    }

    private static func receipt(_ output: Data) throws -> Environment {
        let answer = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = try? JSONDecoder().decode(Receipt.self, from: output),
              value.paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains(":") && !$0.contains("\0") && !$0.contains("\n") }) else {
            let reason = answer.hasPrefix("setup: ") ? String(answer.dropFirst(7).prefix(240)) : "The Drone did not confirm installation."
            throw Failure(reason: reason)
        }
        return Environment(paths: value.paths, installed: value.installed)
    }

    static func process(
        executable: String, arguments: [String], workspace: String, harvest: DroneHarvestSpec?, setup: Environment
    ) -> DroneToolProcessRequest {
        // Only known tool names need the private runtime path. Keep user
        // arguments separate from the fixed shell program, including $ and quotes.
        let managed = ["node", "npm", "npx", "bun", "pnpm", "yarn", "python", "python3", "pip", "pip3", "uv", "sh", "bash", "zsh"]
        if !setup.paths.isEmpty, managed.contains(executable) {
            return DroneToolProcessRequest(executable: "sh", arguments: ["-c", setup.export + "exec \"$@\"", "pilot", executable] + arguments,
                                           workspaceKey: workspace, harvest: harvest)
        }
        return DroneToolProcessRequest(executable: executable, arguments: arguments, workspaceKey: workspace, harvest: harvest)
    }

    /// Tool arguments are individually bounded. Perl joins consecutive -e
    /// lines before parsing. No project values are interpolated into code.
    static func request(workspace: String, requireNode: Bool) -> DroneToolProcessRequest {
        var args: [String] = [], chunk = ""
        for line in program.split(separator: "\n", omittingEmptySubsequences: false) {
            if chunk.utf8.count + line.utf8.count + 1 > DroneLimits.maxToolArgumentBytes {
                args += ["-e", chunk]
                chunk = ""
            }
            chunk += line + "\n"
        }
        args += ["-e", chunk, "--", ".", "", requireNode ? "1" : "0"]
        return DroneToolProcessRequest(executable: "perl", arguments: args, timeout: 900, outputLimit: 16_384, workspaceKey: workspace)
    }

    static func prepare(client: DroneToolClient, workspace: String, requireNode: Bool) async throws -> Environment {
        let bytes = OSAllocatedUnfairLock(initialState: Data())
        let result = try await client.run(request(workspace: workspace, requireNode: requireNode), onEvent: { event in
            if case .output(let record) = event { bytes.withLock { $0.append(record.data) } }
        })
        let environment = try receipt(bytes.withLock { $0 })
        guard result.status == .succeeded else { throw Failure(reason: "The installer stopped before the job started.") }
        return environment
    }

    /// Keep package-manager diagnostics on the worker. Never stream registry
    /// credentials, login shell output or install logs into the chat.
    static let program = #"""
    use strict; use Cwd qw(abs_path); use Digest::SHA; use JSON::PP; use Fcntl qw(:DEFAULT :flock);
    my ($folder, $relative, $force_node) = @ARGV;
    sub fail { print "setup: $_[0]\n"; exit 1 }
    chdir $folder or fail("Missing checkout.");
    my $root = abs_path(".");
    for (keys %ENV) { delete $ENV{$_} unless /^(HOME|PATH|TMPDIR|LANG|LC_ALL|USER|LOGNAME|SHELL)$/ }
    my @bins; my @installed;
    $ENV{PATH} .= ":$ENV{HOME}/.bun/bin:$ENV{HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin";
    $ENV{CI} = "1"; $ENV{GIT_TERMINAL_PROMPT} = "0"; $ENV{HOMEBREW_NO_AUTO_UPDATE} = "1";
    $ENV{HOMEBREW_NO_INSTALL_CLEANUP} = "1";
    open STDIN, "<", "/dev/null" or fail("Cannot open null device.");
    sub find_tool {
      for (split /:/, $ENV{PATH}) { return "$_/$_[0]" if m{^/} && -f "$_/$_[0]" && -x _ }
      return "";
    }
    sub prepend { unshift @bins, $_[0]; $ENV{PATH} = "$_[0]:$ENV{PATH}" }
    sub run {
      my ($step, @cmd) = @_;
      my $pid = fork; defined $pid or fail("Cannot start $step.");
      if (!$pid) {
        open STDOUT, ">", "/dev/null" or exit 1; open STDERR, ">&STDOUT" or exit 1;
        exec { $cmd[0] } @cmd; exit 127;
      }
      waitpid($pid,0); my $rc = $?;
      fail("$step failed (exit ".($rc & 127 ? 128 + ($rc & 127) : $rc >> 8)."). Check the worker's tools, registry access and lockfile.") if $rc;
      push @installed, $step;
    }
    sub brew {
      my ($formula) = @_;
      my $brew = find_tool("brew") or fail("Homebrew is required to install $formula.");
      run("brew install $formula", $brew, "install", "--formula", $formula);
    }
    sub read_small {
      my ($path) = @_;
      return "" unless -f $path;
      fail("Invalid manifest.") if -l $path || -s $path > 4194304;
      open my $fh, "<", $path or fail("Cannot read manifest."); local $/; return scalar(<$fh>) // "";
    }
    sub capture {
      open my $fh, "-|", @_ or fail("Cannot inspect tools.");
      my $text = <$fh> // ""; close $fh or fail("Cannot inspect tools.");
      chomp $text; return $text;
    }
    sub node {
      my $version = read_small(".nvmrc") || read_small(".node-version");
      my ($major) = $version =~ /^\s*v?(\d+)(?:\.|\s|$)/;
      my $current = find_tool("node");
      my $active = $current ? capture($current, "-v") : "";
      return $active if $active =~ /^v(\d+)\./ && ($major ? $1 == $major : $1 >= 20) && find_tool("npm");
      $major ||= 24;
      fail("Unsupported Node major version.") unless $major =~ /^(20|22|24|26)$/;
      my $formula = "node\@$major";
      for my $attempt (1,2) {
        for my $prefix ("/opt/homebrew", "/usr/local") {
          my $bin = "$prefix/opt/$formula/bin";
          next unless -x "$bin/node" && -x "$bin/npm";
          prepend($bin); return capture("$bin/node","-v");
        }
        brew($formula) if $attempt == 1;
      }
      fail("Node and npm unavailable after Homebrew install.");
    }
    sub signature {
      my $hash = Digest::SHA->new(256);
      for my $f (@_) {
        $hash->add($f, "\0");
        next unless -f $f;
        fail("Invalid dependency input.") if -l $f || -s $f > 67108864;
        open my $h, "<", $f or fail("Cannot read dependency input.");
        $hash->addfile($h); $hash->add("\0");
      }
      return $hash->hexdigest;
    }
    sub stamp {
      my ($path,$hash) = @_;
      my $tmp = "$path.$$";
      sysopen my $fh, $tmp, O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW, 0600 or fail("Cannot create install receipt.");
      print $fh $hash or fail("Cannot write receipt."); close $fh or fail("Cannot save receipt.");
      rename $tmp, $path or fail("Cannot store receipt.");
    }
    my @locations = (".");
    my $sub = "";
    for (split m{/}, $relative) {
      next if !length || $_ eq ".";
      fail("Invalid project folder.") if $_ eq "..";
      $sub = length $sub ? "$sub/$_" : $_;
      fail("Linked project folder.") if -l $sub;
      push @locations, $sub;
    }
    my @locks = qw(npm-shrinkwrap.json package-lock.json pnpm-lock.yaml yarn.lock bun.lock bun.lockb);
    my ($js) = grep { my $p = $_; -f "$p/package.json" && grep { -f "$p/$_" } @locks } reverse @locations;
    ($js) = grep { -f "$_/package.json" } reverse @locations unless defined $js;
    my ($py) = grep { -f "$_/requirements.txt" || (-f "$_/uv.lock" && -f "$_/pyproject.toml") } reverse @locations;
    my ($git, $lock);
    if (defined $js || defined $py) {
      $git = capture("/usr/bin/git", "rev-parse", "--absolute-git-dir");
      fail("Missing project state.") unless -d $git;
      sysopen $lock, "$git/pilot-setup.lock", O_CREAT|O_RDWR|O_NOFOLLOW, 0600 or fail("Cannot lock checkout.");
      flock $lock, LOCK_EX or fail("Cannot lock checkout.");
      if (-d ".git") {
        mkdir ".git/info" unless -d ".git/info";
        fail("Invalid Git metadata.") if -l ".git/info" || -l ".git/info/exclude";
        my $exclude = read_small(".git/info/exclude");
        unless ($exclude =~ /^# Pilot dependency directories$/m) {
          open my $out, ">>", ".git/info/exclude" or fail("Cannot exclude installed packages.");
          print $out "\n# Pilot dependency directories\nnode_modules/\n.venv/\n"; close $out or fail("Cannot save exclusions.");
        }
      }
    }
    if (defined $js || $force_node) {
      chdir "$root/$js" or fail("Missing JavaScript project.") if defined $js;
      my $runtime = node();
      if (defined $js) {
        my $pkg = eval { decode_json(read_small("package.json")) };
        fail("Invalid package.json.") unless ref $pkg eq "HASH";
        my @found = grep { -f } @locks;
        my $manager = $found[0] // "npm";
        $manager =~ s/[-.].*//; $manager = "npm" if $manager eq "package";
        my $pin = $pkg->{packageManager} // "";
        if ($pin =~ /^(npm|bun|pnpm|yarn)\@(\d+\.\d+\.\d+)(?:\+.*)?$/) {
          $manager = $1; $pin = "$1\@$2";
        } else { $pin = "" }
        fail("Unsupported dependency manager.") unless $manager =~ /^(npm|bun|pnpm|yarn)$/;
        my $tool = find_tool($manager);
        if (!$tool || ($pin && "$manager\@".capture($tool, "--version") ne $pin)) {
          my %defaults = (bun=>"bun@1.4.4", pnpm=>"pnpm@10.28.0", yarn=>"yarn@1.22.22");
          my $spec = $pin || $defaults{$manager} or fail("Missing npm.");
          my $prefix = "$git/pilot-$spec";
          $spec =~ s/^yarn\@([2-9])/\@yarnpkg\/cli-dist\@$1/;
          fail("Linked package manager directory.") if -l $prefix;
          unless (-x "$prefix/node_modules/.bin/$manager") {
            run("Install $manager", "npm", "install", "--prefix", $prefix, "--no-save", "--no-audit", "--no-fund", $spec);
          }
          prepend("$prefix/node_modules/.bin"); $tool = find_tool($manager);
        }
        my $version = capture($tool, "--version");
        my @inputs = ("package.json", @locks, ".npmrc", ".yarnrc.yml", "pnpm-workspace.yaml");
        if ($pkg->{workspaces} || -f "pnpm-workspace.yaml") {
          open my $ls, "-|", "/usr/bin/git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", "*/package.json" or fail("Cannot list workspace packages.");
          local $/ = "\0";
          while (my $p = <$ls>) { chomp $p; push @inputs, $p; fail("Too many packages.") if @inputs > 4096 }
          close $ls or fail("Cannot read workspace packages.");
        }
        my $key = Digest::SHA::sha256_hex(join("\0",$runtime,$manager,$version,signature(@inputs)));
        my $state = "$git/pilot-js-".Digest::SHA::sha256_hex($js);
        fail("Linked node_modules.") if -l "node_modules";
        my @required;
        for my $group (qw(dependencies devDependencies)) {
          next unless ref $pkg->{$group} eq "HASH";
          push @required, grep { m{^(?:\@[\w.-]+/)?[\w.-]+$} } keys %{$pkg->{$group}};
        }
        my $missing = !-f ".pnp.cjs" && grep { !-d "node_modules/$_" } @required;
        if (read_small($state) ne $key || $missing || (!-d "node_modules" && !-f ".pnp.cjs" && $pkg->{workspaces})) {
          my $frozen = @found > 0;
          my @args = $manager eq "npm" ? ($frozen ? "ci" : ("install","--no-package-lock"),"--include=dev","--no-audit","--no-fund")
            : ("install", $frozen ? ($manager eq "yarn" && $version !~ /^1\./ ? "--immutable" : "--frozen-lockfile") : ());
          unlink $state if -f $state;
          run("$manager $args[0]", $tool, @args);
          stamp($state,$key);
        }
        push @bins, abs_path(".")."/node_modules/.bin" if -d "node_modules/.bin";
      }
    }
    if (defined $py) {
      chdir "$root/$py" or fail("Missing Python project.");
      fail("Linked Python environment.") if -l ".venv";
      my $use_uv = -f "uv.lock" && -f "pyproject.toml";
      my $key = signature(qw(uv.lock pyproject.toml requirements.txt));
      my $state = "$git/pilot-python-".Digest::SHA::sha256_hex($py);
      if (read_small($state) ne $key || !-x ".venv/bin/python") {
        unlink $state if -f $state;
        if ($use_uv) {
          brew("uv") unless find_tool("uv");
          run("uv sync", "uv", "sync", "--frozen");
        } else {
          run("python3 -m venv", "python3", "-m", "venv", ".venv") unless -x ".venv/bin/python";
          run("pip install", ".venv/bin/python", "-m", "pip", "install", "--disable-pip-version-check", "-r", "requirements.txt");
        }
        stamp($state,$key);
      }
      prepend(abs_path(".")."/.venv/bin");
    }
    print encode_json({paths=>\@bins,installed=>\@installed});
    """#
}
