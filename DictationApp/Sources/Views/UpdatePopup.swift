import AppKit
import SwiftUI

// MARK: - Content

/// What the update card shows; UpdateManager builds one per step of an update.
struct UpdateCard {
    struct Action {
        let title: String
        let run: @MainActor () -> Void
    }

    var title: String
    var subtitle: String
    var notes: [String] = []
    /// Download or install progress from 0 to 1; nil hides the bar.
    var progress: Double?
    var primary: Action?
    var secondary: Action?
}

// MARK: - View

/// Glass card in the style of the recording pill: app icon, title, release notes, buttons.
struct UpdatePopupView: View {
    let card: UpdateCard
    @State private var appeared = false

    private static let maxNotes = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.headline)
                    Text(card.subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }

            if !card.notes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(card.notes.prefix(Self.maxNotes).enumerated()), id: \.offset) { _, note in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "sparkle").foregroundStyle(.secondary).font(.caption)
                            Text(note)
                        }
                    }
                    if card.notes.count > Self.maxNotes {
                        Text("and \(card.notes.count - Self.maxNotes) more").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let progress = card.progress {
                ProgressView(value: progress)
            }

            if card.primary != nil || card.secondary != nil {
                HStack {
                    Spacer()
                    if let secondary = card.secondary {
                        Button(secondary.title) { secondary.run() }
                    }
                    if let primary = card.primary {
                        Button(primary.title) { primary.run() }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 320)
        .glass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .scaleEffect(appeared ? 1 : 0.9)
        .padding(RecordingPillController.shadowInset)  // room for the shadow inside the panel
        .onAppear {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { appeared = true }
        }
    }
}

// MARK: - Controller

/// Floating card in the top-right corner. Non-activating like the recording pill, so it never
/// takes focus from the app being dictated into; it stays until a button is clicked.
@MainActor
final class UpdatePopupController {
    static let shared = UpdatePopupController()

    private var panel: NSPanel?
    private var host: NSHostingView<UpdatePopupView>?
    private var card: UpdateCard?
    private var isShown = false

    private init() {}

    func present(_ card: UpdateCard) {
        self.card = card
        if let host {
            host.rootView = UpdatePopupView(card: card)
        } else {
            let host = NSHostingView(rootView: UpdatePopupView(card: card))
            self.host = host
            let panel = makePanel()
            panel.contentView = host
            self.panel = panel
        }
        place()

        guard !isShown, let panel else { return }
        isShown = true
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            panel.animator().alphaValue = 1
        }
    }

    /// Updates only the progress bar of the card on screen.
    func setProgress(_ progress: Double) {
        guard var card, isShown else { return }
        card.progress = progress
        self.card = card
        host?.rootView = UpdatePopupView(card: card)
    }

    func hide() {
        guard isShown, let panel else { return }
        isShown = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            panel.animator().alphaValue = 0
        }
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !isShown {
                panel.orderOut(nil)
                // Drop the SwiftUI root so the next card plays its pop-in again.
                host = nil
                self.panel = nil
            }
        }
    }

    /// Top-right corner of the screen with the mouse, just below the menu bar.
    private func place() {
        guard let panel, let host else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let size = host.fittingSize
        let area = screen.visibleFrame
        let margin: CGFloat = 12
        panel.setFrame(NSRect(x: area.maxX - margin + RecordingPillController.shadowInset - size.width,
                              y: area.maxY - margin + RecordingPillController.shadowInset - size.height,
                              width: size.width, height: size.height), display: true)
    }

    private func makePanel() -> NSPanel {
        let panel = KeyablePanel(contentRect: .zero,
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false  // menu bar app is almost never active
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        return panel
    }
}

/// Borderless panels can't become key by default, which would make buttons ignore the first click.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
