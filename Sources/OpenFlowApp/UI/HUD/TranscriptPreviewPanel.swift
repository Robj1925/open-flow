import AppKit
import OpenFlowCore
import SwiftUI

/// Floating live transcript shown above the recording pill: words pop in as
/// the engine recognizes them, so the user sees dictation land while still
/// speaking. Non-activating, so keyboard focus stays in the target app.
///
/// The window has a fixed size and ignores the mouse; the transcript bubble
/// sits at its bottom and grows upward inside it. The window is never
/// resized while words arrive, so the text cannot jump.
final class TranscriptPreviewPanel: NSPanel {
    /// Room around the bubble for its shadow.
    static let margin: CGFloat = 24

    init() {
        let size = NSSize(
            width: TranscriptPreviewView.width + Self.margin * 2,
            height: TranscriptPreviewView.maxHeight + Self.margin * 2
        )
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        // The bubble draws its own shadow; the window is mostly transparent.
        hasShadow = false
        ignoresMouseEvents = true
        contentView = NSHostingView(rootView: TranscriptPreviewView())
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Sits just above the recording pill on the screen the mouse is on, and
    /// fades in if it was hidden. Does nothing while already shown.
    func showAbovePill() {
        guard !isShownOrShowing else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let frame = screen.visibleFrame
        // The bubble's bottom edge sits 12 pt above the pill.
        let origin = NSPoint(
            x: frame.midX - self.frame.width / 2,
            y: frame.minY + 84 + 56 + 12 - Self.margin
        )
        fadeIn(at: origin)
    }
}

struct TranscriptPreviewView: View {
    static let width: CGFloat = 560
    static let maxLines = 4
    static let lineSpacing: CGFloat = 5
    static let verticalPadding: CGFloat = 12
    /// Height of the bubble with `maxLines` lines of `.title3` text.
    static let maxHeight: CGFloat = CGFloat(maxLines) * 30 + CGFloat(maxLines - 1) * lineSpacing + verticalPadding * 2

    @ObservedObject private var controller = AppState.shared.controller

    var body: some View {
        let transcript = controller.liveTranscript
        let all = transcript.committed + transcript.tentative
        // Words are laid out from a fixed start, so a new word never moves the
        // words before it. The start jumps forward only in long dictations,
        // and then by many words at once.
        let start = all.count > 200 ? ((all.count - 120) / 80) * 80 : 0
        let committedCount = transcript.committed.count

        VStack(spacing: 0) {
            Spacer(minLength: 0)
            Group {
                if all.isEmpty {
                    Text(controller.state.isTranscribing ? "Finishing…" : "Listening…")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .transition(.opacity)
                } else {
                    FlowLayout(spacing: 6, lineSpacing: Self.lineSpacing, maxLines: Self.maxLines) {
                        ForEach(start..<all.count, id: \.self) { index in
                            // Settled words are solid; the tail the engines
                            // are still deciding on is dimmed, so a changing
                            // word reads as "not settled yet".
                            PreviewWord(text: all[index], solid: index < committedCount)
                        }
                    }
                    .font(.title3)
                    .foregroundStyle(controller.state.isTranscribing ? .secondary : .primary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .bottomLeading)
            .padding(.horizontal, 18)
            .padding(.vertical, Self.verticalPadding)
            .frame(width: Self.width)
            .clipped()
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.12)))
            .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
            // A new line pushes the older lines up in one short, even step.
            .animation(.easeOut(duration: 0.14), value: all.count)
        }
        .padding(TranscriptPreviewPanel.margin)
        .frame(
            width: Self.width + TranscriptPreviewPanel.margin * 2,
            height: Self.maxHeight + TranscriptPreviewPanel.margin * 2
        )
    }
}

/// One word of the preview: fades in with a small rise when it first shows,
/// and changes from dimmed to solid with a short fade.
private struct PreviewWord: View {
    let text: String
    let solid: Bool
    @State private var appeared = false

    var body: some View {
        Text(text)
            .animation(.easeOut(duration: 0.12)) { content in
                content.opacity(solid ? 1 : 0.5)
            }
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 4)
            .onAppear {
                withAnimation(.easeOut(duration: 0.14)) { appeared = true }
            }
    }
}

/// Left-to-right, top-to-bottom wrapping of variable-width children. With
/// `maxLines`, only the last lines are shown; earlier ones are placed out of
/// sight above the bounds (the bubble clips them).
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 4
    var maxLines: Int = .max

    private struct Line {
        var indices: [Int] = []
        var height: CGFloat = 0
    }

    private func lines(width: CGFloat, subviews: Subviews) -> [Line] {
        var result: [Line] = [Line()]
        var x: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                result.append(Line())
                x = 0
            }
            result[result.count - 1].indices.append(index)
            result[result.count - 1].height = max(result[result.count - 1].height, size.height)
            x += size.width + spacing
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        let visible = lines(width: width, subviews: subviews).suffix(maxLines)
        let height = visible.reduce(0) { $0 + $1.height } + CGFloat(max(0, visible.count - 1)) * lineSpacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let all = lines(width: bounds.width, subviews: subviews)
        let hidden = max(0, all.count - maxLines)
        var y = bounds.minY
        for (number, line) in all.enumerated() {
            var x = bounds.minX
            // Hidden lines go above the bubble, stacked so they slide out of
            // the top edge when the text moves up.
            let lineY = number < hidden
                ? bounds.minY - CGFloat(hidden - number) * (line.height + lineSpacing) - 24
                : y
            for index in line.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: lineY), proposal: .unspecified)
                x += size.width + spacing
            }
            if number >= hidden { y += line.height + lineSpacing }
        }
    }
}

extension NSWindow {
    private static var fadeGenerations: [ObjectIdentifier: Int] = [:]

    private var fadeGeneration: Int {
        get { Self.fadeGenerations[ObjectIdentifier(self), default: 0] }
        set { Self.fadeGenerations[ObjectIdentifier(self)] = newValue }
    }

    /// Visible and not fading out.
    var isShownOrShowing: Bool { isVisible && fadingOut == false }

    private static var fadingOutWindows: Set<ObjectIdentifier> = []
    private var fadingOut: Bool {
        get { Self.fadingOutWindows.contains(ObjectIdentifier(self)) }
        set {
            if newValue { Self.fadingOutWindows.insert(ObjectIdentifier(self)) } else { Self.fadingOutWindows.remove(ObjectIdentifier(self)) }
        }
    }

    /// Fades the window in at `origin`, rising the last few points into
    /// place. A window that is already up just moves there.
    func fadeIn(at origin: NSPoint, rise: CGFloat = 6) {
        fadeGeneration += 1
        let wasFadingOut = fadingOut
        fadingOut = false
        let target = NSRect(origin: origin, size: frame.size)
        if isVisible, !wasFadingOut {
            setFrame(target, display: true)
            return
        }
        if !isVisible {
            alphaValue = 0
            setFrame(target.offsetBy(dx: 0, dy: -rise), display: false)
            orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
            animator().setFrame(target, display: true)
        }
    }

    /// Fades the window out, then removes it from the screen. A `fadeIn`
    /// during the fade keeps it.
    func fadeOut() {
        guard isVisible, !fadingOut else { return }
        fadeGeneration += 1
        let generation = fadeGeneration
        fadingOut = true
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.1
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.fadeGeneration == generation else { return }
            self.fadingOut = false
            self.orderOut(nil)
            self.alphaValue = 1
        })
    }
}
