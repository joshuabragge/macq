// The panel and the menu bar glyph. Calm by default: colour is for what needs attention.
import AppKit
import SwiftUI

enum PanelMetrics {
    static let width: CGFloat = 380
    /// Clear space around the panel, for its shadow.
    static let margin: CGFloat = 40
    static let maxHeight: CGFloat = 800
    /// Where along the panel the menu bar item sits, and where it grows from.
    static let anchorX: CGFloat = 0.78
    static let rowHeight: CGFloat = 48
    static let rowsShown = 6
}

final class PanelState: ObservableObject {
    @Published var shown = Presentation(summary: "Loading…")
    @Published var isOpen = false
    /// The waiting job whose cancel is being confirmed.
    @Published var asking: String?
    @Published var problem: String?
    @Published var loginOn = false
    @Published var toolInstalled = false
    @Published var askingReplace = false
    @Published var copied = false
    @Published var showingSettings = false
    @Published var paused = false
    @Published var notifyFailures = false
    @Published var notifyFinish = false
    @Published var pollSeconds = 10.0
    var installTool: (_ replace: Bool) -> Void = { _ in }
    var copyInstructions: () -> Void = {}
    var moveToFront: (String) -> Void = { _ in }
    var cancel: (String) -> Void = { _ in }
    var toggleLogin: () -> Void = {}
    var quit: () -> Void = {}
    var checkNow: () -> Void = {}
    var setPaused: (Bool) -> Void = { _ in }
    var setNotifyFailures: (Bool) -> Void = { _ in }
    var setNotifyFinish: (Bool) -> Void = { _ in }
    var setPollSeconds: (Double) -> Void = { _ in }
}

// MARK: - colours

private func pair(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                       blue: CGFloat(hex & 255) / 255, alpha: 1)
    })
}

private enum Ink {
    static let panel = pair(0xfbfbfc, 0x1f2126)
    static let card = pair(0xeef0f4, 0x2a2d34)
    static let edge = pair(0xdcdee3, 0x383b43)
    static let text = pair(0x16181d, 0xf1f2f5)
    static let dim = pair(0x5b606b, 0xa2a7b3)
    static let track = pair(0xd3d7de, 0x474b55)
    static let accent = pair(0x0a6ae0, 0x4c9dff)
    static let button = pair(0xe4e6eb, 0x383c45)
    static let danger = pair(0xb83a14, 0xb83a14)
    static let warn = pair(0x8a6d1f, 0xffd479)
    static let fail = pair(0xa93410, 0xff9a75)
    static let failGround = pair(0xfbe9e3, 0x3a2620)
    static let warnGround = pair(0xfdf1d8, 0x3a3120)
}

// MARK: - panel

struct PanelRoot: View {
    @ObservedObject var state: PanelState

