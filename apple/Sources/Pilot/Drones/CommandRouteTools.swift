import Darwin
import Foundation

/// The files behind command routing, written to `~/.pilot` when Pilot starts.
///
/// The path has no spaces on purpose: Claude Code reads its wrapper setting as
/// a command line. `on/<pane>` exists while a pane's commands go to a Drone,
/// so a pane that runs locally never waits for Pilot. `commands` holds what
/// Pilot needs to continue a command after it was closed (`RoutedCommandFile`).
enum CommandRouteTools {
    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pilot", isDirectory: true)

    // Terminal startup only needs the configured host label. A kernel lookup
    // also works offline and does not wait for hostname resolution.
    private static var terminalHostName: String {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "localhost" }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    static func install(in folder: URL) throws {
        let files = FileManager.default
        for name in ["", "bin", "shell", "on", "commands"] {
            let directory = folder.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        for (name, text, mode) in [("bin/pilot-route", client, 0o700), ("shell/pilot.zsh", zsh, 0o600), ("shell/.zshenv", zshenv, 0o600)] {
            let file = folder.appendingPathComponent(name)
            if (try? String(contentsOf: file, encoding: .utf8)) != text { try Data(text.utf8).write(to: file, options: .atomic) }
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
    }

    /// What a new terminal's shell needs to load `pilot.zsh`.
    static func environment(paneID: UUID, workspaceID: UUID? = nil, folder: URL = defaultFolder, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var result = wrapper(paneID: paneID, folder: folder, base: base)
        let context = DroneEnvironmentPolicy.terminalContext(session: paneID, workspace: workspaceID.map { "ws:" + $0.uuidString.lowercased() }, host: terminalHostName, release: nil, path: base["PATH"])
        result.merge(context) { _, trusted in trusted }
        // Without the file, zsh would skip the user's own startup files.
        let shell = folder.appendingPathComponent("shell", isDirectory: true)
        if (base["SHELL"] ?? "/bin/zsh").hasSuffix("/zsh"),
           FileManager.default.isReadableFile(atPath: shell.appendingPathComponent(".zshenv").path) {
            result["ZDOTDIR"] = shell.path
            if let own = base["ZDOTDIR"], !own.isEmpty { result["PILOT_ZDOTDIR"] = own }
        }
        return result
    }

    /// What Claude Code needs to route its commands.
    static func wrapper(paneID: UUID, folder: URL = defaultFolder, base: [String: String]) -> [String: String] {
        let program = folder.path + "/bin/pilot-route"
        var result = ["PILOT_PANE": paneID.uuidString.lowercased()]
        // A wrapper of the user's own wins, and one that is missing would
        // stop every command.
        if base["CLAUDE_CODE_SHELL_PREFIX"] == nil, FileManager.default.isExecutableFile(atPath: program) {
            result["CLAUDE_CODE_SHELL_PREFIX"] = program
        }
        return result
    }

    /// Typed into a shell that started without `environment`.
    static func loadCommand(paneID: UUID, folder: URL = defaultFolder) -> String {
        " export PILOT_PANE=\(paneID.uuidString.lowercased()) CLAUDE_CODE_SHELL_PREFIX=${CLAUDE_CODE_SHELL_PREFIX:-\(folder.path)/bin/pilot-route}; "
            + "[ -z \"$ZSH_VERSION\" ] || source \(folder.path)/shell/pilot.zsh"
    }

    /// Programs that belong to this Mac: its repository, sign-ins, editors,
    /// and screen. Agents stay here too; the commands they run are routed.
    static let localPrograms = [
        "git", "gh", "git-lfs", "lazygit", "claude", "codex", "kimi", "cursor-agent", "grok", "gemini", "agy", "opencode",
        "ssh", "scp", "sftp", "mosh", "tmux", "screen", "vi", "vim", "nvim", "nano", "emacs", "hx", "code", "cursor", "zed", "xed",
        "open", "less", "more", "man", "pbcopy", "pbpaste", "osascript", "security", "drone", "sudo", "pilot-route",
    ]

    // MARK: On this Mac

    /// Runs one command where the pane's Run On menu says.
    ///
    /// Claude Code hands every shell command it starts to this program, also
    /// hooks and MCP servers. Those belong to the Mac Claude runs on, so only
    /// its Bash tool's commands, which load a shell snapshot and end by
    /// recording their folder, are routed.
    static let client = #"""
    #!/usr/bin/perl
    # Written by Pilot. Changes are replaced when Pilot starts.
    use strict; use warnings; use Cwd (); use Fcntl qw(:flock); use File::Basename (); use IO::Select; use IO::Socket::UNIX;
    my $base = File::Basename::dirname(File::Basename::dirname(Cwd::abs_path($0)));
    my $tty = @ARGV && $ARGV[0] eq "--tty" ? shift(@ARGV) : "";
    # --resume continues a command a closed Pilot left running; a new shell asks.
    my $token = @ARGV > 1 && $ARGV[0] eq "--resume" ? (splice @ARGV, 0, 2)[1] : "";
    my $resuming = length $token;
    my $command = join " ", @ARGV;
    my $pane = $ENV{PILOT_PANE} // "";
    my $own = ($ENV{SHELL} // "") =~ m{/(?:zsh|bash)$} ? $ENV{SHELL} : "/bin/zsh";
    my $shell = $tty || $command =~ m{/shell-snapshots/snapshot-zsh} ? ($own =~ /zsh$/ ? $own : "/bin/zsh")
      : $command =~ m{/shell-snapshots/} ? ($own =~ /bash$/ ? $own : "/bin/bash") : "/bin/bash";
    my $saved = "";
    sub note { print STDERR "[Pilot] $_[0]" . ($saved ? "\r\n" : "\n") }
    sub here { exec { $shell } $shell, "-c", $command; exit 127 }

    my ($record, $text) = ($ENV{PILOT_CWD_FILE} // "", $command);
    if (!$tty) {
      here() unless $command =~ m{/shell-snapshots/} && $command =~ s/ && pwd -P >\| (\S+)\s*$/ && pwd -P >&8/;
      $record = $1; $text = $command; $text =~ s/^.*?&& eval //s;
      $record =~ s/^(['"])(.*)\1$/$2/;
    }
    # From here on `here` needs the command as Claude wrote it.
    $command = join " ", @ARGV; my $send = $command; $send =~ s/ && pwd -P >\| \S+\s*$/ && pwd -P >&8/ unless $tty;
    exit 0 if $resuming && ($pane !~ /^[0-9a-f-]{36}$/ || $token !~ /^[0-9a-f-]{36}$/);
    unless ($resuming) {
      here() if $pane !~ /^[0-9a-f-]{36}$/ || !-e "$base/on/$pane";
      my $names = "@LOCAL@";
      here() if $text =~ m{(?:^|[;&|(\n`'"]|\b(?:then|do|else|exec|time|xargs|command|env|nohup)\s)\s*(?:\w+=\S*\s+)*(?:[\w./~-]*/)?(?:$names)(?=[\s;&|)'"]|$)};
      if ($text =~ m{/tmp/claude-\d+/} && (Cwd::getcwd() // "") !~ m{/tmp/claude-\d+/}) { note("This uses Claude's temporary files, so it ran on this Mac."); here() }
    }

    # Only one terminal follows a command; another shell in the pane leaves it be.
    my $lock;
    sub hold { $token =~ /^[0-9a-f-]{36}$/ && open($lock, ">>", "$base/commands/$token.lock") && flock($lock, LOCK_EX | LOCK_NB) }
    if ($resuming) { exit 0 unless hold(); note("Continuing a command that was running on a Drone when this terminal closed.") }
    my $socket = $resuming ? undef : IO::Socket::UNIX->new(Peer => "$base/route");
    unless ($resuming || $socket) { note("Pilot isn't open, so this ran on this Mac."); here() }
    $SIG{PIPE} = "IGNORE";
    # Stopped while Pilot is closed: the next Pilot ends it on the Drone.
    my $waiting = 0;
    sub stopped { if ($waiting && length $token && open my $file, ">", "$base/commands/$token.stop") { close $file } }
    $SIG{INT} = $SIG{TERM} = sub { stopped(); exit 130 };
    # A terminal that closes leaves the command to the pane's next shell.
    $SIG{HUP} = sub { stopped() unless $tty; exit 129 };
    sub put { my ($to, $data) = @_; my $at = 0;
      while ($at < length $data) { my $n = syswrite($to, $data, length($data) - $at, $at); next if !defined $n && $!{EINTR}; return 0 unless $n; $at += $n } 1 }
    my ($rows, $cols) = (24, 80);
    if ($tty && -t STDIN) {
      ($rows, $cols) = split " ", `/bin/stty size`; chomp($saved = `/bin/stty -g`);
      system "/bin/stty", "raw", "-echo";
    }
    END { my $code = $?; system "/bin/stty", $saved if $saved; $? = $code }

    # Output passed on and keys Pilot confirmed, so a returning Pilot neither
    # repeats the one nor loses the other. Unknown until Pilot names the command.
    my ($known, $shown, $confirmed, $pending, $typing) = (0, 0, 0, "", $tty ? 1 : 0);
    sub rejoin {
      $waiting = 1;
      my ($held, $told) = ("", 0);
      while (1) {
        my $next = IO::Socket::UNIX->new(Peer => "$base/route");
        if ($next) {
          $pending .= $held;
          put($next, join("", map { pack "N/a*", $_ } "2", $pane, $token, $known ? ($shown, $confirmed) : ("", "")) . $pending);
          $waiting = 0;
          return $next;
        }
        unless ($told++) {
          note(($resuming && !$known ? "Pilot isn't open." : "Pilot closed.")
            . " This command keeps running on the Drone and continues here when Pilot opens. Press Control-C to stop it.");
        }
        if ($typing && IO::Select->new(\*STDIN)->can_read(0.5)) {
          if (sysread STDIN, my $keys, 16384) {
            if ($keys =~ /\x03/) { stopped(); exit 130 }
            $held .= $keys if length $held < 1048576;
          } else { $typing = 0 }
        } elsif (!$typing) { select undef, undef, undef, 0.5 }
      }
    }
    if ($resuming) { $socket = rejoin() }
    else { put($socket, join "", map { pack "N/a*", $_ } "1", $pane, Cwd::getcwd() // "", $ENV{PWD} // "", $tty ? 1 : 0, $rows || 24, $cols || 80, $shell, $send) }
    my $ready = IO::Select->new($socket); $ready->add(\*STDIN) if $typing;
    my $buffer = "";
    while (1) {
      for my $from ($ready->can_read) {
        if ($from != $socket) {
          if (sysread STDIN, my $keys, 16384) { $pending .= $keys; put($socket, $keys) } else { $typing = 0; $ready->remove($from) }
          next;
        }
        my $n = sysread $socket, $buffer, 65536, length $buffer;
        next if !defined $n && $!{EINTR};
        unless ($n) {
          unless (length $token) { note("The connection to Pilot ended before this command finished."); exit 1 }
          $buffer = "";
          $socket = rejoin();
          $ready = IO::Select->new($socket); $ready->add(\*STDIN) if $typing;
          last;
        }
        while (length $buffer >= 5 && length $buffer >= 5 + unpack "x N", $buffer) {
          my ($kind, $data) = unpack "a N/a*", $buffer; substr($buffer, 0, 5 + length $data) = "";
          if ($kind eq "O") { exit 141 unless put(\*STDOUT, $data); $shown += length $data }
          elsif ($kind eq "R") { put(\*STDERR, $data); $shown += length $data }
          elsif ($kind eq "N") { put(\*STDERR, $data) }
          elsif ($kind eq "S") {
            my ($name, $from, $to) = split " ", $data;
            ($shown, $confirmed, $known) = ($from, $to, 1) unless $known;
            unless ($lock) { $token = $name; hold() }
          } elsif ($kind eq "A" && length $data == 8) {
            my $to = unpack "Q>", $data;
            if ($to > $confirmed) { substr($pending, 0, ($to - $confirmed < length $pending ? $to - $confirmed : length $pending)) = ""; $confirmed = $to }
          } elsif ($kind eq "L") {
            note($data) if length $data;
            if ($saved) { system "/bin/stty", $saved; $saved = "" }
            here();
          } elsif ($kind eq "X") {
            my ($code, $folder) = unpack "C a*", $data;
            if (length $record && length $folder && open my $file, ">", $record) { print $file $folder; close $file }
            exit $code;
          }
        }
      }
    }
    """#.replacingOccurrences(of: "@LOCAL@", with: localPrograms.map { $0.replacingOccurrences(of: "-", with: "\\\\-") }.joined(separator: "|")) + "\n"

    /// Restores the user's own zsh setup first; Pilot's part loads after it.
    static let zshenv = #"""
    # Written by Pilot. Changes are replaced when Pilot starts.
    if [[ -n $PILOT_ZDOTDIR ]]; then export ZDOTDIR=$PILOT_ZDOTDIR; else unset ZDOTDIR; fi
    unset PILOT_ZDOTDIR
    [[ -r ${ZDOTDIR:-$HOME}/.zshenv ]] && source ${ZDOTDIR:-$HOME}/.zshenv
    if [[ -o interactive ]]; then
      typeset -g _pilot_file=${${(%):-%x}:A:h}/pilot.zsh
      _pilot_start() { precmd_functions=(${precmd_functions:#_pilot_start}); [[ -r $_pilot_file ]] && source $_pilot_file }
      precmd_functions+=(_pilot_start)
    fi

    """#

    /// Sends typed commands along. A line that changes this shell, or names
    /// only programs of this Mac, runs here as usual.
    static let zsh = #"""
    # Written by Pilot. Changes are replaced when Pilot starts.
    [[ -o interactive && -n $PILOT_PANE && -z $_pilot_base ]] || return 0
    typeset -g _pilot_base=${${(%):-%x}:A:h:h}
    export PILOT_PANE
    [[ -n $CLAUDE_CODE_SHELL_PREFIX ]] || export CLAUDE_CODE_SHELL_PREFIX=$_pilot_base/bin/pilot-route

    _pilot_routes() {
      emulate -L zsh
      local word start=1 answer=1 setting=0
      for word in "${(@z)1}"; do
        case $word in
          ';'|'&&'|'||'|'|'|'|&'|'!') (( setting )) && return 1; start=1; continue ;;
          '&'|'&!'|'&|'|'('|'{'|'(('|'<<'*) return 1 ;;
        esac
        (( start )) || continue
        # `CI=1 make` can go; `CI=1` alone sets a variable of this shell.
        if [[ $word =~ '^[A-Za-z_][A-Za-z0-9_]*=' ]]; then setting=1; continue; fi
        start=0 setting=0
        case ${word:t} in
          (@LOCAL@) return 1 ;;
          (cd|echo|printf|test|\[|true|false|pwd) continue ;;
        esac
        (( $+builtins[$word] || $+functions[$word] || $+reswords[$word] || $reswords[(Ie)$word] )) && return 1
        (( $+aliases[$word] && ! $+commands[$word] )) && return 1
        answer=0
      done
      (( setting )) && return 1
      return answer
    }

    _pilot_run() {
      local record=$(mktemp -t pilot-folder) code folder
      PILOT_CWD_FILE=$record $_pilot_base/bin/pilot-route --tty "$@"
      code=$?
      folder=$(<$record); rm -f -- $record
      [[ -n $folder && $folder != $PWD && -d $folder ]] && cd -q -- $folder
      return $code
    }

    _pilot_accept_line() {
      local on=$_pilot_base/on/$PILOT_PANE
      if [[ $CONTEXT == start && -r $on ]] && _pilot_routes "$BUFFER"; then
        local name=@${"$(<$on)"//[^A-Za-z0-9._-]/-}
        print -sr -- "$BUFFER"
        functions[$name]='_pilot_run "$@"'
        BUFFER=" $name ${(qq)BUFFER}"
        CURSOR=$#BUFFER
      fi
      zle _pilot_own_accept_line
    }
    # The line as typed is in the history already.
    _pilot_history() { [[ $1 != ' @'* ]] }
    zmodload zsh/parameter
    zshaddhistory_functions+=(_pilot_history)
    zle -A accept-line _pilot_own_accept_line
    zle -N accept-line _pilot_accept_line

    # A command that was running when this pane's last shell ended.
    () {
      local file
      for file in $_pilot_base/commands/$PILOT_PANE.t.*.json(N); do _pilot_run --resume ${${file:t:r}##*.}; done
    }

    """#.replacingOccurrences(of: "@LOCAL@", with: localPrograms.joined(separator: "|"))

    // MARK: On the Drone

    /// The login shell's environment, NUL-separated.
    static let loginEnvironment = #""$SHELL" -l -i -c '/usr/bin/env -0 >&9' 9>&1 </dev/null >/dev/null 2>&1"#

    /// Reads one command from stdin, runs it, and prints framed output:
    /// a letter, a length, and data. `X` ends it with the exit code and folder.
    static let runner: String = "exec /usr/bin/perl -e " + DroneShellCommand.quoted(#"""
    use strict; use IO::Select; use POSIX ();
    sub take { my ($n, $b) = (shift, ""); while (length $b < $n) { sysread(STDIN, $b, $n - length $b, length $b) or exit 1 } $b }
    my ($dir, $tty, $rows, $cols, $shell, $command, @env) = map { take(unpack "N", take(4)) } 1 .. unpack "N", take(4);
    my ($drone_session, $drone_bin, $drone_browser) = ($ENV{DRONE_SESSION}, $ENV{DRONE_BIN_DIR}, $ENV{BROWSER});
    for (@env) { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if defined $v && $k =~ /^\w+$/ }
    delete @ENV{qw(PWD OLDPWD SHLVL _)};
    $ENV{PATH} .= join "", map { ":$_" } "$ENV{HOME}/.local/bin", "$ENV{HOME}/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin";
    if (defined $drone_session && length $drone_session) { $ENV{DRONE_SESSION} = $drone_session; }
    if (defined $drone_bin && length $drone_bin) {
      $ENV{DRONE_BIN_DIR} = $drone_bin;
      $ENV{PATH} = "$drone_bin:$ENV{PATH}";
    }
    if (($ENV{DRONE_BROWSER} // "") eq "off" && defined $drone_browser && ($ENV{BROWSER} // "") eq $drone_browser) {
      delete $ENV{BROWSER};
    }
    sub frame { my ($b, $at) = ($_[0] . pack("N/a*", $_[1]), 0);
      while ($at < length $b) { my $n = syswrite(STDOUT, $b, length($b) - $at, $at); exit 1 unless $n; $at += $n } }
    unless (chdir $dir) { frame("R", "This folder is not in the copy on the Drone.\n"); frame("X", pack "C", 1); exit }
    $^F = 20; pipe my $out, my $out_w; pipe my $err, my $err_w; pipe my $cwd, my $cwd_w;
    my $pid = fork // exit 1;
    if (!$pid) {
      open STDIN, "<", "/dev/null" unless $tty;
      POSIX::dup2(fileno $out_w, 1); POSIX::dup2(fileno($tty ? $out_w : $err_w), 2); POSIX::dup2(fileno $cwd_w, 8);
      for ($out, $out_w, $err, $err_w, $cwd, $cwd_w) { POSIX::close(fileno $_) unless fileno $_ == 8 }
      if ($tty) { $ENV{TERM} = "xterm-256color"; $ENV{COLORTERM} = "truecolor";
        exec "/usr/bin/script", "-q", "/dev/null", $shell, "-c", "stty rows $rows cols $cols 2>/dev/null\n$command\ncode=\$?; pwd -P >&8; exit \$code" }
      exec $shell, "-c", $command; exit 127;
    }
    close $_ for $out_w, $err_w, $cwd_w;
    my %kind = (fileno $out, "O", fileno $err, "R"); my ($folder, $status) = ("");
    my $open = IO::Select->new($out, $err, $cwd);
    while (1) {
      my @ready = $open->can_read(defined $status ? 0.05 : 0.02);
      for my $from (@ready) {
        my $n = sysread $from, my $data, 32768;
        if (!$n) { $open->remove($from) } elsif ($from == $cwd) { $folder .= $data } else { frame($kind{fileno $from}, $data) }
      }
      last if defined $status && !@ready;
      if (!defined $status) { select undef, undef, undef, 0.02 unless $open->count; $status = $? if waitpid($pid, POSIX::WNOHANG) == $pid }
    }
    $folder =~ s/\n\z//;
    frame("X", pack("C", $status & 127 ? 128 + ($status & 127) : $status >> 8) . $folder);
    """#)
}

// MARK: - The terminal's session

extension PersistentTerminalSession {
    /// Whether the session runs, but was started without this variable.
    static func isMissing(_ name: String, sessionName: String) async -> Bool {
        guard let output = await tmux(["show-environment", "-t", "=\(sessionName)"]) else { return false }
        return !output.split(separator: "\n").contains { $0.hasPrefix(name + "=") }
    }

    static func setEnvironment(_ name: String, _ value: String, sessionName: String) async {
        _ = await tmux(["set-environment", "-t", "=\(sessionName)", name, value])
    }

    private static func tmux(_ arguments: [String]) async -> String? {
        guard let path = tmuxExecutablePath() else { return nil }
        let result = try? await ProcessRunner.run(ProcessInvocation(
            executableURL: URL(fileURLWithPath: path), arguments: arguments,
            timeout: .seconds(1), standardOutputLimit: 65_536, standardErrorLimit: 4096
        ))
        return result.map { String(decoding: $0.standardOutput, as: UTF8.self) }
    }
}
