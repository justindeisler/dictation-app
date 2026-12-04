import AppKit
import SwiftUI

// MARK: - Model

@MainActor
@Observable
final class RecordingPillModel {
    static let barCount = 28
    var levels = [CGFloat](repeating: 0, count: barCount)
    var isProcessing = false
}

// MARK: - View

/// Glass capsule with a live waveform, shown above the Dock while dictating.
struct RecordingPillView: View {
    let model: RecordingPillModel
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        bars
            .frame(height: 28)
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glass(in: Capsule())
            .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
            .scaleEffect(appeared ? 1 : 0.8)
            .padding(RecordingPillController.shadowInset)  // room for the shadow inside the panel
            .onAppear {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { appeared = true }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.isProcessing ? "Transcribing" : "Recording")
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
    private var isShown = false

    private init() {}

    func update(for state: MenuBarIconState) {
        switch state {
        case .recording:
            show()
            startMetering()
        case .processing:
            meterTask?.cancel()
            model.isProcessing = true
        case .idle, .error:
            meterTask?.cancel()
            hide()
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

        model.isProcessing = false
        model.levels = [CGFloat](repeating: 0, count: RecordingPillModel.barCount)

        let panel = self.panel ?? makePanel()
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
            if !isShown { self.panel?.orderOut(nil) }  // skip if a new recording re-showed it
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
