import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            TopBar()
            if model.learnMode { LearnBanner() }
            if let err = model.audioError { ErrorBanner(text: err) }
            if model.micDenied { ErrorBanner(text: "沒有麥克風權限，輸入會是靜音。請到「系統設定 > 隱私權與安全性 > 麥克風」允許 Looper，然後重新開啟。") }
            HStack(spacing: 8) {
                ForEach(0..<LoopEngine.trackCount, id: \.self) { i in
                    TrackStrip(index: i)
                }
            }
            .padding(10)
            BottomBar()
        }
        .background(Theme.bg)
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $model.showSettings) { SettingsView().environment(model) }
        .sheet(isPresented: $model.showMappings) { MappingsView().environment(model) }
    }
}

struct TopBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.settings
        HStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(model.bpmText).font(Theme.mono(30, .semibold))
                    .foregroundStyle(model.countingIn && model.blink ? Theme.rec : Theme.text)
                Text(model.countingIn ? "COUNT-IN" : "BPM").font(Theme.label(10))
                    .foregroundStyle(model.countingIn ? Theme.rec : Theme.dim)
            }
            .frame(width: 150, alignment: .leading)

            CycleView()
                .frame(minWidth: 100, maxWidth: 420)
                .layoutPriority(-1)

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                Chip(title: "SYNC", value: s.sync ? "ON" : "OFF", on: s.sync) { model.settings.sync.toggle() }
                Chip(title: "QUANT", value: s.grid == .cycle ? "CYCLE" : "BEAT", on: s.sync) {
                    model.settings.grid = s.grid == .cycle ? .beat : .cycle
                }
                Chip(title: "REC →", value: s.recAction == .recToDub ? "DUB" : "PLAY", color: Theme.dub) {
                    model.settings.recAction = s.recAction == .recToDub ? .recToPlay : .recToDub
                }
                Chip(title: "TEMPO", value: s.tempoMode == .free ? "FREE" : "FIXED", on: s.tempoMode == .fixed) {
                    model.settings.tempoMode = s.tempoMode == .free ? .fixed : .free
                }
                .disabled(model.cycleLength > 0)
                Chip(title: "CLICK", value: s.clickMode == .off ? "OFF" : (s.clickMode == .on ? "ON" : "COUNT-IN"),
                     on: s.clickMode != .off) {
                    model.settings.clickMode = ClickMode(rawValue: (s.clickMode.rawValue + 1) % 3) ?? .off
                }
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 2) {
                Text(model.route?.deviceName ?? "no audio device")
                    .font(Theme.label(11, .semibold)).foregroundStyle(Theme.text)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 190, alignment: .trailing)
                HStack(spacing: 0) {
                    Text(String(format: "%.1fk · %d · RTL %.1fms · ", model.sampleRate / 1000,
                                model.route?.bufferFrames ?? 0, model.roundTripMs))
                        .foregroundStyle(Theme.dim)
                    Text(String(format: "CPU %.0f%%", model.cpu * 100))
                        .foregroundStyle(model.cpu > 0.7 ? Theme.rec : Theme.dim)
                }
                .font(Theme.mono(10))
                .lineLimit(1)
                .fixedSize()
            }

            HStack(spacing: 6) {
                Button { model.toggleLearn() } label: {
                    Text("LEARN").font(Theme.label(11, .bold))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(model.learnMode ? Theme.accent : Theme.raised))
                        .foregroundStyle(model.learnMode ? Color.black : Theme.text)
                }
                .buttonStyle(.plain).focusable(false)
                .fixedSize()
                IconButton(symbol: "slider.horizontal.3", help: "Mappings") { model.showMappings = true }
                IconButton(symbol: "square.and.arrow.down", help: "Export loops as WAV") { model.exportLoops() }
                IconButton(symbol: "gearshape", help: "Settings") { model.showSettings = true }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 64)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 30, height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.raised))
        }
        .buttonStyle(.plain).focusable(false).help(help)
    }
}

struct CycleView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let beats = max(1, model.beatsPerCycle)
        let bpb = max(1, model.settings.beatsPerBar)
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(0..<beats, id: \.self) { b in
                    let lit = model.beatIndex == b && (model.transportActive || model.countingIn)
                    RoundedRectangle(cornerRadius: 3)
                        .fill(lit ? (b % bpb == 0 ? Theme.rec : Theme.text) : Theme.raised)
                        .frame(height: 12)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.raised)
                    if model.cycleLength > 0 {
                        Capsule().fill(Theme.accent)
                            .frame(width: geo.size.width * CGFloat(model.cyclePosition) / CGFloat(model.cycleLength))
                    }
                }
            }
            .frame(height: 4)
        }
    }
}

