import SwiftUI

enum Theme {
    static let bg = Color(red: 0.047, green: 0.051, blue: 0.063)
    static let panel = Color(red: 0.082, green: 0.090, blue: 0.106)
    static let raised = Color(red: 0.125, green: 0.133, blue: 0.157)
    static let line = Color.white.opacity(0.07)
    static let text = Color(red: 0.91, green: 0.915, blue: 0.93)
    static let dim = Color(red: 0.50, green: 0.52, blue: 0.56)
    static let faint = Color(red: 0.30, green: 0.32, blue: 0.36)
    static let rec = Color(red: 1.00, green: 0.25, blue: 0.27)
    static let dub = Color(red: 1.00, green: 0.63, blue: 0.10)
    static let play = Color(red: 0.16, green: 0.84, blue: 0.50)
    static let idle = Color(red: 0.38, green: 0.40, blue: 0.45)
    static let accent = Color(red: 0.36, green: 0.62, blue: 1.00)

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func label(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

extension TrackUI {
    func color(blink: Bool) -> Color {
        switch phase {
        case .empty: return Theme.idle
        case .waitRec: return blink ? Theme.rec : Theme.rec.opacity(0.25)
        case .recording: return Theme.rec
        case .playing:
            if stopping { return blink ? Theme.play : Theme.play.opacity(0.3) }
            if dubbing { return Theme.dub }
            return muted ? Theme.play.opacity(0.35) : Theme.play
        case .stopped: return Theme.idle
        case .waitPlay: return blink ? Theme.play : Theme.play.opacity(0.25)
        }
    }

    var stateText: String {
        switch phase {
        case .empty: return "EMPTY"
        case .waitRec: return "REC WAIT"
        case .recording: return dubbing ? "REC → DUB" : "REC"
        case .playing:
            if stopping { return "STOPPING" }
            if dubbing { return "DUB" }
            return muted ? "MUTED" : "PLAY"
        case .stopped: return "STOP"
        case .waitPlay: return "PLAY WAIT"
        }
    }

    func primaryLabel(recAction: RecAction) -> String {
        switch phase {
        case .empty: return "REC"
        case .waitRec, .waitPlay: return "CANCEL"
        case .recording: return recAction == .recToDub ? "DUB" : "PLAY"
        case .playing: return stopping ? "RESUME" : (dubbing ? "PLAY" : "DUB")
        case .stopped: return "PLAY"
        }
    }
}

/// Fires on mouse-down (not mouse-up) so clicks are as tight as key presses.
struct PressPad<Content: View>: View {
    @Environment(AppModel.self) private var model
    let action: ControlAction
    var hold: ControlAction? = nil
    var fill: Color = Theme.raised
    var corner: CGFloat = 8
    var showHint = true
    /// false = only the hold action fires (destructive controls such as CLEAR)
    var pressFires = true
    @ViewBuilder var content: () -> Content
    @State private var pressed = false

    var body: some View {
        let isTarget = model.learnTarget?.action == action
        let hint = showHint ? model.hint(action) : ""
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: corner).fill(fill))
            .overlay {
                RoundedRectangle(cornerRadius: corner)
                    .strokeBorder(isTarget ? Theme.accent : (model.learnMode ? Theme.accent.opacity(0.45) : Theme.line),
                                  style: StrokeStyle(lineWidth: isTarget ? 2.5 : 1, dash: model.learnMode && !isTarget ? [4, 3] : []))
            }
            .overlay(alignment: .bottomTrailing) {
                if !hint.isEmpty {
                    Text(hint)
                        .font(Theme.mono(9, .regular))
                        .foregroundStyle(Theme.text.opacity(0.55))
                        .padding(.horizontal, 5).padding(.vertical, 3)
                }
            }
            .scaleEffect(pressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.06), value: pressed)
            .contentShape(RoundedRectangle(cornerRadius: corner))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !pressed { pressed = true; model.padDown(action, hold: pressFires ? hold : action, pressFires: pressFires) }
                    }
                    .onEnded { _ in
                        pressed = false
                        model.padUp()
                    }
            )
            .contextMenu {
                Button("Learn \(action.description)") { model.beginLearn(action, .press) }
                Button("Learn hold (長按) for \(action.description)") { model.beginLearn(action, .hold) }
                Divider()
                Button("Remove mappings") { model.removeBindings(for: action) }
            }
    }
}

struct LoopRing: View {
    let track: TrackUI
    let wave: [Float]
    let color: Color
    let cycleLength: Int
    let sampleRate: Double

