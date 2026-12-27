import Foundation

/// Only an explicitly trusted, currently authenticated worker may receive a
/// launch credential. Binding consent to the pairing fingerprint handles both
/// replacement machines and retries of an interrupted pipe.
enum DroneSubscription {
    enum Provider: String, CaseIterable, Sendable {
        case claude, codex, agy, kimi, grok

        var controllerLogin: Bool { self != .agy }

        var harness: DroneKnownHarness {
            switch self {
            case .claude: .claudeCode
            case .codex: .codex
            case .agy: .antigravityCLI
            case .kimi: .kimi
            case .grok: .grokBuild
            }
        }

        var title: String {
            switch self {
            case .claude: "Claude"
            case .codex: "Codex"
            case .agy: "Antigravity"
            case .kimi: "Kimi"
            case .grok: "Grok"
            }
        }
    }

    struct Failure: LocalizedError {
        let provider: Provider
        var errorDescription: String? {
            "Open \(provider.rawValue) on this Mac to renew its subscription sign-in, then retry the job."
        }
    }

    static func key(id: UUID) -> String { "DroneSubscriptionPeer." + id.uuidString.lowercased() }

    @MainActor static func endpoint(for id: UUID, store: DroneStore = .shared) -> DronePipe.Endpoint? {
        guard let fingerprint = UserDefaults.standard.string(forKey: key(id: id)),
              case .connected(let peer) = store.states[id], peer.identityFingerprint == fingerprint else { return nil }
        return {
            await MainActor.run {
                guard UserDefaults.standard.string(forKey: key(id: id)) == fingerprint,
                      case .connected(let peer) = store.states[id], peer.identityFingerprint == fingerprint else { return nil }
                return store.pipeClient(for: id)
            }
        }
    }

    /// Refresh and API credentials are deliberately absent from the wire format.
    static func credential(_ provider: Provider) async throws -> Data {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch provider {
        case .claude:
            if let token = ProcessInfo.processInfo.environment["CLAUDE_CODE_OAUTH_TOKEN"], !token.isEmpty {
                return Data(token.utf8)
            }
            guard let session = await UsageSessions.ClaudeSession.loadAsync(), session.scopes.contains("user:inference"),
                  session.expiresAt.map({ $0 > Date() }) ?? true else {
                throw Failure(provider: provider)
            }
            return Data(session.accessToken.utf8)
        case .codex:
            let directory = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
                ?? home.appendingPathComponent(".codex")
            guard let input = try? Data(contentsOf: directory.appendingPathComponent("auth.json")) else { throw Failure(provider: provider) }
            return try project(input, for: provider)
        case .kimi, .grok: return try await DroneJobProfiles.shared.load(provider)
        case .agy:
            // Antigravity's subscription login belongs to its own secure keyring.
            throw Failure(provider: provider)
        }
    }