struct LearnBanner: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "dot.radiowaves.left.and.right")
            if let t = model.learnTarget {
                Text("等待輸入：\(t.action.description)\(t.gesture == .hold ? "（長按）" : "")。請按鍵盤按鍵、踩 MIDI 踏板或轉動 CC。Esc 取消")
            } else {
                Text("LEARN 模式：點選要對應的按鈕或推桿，再按鍵盤或送出 MIDI。右鍵可指定長按（hold）。Esc 或再按 LEARN 離開")
            }
            Spacer()
            if !model.lastMIDI.isEmpty {
                Text("MIDI: \(model.lastMIDI)").font(Theme.mono(11)).foregroundStyle(.black.opacity(0.7))
            }
        }
        .font(Theme.label(12, .medium))
        .foregroundStyle(.black)
        .padding(.horizontal, 16).padding(.vertical, 7)
        .background(Theme.accent)
    }
}

struct ErrorBanner: View {
    let text: String
    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(text)
            Spacer()
        }
        .font(Theme.label(12, .medium))
        .foregroundStyle(.black)
        .padding(.horizontal, 16).padding(.vertical, 7)
        .background(Theme.dub)
    }
}

struct TrackStrip: View {
    @Environment(AppModel.self) private var model
    let index: Int

    var body: some View {
        let t = model.tracks[index]
        let ts = model.settings.tracks[index]
        let color = t.color(blink: model.blink)
        let isSel = model.selected == index
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(index + 1)").font(Theme.label(22, .heavy))
                    .foregroundStyle(isSel ? Theme.accent : Theme.text)
                Spacer()
                Text(t.stateText).font(Theme.label(10, .bold)).foregroundStyle(color).lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture { model.select(index) }

            LoopRing(track: t, wave: model.waveforms[index], color: color,
                     cycleLength: model.cycleLength, sampleRate: model.sampleRate)
                .aspectRatio(1, contentMode: .fit)
                .contentShape(Rectangle())
                .onTapGesture { model.select(index) }

            PressPad(action: ControlAction(kind: .primary, track: index),
                     hold: ControlAction(kind: .undoRedo, track: index),
                     fill: t.phase == .empty ? Theme.raised : color.opacity(0.22)) {
                Text(t.primaryLabel(recAction: model.settings.recAction))
                    .font(Theme.label(17, .heavy))
                    .foregroundStyle(t.phase == .empty ? Theme.rec : color)
            }
            .frame(height: 54)

            HStack(spacing: 6) {
                PressPad(action: ControlAction(kind: .stop, track: index),
                         hold: ControlAction(kind: .clear, track: index)) {
                    Image(systemName: "stop.fill").font(.system(size: 13))
                }
                PressPad(action: ControlAction(kind: .mute, track: index),
                         fill: t.muted ? Theme.dub.opacity(0.3) : Theme.raised) {
                    Text("M").font(Theme.label(13, .heavy)).foregroundStyle(t.muted ? Theme.dub : Theme.text)
                }
            }
            .frame(height: 32)

            HStack(spacing: 6) {
                PressPad(action: ControlAction(kind: .undoRedo, track: index)) {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 10, weight: .bold))
                        Text(t.redo > 0 && t.undo == 0 ? "REDO" : "UNDO").font(Theme.label(10, .bold))
                    }
                    .foregroundStyle(t.undo + t.redo > 0 ? Theme.text : Theme.faint)
                }
                PressPad(action: ControlAction(kind: .clear, track: index), showHint: false, pressFires: false) {
                    Text("CLR").font(Theme.label(10, .bold)).foregroundStyle(Theme.dim)
                }
            }
            .frame(height: 26)

            HStack(spacing: 8) {
                VerticalFader(gain: ts.volume, level: t.level,
                              learnAction: ControlAction(kind: .volume, track: index)) { g in
                    model.settings.tracks[index].volume = g
                }
                .frame(width: 22)
                VStack(alignment: .leading, spacing: 6) {
                    Text(Fader.db(ts.volume)).font(Theme.mono(10)).foregroundStyle(Theme.dim)
                    Spacer(minLength: 0)
                    Text("PAN").font(Theme.label(9)).foregroundStyle(Theme.faint)
                    Slider(value: Binding(get: { Double(ts.pan) },
                                          set: { model.settings.tracks[index].pan = Float($0) }), in: -1...1)
                        .controlSize(.mini)
                        .onTapGesture(count: 2) { model.settings.tracks[index].pan = 0 }
                    InputMenu(index: index)
                    Button {
                        model.settings.tracks[index].monitor = ts.monitor == .off ? .on : .off
                    } label: {
                        Text("MON").font(Theme.label(9, .bold))
                            .frame(maxWidth: .infinity).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 4)
                                .fill(ts.monitor != .off ? Theme.accent.opacity(0.25) : Theme.raised))
                            .foregroundStyle(ts.monitor != .off ? Theme.accent : Theme.dim)
                    }
                    .buttonStyle(.plain).focusable(false)
                    .help("軟體監聽此軌的輸入（錄音介面有直接監聽時可關閉）")
                }
            }
            .frame(minHeight: 120, maxHeight: .infinity)
        }
        .padding(10)
        .frame(minWidth: 120, maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isSel ? Theme.accent.opacity(0.7) : Theme.line, lineWidth: isSel ? 1.5 : 1)
        }
    }
}