    var body: some View {
        Canvas { ctx, size in
            let side = min(size.width, size.height)
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let R = side / 2 - 4
            // base ring
            var base = Path()
            base.addArc(center: c, radius: R, startAngle: .degrees(0), endAngle: .degrees(360), clockwise: false)
            ctx.stroke(base, with: .color(Theme.line), lineWidth: 5)

            // waveform
            if !wave.isEmpty && track.length > 0 {
                let mid = R * 0.68, span = R * 0.22
                var p = Path()
                let n = wave.count
                for i in 0..<n {
                    let a = -Double.pi / 2 + 2 * Double.pi * Double(i) / Double(n)
                    let h = max(0.6, CGFloat(wave[i]) * span)
                    let ca = CGFloat(cos(a)), sa = CGFloat(sin(a))
                    p.move(to: CGPoint(x: c.x + ca * (mid - h), y: c.y + sa * (mid - h)))
                    p.addLine(to: CGPoint(x: c.x + ca * (mid + h), y: c.y + sa * (mid + h)))
                }
                ctx.stroke(p, with: .color(color.opacity(track.muted ? 0.3 : 0.75)), lineWidth: max(1, side / 110))
            }

            // progress arc
            var frac: Double = 0
            switch track.phase {
            case .playing:
                frac = track.length > 0 ? Double(track.position) / Double(track.length) : 0
            case .recording:
                frac = cycleLength > 0 ? Double(track.position % cycleLength) / Double(cycleLength)
                    : (Double(track.position) / sampleRate).truncatingRemainder(dividingBy: 1)
            case .waitRec, .waitPlay:
                frac = cycleLength > 0 ? 1 - Double(track.waitFrames % max(1, cycleLength)) / Double(cycleLength) : 0
            default: frac = 0
            }
            if frac > 0 {
                var arc = Path()
                arc.addArc(center: c, radius: R, startAngle: .degrees(-90),
                           endAngle: .degrees(-90 + 360 * frac), clockwise: false)
                ctx.stroke(arc, with: .color(color), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                if track.phase == .playing {
                    let a = -Double.pi / 2 + 2 * Double.pi * frac
                    var head = Path()
                    head.move(to: CGPoint(x: c.x + CGFloat(cos(a)) * R * 0.42, y: c.y + CGFloat(sin(a)) * R * 0.42))
                    head.addLine(to: CGPoint(x: c.x + CGFloat(cos(a)) * R, y: c.y + CGFloat(sin(a)) * R))
                    ctx.stroke(head, with: .color(Theme.text.opacity(0.55)), lineWidth: 1)
                }
            }
        }
        .overlay {
            VStack(spacing: 2) {
                Text(centerTop).font(Theme.label(15, .bold)).foregroundStyle(color)
                Text(centerBottom).font(Theme.mono(10)).foregroundStyle(Theme.dim)
            }
        }
    }

    private var centerTop: String {
        switch track.phase {
        case .empty: return "—"
        case .waitRec, .waitPlay: return "WAIT"
        case .recording: return "REC"
        default:
            if cycleLength > 0 && track.length % cycleLength == 0 { return "×\(track.length / cycleLength)" }
            return String(format: "%.2fs", Double(track.length) / sampleRate)
        }
    }

    private var centerBottom: String {
        switch track.phase {
        case .empty: return ""
        case .recording: return String(format: "%.1fs", Double(track.position) / sampleRate)
        case .waitRec, .waitPlay: return String(format: "%.2fs", Double(track.waitFrames) / sampleRate)
        default: return String(format: "%.2fs", Double(track.length) / sampleRate)
        }
    }
}

/// Vertical fader with a built-in peak meter. Double-click resets to unity gain.
struct VerticalFader: View {
    @Environment(AppModel.self) private var model
    let gain: Float
    let level: Float
    let learnAction: ControlAction
    let onChange: (Float) -> Void

    var body: some View {
        let isTarget = model.learnTarget?.action == learnAction
        GeometryReader { geo in
            let h = geo.size.height
            let pos = CGFloat(Fader.position(gain))
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 4).fill(Theme.bg)
                RoundedRectangle(cornerRadius: 3)
                    .fill(LinearGradient(colors: [Theme.play, Theme.play, Theme.dub, Theme.rec],
                                         startPoint: .bottom, endPoint: .top))
                    .frame(height: h * Fader.meter(level))
                    .opacity(0.8)
                    .padding(.horizontal, 3)
                Rectangle().fill(Theme.text).frame(height: 2)
                    .offset(y: -(h - 2) * pos)
                    .shadow(color: .black, radius: 2)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(isTarget ? Theme.accent : (model.learnMode ? Theme.accent.opacity(0.45) : Theme.line),
                                  lineWidth: isTarget ? 2 : 1)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                if model.learnMode { model.beginLearn(learnAction, .press); return }
                let p = Float(max(0, min(1, 1 - g.location.y / h)))
                onChange(Fader.gain(p))
            })
            .onTapGesture(count: 2) { onChange(1) }
            .contextMenu {
                Button("Learn MIDI CC") { model.beginLearn(learnAction, .press) }
                Button("Remove mappings") { model.removeBindings(for: learnAction) }
                Button("Reset to 0 dB") { onChange(1) }
            }
        }
    }
}

struct MiniMeter: View {
    let level: Float
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.bg)
                Capsule()
                    .fill(level > 0.89 ? Theme.rec : (level > 0.5 ? Theme.dub : Theme.play))
                    .frame(width: geo.size.width * Fader.meter(level))
            }
        }
        .frame(height: 5)
    }
}

struct Chip: View {
    let title: String
    let value: String
    var on: Bool = true
    var color: Color = Theme.accent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(Theme.label(10)).foregroundStyle(Theme.dim)
                Text(value).font(Theme.label(11, .bold)).foregroundStyle(on ? color : Theme.dim)
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.raised))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(on ? color.opacity(0.35) : Theme.line))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}