    static func project(_ input: Data, for provider: Provider, now: Date = Date()) throws -> Data {
        guard let root = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] else { throw Failure(provider: provider) }
        switch provider {
        case .codex:
            guard let tokens = root["tokens"] as? [String: Any],
                  let access = tokens["access_token"] as? String, !access.isEmpty,
                  let account = tokens["account_id"] as? String, !account.isEmpty,
                  let identity = tokens["id_token"] as? String, !identity.isEmpty else { throw Failure(provider: provider) }
            // Inspect the cache expiry only. The provider still authenticates the token.
            let parts = access.split(separator: ".")
            if parts.count == 3 {
                var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
                if let bytes = Data(base64Encoded: payload), let claims = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
                   let expiry = claims["exp"] as? Double, expiry <= now.timeIntervalSince1970 { throw Failure(provider: provider) }
            }
            // The CLI's file login format requires an ID token and a refresh
            // field. The empty field gives the worker no refresh capability.
            return try JSONSerialization.data(withJSONObject: [
                "auth_mode": "chatgpt", "tokens": ["access_token": access, "account_id": account,
                "id_token": identity, "refresh_token": ""], "last_refresh": ISO8601DateFormatter().string(from: now),
            ])
        case .agy, .kimi, .grok, .claude: throw Failure(provider: provider)
        }
    }

    static func header(_ credential: Data) throws -> Data {
        guard !credential.isEmpty, credential.count <= 65_536 else { throw DronePipe.Failure.corrupted }
        var size = UInt32(credential.count).bigEndian
        return withUnsafeBytes(of: &size) { Data($0) } + credential
    }

    static func arguments(_ provider: Provider, mode: String) -> [String] {
        switch provider {
        case .claude:
            return ["-p", "--permission-mode", mode, "--permission-prompts", "none", "--tools", "Read,Glob,Grep,Edit,Write,Bash", "--output-format", "text"]
        case .codex:
            return ["exec", "--ephemeral", "--sandbox", mode == "plan" ? "read-only" : "workspace-write", "-"]
        case .kimi: return (mode == "plan" ? ["--plan"] : []) + ["--prompt", "--stdin"]
        case .grok: return ["--permission-mode", mode == "manual" ? "default" : mode, "--single"]
        case .agy:
            let flags = ["--no-server", "--disable-slash-commands", "--output-format", "text"]
            switch mode {
            case "plan": return flags + ["--mode", "plan"]
            case "auto": return flags + ["--mode", "auto"]
            case "acceptEdits": return flags + ["--mode", "accept-edits"]
            default: return flags
            }
        }
    }

    static func setup(_ provider: Provider, installMissing: Bool = true, workerLogin: Bool = false) -> String {
        let name = provider.rawValue
        let entry = provider.harness.entry
        let formula = (entry.cask ? "--cask " : "") + entry.package
        let missing = installMissing ? "" : "echo missing; exit 0"
        let verify: String
        switch provider {
        case .agy: verify = #""$tool" login --status >/dev/null 2>&1 && echo ready || echo signed-out"#
        case .kimi where !workerLogin, .grok where !workerLogin: verify = "echo ready"
        case .kimi:
            // An expired access token can still be renewed by the signed-in CLI.
            let probe = #"use JSON::PP; for my $p (@ARGV) { next unless -f $p; open(my $f, "<", $p) or next; local $/; my $j = eval { decode_json(<$f>) }; exit 0 if ref($j) eq "HASH" && ($j->{access_token} || $j->{refresh_token}) } exit 1"#
            verify = "/usr/bin/perl -e " + DroneShellCommand.quoted(probe)
                + #" "${KIMI_CODE_HOME:-$HOME/.kimi-code}"/credentials/kimi-code*.json >/dev/null 2>&1 && echo ready || echo signed-out"#
        case .grok:
            let probe = #"use JSON::PP; open(my $f, "<", $ARGV[0]) or exit 1; local $/; my $j = eval { decode_json(<$f>) }; exit 1 unless ref($j) eq "HASH"; for my $e (values %$j) { exit 0 if ref($e) eq "HASH" && ($e->{auth_mode} // "") eq "oidc" && ($e->{key} || $e->{refresh_token}) } exit 1"#
            verify = "/usr/bin/perl -e " + DroneShellCommand.quoted(probe)
                + #" "${GROK_HOME:-$HOME/.grok}/auth.json" >/dev/null 2>&1 && echo ready || echo signed-out"#
        case .codex: verify = workerLogin ? #""$tool" login status >/dev/null 2>&1 && echo ready || echo signed-out"# : "echo ready"
        case .claude: verify = "echo ready"
        }
        return """
        for bin in "$HOME/.local/bin" "$HOME/.kimi-code/bin" "$HOME/.grok/bin" "$HOME/.bun/bin" "$HOME/.npm-global/bin" /opt/homebrew/bin /usr/local/bin "$HOME"/.nvm/versions/node/*/bin; do
          if [ -x "$bin/\(name)" ]; then tool="$bin/\(name)"; \(verify); exit 0; fi
        done
        \(missing)
        HOMEBREW_NO_AUTO_UPDATE=1 brew install \(formula) >/dev/null 2>&1 || exit 1
        tool="$(command -v \(name))" || exit 1
        \(verify)
        """
    }

    /// Reads the credential from a binary stdin prefix (ACP), or inherited
    /// descriptor 9 (Smart). No shell interprets it or places it in argv.
    static func launcher(provider: Provider, executable: String, arguments: [String], framed: Bool) -> String {
        "exec /usr/bin/perl -e " + DroneShellCommand.quoted(program.replacingOccurrences(of: "@ADAPTER_BIN@", with: DroneACPAdapters.binDirectory)) + " -- "
            + ([provider.rawValue, framed ? "stdin" : "fd", executable] + arguments)
                .map(DroneShellCommand.quoted).joined(separator: " ")
    }

    static let program = #"""
    use strict; use warnings; use File::Temp qw(tempdir); use File::Path qw(remove_tree); use POSIX (); use JSON::PP ();
    my ($provider, $source, $exe, @args) = @ARGV;
    my @bins = ("$ENV{HOME}/@ADAPTER_BIN@", "$ENV{HOME}/.local/bin", "$ENV{HOME}/.bun/bin", "$ENV{HOME}/.npm-global/bin", "$ENV{HOME}/.kimi-code/bin", "$ENV{HOME}/.grok/bin",
      "/opt/homebrew/bin", "/usr/local/bin", reverse(sort glob "$ENV{HOME}/.nvm/versions/node/*/bin"), "/usr/bin", "/bin");
    sub installed { my ($name) = @_; die "Invalid CLI name\n" unless $name =~ /^[a-z0-9-]+$/;
      for my $bin (@bins) { return "$bin/$name" if -f "$bin/$name" && -x _ } die "Install $name on this Drone.\n";
    }
    $exe = installed($exe);
    my $tools = $ENV{PATH} // ""; $ENV{PATH} = join(":", @bins, $tools);
    delete @ENV{qw(CLAUDECODE CLAUDE_CODE_SHELL_PREFIX PILOT_PANE PILOT_AGENT_SHELL)};
    $ENV{CLAUDE_CODE_EXECUTABLE} = installed("claude") if $exe =~ m{/claude-agent-acp$};
    $ENV{CODEX_PATH} = installed("codex") if $exe =~ m{/codex-acp$};
    my $input;
    if ($source eq "fd") { open($input, "<&=9") or die "Missing subscription descriptor\n" }
    else { $input = \*STDIN }
    sub take { my ($count) = @_; my $data = "";
      while (length($data) < $count) { sysread($input, $data, $count-length($data), length($data)) or die "Incomplete subscription frame\n" }
      return $data;
    }
    my $size = unpack("N", take(4)); die "Invalid subscription frame\n" unless $size > 0 && $size <= 65536;
    my $secret = take($size); close($input) if $source eq "fd";
    delete @ENV{qw(ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_OAUTH_TOKEN OPENAI_API_KEY OPENAI_BASE_URL CODEX_ACCESS_TOKEN GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_GENAI_USE_VERTEXAI XAI_API_KEY GROK_MODELS_BASE_URL GROK_MODELS_LIST_URL GROK_XAI_API_BASE_URL KIMI_API_KEY KIMI_MODEL_NAME KIMI_MODEL_BASE_URL KIMI_MODEL_API_KEY KIMI_CODE_CUSTOM_HEADERS BASH_ENV ENV NODE_OPTIONS)};
    umask 0077;
    my ($dir, $lifetime, $watcher);
    sub private_file { my ($path, $bytes) = @_; open(my $f, ">", $path) or die "Cannot initialize job login\n";
      print {$f} $bytes or die "Cannot initialize job login\n"; close($f) or die "Cannot initialize job login\n"; }
    if ($provider =~ /^(?:codex|kimi|grok)$/) {
      $dir = tempdir("pilot-$provider-XXXXXXXX", DIR => "/private/tmp");
      # A separate watcher removes the private home even if the supervisor is killed.
      pipe(my $watch, $lifetime) or die "Cannot watch job login\n";
      $watcher = fork // die "Cannot watch job login\n";
      if (!$watcher) {
        close($lifetime); close(STDIN); close(STDOUT); close(STDERR);
        sysread($watch, my $unused, 1); remove_tree($dir); POSIX::_exit(0);
      }
      close($watch);
      my %homes = (codex => ["CODEX_HOME",".codex"], kimi => ["KIMI_CODE_HOME",".kimi-code"], grok => ["GROK_HOME",".grok"]);
      my ($variable, $default) = @{$homes{$provider}};
      if ($source eq "stdin") {
        my $sessions = ($ENV{$variable} // "$ENV{HOME}/$default") . "/sessions";
        File::Path::make_path($sessions, {mode => 0700});
        symlink($sessions, "$dir/sessions") or die "Cannot open Drone conversations\n";
      }
      $ENV{$variable} = $dir;
      if ($provider eq "kimi") {
        my $profile = eval { JSON::PP::decode_json($secret) };
        die "Invalid Kimi job login\n" unless ref($profile) eq "HASH" && $profile->{key} =~ /^kimi-code(?:-env-[a-zA-Z0-9]+)?$/;
        mkdir("$dir/credentials", 0700) or die "Cannot initialize job login\n";
        private_file("$dir/credentials/$profile->{key}.json", JSON::PP::encode_json($profile->{login}));
        private_file("$dir/config.toml", $profile->{config});
      } elsif ($provider eq "grok") {
        private_file("$dir/pilot-login.json", $secret);
        $ENV{GROK_AUTH_PROVIDER_COMMAND} = '/bin/cat "$GROK_HOME/pilot-login.json"';
        $ENV{GROK_AUTH_PROVIDER_LABEL} = "Pilot";
        if ($source eq "stdin") {
          my $login = fork // die "Cannot sign Grok in\n";
          if (!$login) {
            undef $dir; open(STDIN,"<","/dev/null"); open(STDOUT,">","/dev/null"); open(STDERR,">&STDOUT");
            $ENV{BROWSER} = "/usr/bin/false"; alarm 45; exec {$exe} $exe, "login" or POSIX::_exit(127);
          }
          waitpid($login,0); die "Grok job sign-in failed\n" if $?;
        }
      } else {
        private_file("$dir/auth.json", $secret);
        private_file("$dir/config.toml", "cli_auth_credentials_store = \"file\"\n") if $provider eq "codex";
      }
    } elsif ($provider eq "claude" && $exe =~ m{/claude-agent-acp$}) {
      # Node adapters spawn the provider CLI with a fresh descriptor table.
      $ENV{CLAUDE_CODE_OAUTH_TOKEN} = $secret;
    } elsif ($provider eq "claude") {
      # The CLI reads the token once. Tools do not inherit a bearer-token environment variable.
      pipe(my $r, my $w) or die "Cannot initialize subscription descriptor\n";
      my $writer = fork // die "Cannot initialize subscription descriptor\n";
      if (!$writer) { close($r); print {$w} $secret; close($w); POSIX::_exit(0) }
      close($w); POSIX::dup2(fileno($r), 19) >= 0 or die "Cannot initialize subscription descriptor\n";
      $ENV{CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR} = "19";
    } else { die "Unsupported provider\n" }
    undef $secret;
    if (!defined $dir) { exec {$exe} $exe, @args or exit 127 }
    # Reap the CLI and remove its private home on exit or cancellation.
    my $child;
    END { my $status = $?; if (defined $dir) { close($lifetime) if $lifetime; waitpid($watcher, 0) if $watcher; remove_tree($dir) if -d $dir } $? = $status }
    for my $signal (qw(TERM INT HUP)) { $SIG{$signal} = sub { kill $signal, $child if $child; exit 1 } }
    $child = fork // die "Cannot start agent\n";
    if (!$child) { undef $dir; exec {$exe} $exe, @args or POSIX::_exit(127) }
    waitpid($child, 0); exit(($? & 127) ? 128 + ($? & 127) : $? >> 8);
    """#
}

/// Build narrow job profiles for the native Kimi and Grok CLIs. Concurrent
/// dispatches share one controller-side refresh for a provider.
private actor DroneJobProfiles {
    static let shared = DroneJobProfiles()
    private var work: [DroneSubscription.Provider: Task<Data, any Error>] = [:]

    func load(_ provider: DroneSubscription.Provider) async throws -> Data {
        if let existing = work[provider] { return try await existing.value }
        let task = Task { try await (provider == .kimi ? Self.kimi() : Self.grok()) }
        work[provider] = task
        defer { work[provider] = nil }
        return try await task.value
    }

    private static func grok() async throws -> Data {
        let failure = DroneSubscription.Failure(provider: .grok)
        guard var login = UsageSessions.GrokSession.load(), login.authMode == "oidc", login.oidcIssuer == "https://auth.x.ai" else { throw failure }
        if login.expiresAt.map({ $0.timeIntervalSinceNow < 120 }) ?? true {
            guard let fresh = await UsageSessions.GrokSession.refresh(session: login) else { throw failure }
            login = fresh
        }
        guard let expiry = login.expiresAt, expiry > Date() else { throw failure }
        return try JSONSerialization.data(withJSONObject: [
            "access_token": login.accessToken, "issuer": "https://auth.x.ai", "expires_in": max(1, Int(expiry.timeIntervalSinceNow)),
        ])
    }

    private static func kimi() async throws -> Data {
        let failure = DroneSubscription.Failure(provider: .kimi)
        guard var login = UsageSessions.KimiSession.load(), let file = login.fileURL else { throw failure }
        let region = UsageSessions.KimiSession.oauthHost()
        guard ["https://auth.kimi.com", "https://auth.kimi.ai"].contains(region) else { throw failure }
        if login.expiresAt.map({ $0.timeIntervalSinceNow < 180 }) ?? true {
            guard let fresh = await UsageSessions.KimiSession.refresh(session: login, host: region) else { throw failure }
            login = fresh
        }
        let key = file.deletingPathExtension().lastPathComponent
        guard key.wholeMatch(of: #/kimi-code(?:-env-[a-zA-Z0-9]+)?/#) != nil, let expiry = login.expiresAt,
              let config = try? String(contentsOf: file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("config.toml"), encoding: .utf8) else { throw failure }
        // The Kimi CLI writes quoted table names. Copy only model settings
        // from its selected managed model; service URLs and API keys stay out.
        var section = "", tables: [String: [String: String]] = [:]
        var arrayKey: String?
        for line in config.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if let pending = arrayKey {
                tables[section, default: [:]][pending, default: ""] += text
                if text.contains("]") { arrayKey = nil }
            } else if text.hasPrefix("["), text.hasSuffix("]") {
                section = String(text.dropFirst().dropLast())
            } else if let equal = text.firstIndex(of: "=") {
                let name = text[..<equal].trimmingCharacters(in: .whitespaces)
                let value = text[text.index(after: equal)...].trimmingCharacters(in: .whitespaces)
                tables[section, default: [:]][name] = value
                if value.hasPrefix("["), !value.contains("]") { arrayKey = name }
            }
        }
        guard tables["providers.\"managed:kimi-code\".oauth"]?["key"] == "\"oauth/\(key)\"" else { throw failure }
        let quotedName = tables[""]?["default_model"] ?? ""
        guard quotedName.hasPrefix("\"kimi-code/"), let model = tables["models." + quotedName],
              model["provider"] == "\"managed:kimi-code\"", let slug = model["model"],
              slug.wholeMatch(of: #/"[a-zA-Z0-9._-]+"/#) != nil, let size = model["max_context_size"].flatMap(Int.init), size > 0 else { throw failure }
        let api = region == "https://auth.kimi.ai" ? "https://api.kimi.ai/coding/v1" : "https://api.kimi.com/coding/v1"
        let modelFlags = ["capabilities", "support_efforts", "default_effort"].compactMap { name -> String? in
            guard let value = model[name], value.wholeMatch(of: #/[a-zA-Z0-9_"\[\], -]+/#) != nil else { return nil }
            return name + " = " + value
        }.joined(separator: "\n")
        let thinking = tables["thinking"]?["enabled"] == "false" ? "false" : "true"
        let jobConfig = """
        default_model = "job"
        [thinking]
        enabled = \(thinking)
        [providers."managed:kimi-code"]
        type = "kimi"
        api_key = ""
        base_url = "\(api)"
        [providers."managed:kimi-code".oauth]
        storage = "file"
        oauth_host = "\(region)"
        key = "oauth/\(key)"
        [models.job]
        provider = "managed:kimi-code"
        model = \(slug)
        max_context_size = \(size)
        \(modelFlags)
        """
        let token: [String: Any] = ["access_token": login.accessToken, "token_type": "Bearer", "refresh_token": "",
                                    "expires_at": Int(expiry.timeIntervalSince1970), "expires_in": max(0, Int(expiry.timeIntervalSinceNow))]
        return try JSONSerialization.data(withJSONObject: ["key": key, "login": token, "config": jobConfig])
    }
}