    var body: some View {
        VStack(spacing: 0) {
            if state.isOpen { PanelView(state: state) }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

struct PanelView: View {
    @ObservedObject var state: PanelState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrived = false

    private var shown: Presentation { state.shown }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let problem = state.problem {
                NoticeCard(title: problem, detail: nil, ground: Ink.failGround)
            }
            if let notice = shown.notice {
                NoticeCard(title: notice.title, detail: notice.detail, ground: Ink.warnGround)
            }
            if let hero = shown.hero {
                HeroCard(hero: hero)
                    .id(hero.id)
                    .transition(.asymmetric(
                        insertion: .offset(y: 18).combined(with: .opacity), removal: .opacity))
            }
            if shown.isClear { clear }
            if !shown.waiting.isEmpty { queue }
            if !shown.outside.isEmpty { outside }
            if !shown.recent.isEmpty { recent }
            footer
        }
        .frame(width: PanelMetrics.width)
        .foregroundColor(Ink.text)
        .background(Ink.panel)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Ink.edge))
        .shadow(color: .black.opacity(0.26), radius: 22, y: 12)
        .padding(.top, 6)
        .scaleEffect(arrived || reduceMotion ? 1 : 0.965,
                     anchor: UnitPoint(x: PanelMetrics.anchorX, y: 0))
        .offset(y: arrived || reduceMotion ? 0 : -6)
        .opacity(arrived || reduceMotion ? 1 : 0)
        .onAppear {
            withAnimation(.timingCurve(0.2, 0.9, 0.25, 1, duration: 0.26)) { arrived = true }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("macq").font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if state.paused {
                Text("Paused")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Ink.warn)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Ink.warnGround))
                    .accessibilityLabel("Checking is paused")
            }
            Spacer()
            if let checked = shown.asOf, !state.isOpen || Date().timeIntervalSince1970 - checked > 20 {
                Text("Checked \(clockTime(checked))")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(Ink.dim)
            }
            Text(shown.summary).font(.system(size: 12).monospacedDigit()).foregroundColor(Ink.dim)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var clear: some View {
        VStack(spacing: 4) {
            Text("Queue is clear").font(.system(size: 15, weight: .semibold))
            Text("The next run starts right away.").font(.system(size: 12)).foregroundColor(Ink.dim)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
        .padding(.horizontal, 8)
    }

    private var queue: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Up next").accessibilityAddTraits(.isHeader)
                Spacer()
                if shown.waiting.contains(where: { $0.at != nil }) { Text("Starts about") }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(Ink.dim)
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 6)
            if shown.waiting.count > PanelMetrics.rowsShown {
                ScrollView { rows }
                    .frame(height: (CGFloat(PanelMetrics.rowsShown) + 0.5) * PanelMetrics.rowHeight)
            } else {
                rows
            }
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(shown.waiting) { row in
                QueueRow(row: row, state: state)
                    .transition(.asymmetric(
                        insertion: .opacity, removal: .scale(scale: 0.97).combined(with: .opacity)))
            }
        }
        .padding(.horizontal, 8)
    }

    private var outside: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionTitle("Outside the queue")
            ForEach(Array(shown.outside.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 12)).lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Ink.edge).frame(height: 1).padding(.bottom, 10)
            SectionTitle("Recent").padding(.horizontal, 16).padding(.bottom, 4)
            ForEach(shown.recent) { row in
                ResultRow(row: row)
                    .transition(.asymmetric(
                        insertion: .offset(y: -8).combined(with: .opacity), removal: .opacity))
            }
        }
        .padding(.top, 10)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Ink.edge).frame(height: 1)
            if state.showingSettings {
                settings
                Rectangle().fill(Ink.edge).frame(height: 1)
            } else if state.askingReplace {
                replaceTool
            } else {
                tool
            }
            HStack {
                Button(action: state.toggleLogin) {
                    Text(state.loginOn ? "✓ Open at login" : "Open at login")
                }
                .accessibilityAddTraits(state.loginOn ? .isSelected : [])
                Spacer()
                Button("Check now") { state.checkNow() }
                Button(state.showingSettings ? "Hide settings" : "Settings") {
                    state.showingSettings.toggle()
                }
                Button("Quit", action: state.quit)
            }
            .buttonStyle(QuietButton())
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .padding(.top, 8)
    }

    /// How often to check, pausing, and what ends a job should be announced. Chips, not switches,
    /// so every state is written out and nothing depends on a system control's look.
    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Check every").font(.system(size: 12))
                HStack(spacing: 6) {
                    ForEach([5.0, 10.0, 30.0], id: \.self) { seconds in
                        Button(state.pollSeconds == seconds ? "✓ \(Int(seconds))s" : "\(Int(seconds))s") {
                            state.setPollSeconds(seconds)
                        }
                        .buttonStyle(ChipButton())
                        .accessibilityAddTraits(state.pollSeconds == seconds ? .isSelected : [])
                    }
                    Spacer(minLength: 0)
                    Button(state.paused ? "▶ Resume" : "❚❚ Pause") {
                        state.setPaused(!state.paused)
                    }
                    .buttonStyle(ChipButton())
                    .accessibilityLabel(state.paused ? "Resume checking" : "Pause checking")
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Notify when a job").font(.system(size: 12))
                HStack(spacing: 6) {
                    Button(state.notifyFailures ? "✓ fails" : "fails") {
                        state.setNotifyFailures(!state.notifyFailures)
                    }
                    .buttonStyle(ChipButton())
                    .accessibilityAddTraits(state.notifyFailures ? .isSelected : [])
                    Button(state.notifyFinish ? "✓ finishes" : "finishes") {
                        state.setNotifyFinish(!state.notifyFinish)
                    }
                    .buttonStyle(ChipButton())
                    .accessibilityAddTraits(state.notifyFinish ? .isSelected : [])
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .transition(.opacity)
    }

    /// The command for shells and agents, and what to tell an agent about it.
    private var tool: some View {
        HStack {
            if state.toolInstalled {
                Text("✓ Command line tool").font(.system(size: 12)).foregroundColor(Ink.dim)
                    .padding(.horizontal, 10)
            } else {
                Button("Install command line tool") { state.installTool(false) }
            }
            Spacer()
            Button(state.copied ? "✓ Copied" : "Copy agent instructions",
                   action: state.copyInstructions)
        }
        .buttonStyle(QuietButton())
        .padding(.horizontal, 6)
        .padding(.top, 4)
    }

    private var replaceTool: some View {
        HStack(spacing: 8) {
            Text("Replace the macq in ~/.local/bin?").font(.system(size: 12))
            Spacer(minLength: 0)
            Button("Keep") { state.askingReplace = false }
                .buttonStyle(ChipButton())
                .keyboardShortcut(.defaultAction)
            Button("Replace") { state.installTool(true) }
                .buttonStyle(ChipButton(ground: Ink.danger, text: .white))
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.top, 6)
    }
}

