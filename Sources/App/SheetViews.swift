import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack {
                Text("Settings").font(Theme.label(16, .bold))
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Form {
                Section("Audio") {
                    Picker("Input device", selection: Binding(
                        get: { model.settings.inputUID ?? "" },
                        set: { model.selectDevices(input: $0, output: model.settings.outputUID) })) {
                        Text("System default").tag("")
                        ForEach(model.devices.filter { $0.inputChannels > 0 }) { d in
                            Text("\(d.name) (\(d.inputChannels) in)").tag(d.uid)
                        }
                    }
                    Picker("Output device", selection: Binding(
                        get: { model.settings.outputUID ?? "" },
                        set: { model.selectDevices(input: model.settings.inputUID, output: $0) })) {
                        Text("System default").tag("")
                        ForEach(model.devices.filter { $0.outputChannels > 0 }) { d in
                            Text("\(d.name) (\(d.outputChannels) out)").tag(d.uid)
                        }
                    }
                    Picker("Buffer size", selection: $model.settings.bufferFrames) {
                        ForEach([32, 64, 128, 256, 512, 1024], id: \.self) { Text("\($0) frames").tag($0) }
                    }
                    LabeledContent("Sample rate", value: String(format: "%.0f Hz（在「音訊 MIDI 設定」調整）", model.sampleRate))
                    LabeledContent("Round-trip latency", value: String(format: "%.2f ms（含校正）", model.roundTripMs))
                    HStack {
                        Text("Latency calibration")
                        Slider(value: $model.settings.latencyOffsetMs, in: -20...40, step: 0.1)
                        Text(String(format: "%+.1f ms", model.settings.latencyOffsetMs)).font(Theme.mono(11)).frame(width: 64)
                    }
                    Text("疊錄若比原本的拍點晚，請調大校正值；若偏早則調小。裝置回報的延遲已自動扣除。")
                        .font(.caption).foregroundStyle(Theme.dim)
                    Button("Restart audio") { model.startAudio() }
                }

                Section("Outputs") {
                    Picker("Main out", selection: $model.settings.mainOut) {
                        ForEach(model.outputPairs) { Text($0.label).tag($0.l) }
                    }
                    Picker("Click out", selection: $model.settings.clickOut) {
                        Text("Main mix").tag(-1)
                        ForEach(model.outputPairs) { Text($0.label).tag($0.l) }
                    }
                    Text("可以把 click 送到另一組輸出（例如耳機），觀眾聽不到。")
                        .font(.caption).foregroundStyle(Theme.dim)
                }

                Section("Looping") {
                    Toggle("Loop sync（第一軌決定循環長度，其他軌對齊並取整數倍）", isOn: $model.settings.sync)
                    Picker("Quantize start", selection: $model.settings.grid) {
                        Text("Cycle").tag(QuantizeGrid.cycle)
                        Text("Beat").tag(QuantizeGrid.beat)
                    }
                    Picker("After REC", selection: $model.settings.recAction) {
                        Text("REC → DUB").tag(RecAction.recToDub)
                        Text("REC → PLAY").tag(RecAction.recToPlay)
                    }
                    Picker("Dub mode", selection: $model.settings.dubMode) {
                        Text("Overdub").tag(DubMode.overdub)
                        Text("Replace").tag(DubMode.replace)
                    }
                    Picker("Stop mode", selection: $model.settings.stopMode) {
                        Text("Immediate").tag(StopMode.immediate)
                        Text("Loop end").tag(StopMode.loopEnd)
                        Text("Fade out").tag(StopMode.fadeOut)
                    }
                    if model.settings.stopMode == .fadeOut {
                        Stepper("Fade time \(model.settings.fadeOutMs) ms", value: $model.settings.fadeOutMs, in: 200...10000, step: 100)
                    }
                    Stepper("Late-press tolerance \(model.settings.lateToleranceMs) ms", value: $model.settings.lateToleranceMs, in: 0...300, step: 10)
                    Text("在小節線後這段時間內才按下，仍會從小節線開始錄（從輸入緩衝回補）或在小節線結束。")
                        .font(.caption).foregroundStyle(Theme.dim)
                    Picker("Max loop length", selection: $model.settings.maxLoopSeconds) {
                        ForEach([60, 120, 240, 480], id: \.self) { Text("\($0) s / track").tag($0) }
                    }
                    Text("變更最長長度會在下次重新建立 engine（換取樣率或重開 app）時生效。")
                        .font(.caption).foregroundStyle(Theme.dim)
                }

                Section("Tempo & click") {
                    Picker("Tempo", selection: $model.settings.tempoMode) {
                        Text("Free（第一個 loop 決定）").tag(TempoMode.free)
                        Text("Fixed BPM").tag(TempoMode.fixed)
                    }
                    .disabled(model.cycleLength > 0)
                    if model.settings.tempoMode == .fixed {
                        HStack {
                            Text("BPM")
                            TextField("BPM", value: $model.settings.bpm, format: .number.precision(.fractionLength(1)))
                                .frame(width: 80)
                            Stepper("", value: $model.settings.bpm, in: 30...300, step: 1).labelsHidden()
                        }
                        .disabled(model.cycleLength > 0)
                        Toggle("Count-in（一小節）", isOn: $model.settings.countIn)
                    }
                    Stepper("Beats per bar: \(model.settings.beatsPerBar)", value: $model.settings.beatsPerBar, in: 1...16)
                    Stepper("Bars per cycle: \(model.settings.barsPerCycle)", value: $model.settings.barsPerCycle, in: 1...16)
                    Picker("Click", selection: $model.settings.clickMode) {
                        Text("Off").tag(ClickMode.off)
                        Text("Count-in only").tag(ClickMode.countInOnly)
                        Text("On").tag(ClickMode.on)
                    }
                    HStack {
                        Text("Click level")
                        Slider(value: $model.settings.clickLevel, in: 0...1)
                    }
                }

                Section("Controls") {
                    HStack {
                        Text("Hold time（長按判定）")
                        Slider(value: $model.settings.holdSeconds, in: 0.3...2.0, step: 0.05)
                        Text(String(format: "%.2f s", model.settings.holdSeconds)).font(Theme.mono(11)).frame(width: 56)
                    }
                    LabeledContent("MIDI inputs", value: model.midiSources.isEmpty ? "none" : model.midiSources.joined(separator: ", "))
                    if !model.lastMIDI.isEmpty { LabeledContent("Last MIDI", value: model.lastMIDI) }
                    Button("Edit mappings…") { dismiss(); DispatchQueue.main.async { model.showMappings = true } }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 620, height: 720)
    }
}

