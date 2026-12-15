import os
import SwiftUI
import UIKit

/// Sums per-event drag deltas so moves go out at most once per display frame
/// on high-refresh devices instead of once per gesture event. Delta summing is
/// lossless: the Pilot receiver applies each move additively to the cursor.
struct TrackpadMoveCoalescer: Sendable {
    /// Minimum spacing between coalesced sends (~one 120 Hz frame).
    static let sendInterval: Duration = .milliseconds(8)

    private var pendingDX: Float = 0
    private var pendingDY: Float = 0
    private var lastSend: ContinuousClock.Instant?

    var hasPendingDelta: Bool { pendingDX != 0 || pendingDY != 0 }

    /// Returns a move to send immediately, or nil when the delta was
    /// accumulated and the caller must guarantee one trailing flush.
    mutating func accumulate(
        dx: Float,
        dy: Float,
        now: ContinuousClock.Instant
    ) -> MouseMove? {
        pendingDX += dx
        pendingDY += dy
        if let lastSend, now - lastSend < Self.sendInterval { return nil }
        return take(now: now)
    }

    /// Drains any pending delta regardless of pacing (drag end, click, timer).
    mutating func flush(now: ContinuousClock.Instant) -> MouseMove? {
        hasPendingDelta ? take(now: now) : nil
    }

    private mutating func take(now: ContinuousClock.Instant) -> MouseMove {
        defer {
            pendingDX = 0
            pendingDY = 0
            lastSend = now
        }
        return MouseMove(dx: pendingDX, dy: pendingDY)
    }
}

/// Imperative drag & tap state kept out of SwiftUI `@State` so 125 Hz touch
/// samples never trigger ViewGraph updates or spawn/cancel per-event `Task`s.
@MainActor
private final class TrackpadDragController {
    private let sensitivity: Float = 2.0
    private var lastTranslation: CGSize = .zero
    private var coalescer = TrackpadMoveCoalescer()
    private let tapHaptic = UIImpactFeedbackGenerator(style: .light)
    private var hasScheduledFlush = false
    private weak var lastSyncService: PeerSyncService?
    private nonisolated let timerBox = OSAllocatedUnfairLock<DispatchSourceTimer?>(initialState: nil)

    deinit {
        timerBox.withLock { timer in
            timer?.setEventHandler(handler: nil)
            timer?.cancel()
            timer = nil
        }
    }

    func handleDragChanged(translation: CGSize, syncService: PeerSyncService?) {
        let dx = Float(translation.width - lastTranslation.width) * sensitivity
        let dy = Float(translation.height - lastTranslation.height) * sensitivity
        lastTranslation = translation
        lastSyncService = syncService

        if let move = coalescer.accumulate(dx: dx, dy: dy, now: .now) {
            disarmTrailingFlush()
            // Mid-drag deltas commute on the receiver and the replay window
            // accepts out-of-order sequences, so unreliable delivery avoids
            // head-of-line blocking of the reliable ordered stream.
            syncService?.send(.mouseMove(move), reliable: false)
        } else {
            armTrailingFlush()
        }
    }

    func handleDragEnded(syncService: PeerSyncService?) {
        lastTranslation = .zero
        flushPendingMoveReliably(syncService: syncService)
        tapHaptic.prepare()
    }

    func handleTap(syncService: PeerSyncService?) {
        tapHaptic.impactOccurred()
        flushPendingMoveReliably(syncService: syncService)
        syncService?.send(.mouseClick(MouseClick(button: 0)))
    }

    func cancelPendingFlush() {
        disarmTrailingFlush()
        lastTranslation = .zero
    }

    /// Guarantees the tail of a fast flick is sent using a single reusable
    /// `DispatchSourceTimer` instead of spawning/cancelling a `Task` per sample.
    private func armTrailingFlush() {
        guard !hasScheduledFlush else { return }
        hasScheduledFlush = true
        let timer = ensureTimer()
        timer.schedule(deadline: .now() + .milliseconds(8), leeway: .milliseconds(1))
    }

    private func disarmTrailingFlush() {
        guard hasScheduledFlush else { return }
        hasScheduledFlush = false
        timerBox.withLock { $0 }?.schedule(deadline: .distantFuture)
    }

    private func ensureTimer() -> DispatchSourceTimer {
        if let existing = timerBox.withLock({ $0 }) {
            return existing
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .distantFuture)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.fireTrailingFlush()
            }
        }
        timer.resume()
        timerBox.withLock { $0 = timer }
        return timer
    }

    private func fireTrailingFlush() {
        hasScheduledFlush = false
        if let move = coalescer.flush(now: .now) {
            lastSyncService?.send(.mouseMove(move), reliable: false)
        }
    }

    /// Final drag position must land before a subsequent click, so this flush
    /// rides the reliable ordered stream like the click itself.
    private func flushPendingMoveReliably(syncService: PeerSyncService?) {
        disarmTrailingFlush()
        if let move = coalescer.flush(now: .now) {
            syncService?.send(.mouseMove(move))
        }
    }
}

struct TrackpadView: View {
    let syncService: PeerSyncService?
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var dragController = TrackpadDragController()

    var body: some View {
        // Floating input surface: Liquid Glass (non-interactive, so the glass
        // doesn't flex under a drag) in place of a hand-filled material.
        // The label is the glass's own content so it renders above the glass
        // with system vibrancy instead of being sampled beneath it.
        // Primary, not secondary: glass vibrancy pulled the secondary
        // caption to about 3:1 in both appearances (TYPE-3).
        VStack(spacing: LiquidGlassMetrics.Spacing.xxSmall) {
            Image(systemName: "hand.point.up.left")
                .font(.title3.weight(.medium))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Trackpad")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: verticalSizeClass == .compact ? 96 : 200)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: LiquidGlassMetrics.Spacing.xxLarge, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: LiquidGlassMetrics.Spacing.xxLarge, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Trackpad")
        .accessibilityHint("Drag to move pointer, tap to click")
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        dragController.handleDragChanged(
                            translation: value.translation,
                            syncService: syncService
                        )
                    }
                    .onEnded { _ in
                        dragController.handleDragEnded(syncService: syncService)
                    }
            )
            .onTapGesture {
                dragController.handleTap(syncService: syncService)
            }
            .onDisappear {
                dragController.cancelPendingFlush()
            }
            .padding(.horizontal)
    }
}

#Preview {
    TrackpadView(syncService: PeerSyncService(role: .browser, displayName: "Preview"))
}
