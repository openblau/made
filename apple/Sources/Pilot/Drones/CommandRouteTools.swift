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
        for name in ["", "bin", "shell", "on", "smart", "commands", "cwd", "claude-plugin/hooks", "claude-plugin/.claude-plugin"] {
            let directory = folder.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/pilot-route")
        guard files.isExecutableFile(atPath: bundled.path) else { throw CocoaError(.fileNoSuchFile) }
        let program = folder.appendingPathComponent("bin/pilot-route")
        if (try? files.destinationOfSymbolicLink(atPath: program.path)) != bundled.path {
            let temporary = program.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
            try files.createSymbolicLink(at: temporary, withDestinationURL: bundled)
            defer { try? files.removeItem(at: temporary) }
            guard rename(temporary.path, program.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        let hooks = #"{"hooks":{"SubagentStart":[{"matcher":"^(general-purpose|workflow-subagent)$","hooks":[{"type":"command","command":"\"${CLAUDE_PLUGIN_ROOT}/hooks/pilot-subagent-hook\""}]}]}}"#
        for (name, text, mode) in [("claude-plugin/hooks/hooks.json", hooks, 0o600),
                                   ("claude-plugin/.claude-plugin/plugin.json", #"{"name":"pilot-smart","version":"1.0.0"}"#, 0o600),
                                   ("claude-plugin/hooks/pilot-subagent-hook", subagentHook, 0o700), ("shell/smart-claude.md", smartClaudeInstructions, 0o600), ("shell/pilot.zsh", zsh, 0o600), ("shell/.zshenv", zshenv, 0o600)] {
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
    static let localPrograms = RouteShell.desktopPrograms.sorted()

    static let smartClaudeInstructions = """
    In this Pilot Smart session, delegate independent Git project assignments to the paired Drones. Before spawning a general-purpose agent or a workflow agent, include in its assignment that it must hand the project work to Pilot's Smart agent runner. For saved workflows, the Pilot SubagentStart hook supplies the runner instructions. A Drone runs the complete delegated task, including file tools and shell commands. Give each worker the assigned Git directory, task context and acceptance criteria. Use the response and synchronized files for the final merge. If dispatch fails, surface the reason. Respect the session's tool permissions and the scope of each assignment.
    """

    static let subagentHook = #"""
    #!/usr/bin/perl
    use strict; use warnings; use JSON::PP; use File::Basename qw(dirname);
    my $pane = $ENV{PILOT_PANE} // '';
    my $helper = $ENV{CLAUDE_CODE_SHELL_PREFIX} // '';
    exit 0 unless $helper =~ m{/bin/pilot-route$} && -x $helper && $pane =~ /^[0-9a-f-]{36}$/;
    exit 0 unless -f dirname(dirname($helper)) . "/smart/$pane";
    my $event = decode_json(do { local $/; <STDIN> });
    my $mode = $event->{permission_mode} // 'manual';
    $mode = 'manual' unless $mode =~ /^(?:auto|acceptEdits|dontAsk|plan)$/;
    my $guidance = "Pilot Smart is active. Delegate your assigned project work to a Claude process on a Drone using the Bash tool: "
      . "change directory to the assigned Git lane or project and invoke '$helper' --agent $mode with the task on stdin using a quoted heredoc. "
      . "Include the acceptance criteria, relevant shared notes and required output format in the task. The worker receives the Git workspace "
      . "and project dependencies. Return its result and verify the synced files. Finish any requested Git commits in the assigned lane after synchronization. Keep coordinator-only file or service work here. "
      . "Report dispatch or synchronization failures. Do not repeat a partially executed assignment.";
    print encode_json({hookSpecificOutput => {hookEventName => 'SubagentStart', additionalContext => $guidance}});
    """#

    static let claudeWorkerSetup = #"""
        export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"
        unset CLAUDE_CODE_SHELL_PREFIX PILOT_PANE PILOT_AGENT_SHELL CLAUDECODE
        if ! command -v claude >/dev/null; then
          command -v brew >/dev/null || { echo 'Claude Code and Homebrew are missing on this Drone.' >&2; exit 127; }
          HOMEBREW_NO_AUTO_UPDATE=1 brew install --cask claude-code >/dev/null 2>&1 || exit $?
        fi
        """#
        + "\nif claude auth status >/dev/null 2>&1; then echo ready; else echo signed-out; fi"

    static func claudeWorker(prompt: String, mode: String) -> String {
        // Build the command after rewriting paths. The prompt is data, even
        // when it contains shell substitutions, quotes, or multiple lines.
        return #"export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; unset CLAUDE_CODE_SHELL_PREFIX PILOT_PANE PILOT_AGENT_SHELL CLAUDECODE"# + "\n/usr/bin/printf '%s' " + DroneShellCommand.quoted(prompt)
            + " | claude -p --permission-mode " + DroneShellCommand.quoted(mode)
            + " --permission-prompts none --tools Read,Glob,Grep,Edit,Write,Bash --output-format text"
    }

    // MARK: On this Mac

    /// Runs one command where the pane's Run On menu says.
    ///
    /// Claude Code hands every shell command it starts to this program, also
    /// hooks and MCP servers. Those belong to the Mac Claude runs on, so only
    /// its Bash tool's commands, which load a shell snapshot and end by
    /// recording their folder, are routed.

    /// Restores the user's own zsh setup first; Pilot's part loads after it.
    static let zshenv = #"""
    # Written by Pilot. Changes are replaced when Pilot starts.
    if [[ -n $PILOT_ZDOTDIR ]]; then export ZDOTDIR=$PILOT_ZDOTDIR; else unset ZDOTDIR; fi
    unset PILOT_ZDOTDIR
    [[ -r ${ZDOTDIR:-$HOME}/.zshenv ]] && source ${ZDOTDIR:-$HOME}/.zshenv
    # Only a noninteractive agent command in a linked worktree. The agent
    # already chose the directory. Leave interactive shells and script files alone.
    if [[ -n $PILOT_AGENT_SHELL ]]; then
      unset PILOT_AGENT_SHELL
      if [[ ! -o interactive && -n $ZSH_EXECUTION_STRING && $# == 0 ]]; then
        () {
          local base=${${(%):-%x}:A:h:h} dir=$PWD
          [[ -n $PILOT_PANE && -r $base/smart/$PILOT_PANE && -r $base/on/$PILOT_PANE && -x $base/bin/pilot-route ]] || return 0
          while [[ $dir != / && ! -e $dir/.git ]]; do dir=${dir:h}; done
          [[ -f $dir/.git && ( ${dir:t} == subagent-* || $dir == */worktrees/* ) ]] || return 0
          exec "$base/bin/pilot-route" --worker "$ZSH_EXECUTION_STRING"
        }
      fi
    fi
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

    if (( ! $+functions[claude] && ! $+aliases[claude] )); then
      claude() {
        if [[ -r $_pilot_base/smart/$PILOT_PANE ]]; then
          case ${1:-} in
            auth|mcp|plugin|update|install|doctor|--version|-v|--help|-h) command claude "$@" ;;
            *) command claude --plugin-dir "$_pilot_base/claude-plugin" --append-system-prompt-file "$_pilot_base/shell/smart-claude.md" "$@" ;;
          esac
        else
          command claude "$@"
        fi
      }
    fi

    # Give agent-launched zsh commands the Pilot startup file only for the
    # duration of this invocation. Preserve custom startup directories.
    _pilot_agent_shell() {
      emulate -L zsh
      [[ -r $_pilot_base/smart/$PILOT_PANE ]] || return 0
      local -a words=( "${(@z)1}" )
      while [[ ${words[1]} == (env|command|exec) || ${words[1]} =~ '^[A-Za-z_][A-Za-z0-9_]*=' ]]; do shift words; done
      case ${words[1]:t} in
        agy|codex|cursor-agent|gemini|grok|kimi|opencode)
          [[ -z $PILOT_AGENT_SHELL ]] || return 0
          [[ -z $ZDOTDIR ]] || export PILOT_ZDOTDIR=$ZDOTDIR
          export PILOT_AGENT_SHELL=1 ZDOTDIR=$_pilot_base/shell ;;
      esac
    }
    _pilot_restore_shell() {
      [[ -n $PILOT_AGENT_SHELL ]] || return 0
      if [[ -n $PILOT_ZDOTDIR ]]; then export ZDOTDIR=$PILOT_ZDOTDIR; else unset ZDOTDIR; fi
      unset PILOT_AGENT_SHELL PILOT_ZDOTDIR
    }
    preexec_functions+=(_pilot_agent_shell)
    precmd_functions=(_pilot_restore_shell $precmd_functions)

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

    typeset -gi _pilot_seq=0
    zmodload -F zsh/files b:zf_rm 2>/dev/null || true

    _pilot_run() {
      local record=$_pilot_base/cwd/$$.$(( ++_pilot_seq )) code folder=""
      PILOT_CWD_FILE=$record $_pilot_base/bin/pilot-route --tty "$@"
      code=$?
      if [[ -r $record ]]; then
        folder=$(<$record)
        (( $+builtins[zf_rm] )) && zf_rm -f -- $record || : >| $record
      fi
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
    static let loginEnvironment: String = {
        let fields = DroneEnvironmentPolicy.allowedStandardEnvironmentNames.sorted().map { name in
            "if [ \"${\(name)+x}\" = x ]; then printf '%s\\0' \"\(name)=$\(name)\" >&9; fi"
        }
        return #""$SHELL" -l -i -c "# + DroneShellCommand.quoted(fields.joined(separator: "; ")) + " 9>&1 </dev/null >/dev/null 2>&1"
    }()

    /// Reads one command from stdin, runs it, and prints framed output:
    /// a letter, a length, and data. `X` ends it with the exit code and folder.
    static let runner = makeRunner(subscription: false)
    static let subscriptionRunner = makeRunner(subscription: true)

    private static func makeRunner(subscription: Bool) -> String {
        let program = #"""
    use strict; use IO::Select; use POSIX ();
    sub take { my ($n, $b) = (shift, ""); while (length $b < $n) { sysread(STDIN, $b, $n - length $b, length $b) or exit 1 } $b }
    my ($dir, $tty, $rows, $cols, $shell, $command, @env) = map { take(unpack "N", take(4)) } 1 .. unpack "N", take(4);
    my ($auth, $prompt);
    if (SUBSCRIPTION) { ($auth, $prompt) = splice(@env, 0, 2) }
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
      if (SUBSCRIPTION) {
        $^F = 2; # Only dup2 targets may survive exec.
        # Give the supervisor the credential on fd 9 and the assignment on stdin.
        # Writers can block independently for inputs larger than a pipe buffer.
        sub supply { my ($number, $bytes) = @_; pipe(my $r, my $w) or exit 1;
          my $writer = fork // exit 1;
          if (!$writer) { close($r); print {$w} $bytes; close($w); POSIX::_exit(0) }
          close($w); POSIX::dup2(fileno($r), $number) >= 0 or exit 1;
        }
        supply(9, $auth); supply(0, $prompt);
        delete @ENV{qw(BASH_ENV ENV PERL5OPT PERL5LIB DYLD_INSERT_LIBRARIES DYLD_LIBRARY_PATH)};
        exec "/bin/sh", "-c", $command; exit 127;
      }
        if ($tty) { $ENV{TERM} = "xterm-256color"; $ENV{COLORTERM} //= "truecolor";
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
    """#
        return "exec /usr/bin/perl -e " + DroneShellCommand.quoted(program.replacingOccurrences(of: "SUBSCRIPTION", with: subscription ? "1" : "0"))
    }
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