private struct SectionTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundColor(Ink.dim)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct NoticeCard: View {
    let title: String
    let detail: String?
    let ground: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: detail == nil ? 12 : 15, weight: .semibold))
            if let detail {
                Text(detail).font(.system(size: 12)).foregroundColor(Ink.dim)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(ground))
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }
}

// MARK: - running job

private struct HeroCard: View {
    let hero: Hero

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(hero.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    Text(hero.sub).font(.system(size: 12)).foregroundColor(Ink.dim).lineLimit(1)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 0) {
                    Text(hero.big).font(.system(size: 26, weight: .semibold).monospacedDigit())
                    Text(hero.bigNote).font(.system(size: 11)).foregroundColor(Ink.dim)
                }
                .fixedSize()
            }
            ProgressTrack(fraction: hero.fraction, overdue: hero.overdue)
                .frame(height: 6)
                .padding(.top, 12)
            Text(hero.detail).font(.system(size: 11).monospacedDigit()).foregroundColor(Ink.dim)
                .padding(.top, 7)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
        .padding(.horizontal, 8)
        .help(hero.tooltip)
        .accessibilityElement(children: .combine)
    }
}

/// Fills toward the usual time; striped once past it; only a passing light when there is none.
private struct ProgressTrack: View {
    let fraction: Double?
    let overdue: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var swept = false

    var body: some View {
        GeometryReader { space in
            let width = space.size.width
            let filled = fraction.map { max(6, width * $0) } ?? width
            ZStack(alignment: .leading) {
                Capsule().fill(Ink.track)
                ZStack(alignment: .leading) {
                    if fraction != nil { Capsule().fill(Ink.accent) }
                    if overdue {
                        Stripes().fill(Color.white.opacity(0.32))
                    } else if !reduceMotion {
                        Capsule()
                            .fill(fraction == nil ? Ink.accent.opacity(0.7) : .white.opacity(0.38))
                            .frame(width: filled * 0.3)
                            .offset(x: swept ? filled * 1.4 : -filled * 0.4)
                    }
                }
                .frame(width: filled, alignment: .leading)
                .clipShape(Capsule())
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 2.2).delay(1).repeatForever(autoreverses: false)) {
                swept = true
            }
        }
        .accessibilityHidden(true)
    }
}

