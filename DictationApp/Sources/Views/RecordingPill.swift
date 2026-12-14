import AppKit
import SwiftUI

// MARK: - Model

@MainActor
@Observable
final class RecordingPillModel {
    static let barCount = 28
    var levels = [CGFloat](repeating: 0, count: barCount)
    var isProcessing = false
    /// Set when the dictation ends: the pill then draws a check mark or a cross before it leaves.
    var outcome: Outcome?
    /// Why it failed, shown after the cross; nil shows the cross alone.
    var failureHint: (symbol: String, text: String)?

    enum Outcome { case success, failure }
}

// MARK: - View

/// Glass capsule with a live waveform, shown above the Dock while dictating.
/// When the dictation ends it shrinks to a circle and draws a green check mark or a red cross.
struct RecordingPillView: View {
    let model: RecordingPillModel
    @State private var appeared = false
    @State private var markDrawn = false
    @State private var showsReason = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let barsWidth = CGFloat(RecordingPillModel.barCount * 6 - 3)  // 3 pt bars, 3 pt gaps
    private static let circleWidth: CGFloat = 12  // content width that makes the 48 pt high capsule a circle

    var body: some View {
        let outcome = model.outcome
        let moves = !reduceMotion
        let compact = outcome != nil && moves && !showsReason
        ZStack {
            // Success: the bars run together. Failure: they also fall flat.
            bars
                .scaleEffect(x: compact ? Self.circleWidth / Self.barsWidth : 1,
                             y: outcome == .failure && moves ? 0.15 : 1)
                .opacity(outcome == nil ? 1 : 0)
            if let outcome {
                OutcomeMark(outcome: outcome)
                    .trim(from: 0, to: markDrawn || !moves ? 1 : 0)
                    .stroke(outcome == .success ? Color.green : .red,
                            style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    .frame(width: 20, height: 20)
                    .scaleEffect(showsReason ? 0.4 : markDrawn || !moves ? 1 : 0.6)
                    .opacity(markDrawn && !showsReason ? 1 : 0)
            }
            // After the cross, the capsule opens again and says why it failed.
            if let hint = model.failureHint {
                HStack(spacing: 6) {
                    Image(systemName: hint.symbol).foregroundStyle(.red)
                    Text(hint.text)
                }
                .font(.system(size: 12, weight: .semibold))
                .fixedSize()
                .opacity(showsReason ? 1 : 0)
            }
        }
        .frame(width: compact ? Self.circleWidth : Self.barsWidth, height: 28)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glass(in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .keyframeAnimator(initialValue: PillMotion(), trigger: outcome) { view, motion in
            view.scaleEffect(motion.scale).offset(x: motion.x)
        } keyframes: { _ in
            // One pulse for success, a decaying shake for failure; neither with Reduce Motion.
            let pulse = model.outcome == .success && moves ? 0.12 : 0
            let shake = model.outcome == .failure && moves ? 1.0 : 0
            KeyframeTrack(\.scale) {
                LinearKeyframe(1.0, duration: 0.3)
                SpringKeyframe(1 + pulse, duration: 0.18, spring: .snappy)
                SpringKeyframe(1.0, duration: 0.4, spring: .bouncy)
            }
            KeyframeTrack(\.x) {
                LinearKeyframe(0.0, duration: 0.2)
                CubicKeyframe(-9 * shake, duration: 0.07)
                CubicKeyframe(8 * shake, duration: 0.09)
                CubicKeyframe(-6 * shake, duration: 0.09)
                CubicKeyframe(4 * shake, duration: 0.09)
                CubicKeyframe(-2 * shake, duration: 0.08)
                CubicKeyframe(0.0, duration: 0.08)
            }
        }
        .scaleEffect(appeared ? 1 : 0.8)
        .frame(width: Self.barsWidth + 36)  // full pill width, so the panel keeps its size while the capsule shrinks
        // After the fixed frame, so the capsule's position animates with its width: both ends move to the middle.
        .animation(.spring(response: 0.35, dampingFraction: 0.75), value: outcome)
        .padding(RecordingPillController.shadowInset)  // room for the shadow inside the panel
        .onAppear {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { appeared = true }
        }
        .onChange(of: outcome) {
            // The mark draws itself once the capsule has started to shrink, and overshoots a little.
            withAnimation(.spring(response: 0.35, dampingFraction: 0.55).delay(0.15)) { markDrawn = true }
        }
        .task(id: outcome) {
            // The cross and its shake first, then the reason. A real wait: the state must not change before.
            guard outcome == .failure, model.failureHint != nil,
                  (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { showsReason = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        switch model.outcome {
        case .success: "Dictation finished"
        case .failure: model.failureHint.map { "Dictation failed: \($0.text)" } ?? "Dictation failed"
        case nil: model.isProcessing ? "Transcribing" : "Recording"
        }
    }

    @ViewBuilder private var bars: some View {
        if model.isProcessing && !reduceMotion {
            // Gentle travelling wave while Whisper transcribes.
            TimelineView(.animation) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                barRow((0..<RecordingPillModel.barCount).map { CGFloat(0.25 + 0.2 * sin(t * 4 - Double($0) * 0.45)) })
            }
            .foregroundStyle(.secondary)
        } else {
            barRow(model.levels)
                .foregroundStyle(model.isProcessing ? HierarchicalShapeStyle.secondary : .primary)
                .animation(.easeOut(duration: 0.08), value: model.levels)
        }
    }

    private func barRow(_ levels: [CGFloat]) -> some View {
        HStack(spacing: 3) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule().frame(width: 3, height: 4 + 24 * levels[i])
            }
        }
    }
}

/// Scale and sideways offset of the capsule during the closing pulse or shake.
private struct PillMotion {
    var scale = 1.0
    var x = 0.0
}

/// Check mark or cross as one path, so trimming draws it stroke by stroke.
private struct OutcomeMark: Shape {
    let outcome: RecordingPillModel.Outcome

    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        var path = Path()
        switch outcome {
        case .success:
            path.move(to: point(0.08, 0.55))
            path.addLine(to: point(0.38, 0.85))
            path.addLine(to: point(0.92, 0.18))
        case .failure:
            path.move(to: point(0.15, 0.15))
            path.addLine(to: point(0.85, 0.85))
            path.move(to: point(0.85, 0.15))
            path.addLine(to: point(0.15, 0.85))
        }
        return path
    }
}

/// Liquid Glass on macOS 26, frosted material before. Shared by the recording pill and the update card.
extension View {
    @ViewBuilder func glass<S: InsettableShape>(in shape: S) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            materialBackground(in: shape)
        }
        #else
        materialBackground(in: shape)
        #endif
    }

    private func materialBackground<S: InsettableShape>(in shape: S) -> some View {
        background(.ultraThinMaterial, in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.15), lineWidth: 0.5))
    }
}