struct InputMenu: View {
    @Environment(AppModel.self) private var model
    let index: Int
    var body: some View {
        let ts = model.settings.tracks[index]
        Menu {
            ForEach(model.inputOptions) { o in
                Button(o.label) {
                    model.settings.tracks[index].inputL = o.l
                    model.settings.tracks[index].inputR = o.r
                }
            }
        } label: {
            Text(model.inputLabel(for: ts)).font(Theme.mono(9))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .focusable(false)
    }
}

struct BottomBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.settings
        HStack(spacing: 16) {
            PressPad(action: ControlAction(kind: .allStartStop),
                     fill: model.transportActive ? Theme.play.opacity(0.2) : Theme.raised) {
                HStack(spacing: 8) {
                    Image(systemName: model.transportActive ? "stop.fill" : "play.fill")
                    Text("ALL START / STOP").font(Theme.label(12, .heavy))
                }
                .foregroundStyle(model.transportActive ? Theme.play : Theme.text)
            }
            .frame(width: 210, height: 44)

            PressPad(action: ControlAction(kind: .undoRedo)) {
                Text("UNDO (SEL)").font(Theme.label(11, .bold))
            }
            .frame(width: 100, height: 44)

            PressPad(action: ControlAction(kind: .clearAll), showHint: false, pressFires: false) {
                Text("CLEAR ALL (hold)").font(Theme.label(11, .bold)).foregroundStyle(Theme.rec.opacity(0.8))
            }
            .frame(width: 100, height: 44)

            Spacer()

            if let toast = model.toast {
                Text(toast).font(Theme.label(12, .medium)).foregroundStyle(Theme.accent).lineLimit(1)
            }

            Spacer()

            InputMeters()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("MON").font(Theme.label(9, .bold)).foregroundStyle(s.monitorEnabled ? Theme.accent : Theme.dim)
                        .onTapGesture { model.settings.monitorEnabled.toggle() }
                    Slider(value: Binding(get: { Double(Fader.position(s.monitorLevel)) },
                                          set: { model.settings.monitorLevel = Fader.gain(Float($0)) }), in: 0...1)
                        .controlSize(.mini)
                }
                HStack {
                    Text("OUT").font(Theme.label(9, .bold)).foregroundStyle(Theme.dim)
                    Slider(value: Binding(get: { Double(Fader.position(s.masterVolume)) },
                                          set: { model.settings.masterVolume = Fader.gain(Float($0)) }), in: 0...1)
                        .controlSize(.mini)
                }
            }
            .frame(width: 180)

            VStack(spacing: 4) {
                MiniMeter(level: model.outLevelL)
                MiniMeter(level: model.outLevelR)
            }
            .frame(width: 90)
        }
        .padding(.horizontal, 16)
        .frame(height: 68)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }
}

struct InputMeters: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let count = min(model.route?.inputLabels.count ?? 0, 8)
        HStack(spacing: 3) {
            ForEach(0..<count, id: \.self) { c in
                VStack(spacing: 2) {
                    GeometryReader { geo in
                        ZStack(alignment: .bottom) {
                            Capsule().fill(Theme.bg)
                            Capsule().fill(model.inputLevels[c] > 0.89 ? Theme.rec : Theme.play)
                                .frame(height: geo.size.height * Fader.meter(model.inputLevels[c]))
                        }
                    }
                    .frame(width: 5)
                    Text("\(c + 1)").font(Theme.mono(8)).foregroundStyle(Theme.faint)
                }
            }
        }
        .frame(height: 40)
        .help("輸入電平")
    }
}