struct MappingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    var body: some View {
        let list = model.settings.bindings
            .filter { filter.isEmpty || $0.action.description.localizedCaseInsensitiveContains(filter)
                || $0.trigger.description.localizedCaseInsensitiveContains(filter) }
            .sorted { ($0.action.track, $0.action.kind.label, $0.gesture.rawValue) < ($1.action.track, $1.action.kind.label, $1.gesture.rawValue) }
        VStack(spacing: 0) {
            HStack {
                Text("Mappings").font(Theme.label(16, .bold))
                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(width: 180)
                Spacer()
                Button("Reset to defaults") { model.resetBindings() }
                Button("Remove all MIDI") { model.settings.bindings.removeAll { $0.trigger.isMIDI } }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Text("新增對應：關閉此視窗，按上方 LEARN，點選控制項後按鍵盤或踩踏板。右鍵控制項可指定「長按」。CC 的 Toggle 適用每踩一次就切換數值的鎖定式踏板。")
                .font(.caption).foregroundStyle(Theme.dim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.bottom, 8)
            Table(list) {
                TableColumn("Action") { b in Text(b.action.description) }
                TableColumn("Gesture") { b in Text(b.gesture == .hold ? "hold" : "press").foregroundStyle(b.gesture == .hold ? Theme.dub : Theme.text) }
                    .width(70)
                TableColumn("Input") { b in Text(b.trigger.description).font(Theme.mono(11)) }
                TableColumn("CC toggle") { b in
                    if b.trigger.isCC && !b.action.kind.isContinuous {
                        Toggle("", isOn: Binding(
                            get: { b.ccToggle },
                            set: { v in
                                if let i = model.settings.bindings.firstIndex(where: { $0.id == b.id }) {
                                    model.settings.bindings[i].ccToggle = v
                                }
                            })).labelsHidden()
                    }
                }
                .width(80)
                TableColumn("") { b in
                    Button { model.settings.bindings.removeAll { $0.id == b.id } } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
                .width(36)
            }
        }
        .frame(width: 760, height: 620)
    }
}