// MARK: - Controller

/// Owns the floating, non-activating panel. Driven by the menu bar icon state machine.
@MainActor
final class RecordingPillController {
    static let shared = RecordingPillController()
    static let shadowInset: CGFloat = 16

    private let model = RecordingPillModel()
    private var panel: NSPanel?
    private var meterTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var isShown = false

    private init() {}

    /// - Parameters:
    ///   - succeeded: with `.idle`, the dictation produced text, so the pill leaves with a check mark.
    ///   - failure: with `.error`, symbol and short text of the reason, shown after the cross.
    func update(for state: MenuBarIconState, succeeded: Bool = false, failure: (symbol: String, text: String)? = nil) {
        switch state {
        case .recording:
            show()
            startMetering()
        case .processing:
            meterTask?.cancel()
            model.isProcessing = true
        case .idle:
            meterTask?.cancel()
            if succeeded { finish(.success) } else { hide() }
        case .error:
            meterTask?.cancel()
            model.failureHint = failure
            finish(.failure)
        }
    }

    /// Plays the check mark or the cross, then fades the pill out.
    private func finish(_ outcome: RecordingPillModel.Outcome) {
        guard isShown else { return }
        model.outcome = outcome
        finishTask?.cancel()
        finishTask = Task {
            // Long enough to read the reason when there is one.
            let shown = outcome == .success ? 900 : model.failureHint == nil ? 1300 : 4000
            try? await Task.sleep(for: .milliseconds(shown))
            if !Task.isCancelled { hide() }  // a new recording cancels this
        }
    }

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task {
            while !Task.isCancelled {
                model.levels.removeFirst()
                model.levels.append(CGFloat(AudioRecorder.shared.normalizedLevel))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func show() {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }

        finishTask?.cancel()
        model.outcome = nil
        model.isProcessing = false
        model.levels = [CGFloat](repeating: 0, count: RecordingPillModel.barCount)

        // A new panel for every recording: one kept for days can drop to a single Space in the
        // window server and then opens on a desktop the user is not on.
        self.panel?.orderOut(nil)
        let panel = makePanel()
        self.panel = panel
        // Fresh SwiftUI root each time so the pop-in animation replays.
        let host = NSHostingView(rootView: RecordingPillView(model: model))
        panel.contentView = host

        // visibleFrame already excludes the Dock, so this sits just above it.
        let size = host.fittingSize
        let area = screen.visibleFrame
        panel.setFrame(NSRect(x: area.midX - size.width / 2,
                              y: area.minY + 20 - Self.shadowInset,
                              width: size.width, height: size.height), display: true)

        isShown = true
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 1
        }
    }

    private func hide() {
        guard isShown, let panel else { return }
        isShown = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            panel.animator().alphaValue = 0
        }
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !isShown {  // skip if a new recording re-showed it
                self.panel?.orderOut(nil)
                self.panel = nil
            }
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false  // menu bar app is almost never active
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        return panel
    }
}
