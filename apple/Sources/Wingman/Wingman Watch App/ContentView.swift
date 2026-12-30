import SwiftUI

struct ContentView: View {
    let sessionDelegate: WatchSessionDelegate
    let isDemoMode: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var didPinch = false

    init(sessionDelegate: WatchSessionDelegate, isDemoMode: Bool = false) {
        self.sessionDelegate = sessionDelegate
        self.isDemoMode = isDemoMode
    }

    private var connected: Bool { isDemoMode || sessionDelegate.isReachable }
    private var hasGesture: Bool { didPinch || isDemoMode }

    var body: some View {
        NavigationStack {
            // Keep the entire stack scrollable at accessibility text sizes.
            ScrollView {
                VStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                    gestureDisplay
                    Button {
                        didPinch = true
                        sessionDelegate.sendDoublePinch()
                    } label: {
                        Label("Send to Walkie", systemImage: "arrow.up.circle.fill")
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .handGestureShortcut(.primaryAction)
                    connectionStatus
                }
            }
            .navigationTitle("Trigger")
        }
        .tint(.blue)
        .onChange(of: sessionDelegate.isReachable) { _, isReachable in
            if isReachable {
                didPinch = false
            }
        }
        .onChange(of: sessionDelegate.deliveryStatus) { _, status in
            if status == "Ready" {
                didPinch = false
            }
        }
    }

    private var gestureDisplay: some View {
        // Put delivery next to the gesture that produced it. Allow both
        // lines to wrap without moving the action off a small display.
        HStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
            Image(systemName: hasGesture ? "hand.pinch.fill" : "hand.raised.fill")
                .font(.title3)
                .foregroundStyle(.blue)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(hasGesture ? "Double Pinch" : "Waiting…")
                    .font(.caption.weight(.semibold))
                Text(sessionDelegate.deliveryStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: sessionDelegate.deliveryStatus)
            }
        }
        .padding(.vertical, LiquidGlassMetrics.Spacing.xSmall)
        .frame(maxWidth: .infinity)
        .groupedSurface()
        .accessibilityElement(children: .combine)
        .animation(reduceMotion ? nil : .snappy, value: hasGesture)
    }

    private var connectionStatus: some View {
        HStack(spacing: LiquidGlassMetrics.Spacing.xxSmall) {
            Circle()
                .fill(connected ? .green : .red)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(connected ? "Walkie Connected" : "Walkie Disconnected")
                .font(.caption2)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, LiquidGlassMetrics.Spacing.xSmall)
        .padding(.vertical, LiquidGlassMetrics.Spacing.xxSmall)
        .background((connected ? Color.green : .red).opacity(0.14), in: Capsule())
    }
}

#Preview {
    ContentView(sessionDelegate: WatchSessionDelegate())
}
