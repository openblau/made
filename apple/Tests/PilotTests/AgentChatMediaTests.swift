import AppKit
import AVFoundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Pilot

@Suite("Agent chat media and model selection")
@MainActor
struct AgentChatMediaTests {
    @Test("Images are bounded, previewed, and encoded only for image-capable agents")
    func imageImport() async throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try await AgentChatAttachmentStore.importMedia(.image(png(), name: "Screenshot.png"), into: root)
        #expect(image.name == "Screenshot.png")
        #expect(image.thumbnail.flatMap(NSImage.init(data:)) != nil)
        #expect(image.byteCount <= AgentChatAttachmentStore.maximumImageBytes)
        let inline = try image.promptContent(supportsImages: true)
        #expect(inline["type"]?.stringValue == "image")
        #expect(Data(base64Encoded: try #require(inline["data"]?.stringValue)) == (try Data(contentsOf: image.url)))
        let linked = try image.promptContent(supportsImages: false)
        #expect(linked["type"]?.stringValue == "resource_link")
        #expect(linked["uri"]?.stringValue == image.url.absoluteString)
        #expect(linked["data"] == nil)
        await #expect(throws: (any Error).self) {
            try await AgentChatAttachmentStore.importMedia(.image(Data("invalid".utf8), name: "bad.png"), into: root)
        }
        await #expect(throws: (any Error).self) {
            try await AgentChatAttachmentStore.importMedia(.image(Data(count: 20 * 1_048_576 + 1), name: "huge.png"), into: root)
        }
        #expect(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).count == 1)
    }

    @Test("Video files have a preview and remain readable after the source is removed")
    func videoImport() async throws {
        let root = temporaryDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("clip.mov")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
                                                                        AVVideoWidthKey: 32, AVVideoHeightKey: 32])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                                           kCVPixelBufferWidthKey as String: 32, kCVPixelBufferHeightKey as String: 32])
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32ARGB, nil, &buffer) == kCVReturnSuccess)
        let pixel = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixel, [])
        if let address = CVPixelBufferGetBaseAddress(pixel) { memset(address, 80, CVPixelBufferGetDataSize(pixel)) }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        try await waitUntil { input.isReadyForMoreMediaData }
        try #require(adaptor.append(pixel, withPresentationTime: .zero))
        try #require(adaptor.append(pixel, withPresentationTime: CMTime(value: 1, timescale: 30)))
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
        let video = try await AgentChatAttachmentStore.importMedia(.file(source), into: root.appendingPathComponent("saved"))
        try FileManager.default.removeItem(at: source)
        #expect(!video.isImage)
        #expect(video.thumbnail != nil)
        #expect(FileManager.default.fileExists(atPath: video.url.path))
        #expect(try video.promptContent(supportsImages: true)["type"]?.stringValue == "resource_link")
    }

    @Test("Model discovery prefers grouped configuration choices and rejects unknown IDs")
    func modelDiscovery() throws {
        let state = try #require(ACPSessionConfig(json(#"""
        {"models":{"currentModelId":"old","availableModels":[]},"configOptions":[
          {"id":"llm","category":"model","type":"select","currentValue":"opus","options":[
            {"group":"recommended","name":"Recommended","options":[
              {"value":"opus","name":"Opus","description":"Reasoning"},
              {"value":"sonnet","name":"Sonnet"}]}]}]}
        """#))?.model)
        #expect(state.currentName == "Opus")
        #expect(state.choices.map(\.name) == ["Opus", "Sonnet"])
        #expect(state.choices.first?.group == "Recommended")
        #expect(state.request(sessionID: "s", value: "invented") == nil)
        let request = try #require(state.request(sessionID: "s", value: "sonnet"))
        #expect(request.method == "session/set_config_option")
        #expect(request.params["configId"]?.stringValue == "llm")
        #expect(ACPAgentInfo([:]).supportsImages == false)
    }

    @Test("Model changes are confirmed by the agent and media-only messages reach its prompt", arguments: ["config", "legacy", "rejected"])
    func modelAndMediaPrompt(backend: String) async throws {
        let root = temporaryDirectory()
        let suite = "AgentChatMediaTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let initial = backend == "legacy"
            ? #"{"models":{"currentModelId":"quality","availableModels":[{"modelId":"quality","name":"Quality"},{"modelId":"fast","name":"Fast"}]}}"#
            : #"{"configOptions":[{"id":"model","type":"select","category":"model","currentValue":"quality","options":[{"value":"quality","name":"Quality"},{"value":"fast","name":"Fast"}]}]}"#
        let initialResult = initial.dropLast() + #", "sessionId":"media"}"#
        let updated = initial.replacingOccurrences(of: #""currentValue":"quality""#, with: #""currentValue":"fast""#)
        let reply = backend == "rejected" ? #""error":{"code":-32602,"message":"Unavailable"}"#
            : #""result":"# + (backend == "legacy" ? "{}" : updated)
        let method = backend == "legacy" ? "session/set_model" : "session/set_config_option"
        let launch = ACPConnection.LaunchConfiguration(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", """
        read -r _
        printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true}}}}'
        read -r _
        printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":\(initialResult)}'
        read -r selection
        case "$selection" in *'"method":"\(method)"'*) ;; *) exit 1 ;; esac
        case "$selection" in *'"fast"'*) ;; *) exit 1 ;; esac
        printf '%s\\n' '{"jsonrpc":"2.0","id":3,\(reply)}'
        read -r prompt
        case "$prompt" in *'"type":"image"'*) answer='Image received' ;; *) answer='Missing image' ;; esac
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"media","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"%s"}}}}\\n' "$answer"
        printf '%s\\n' '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        read -r _
        """], environment: [:], currentDirectory: FileManager.default.temporaryDirectory)
        let pane = Pane(kind: .agentChat)
        let session = AgentChatSession(paneID: pane.id, agent: .claude, workingDirectory: NSTemporaryDirectory(), defaults: defaults,
                                       resolveLaunch: { _, _ in .success(launch) }, attachmentDirectory: root)
        defer { session.shutDown() }
        session.start()
        try await waitUntil { session.phase == .ready }
        session.draft = "Keep this draft"
        session.selectModel("fast")
        #expect(!session.canSend)
        try await waitUntil { !session.isChangingModel }
        #expect(session.modelName == (backend == "rejected" ? "Quality" : "Fast"))
        #expect((session.composerError != nil) == (backend == "rejected"))
        #expect(session.draft == "Keep this draft")
        session.draft = ""
        session.addAttachments([.image(try png(), name: "image.png")])
        #expect(!session.canSend)
        try await waitUntil { !session.isImportingAttachments }
        #expect(session.canSend)
        session.send()
        try await waitUntil { session.phase == .ready && !session.isPreparingPrompt && session.transcript.items.count == 2 }
        #expect(session.attachments.isEmpty)
        #expect(session.transcript.items.first?.attachments.count == 1)
        #expect(session.transcript.items.last?.content == .assistant("Image received"))
    }

    @Test("A native media paste creates removable chips without inserting an image into the text")
    func nativeMediaPaste() async throws {
        let root = temporaryDirectory()
        let suite = "AgentChatMediaTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let pane = Pane(kind: .agentChat)
        let session = AgentChatSession(paneID: pane.id, agent: .claude, workingDirectory: nil, defaults: defaults, attachmentDirectory: root)
        let controller = AgentChatPaneViewController(pane: pane, session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        SnapshotCapture.mountPane(controller, in: window)
        window.setContentSize(NSSize(width: 280, height: 600))
        defer { controller.closePane(); window.close() }
        controller.updatePresentation(isActive: true, isSelected: false)
        let composer = try #require(descendants(controller.view).compactMap { $0 as? AgentChatComposerTextView }.first)
        #expect(composer.readablePasteboardTypes.contains(.png))
        #expect(composer.acceptableDragTypes.contains(.fileURL))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setData(try png(), forType: .png)
        #expect(AgentChatMediaPasteboard.canRead(pasteboard))
        #expect(composer.readSelection(from: pasteboard, type: .png))
        try await waitUntil { !session.isImportingAttachments && !session.attachments.isEmpty }
        try await Task.sleep(for: .milliseconds(40))
        controller.view.layoutSubtreeIfNeeded()
        #expect(composer.string.isEmpty)
        let remove = try #require(descendants(controller.view).compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Remove image.png" })
        #expect(remove.frame.width > 0)
        if let destination = ProcessInfo.processInfo.environment["MADE_TOOL_REVIEW_OUTPUT"] {
            let output = URL(fileURLWithPath: destination)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try await SnapshotCapture.writeBoth(window, to: output, name: "agent-media-chip")
        }
        remove.performClick(nil)
        #expect(session.attachments.isEmpty)
        let source = root.appendingPathComponent("picked.png")
        try png().write(to: source)
        pasteboard.clearContents()
        pasteboard.writeObjects([source as NSURL])
        #expect(AgentChatMediaPasteboard.canRead(pasteboard))
        let card = try #require(descendants(controller.view).compactMap { $0 as? AgentChatComposerCard }.first)
        #expect(card.onPasteMedia?(pasteboard) == true, "File drops use the same importer as clipboard images")
        try await waitUntil { !session.isImportingAttachments && session.attachments.count == 1 }
        #expect(session.attachments.first?.name == "picked.png")
        session.addAttachments(Array(repeating: .file(source), count: 9))
        #expect(session.attachments.count == 1)
        #expect(session.composerError == AgentChatAttachmentError.tooMany.localizedDescription)
        pasteboard.clearContents()
        pasteboard.setString("Ordinary pasted text", forType: .string)
        #expect(!AgentChatMediaPasteboard.canRead(pasteboard))
        let noteURL = root.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: noteURL)
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(noteURL.absoluteString, forType: .fileURL)
        item.setData(try png(), forType: .png)
        pasteboard.writeObjects([item])
        #expect(AgentChatMediaPasteboard.inputs(pasteboard).count == 1)
    }

    @Test("Steered and queued prompts include attached images and restore them on failure or cancel")
    func steerAndQueueCarryAttachedImages() async throws {
        let root = temporaryDirectory()
        let suite = "AgentChatMediaTests.SteerQueue.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }

        // 1. Steering sends inline image blocks in `_session/steering`, clears composer attachments,
        // records the attachment on the steered user message, and restores attachments on failure.
        let steerLaunch = ACPConnection.LaunchConfiguration(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", #"""
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true}},"_meta":{"steering":{"supported":true}}}}'
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"steer-media"}}'
        read -r _
        read -r steer1
        case "$steer1" in *'"method":"_session/steering"'*) ;; *) exit 11 ;; esac
        case "$steer1" in *'"type":"image"'*) ;; *) exit 11 ;; esac
        case "$steer1" in *'"Look at this"'*) ;; *) exit 11 ;; esac
        printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"outcome":"injected"}}'
        read -r steer2
        case "$steer2" in *'"method":"_session/steering"'*) ;; *) exit 12 ;; esac
        case "$steer2" in *'"type":"image"'*) ;; *) exit 12 ;; esac
        printf '%s\n' '{"jsonrpc":"2.0","id":5,"error":{"code":-32603,"message":"Rejected"}}'
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}'
        read -r _
        """#], environment: [:], currentDirectory: FileManager.default.temporaryDirectory)
        let steerPane = Pane(kind: .agentChat)
        let steerSession = AgentChatSession(
            paneID: steerPane.id, agent: .claude, workingDirectory: NSTemporaryDirectory(), defaults: defaults,
            resolveLaunch: { _, _ in .success(steerLaunch) }, attachmentDirectory: root
        )
        defer { steerSession.shutDown() }
        steerSession.start()
        try await waitUntil { steerSession.phase == .ready }
        steerSession.draft = "Start turn"
        steerSession.send()
        try await waitUntil { steerSession.isTurnRunning && steerSession.canSteer }

        steerSession.addAttachments([.image(try png(), name: "shot1.png")])
        try await waitUntil { !steerSession.isImportingAttachments && steerSession.attachments.count == 1 }
        steerSession.draft = "Look at this"
        steerSession.steer(steerSession.draft, attachments: steerSession.attachments)
        #expect(steerSession.draft.isEmpty)
        #expect(steerSession.attachments.isEmpty)
        #expect(steerSession.pendingSteerAttachments.count == 1)
        try await waitUntil { steerSession.pendingSteer == nil }
        let delivered = try #require(steerSession.transcript.items.last)
        #expect(delivered.content == .user("Look at this"))
        #expect(delivered.attachments.map(\.name) == ["shot1.png"])

        // Failed image-only steer restores the attachment back to the composer.
        steerSession.addAttachments([.image(try png(), name: "shot2.png")])
        try await waitUntil { !steerSession.isImportingAttachments && steerSession.attachments.count == 1 }
        steerSession.steer("", attachments: steerSession.attachments)
        #expect(steerSession.attachments.isEmpty)
        try await waitUntil { steerSession.pendingSteer == nil }
        #expect(steerSession.attachments.map(\.name) == ["shot2.png"])
        #expect(steerSession.composerError != nil)
        steerSession.cancelTurn()
        try await waitUntil { steerSession.phase == .ready }

        // 2. Queued prompts carry attached images into the next turn and restore them on cancel/edit.
        let queueLaunch = ACPConnection.LaunchConfiguration(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", #"""
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"promptCapabilities":{"image":true}}}}'
        read -r _
        printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"queue-media"}}'
        read -r _
        /bin/sleep 0.35
        printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        read -r queued
        answer='Queued image received'
        case "$queued" in *'"method":"session/prompt"'*) ;; *) answer='Missing prompt method' ;; esac
        case "$queued" in *'"type":"image"'*) ;; *) answer='Missing queued image' ;; esac
        case "$queued" in *'"Check queued"'*) ;; *) answer='Missing queued text' ;; esac
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"queue-media","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"%s"}}}}\n' "$answer"
        read -r cancel
        case "$cancel" in *'"session/cancel"'*) printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"cancelled"}}' ;; esac
        read -r _
        """#], environment: [:], currentDirectory: FileManager.default.temporaryDirectory)
        let queuePane = Pane(kind: .agentChat)
        let queueSession = AgentChatSession(
            paneID: queuePane.id, agent: .cursor, workingDirectory: NSTemporaryDirectory(), defaults: defaults,
            resolveLaunch: { _, _ in .success(queueLaunch) }, attachmentDirectory: root
        )
        defer { queueSession.shutDown() }
        queueSession.start()
        try await waitUntil { queueSession.phase == .ready }
        queueSession.draft = "First turn"
        queueSession.send()
        try await waitUntil { queueSession.isTurnRunning }

        queueSession.addAttachments([.image(try png(), name: "queued.png")])
        try await waitUntil { !queueSession.isImportingAttachments && queueSession.attachments.count == 1 }
        queueSession.draft = "Check queued"
        queueSession.queueForNextTurn(queueSession.draft, attachments: queueSession.attachments)
        #expect(queueSession.draft.isEmpty)
        #expect(queueSession.attachments.isEmpty)
        #expect(queueSession.queuedAttachments.map(\.name) == ["queued.png"])
        queueSession.editQueuedPrompt()
        #expect(queueSession.queuedPrompt == nil && queueSession.queuedAttachments.isEmpty)
        #expect(queueSession.draft == "Check queued" && queueSession.attachments.map(\.name) == ["queued.png"])
        queueSession.queueForNextTurn(queueSession.draft, attachments: queueSession.attachments)
        try await waitUntil {
            queueSession.transcript.items.contains { $0.content == .assistant("Queued image received") }
        }
        let queuedSent = try #require(queueSession.transcript.items.first { $0.content == .user("Check queued") })
        #expect(queuedSent.attachments.map(\.name) == ["queued.png"])

        // Cancelled turn restores queued image back into the composer.
        queueSession.addAttachments([.image(try png(), name: "restore.png")])
        try await waitUntil { !queueSession.isImportingAttachments && queueSession.attachments.count == 1 }
        queueSession.queueForNextTurn("After cancel", attachments: queueSession.attachments)
        queueSession.cancelTurn()
        try await waitUntil { queueSession.phase == .ready }
        #expect(queueSession.queuedPrompt == nil && queueSession.queuedAttachments.isEmpty)
        #expect(queueSession.draft == "After cancel")
        #expect(queueSession.attachments.map(\.name) == ["restore.png"])
    }

    private func png() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func temporaryDirectory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("AgentChatMedia-\(UUID())") }
    private func json(_ text: String) throws -> JSONValue { try JSONValue.parse(Data(text.utf8)) }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(predicate())
    }
}
