import Foundation

/// Text for a shell on a Drone.
enum DroneShellCommand {
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    /// Runs `script` with the environment a new terminal on the Drone gets,
    /// where the user's PATH and agent settings are. The shell's startup
    /// output and its use of stdin stay away from the script's own.
    static func inLoginEnvironment(_ script: String) -> String {
        let start = #"""
        sub run { for (split /\0/, $_[0] // "") { my ($k, $v) = split /=/, $_, 2; $ENV{$k} = $v if defined $v && $k =~ /^\w+$/ }
          $ENV{PATH} .= join "", map { ":$ENV{HOME}/$_" } qw(.local/bin .bun/bin .npm-global/bin .kimi-code/bin .grok/bin);
          $ENV{PATH} .= ":/opt/homebrew/bin:/usr/local/bin"; open(STDIN, "<&3") or exit 1; exec "/bin/sh", "-c", $ARGV[0]; exit 1 }
        $SIG{ALRM} = sub { run("") }; alarm 10; my $all = do { local $/; <STDIN> }; alarm 0; run($all);
        """#
        return """
        exec 3<&0
        "$SHELL" -l -i -c '/usr/bin/env -0 >&9' 9>&1 </dev/null >/dev/null 2>&1 | \
        /usr/bin/perl -e \(DroneShellCommand.quoted(start)) \(DroneShellCommand.quoted(script))
        """
    }
}
