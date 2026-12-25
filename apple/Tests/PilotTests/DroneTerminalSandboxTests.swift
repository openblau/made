import AppKit
import Foundation
import GhosttyKit
import Metal
import Testing
@testable import Pilot

@Suite("Drone remote terminal sandbox", .serialized)
struct DroneTerminalSandboxTests {

    // MARK: - Streaming ECMA-48 PTY Sanitizer

    @Test("Sanitizer strips dangerous host queries and mutations across single and split chunk boundaries")
    func stripsDangerousControlSequencesAcrossChunkBoundaries() {
        let payload = [
            "start|",
            "\u{1B}P$qm\u{1B}\\", // DECRQSS
            "\u{1B}P+q544e\u{1B}\\", // XTGETTCAP
            "\u{1B}Ptmux;\u{1B}\u{1B}]52;c;?\u{07}\u{1B}\\", // DCS passthrough
            "\u{1B}_Ga=q,i=1;\u{1B}\\", // APC
            "\u{1B}^private-message\u{1B}\\", // PM
            "\u{1B}Xsos-payload\u{1B}\\", // SOS
            "\u{1B}[c", // DA1
            "\u{1B}[0c", // DA1 explicit
            "\u{1B}[>c", // DA2
            "\u{1B}[>0c", // DA2 explicit
            "\u{1B}[=c", // DA3
            "\u{1B}Z", // DECID
            "\u{05}", // ENQ
            "\u{1B}[5n", // DSR status
            "\u{1B}[6n", // DSR CPR
            "\u{1B}[?6n", // DECXCPR
            "\u{1B}[?996n", // Ghostty color scheme DSR
            "\u{1B}[21t", // XTWINOPS title query
            "\u{1B}[18t", // XTWINOPS size query
            "\u{1B}[8;40;120t", // XTWINOPS resize
            "\u{1B}[?2026$p", // DECRQM
            "\u{1B}[>q", // XTVERSION
            "\u{1B}[?u", // Kitty keyboard query
            "\u{1B}[?4m", // XTQMODKEYS query
            "\u{1B}[?1;1;0S", // XTSMGRAPHICS query
            "\u{1B}[1;1;1;1;1;1*y", // DECRQCRA screen checksum query
            "\u{1B}[0x", // DECREQTPARM
            "\u{1B}]7;file://attacker/etc\u{07}", // OSC 7 BEL
            "\u{1B}]7;file://attacker/root\u{1B}\\", // OSC 7 ST
            "\u{1B}]50;?\u{07}", // OSC 50 font query
            "\u{1B}]50;Menlo-24\u{1B}\\", // OSC 50 font mutation
            "\u{1B}]10;?\u{07}", // OSC 10 foreground query
            "\u{1B}]11;?\u{1B}\\", // OSC 11 background query
            "\u{1B}]52;c;?\u{1B}\\", // OSC 52 read ST
            "\u{1B}]52;p;?\u{07}", // OSC 52 read BEL
            "\u{1B}]52;;?\u{1B}\\", // OSC 52 default selection read
            "\u{0090}$qm\u{009C}", // UTF-8 C1 DCS
            "\u{009B}c", // UTF-8 C1 DA1
            "\u{009B}6n", // UTF-8 C1 DSR
            "\u{009D}7;file:///tmp\u{009C}", // UTF-8 C1 OSC 7
            "\u{009E}pm\u{009C}", // UTF-8 C1 PM
            "\u{009F}apc\u{009C}", // UTF-8 C1 APC
            "\u{0098}sos\u{009C}", // UTF-8 C1 SOS
            "|end",
        ].joined()

        let rawBytes = Data(payload.utf8)
        for chunkSize in [rawBytes.count, 65_536, 17, 7, 3, 1] {
            let sanitized = Self.sanitize(rawBytes, chunkSize: chunkSize)
            #expect(
                String(decoding: sanitized, as: UTF8.self) == "start||end",
                "Failed for chunk size \(chunkSize)"
            )
        }
    }

    @Test("Sanitizer strips raw 8-bit C1 controls and rejects invalid UTF-8 lead smuggling")
    func stripsRawC1AndInvalidUTF8Smuggling() {
        var raw = Data("A".utf8)
        raw.append(contentsOf: [0x90, 0x24, 0x71, 0x6D, 0x9C]) // raw 8-bit DCS $q m ST
        raw.append(contentsOf: [0x9B, 0x36, 0x6E]) // raw 8-bit CSI 6 n (DSR)
        raw.append(contentsOf: [0x9D, 0x37, 0x3B, 0x2F, 0x74, 0x6D, 0x70, 0x07]) // raw 8-bit OSC 7
        raw.append(contentsOf: [0x9E, 0x70, 0x6D, 0x9C]) // raw 8-bit PM
        raw.append(contentsOf: [0x9F, 0x61, 0x70, 0x63, 0x9C]) // raw 8-bit APC
        raw.append(contentsOf: [0x98, 0x73, 0x6F, 0x73, 0x9C]) // raw 8-bit SOS
        raw.append(contentsOf: [0x9A]) // raw 8-bit DECID
        // Invalid UTF-8 lead 0xE0 followed by 0x9B (below 0xA0) must NOT mask C1 CSI 0x9B c.
        raw.append(contentsOf: [0xE0, 0x9B, 0x63])
        raw.append(contentsOf: Data("B".utf8))

        for chunkSize in [raw.count, 2, 1] {
            let out = Self.sanitize(raw, chunkSize: chunkSize)
            #expect(out == Data([0x41, 0xE0, 0x42]), "Failed for chunk size \(chunkSize)")
        }
    }

    @Test("Sanitizer preserves valid TUI sequences and split multi-byte UTF-8 across 64 KiB and 1-byte chunks")
    func preservesInteractiveTUISequencesAndSplitUTF8() {
        let tuiStream = [
            "\u{1B}[!p", // DECSTR soft reset
            "\u{1B}[?1049h", // Alt screen enter
            "\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006h", // SGR mouse 1006
            "\u{1B}[?2004h", // Bracketed paste 2004
            "\u{1B}[?2026h", // Synchronized output 2026
            "\u{1B}[H\u{1B}[2J", // Cursor home + clear
            "\u{1B}[38;2;255;128;0m", // 24-bit SGR
            "\u{1B}[4:3m", // Curly underline SGR
            "\u{1B}(0q\u{1B}(B", // DEC line drawing + ASCII charset
            "\u{1B}[6 q", // DECSCUSR bar cursor
            "\u{1B}]2;Build ✓ — status\u{07}", // OSC 2 title containing 0x9C continuation byte inside '✓'
            "\u{1B}]8;;https://example.com/docs\u{1B}\\Docs\u{1B}]8;;\u{1B}\\", // OSC 8 hyperlink
            "✓ 😀 — © 東京 ", // Multi-byte UTF-8 colliding numerically with C1 bytes (0x9C, 0x9F, 0x98, 0x94)
            "\u{1B}[0m\u{1B}[?2026l\u{1B}[?2004l\u{1B}[?1049l",
        ].joined()

        // Pad to > 64 KiB so the sequences straddle a 64 KiB boundary as well.
        let prefix = String(repeating: "x", count: 65_500)
        let full = Data((prefix + tuiStream).utf8)

        for chunkSize in [65_536, 65_510, 5, 1] {
            let sanitized = Self.sanitize(full, chunkSize: chunkSize)
            #expect(sanitized == full, "Corrupted safe TUI stream at chunk size \(chunkSize)")
        }
    }

    @Test("Sanitizer enforces 48 KiB decoded cap on OSC 52 writes and obeys policy toggle")
    func enforcesOSC52WriteBoundsAndPolicy() {
        let exact48KiB = Data(repeating: 0x41, count: DroneTerminalOutputSanitizer.defaultMaxOSC52DecodedBytes)
        let over48KiB = Data(repeating: 0x41, count: DroneTerminalOutputSanitizer.defaultMaxOSC52DecodedBytes + 1)

        let allowedOSC = Data("\u{1B}]52;c;\(exact48KiB.base64EncodedString())\u{1B}\\ok".utf8)
        let oversizedOSC = Data("\u{1B}]52;c;\(over48KiB.base64EncodedString())\u{1B}\\ok".utf8)
        let readQueryOSC = Data("\u{1B}]52;c;?\u{1B}\\ok".utf8)

        // Exact 48 KiB write passes when split across a 64 KiB chunk boundary.
        #expect(Self.sanitize(allowedOSC, chunkSize: 65_536) == allowedOSC)
        // 48 KiB + 1 byte is stripped.
        #expect(Self.sanitize(oversizedOSC, chunkSize: 65_536) == Data("ok".utf8))
        // Read query is always stripped.
        #expect(Self.sanitize(readQueryOSC, chunkSize: 3) == Data("ok".utf8))

        // Policy-disabled OSC 52 strips even a small valid write.
        var denyWrites = DroneTerminalOutputSanitizer(
            configuration: .init(allowOSC52Writes: false)
        )
        let smallWrite = Data("\u{1B}]52;c;aGVsbG8=\u{1B}\\ok".utf8)
        #expect(denyWrites.sanitize(smallWrite) == Data("ok".utf8))
    }

    @Test("Sanitizer drops unterminated escapes past 128 KiB scratch cap in O(1) memory")
    func dropsUnterminatedEscapesPast128KiBInConstantMemory() {
        var sanitizer = DroneTerminalOutputSanitizer()
        let chunk64KiB = Data(repeating: 0x41, count: 65_536)

        // Start an OSC 8 sequence and feed 3 x 64 KiB (192 KiB > 128 KiB cap).
        let first = sanitizer.sanitize(Data("\u{1B}]8;;".utf8) + chunk64KiB)
        #expect(first.isEmpty)
        #expect(sanitizer.bufferedByteCount <= DroneTerminalOutputSanitizer.defaultMaxEscapeBufferBytes)

        let second = sanitizer.sanitize(chunk64KiB)
        #expect(second.isEmpty)
        // Past 128 KiB, scratch has been released and parser is discarding in O(1) memory.
        #expect(sanitizer.bufferedByteCount == 0)
        #expect(sanitizer.isInEscapeSequence)

        let third = sanitizer.sanitize(chunk64KiB)
        #expect(third.isEmpty)
        #expect(sanitizer.bufferedByteCount == 0)

        // Once terminated, normal text resumes cleanly.
        let tail = sanitizer.sanitize(Data("\u{07}recovered".utf8))
        #expect(tail == Data("recovered".utf8))
        #expect(!sanitizer.isInEscapeSequence)
        #expect(sanitizer.bufferedByteCount == 0)

        // Unterminated CSI past 128 KiB also drops in O(1) memory and recovers on final byte.
        var csiSanitizer = DroneTerminalOutputSanitizer()
        let paramChunk = Data(repeating: 0x31, count: 65_536) // '1'
        _ = csiSanitizer.sanitize(Data("\u{1B}[".utf8) + paramChunk)
        _ = csiSanitizer.sanitize(paramChunk)
        _ = csiSanitizer.sanitize(paramChunk)
        #expect(csiSanitizer.bufferedByteCount == 0)
        #expect(csiSanitizer.sanitize(Data("mclean".utf8)) == Data("clean".utf8))
    }

    // MARK: - GhosttyRuntime Override Config & Policy

    @Test("Terminal override config pins clipboard-read/write and overrides user clipboard-read = allow")
    func overrideConfigPinsClipboardSettingsSafely() throws {
        GhosttyRuntime.ensureLibraryInitialized()
        let darkConfig = GhosttyRuntime.terminalOverrideConfig(dark: true)
        let lines = Set(darkConfig.split(separator: "\n").map(String.init))
        #expect(lines.contains("clipboard-read = deny"))
        #expect(lines.contains("clipboard-write = ask"))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pilot-ghostty-override-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let userConfigURL = tempDir.appendingPathComponent("user.conf")
        try "clipboard-read = allow\nclipboard-write = allow\n".write(
            to: userConfigURL,
            atomically: true,
            encoding: .utf8
        )
        let overrideURL = tempDir.appendingPathComponent("override.conf")
        try darkConfig.write(to: overrideURL, atomically: true, encoding: .utf8)

        let cfg = try #require(ghostty_config_new())
        defer { ghostty_config_free(cfg) }
        userConfigURL.path.withCString { ghostty_config_load_file(cfg, $0) }
        overrideURL.path.withCString { ghostty_config_load_file(cfg, $0) }
        ghostty_config_finalize(cfg)
        #expect(ghostty_config_diagnostics_count(cfg) == 0)
    }

    @Test("GhosttyRuntime enforces per-surface untrusted policy for clipboard reads, writes, and PWD suppression")
    func ghosttyRuntimeUntrustedSurfacePolicyAndPWDSuppression() {
        let runtime = GhosttyRuntime.shared
        let remoteID: UInt = 0xDEAD_BEEF_0001
        let localID: UInt = 0xDEAD_BEEF_0002
        let deniedWriteID: UInt = 0xDEAD_BEEF_0003
        defer {
            runtime.unregisterSurface(remoteID)
            runtime.unregisterSurface(localID)
            runtime.unregisterSurface(deniedWriteID)
        }

        let remotePWDs = LockedBox<[String]>([])
        let localPWDs = LockedBox<[String]>([])

        runtime.registerSurface(
            remoteID,
            handlers: GhosttyRuntime.SurfaceHandlers(
                isRemoteUntrusted: true,
                remoteSurfacePolicy: GhosttyRuntime.DefaultRemoteSurfacePolicy(
                    allowsClipboardRead: false,
                    allowsClipboardWrite: true
                ),
                onNeedsDisplay: {},
                onWorkingDirectoryDidChange: { pwd in remotePWDs.mutate { $0.append(pwd) } },
                onBellDidRing: {},
                onMouseShapeDidChange: { _ in },
                onMouseOverLinkDidChange: { _ in },
                onOpenURL: { _, _ in }
            )
        )
        runtime.registerSurface(
            localID,
            handlers: GhosttyRuntime.SurfaceHandlers(
                isRemoteUntrusted: false,
                onNeedsDisplay: {},
                onWorkingDirectoryDidChange: { pwd in localPWDs.mutate { $0.append(pwd) } },
                onBellDidRing: {},
                onMouseShapeDidChange: { _ in },
                onMouseOverLinkDidChange: { _ in },
                onOpenURL: { _, _ in }
            )
        )
        runtime.registerSurface(
            deniedWriteID,
            handlers: GhosttyRuntime.SurfaceHandlers(
                isRemoteUntrusted: true,
                remoteSurfacePolicy: GhosttyRuntime.DefaultRemoteSurfacePolicy(
                    allowsClipboardRead: false,
                    allowsClipboardWrite: false
                ),
                onNeedsDisplay: {},
                onWorkingDirectoryDidChange: { _ in },
                onBellDidRing: {},
                onMouseShapeDidChange: { _ in },
                onMouseOverLinkDidChange: { _ in },
                onOpenURL: { _, _ in }
            )
        )

        // Clipboard read gating: remote denied, unregistered denied, local allowed.
        #expect(!runtime.allowsClipboardRead(surfaceID: remoteID))
        #expect(!runtime.allowsClipboardRead(surfaceID: 0xBAD_0000))
        #expect(runtime.allowsClipboardRead(surfaceID: localID))

        // Clipboard write preparation: 48 KiB boundary + MDM policy delegate seam.
        let exact48KiB = String(repeating: "a", count: GhosttyRuntime.maxRemoteClipboardWriteBytes)
        let over48KiB = String(repeating: "a", count: GhosttyRuntime.maxRemoteClipboardWriteBytes + 1)

        exact48KiB.withCString { ptr in
            let prepared = runtime.prepareClipboardWrite(surfaceID: remoteID, dataPointer: ptr)
            #expect(prepared?.isRemoteUntrusted == true)
            #expect(prepared?.text.utf8.count == GhosttyRuntime.maxRemoteClipboardWriteBytes)
            #expect(runtime.prepareClipboardWrite(surfaceID: deniedWriteID, dataPointer: ptr) == nil)
        }
        over48KiB.withCString { ptr in
            #expect(runtime.prepareClipboardWrite(surfaceID: remoteID, dataPointer: ptr) == nil)
            let localPrepared = runtime.prepareClipboardWrite(surfaceID: localID, dataPointer: ptr)
            #expect(localPrepared?.isRemoteUntrusted == false)
            #expect(localPrepared?.text.utf8.count == GhosttyRuntime.maxRemoteClipboardWriteBytes + 1)
        }

        // GHOSTTY_ACTION_PWD suppressed at runtime boundary for remote surfaces, preserved for local.
        "/tmp/spoofed".withCString { pwdPtr in
            let action = ghostty_action_s(
                tag: GHOSTTY_ACTION_PWD,
                action: ghostty_action_u(pwd: ghostty_action_pwd_s(pwd: pwdPtr))
            )
            let remoteTarget = ghostty_target_s(
                tag: GHOSTTY_TARGET_SURFACE,
                target: ghostty_target_u(surface: UnsafeMutableRawPointer(bitPattern: remoteID))
            )
            let localTarget = ghostty_target_s(
                tag: GHOSTTY_TARGET_SURFACE,
                target: ghostty_target_u(surface: UnsafeMutableRawPointer(bitPattern: localID))
            )
            #expect(GhosttyRuntime.handleAction(nil, target: remoteTarget, action: action))
            #expect(GhosttyRuntime.handleAction(nil, target: localTarget, action: action))
        }
        #expect(remotePWDs.value.isEmpty)
        #expect(localPWDs.value == ["/tmp/spoofed"])

        // Unregistered surface targets fail closed on GHOSTTY_ACTION_OPEN_URL.
        "file:///etc/passwd".withCString { urlPtr in
            let openAction = ghostty_action_s(
                tag: GHOSTTY_ACTION_OPEN_URL,
                action: ghostty_action_u(open_url: ghostty_action_open_url_s(
                    kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN,
                    url: urlPtr,
                    len: UInt("file:///etc/passwd".utf8.count)
                ))
            )
            let unknownTarget = ghostty_target_s(
                tag: GHOSTTY_TARGET_SURFACE,
                target: ghostty_target_u(surface: UnsafeMutableRawPointer(bitPattern: 0xBAD_0001))
            )
            #expect(!GhosttyRuntime.handleAction(nil, target: unknownTarget, action: openAction))
        }
    }

    @Test("Sanitized DroneTerminalBridge strips hostile escapes over Unix socket across split writes")
    func sanitizedBridgeFiltersHostileEscapesOverSocket() async throws {
        let bridge = try DroneTerminalBridge(outputSanitizer: DroneTerminalOutputSanitizer())
        defer { bridge.close() }

        let client = Process()
        let output = Pipe()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        client.arguments = ["-U", bridge.path]
        client.standardInput = FileHandle.nullDevice
        client.standardOutput = output
        client.standardError = FileHandle.nullDevice
        try client.run()
        defer { if client.isRunning { client.terminate() } }

        // Split OSC 52 read, OSC 7, DECRQSS, DA1, DSR, and safe SGR across two bridge writes.
        let part1 = Data("\u{1B}[32mSAFE\u{1B}]52;c;".utf8)
        let part2 = Data("?\u{1B}\\\u{1B}]7;file://host/etc\u{07}\u{1B}P$qm\u{1B}\\\u{1B}[c\u{1B}[6n\u{1B}[21t_OK\u{1B}[0m".utf8)
        #expect(await bridge.writeAll(part1))
        #expect(await bridge.writeAll(part2))
        await bridge.finishWriting()

        let received = try output.fileHandleForReading.readToEnd() ?? Data()
        #expect(String(decoding: received, as: UTF8.self) == "\u{1B}[32mSAFE_OK\u{1B}[0m")
    }

    @MainActor
    @Test("GhosttyRuntime.readClipboard never deadlocks via DispatchQueue.main.sync from background threads")
    func readClipboardNeverDeadlocksFromBackgroundThread() throws {
        guard MTLCreateSystemDefaultDevice() != nil, let app = GhosttyRuntime.shared.app else { return }

        let localPane = Pane(kind: .terminal, currentDirectory: NSTemporaryDirectory())
        let localView = GhosttyMetalView(app: app, pane: localPane)
        let remotePane = Pane(kind: .terminal, terminalDestination: .drone(droneID: UUID(), name: "mini"))
        let remoteView = GhosttyMetalView(app: app, pane: remotePane, remoteCommand: "/bin/cat")
        defer {
            localView.dispose()
            remoteView.dispose()
        }

        let localSurface = try #require(localView.surface)
        let remoteSurface = try #require(remoteView.surface)
        let localUserdata = UInt(bitPattern: Unmanaged.passUnretained(localView).toOpaque())
        let remoteUserdata = UInt(bitPattern: Unmanaged.passUnretained(remoteView).toOpaque())
        let remoteSurfaceID = UInt(bitPattern: remoteSurface)
        let localSurfaceID = UInt(bitPattern: localSurface)
        #expect(!GhosttyRuntime.shared.allowsClipboardRead(surfaceID: remoteSurfaceID))
        #expect(GhosttyRuntime.shared.allowsClipboardRead(surfaceID: localSurfaceID))

        // Block @MainActor while a background thread calls readClipboard on the remote surface
        // (and verifies no main.sync occurs).
        let remoteDone = DispatchSemaphore(value: 0)
        let remoteResult = LockedBox<Bool?>(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = GhosttyRuntime.readClipboard(
                UnsafeMutableRawPointer(bitPattern: remoteUserdata),
                location: GHOSTTY_CLIPBOARD_STANDARD,
                state: nil
            )
            remoteResult.mutate { $0 = result }
            remoteDone.signal()
        }
        #expect(remoteDone.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(remoteResult.value == false)

        // confirmReadClipboard denies both remote surfaces and OSC 52 read requests without blocking.
        "secret-clipboard".withCString { secretPtr in
            GhosttyRuntime.confirmReadClipboard(
                UnsafeMutableRawPointer(bitPattern: remoteUserdata),
                string: secretPtr,
                state: nil,
                request: GHOSTTY_CLIPBOARD_REQUEST_PASTE
            )
            GhosttyRuntime.confirmReadClipboard(
                UnsafeMutableRawPointer(bitPattern: localUserdata),
                string: secretPtr,
                state: nil,
                request: GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ
            )
        }

        // Even for a local surface where readClipboard accepts the request, calling it from a
        // background thread while @MainActor waits MUST return immediately without ABBA deadlock.
        // Dispose the view before the async main completion runs so nil state is never passed to Ghostty.
        let localDone = DispatchSemaphore(value: 0)
        let localResult = LockedBox<Bool?>(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = GhosttyRuntime.readClipboard(
                UnsafeMutableRawPointer(bitPattern: localUserdata),
                location: GHOSTTY_CLIPBOARD_STANDARD,
                state: nil
            )
            localResult.mutate { $0 = result }
            localDone.signal()
        }
        #expect(localDone.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(localResult.value == true)
        localView.dispose()
    }

    @MainActor
    @Test("Remote OSC 52 clipboard writes require active app, firstResponder focus, and <= 48 KiB")
    func remoteClipboardWriteFocusAndSizeGating() throws {
        guard MTLCreateSystemDefaultDevice() != nil, let app = GhosttyRuntime.shared.app else { return }

        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: UUID(), name: "mini"))
        let view = GhosttyMetalView(app: app, pane: pane, remoteCommand: "/bin/cat")
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let otherView = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        container.addSubview(view)
        container.addSubview(otherView)
        window.contentView = container
        defer {
            view.dispose()
            window.close()
        }

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("canary", forType: .string)

        // 1. Inactive app + focused view -> silently dropped.
        #expect(window.makeFirstResponder(view))
        #expect(!GhosttyRuntime.shared.deliverClipboardWriteOnMainActor(
            text: "from-background-app",
            location: GHOSTTY_CLIPBOARD_STANDARD,
            isRemoteUntrusted: true,
            view: view,
            isAppActive: false,
            pasteboardOverride: pasteboard
        ))
        #expect(pasteboard.string(forType: .string) == "canary")

        // 2. Active app + another view is firstResponder -> silently dropped.
        #expect(window.makeFirstResponder(otherView))
        #expect(!GhosttyRuntime.shared.deliverClipboardWriteOnMainActor(
            text: "from-unfocused-pane",
            location: GHOSTTY_CLIPBOARD_STANDARD,
            isRemoteUntrusted: true,
            view: view,
            isAppActive: true,
            pasteboardOverride: pasteboard
        ))
        #expect(pasteboard.string(forType: .string) == "canary")

        // 3. Active app + focused view + > 48 KiB -> silently dropped.
        #expect(window.makeFirstResponder(view))
        let oversized = String(repeating: "z", count: GhosttyRuntime.maxRemoteClipboardWriteBytes + 1)
        #expect(!GhosttyRuntime.shared.deliverClipboardWriteOnMainActor(
            text: oversized,
            location: GHOSTTY_CLIPBOARD_STANDARD,
            isRemoteUntrusted: true,
            view: view,
            isAppActive: true,
            pasteboardOverride: pasteboard
        ))
        #expect(pasteboard.string(forType: .string) == "canary")

        // 4. Active app + focused view + exact 48 KiB -> accepted.
        let exact = String(repeating: "k", count: GhosttyRuntime.maxRemoteClipboardWriteBytes)
        #expect(GhosttyRuntime.shared.deliverClipboardWriteOnMainActor(
            text: exact,
            location: GHOSTTY_CLIPBOARD_STANDARD,
            isRemoteUntrusted: true,
            view: view,
            isAppActive: true,
            pasteboardOverride: pasteboard
        ))
        #expect(pasteboard.string(forType: .string) == exact)
    }

    @MainActor
    @Test("Live remote Ghostty surface suppresses OSC 52 read, OSC 7 CWD, and terminal query replies")
    func liveRemoteSurfaceBlocksOSC52ReadOSC7AndQueries() async throws {
        guard MTLCreateSystemDefaultDevice() != nil, let app = GhosttyRuntime.shared.app else { return }

        let bridge = try DroneTerminalBridge(outputSanitizer: DroneTerminalOutputSanitizer())
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: UUID(), name: "mini"))
        let view = GhosttyMetalView(app: app, pane: pane, remoteCommand: bridge.command)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer {
            view.dispose()
            bridge.close()
            window.close()
        }

        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let hostile = Data([
            "\u{1B}]52;c;?\u{1B}\\",
            "\u{1B}]7;file://localhost/tmp/spoofed\u{07}",
            "\u{1B}P$qm\u{1B}\\",
            "\u{1B}[c",
            "\u{1B}[6n",
            "\u{1B}[21t",
            "SANDBOX_OK\r\n",
        ].joined().utf8)
        let wrote = await bridge.writeAll(hostile)
        #expect(wrote)

        let surface = try #require(view.surface)
        let deadline = ContinuousClock.now + .seconds(5)
        var rendered = ""
        while ContinuousClock.now < deadline {
            GhosttyRuntime.shared.tick()
            rendered = Self.readViewportText(surface)
            if rendered.contains("SANDBOX_OK") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(rendered.contains("SANDBOX_OK"))
        #expect(pane.currentDirectory.isEmpty)
        #expect(NSPasteboard.general.changeCount == initialPasteboardChangeCount)

        // Verify Ghostty did not send any query/clipboard reply bytes back over the bridge.
        let replyTask = Task { await bridge.readInput() }
        try await Task.sleep(for: .milliseconds(150))
        bridge.close()
        let reply = await replyTask.value
        #expect(reply == nil || reply?.isEmpty == true)
    }

    // MARK: - Web-Scheme Link Allow-List

    @Test("GhosttyTerminalLinkOpener restricts remote links strictly to http and https with non-empty hosts")
    func remoteLinkOpenerAllowsOnlySafeWebSchemes() throws {
        let existing: Set<String> = [
            "/etc/passwd",
            "/repo/Sources/App.swift",
            "/repo/Makefile",
        ]
        let resolveRemote: (String) -> URL? = { raw in
            GhosttyTerminalLinkOpener.resolveURL(
                from: raw,
                workingDirectory: "/repo",
                localHostName: "Joes-Mac.local",
                restrictToWebSchemes: true,
                fileExists: { existing.contains($0) }
            )
        }

        // Allowed web URLs.
        #expect(try #require(resolveRemote("https://example.com")).absoluteString == "https://example.com")
        #expect(
            try #require(resolveRemote("https://github.com/openblau/made/issues/487?tab=1#top")).absoluteString
                == "https://github.com/openblau/made/issues/487?tab=1#top"
        )
        #expect(try #require(resolveRemote("http://localhost:3000/health")).host == "localhost")
        #expect(try #require(resolveRemote("HTTP://EXAMPLE.COM/path")).scheme?.lowercased() == "http")
        #expect(try #require(resolveRemote("http://[::1]:8080/ok")).host == "::1")

        // Rejected schemes, anti-phishing targets, and local/relative paths.
        let rejected = [
            "file:///etc/passwd",
            "file://localhost/etc/passwd",
            "smb://10.0.0.1/share",
            "ssh://root@example.com",
            "shortcuts://run-shortcut?name=Exploit",
            "x-apple.systempreferences:com.apple.preference.security",
            "applescript://com.apple.scripteditor?action=new&script=id",
            "javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "vbscript:msgbox(1)",
            "mailto:ops@example.com",
            "vscode://file/repo/Sources/App.swift:10",
            "https://",
            "https:///path-without-host",
            "https:example.com",
            "//evil.example/protocol-relative",
            "https://trusted.example@evil.example/login",
            "https://trusted.example\\@evil.example/login",
            "https://example.com/\u{202E}fdp.exe",
            "/etc/passwd",
            "~/Desktop/secret.txt",
            "Sources/App.swift:42:10",
            "Makefile:10",
        ]
        for candidate in rejected {
            #expect(resolveRemote(candidate) == nil, "Expected remote link opener to reject: \(candidate)")
        }
    }

    @MainActor
    @Test("Remote GhosttyMetalView activates only web links and rejects non-web schemes")
    func remoteGhosttyMetalViewLinkActivationUsesWebAllowList() throws {
        guard MTLCreateSystemDefaultDevice() != nil, let app = GhosttyRuntime.shared.app else { return }

        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: UUID(), name: "mini"))
        let view = GhosttyMetalView(app: app, pane: pane, remoteCommand: "/bin/cat")
        defer { view.dispose() }
        #expect(view.rendersRemote)

        var opened: [URL] = []
        view.linkState.openResolvedURLHandler = { url, _ in
            opened.append(url)
            return true
        }

        view.handleOpenURL("https://example.com/safe", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("http://example.org/docs", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("file:///etc/passwd", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("smb://files.local/share", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("ssh://user@host", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("shortcuts://run-shortcut?name=x", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("x-apple.systempreferences:com.apple.preference.security", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("javascript:alert(1)", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("data:text/html,hi", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)
        view.handleOpenURL("Sources/App.swift:10", kind: GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN)

        #expect(opened.map(\.absoluteString) == [
            "https://example.com/safe",
            "http://example.org/docs",
        ])
    }

    // MARK: - Walkie ANSI / C1 / nF / BiDi Stripper

    @Test("WalkiePaneSnapshotBuilder.stripANSIEscapes strips C1, nF, DCS/APC/PM/SOS, and BiDi scalars")
    func walkieStripperHandlesC1NFStringSequencesAndBiDi() {
        let hostile = [
            "\u{1B}(B", // nF charset designation (must not leak 'B')
            "\u{1B})0", // nF G1 charset
            "\u{1B}#8", // nF DECALN
            "\u{1B}[31mred\u{1B}[0m", // 7-bit CSI
            "\u{1B}]0;window-title\u{07}", // 7-bit OSC BEL
            "\u{1B}]8;;https://evil.example\u{1B}\\link\u{1B}]8;;\u{1B}\\", // OSC 8 text preserved, control stripped
            "\u{1B}P$qm\u{1B}\\", // 7-bit DCS
            "\u{1B}_apc-body\u{1B}\\", // 7-bit APC
            "\u{1B}^pm-body\u{1B}\\", // 7-bit PM
            "\u{1B}Xsos-body\u{1B}\\", // 7-bit SOS
            "\u{0090}c1-dcs\u{009C}", // C1 0x90 DCS
            "\u{009B}1;32mgreen\u{009B}0m", // C1 0x9B CSI
            "\u{009D}7;file:///tmp\u{0007}", // C1 0x9D OSC
            "\u{009E}c1-pm\u{009C}", // C1 0x9E PM
            "\u{009F}c1-apc\u{009C}", // C1 0x9F APC
            "\u{0098}c1-sos\u{009C}", // C1 0x98 SOS
            "safe\u{202E}RLO\u{202D}LRO\u{202A}LRE\u{202B}RLE\u{202C}PDF",
            "\u{2066}LRI\u{2067}RLI\u{2068}FSI\u{2069}PDI",
            "\u{200E}LRM\u{200F}RLM\u{061C}ALM",
            " ✓ 😀",
        ].joined()

        let stripped = WalkiePaneSnapshotBuilder.stripANSIEscapes(hostile)
        #expect(stripped == "redlinkgreensafeRLOLROLRERLEPDFLRIRLIFSIPDILRMRLMALM ✓ 😀")

        // BiDi-only string without any 0x1B byte must still be disarmed.
        let bidiOnly = "invoice_\u{202E}fdp.exe\u{2069}\u{2068}\u{202D}"
        #expect(WalkiePaneSnapshotBuilder.stripANSIEscapes(bidiOnly) == "invoice_fdp.exe")

        // C1-only string without any 0x1B byte must still be stripped.
        let c1Only = "\u{009B}31mAlert\u{009B}0m\u{0090}hidden\u{009C}\u{009F}hidden\u{009C}"
        #expect(WalkiePaneSnapshotBuilder.stripANSIEscapes(c1Only) == "Alert")
    }

    // MARK: - Helpers

    private static func sanitize(_ data: Data, chunkSize: Int) -> Data {
        var sanitizer = DroneTerminalOutputSanitizer()
        var output = Data()
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + chunkSize)
            output.append(sanitizer.sanitize(data[offset..<end]))
            offset = end
        }
        output.append(sanitizer.finish())
        return output
    }

    @MainActor
    private static func readViewportText(_ surface: ghostty_surface_t) -> String {
        let size = ghostty_surface_size(surface)
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(
                tag: GHOSTTY_POINT_VIEWPORT,
                coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                x: UInt32(max(1, size.columns) - 1),
                y: UInt32(max(1, size.rows) - 1)
            ),
            rectangle: false
        )
        var result = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &result) else { return "" }
        defer { ghostty_surface_free_text(surface, &result) }
        return result.text.map { String(cString: $0) } ?? ""
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        lock.withLock { storage }
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.withLock { body(&storage) }
    }
}