private struct Stripes: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for x in stride(from: -rect.height, to: rect.width, by: 12) {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            path.addLine(to: CGPoint(x: x + rect.height + 6, y: rect.minY))
            path.addLine(to: CGPoint(x: x + 6, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

// MARK: - rows

private struct QueueRow: View {
    let row: WaitRow
    @ObservedObject var state: PanelState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    private var asking: Bool { state.asking == row.id }

    var body: some View {
        Group {
            if asking { confirm } else { normal }
        }
        .frame(height: PanelMetrics.rowHeight)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(Ink.dim.opacity(hovered && !asking ? 0.12 : 0)))
        .contentShape(Rectangle())
        .onHover { over in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { hovered = over }
        }
    }

    private var normal: some View {
        HStack(spacing: 10) {
            Text("\(row.place)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(Ink.dim)
                .frame(width: 20, height: 20)
                .overlay(Circle().strokeBorder(Ink.track))
            VStack(alignment: .leading, spacing: 1) {
                Text(row.name).font(.system(size: 13, weight: .medium))
                Text(row.sub).font(.system(size: 11)).foregroundColor(Ink.dim)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            ZStack(alignment: .trailing) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(row.at ?? "").font(.system(size: 13).monospacedDigit())
                    Text(row.wait ?? "").font(.system(size: 11).monospacedDigit())
                        .foregroundColor(Ink.dim)
                }
                .opacity(hovered ? 0 : 1)
                actions
                    .opacity(hovered ? 1 : 0)
                    .offset(x: hovered || reduceMotion ? 0 : 6)
                    .allowsHitTesting(hovered)
            }
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .help(row.tooltip)
        .contextMenu {
            if row.canFront { Button("Run next") { state.moveToFront(row.id) } }
            Button("Cancel job…") { state.asking = row.id }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Run next") { if row.canFront { state.moveToFront(row.id) } }
        .accessibilityAction(named: "Cancel job") { state.asking = row.id }
    }

    private var actions: some View {
        HStack(spacing: 4) {
            if row.canFront {
                Button("Run next") { state.moveToFront(row.id) }
                    .buttonStyle(ChipButton())
            }
            Button { state.asking = row.id } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(ChipButton(horizontal: 9))
            .accessibilityLabel("Cancel \(row.name)")
        }
    }

    private var confirm: some View {
        HStack(spacing: 8) {
            Text("Cancel \(row.name)? It won't run.").font(.system(size: 12)).lineLimit(2)
            Spacer(minLength: 0)
            Button("Keep") { state.asking = nil }
                .buttonStyle(ChipButton())
                .keyboardShortcut(.defaultAction)  // Return keeps the job
            Button("Cancel job") {
                state.asking = nil
                state.cancel(row.id)
            }
            .buttonStyle(ChipButton(ground: Ink.danger, text: .white))
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .transition(.offset(y: 6).combined(with: .opacity))
    }
}

private struct ResultRow: View {
    let row: RecentRow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false

    private var colour: Color { row.mark == .failed ? Ink.fail : Ink.dim }

    var body: some View {
        HStack(spacing: 10) {
            MarkShape(mark: row.mark)
                .trim(from: 0, to: drawn || reduceMotion ? 1 : 0)
                .stroke(colour, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                .frame(width: 14, height: 14)
                .frame(width: 20)
                .accessibilityLabel(row.mark == .passed ? "Passed"
                                    : row.mark == .failed ? "Failed" : "Ended")
            Text(row.name == row.project ? row.name : "\(row.name) · \(row.project)")
                .font(.system(size: 12)).lineLimit(1)
            Spacer(minLength: 0)
            Text(row.meta).font(.system(size: 11).monospacedDigit()).foregroundColor(colour)
                .fixedSize()
        }
        .frame(height: 30)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 7)
            .fill(row.mark == .failed ? Ink.failGround : .clear))
        .padding(.horizontal, 8)
        .help(row.tooltip)
        .accessibilityElement(children: .combine)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.38).delay(0.08)) { drawn = true }
        }
    }
}

private struct MarkShape: Shape {
    let mark: RecentRow.Mark
    func path(in rect: CGRect) -> Path {
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x / 14 * rect.width, y: rect.minY + y / 14 * rect.height)
        }
        var path = Path()
        switch mark {
        case .passed: path.addLines([at(2.5, 7.5), at(5.5, 10.5), at(11.5, 3.5)])
        case .failed:
            path.addLines([at(3.5, 3.5), at(10.5, 10.5)])
            path.addLines([at(10.5, 3.5), at(3.5, 10.5)])
        case .other: path.addLines([at(3, 7), at(11, 7)])
        }
        return path
    }
}

// MARK: - buttons

private struct ChipButton: ButtonStyle {
    var ground = Ink.button
    var text = Ink.text
    var horizontal: CGFloat = 10
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(text)
            .padding(.horizontal, horizontal)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(ground))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

private struct QuietButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12))
            .foregroundColor(Ink.dim)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

// MARK: - menu bar glyph

/// The queue in miniature: the top bar fills with the running job, the two lines below are waiting
/// jobs. A template, so it follows light and dark menu bars; a failure is a shape, not a colour.
func statusImage(_ icon: Icon, progress: Double, waiting: Int, running: Bool) -> NSImage? {
    if icon == .error {
        let symbol = NSImage(systemSymbolName: "exclamationmark.triangle",
                             accessibilityDescription: "macq, cannot read the queue")
        symbol?.isTemplate = true
        return symbol
    }
    let image = NSImage(size: NSSize(width: 17, height: 14), flipped: true) { frame in
        func bar(_ rect: NSRect, _ radius: CGFloat, _ alpha: CGFloat) {
            NSColor.black.withAlphaComponent(alpha).setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
        let resting = icon == .idle && !running && waiting == 0
        bar(NSRect(x: 0, y: 0, width: 17, height: 6), 2, resting ? 0.55 : 0.28)
        if running { bar(NSRect(x: 0, y: 0, width: max(4, 17 * progress), height: 6), 2, 1) }
        for (line, y) in [8.0, 12.0].enumerated() {
            bar(NSRect(x: 0, y: y, width: 17, height: 2), 1,
                waiting > line ? 1 : resting ? 0.55 : 0.28)
        }
        if icon == .failed {
            let dot = NSRect(x: frame.maxX - 7, y: 0, width: 7, height: 7)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
        return true
    }
    image.isTemplate = true
    image.accessibilityDescription = icon == .failed ? "macq, a job failed" : "macq"
    return image
}
