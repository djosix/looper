import SwiftUI
import AppKit
import AVFoundation
import CoreAudio
import Observation

struct TrackUI: Equatable {
    var phase: TrackPhase = .empty
    var dubbing = false
    var muted = false
    var stopping = false
    var length = 0
    var position = 0
    var waitFrames = 0
    var undo = 0
    var redo = 0
    var level: Float = 0
}

struct ChannelOption: Hashable, Identifiable {
    var l: Int
    var r: Int        // -1 = mono
    var label: String
    var id: String { "\(l):\(r)" }
}

enum Fader {
    static let maxGain: Float = 1.4125   // +3 dB
    static func gain(_ pos: Float) -> Float { pos * pos * maxGain }
    static func position(_ gain: Float) -> Float { sqrt(max(0, gain) / maxGain) }
    static func db(_ gain: Float) -> String {
        gain <= 0.0001 ? "-∞" : String(format: "%+.1f", 20 * log10(gain))
    }
    /// -60 dB ... +6 dB mapped to 0 ... 1 for meters.
    static func meter(_ peak: Float) -> CGFloat {
        guard peak > 0.000_01 else { return 0 }
        return CGFloat(max(0, min(1, (20 * log10(peak) + 60) / 66)))
    }
}

@MainActor
@Observable
final class AppModel {
    @ObservationIgnored let params = EngineParams(trackCount: LoopEngine.trackCount)
    @ObservationIgnored let status = EngineStatus(trackCount: LoopEngine.trackCount)
    @ObservationIgnored let queue = CommandQueue()
    @ObservationIgnored let audio = AudioIO()
    @ObservationIgnored private(set) var engine: LoopEngine?
    @ObservationIgnored let router: ControlRouter
    @ObservationIgnored private var midi: MIDIInput?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var restartWork: DispatchWorkItem?
    @ObservationIgnored private var mouseHold: DispatchWorkItem?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var lastVersions = [Int](repeating: -1, count: LoopEngine.trackCount)
    @ObservationIgnored private var lastWaveTime = [Double](repeating: 0, count: LoopEngine.trackCount)
    @ObservationIgnored private var toastWork: DispatchWorkItem?
    @ObservationIgnored private var started = false

    var settings: AppSettings {
        didSet { settingsChanged(from: oldValue) }
    }
    var devices: [AudioDeviceInfo] = []
    var route: AudioRoute?
    var audioError: String?
    var micDenied = false
    var tracks = [TrackUI](repeating: TrackUI(), count: LoopEngine.trackCount)
    var waveforms = [[Float]](repeating: [], count: LoopEngine.trackCount)
    var cycleLength = 0
    var cyclePosition = 0
    var beatIndex = -1
    var beatsPerCycle = 4
    var countingIn = false
    var transportActive = false
    var selected = 0
    var sampleRate = 48000.0
    var cpu: Float = 0
    var outLevelL: Float = 0
    var outLevelR: Float = 0
    var inputLevels = [Float](repeating: 0, count: EngineStatus.maxInputs)
    var learnMode = false
    var learnTarget: LearnTarget?
    var toast: String?
    var midiSources: [String] = []
    var lastMIDI = ""
    var showSettings = false
    var showMappings = false
    var blink = false

    init() {
        settings = AppSettings.load()
        router = ControlRouter(queue: queue)
        settings.apply(to: params)
        router.setBindings(settings.bindings)
        router.holdSeconds = settings.holdSeconds
        router.onLearned = { [weak self] b in self?.bindingLearned(b) }
        router.onUIAction = { [weak self] a in self?.uiAction(a) }
        router.onContinuous = { [weak self] a, v in self?.continuous(a, v) }
        router.onMIDIActivity = { [weak self] m in self?.midiActivity(m) }
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                         reason: "Live looping")
        let r = router
        midi = MIDIInput { msg in r.midi(msg) }
        midi?.onSourcesChanged = { [weak self] names in self?.midiSources = names }
        midiSources = midi?.sourceNames ?? []
        installKeyMonitor()
        installDeviceListener()
        timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer!, forMode: .common)
        requestMicrophoneThenStart()
    }

    func shutdown() {
        audio.stop()
        settings.save()
    }

    private func requestMicrophoneThenStart() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startAudio()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                DispatchQueue.main.async { [weak self] in
                    self?.micDenied = !ok
                    self?.startAudio()
                }
            }
        default:
            micDenied = true
            startAudio()
        }
    }

    func startAudio() {
        devices = AudioSystem.devices()
        let output = resolveDevice(settings.outputUID, input: false)
        let input = resolveDevice(settings.inputUID, input: true) ?? output
        guard let output, let input else {
            audio.stop()
            route = nil
            audioError = "找不到可用的音訊裝置"
            return
        }
        do {
            let r = try audio.open(input: input, output: output, bufferFrames: settings.bufferFrames)
            if engine == nil || engine!.sampleRate != r.sampleRate {
                if engine != nil { showToast("取樣率改變（\(Int(r.sampleRate)) Hz），loop 已清除") }
                engine = LoopEngine(sampleRate: r.sampleRate, maxSeconds: Double(settings.maxLoopSeconds),
                                    params: params, status: status, queue: queue)
                lastVersions = [Int](repeating: -1, count: LoopEngine.trackCount)
            }
            engine!.configure(inputCount: r.inputLabels.count, outputCount: r.outputLabels.count,
                              roundTripFrames: r.roundTripFrames, outputLatencyFrames: r.outputLatencyFrames)
            route = r
            sampleRate = r.sampleRate
            clampRouting(r)
            if settings.monitorEnabled && AudioSystem.isInternalSpeaker(output.id) && input.inputChannels > 0 {
                settings.monitorEnabled = false
                showToast("輸出是內建喇叭，已關閉軟體監聽以避免回授（可在下方 MON 開啟）")
            }
            try audio.run(engine: engine!)
            audioError = nil
        } catch {
            audio.stop()
            route = nil
            audioError = error.localizedDescription
        }
    }

    private func resolveDevice(_ uid: String?, input: Bool) -> AudioDeviceInfo? {
        let ok: (AudioDeviceInfo) -> Bool = { input ? $0.inputChannels > 0 : $0.outputChannels > 0 }
        if let uid, let d = devices.first(where: { $0.uid == uid && ok($0) }) { return d }
        let def = AudioSystem.defaultDevice(input: input)
        return devices.first(where: { $0.id == def && ok($0) }) ?? devices.first(where: ok)
    }

    private func clampRouting(_ r: AudioRoute) {
        var s = settings
        let ic = r.inputLabels.count, oc = r.outputLabels.count
        for i in s.tracks.indices {
            if s.tracks[i].inputL >= ic { s.tracks[i].inputL = min(r.inputOffset, max(0, ic - 1)) }
            if s.tracks[i].inputR >= ic { s.tracks[i].inputR = -1 }
        }
        if s.mainOut + 1 >= oc { s.mainOut = 0 }
        if s.clickOut + 1 >= oc { s.clickOut = -1 }
        if s != settings { settings = s }
    }

    /// Called when the user picks a different device ("" = system default).
    /// Re-routes every track to the first input pair of the chosen input device: when input and
    /// output differ they are combined into an aggregate whose input channels start with the
    /// output device's own inputs, so the old channel numbers would point at the wrong device.
    func selectDevices(input: String?, output: String?) {
        let inUID = (input?.isEmpty ?? true) ? nil : input
        let outUID = (output?.isEmpty ?? true) ? nil : output
        guard inUID != settings.inputUID || outUID != settings.outputUID else { return }
        devices = AudioSystem.devices()
        var s = settings
        s.inputUID = inUID
        s.outputUID = outUID
        if let outDev = resolveDevice(outUID, input: false),
           let inDev = resolveDevice(inUID, input: true) ?? Optional(outDev) {
            let offset = inDev.id == outDev.id ? 0 : outDev.inputChannels
            for i in s.tracks.indices {
                s.tracks[i].inputL = offset
                s.tracks[i].inputR = inDev.inputChannels > 1 ? offset + 1 : -1
            }
        }
        s.mainOut = 0
        s.clickOut = -1
        settings = s
    }

    private func installDeviceListener() {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }
    }

    private func devicesChanged() {
        let list = AudioSystem.devices()
        let uids = Set(list.map(\.uid))
        // Our own private aggregate appearing/disappearing also fires this; it is filtered out of
        // the list, so an unchanged set means nothing the user cares about changed.
        guard uids != Set(devices.map(\.uid)) else { return }
        devices = list
        let wanted = [settings.inputUID, settings.outputUID].compactMap { $0 }.filter { !$0.isEmpty }
        if route != nil, wanted.contains(where: { !uids.contains($0) }) {
            audio.stop()
            route = nil
            audioError = "音訊裝置已中斷連線"
        } else if route == nil, wanted.allSatisfy({ uids.contains($0) }) {
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        restartWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.startAudio() }
        restartWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: w)
    }

    // MARK: - Settings

    private func settingsChanged(from old: AppSettings) {
        settings.apply(to: params)
        router.holdSeconds = settings.holdSeconds
        if settings.bindings != old.bindings { router.setBindings(settings.bindings) }
        if settings.inputUID != old.inputUID || settings.outputUID != old.outputUID
            || settings.bufferFrames != old.bufferFrames {
            scheduleRestart()
            settings.save()   // persist device choice right away
        }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.settings.save() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    var inputOptions: [ChannelOption] {
        guard let labels = route?.inputLabels else { return [] }
        var opts: [ChannelOption] = []
        var i = 0
        while i + 1 < labels.count {
            opts.append(ChannelOption(l: i, r: i + 1, label: "\(labels[i]) + \(i + 2)"))
            i += 2
        }
        for (k, l) in labels.enumerated() { opts.append(ChannelOption(l: k, r: -1, label: "\(l) (mono)")) }
        return opts
    }

    var outputPairs: [ChannelOption] {
        guard let labels = route?.outputLabels else { return [] }
        return stride(from: 0, to: labels.count - 1, by: 2).map {
            ChannelOption(l: $0, r: $0 + 1, label: "\(labels[$0]) + \(labels[$0 + 1])")
        }
    }

    func inputLabel(for t: TrackSettings) -> String {
        guard let labels = route?.inputLabels, t.inputL < labels.count else { return "—" }
        if t.inputR >= 0 { return "IN \(t.inputL + 1)+\(t.inputR + 1)" }
        return "IN \(t.inputL + 1)"
    }

    var roundTripMs: Double {
        Double(status.roundTripFrames.load(ordering: .relaxed)) / sampleRate * 1000
    }

    var bpmText: String {
        guard cycleLength > 0 else {
            return settings.tempoMode == .fixed ? String(format: "%.1f", settings.bpm) : "FREE"
        }
        let bpm = Double(beatsPerCycle) * 60 * sampleRate / Double(cycleLength)
        return String(format: "%.1f", bpm)
    }

    // MARK: - UI tick

    private func tick() {
        update(\.blink, Int(Date().timeIntervalSinceReferenceDate * 4) % 2 == 0)
        let nowT = Date().timeIntervalSinceReferenceDate
        var newTracks = tracks
        for i in 0..<LoopEngine.trackCount {
            let s = status.tracks[i]
            var t = TrackUI()
            t.phase = TrackPhase(rawValue: s.phase.load(ordering: .relaxed)) ?? .empty
            t.dubbing = s.dubbing.load(ordering: .relaxed)
            t.muted = s.muted.load(ordering: .relaxed)
            t.stopping = s.stopping.load(ordering: .relaxed)
            t.length = s.length.load(ordering: .relaxed)
            t.position = s.position.load(ordering: .relaxed)
            t.waitFrames = s.waitFrames.load(ordering: .relaxed)
            t.undo = s.undoCount.load(ordering: .relaxed)
            t.redo = s.redoCount.load(ordering: .relaxed)
            t.level = decay(s.peak.take(), tracks[i].level, 0.86)
            newTracks[i] = t
            let v = s.contentVersion.load(ordering: .relaxed)
            if v != lastVersions[i] && nowT - lastWaveTime[i] > 0.15 {
                lastVersions[i] = v
                lastWaveTime[i] = nowT
                waveforms[i] = computeWave(i, length: t.length)
            }
        }
        if newTracks != tracks { tracks = newTracks }
        update(\.cycleLength, status.cycleLength.load(ordering: .relaxed))
        update(\.cyclePosition, cycleLength > 0 ? status.cyclePosition.load(ordering: .relaxed) : 0)
        update(\.beatIndex, status.beatIndex.load(ordering: .relaxed))
        update(\.beatsPerCycle, status.beatsPerCycle.load(ordering: .relaxed))
        update(\.countingIn, status.countingIn.load(ordering: .relaxed))
        update(\.transportActive, status.transportActive.load(ordering: .relaxed))
        update(\.selected, status.selected.load(ordering: .relaxed))
        update(\.cpu, decay(status.cpuLoad.take(), cpu, 0.97))
        update(\.outLevelL, decay(status.outPeakL.take(), outLevelL, 0.86))
        update(\.outLevelR, decay(status.outPeakR.take(), outLevelR, 0.86))
        let ic = route?.inputLabels.count ?? 0
        var levels = inputLevels
        for c in 0..<min(ic, levels.count) {
            levels[c] = decay(status.inputPeaks[c].take(), levels[c], 0.86)
        }
        update(\.inputLevels, levels)
    }

    /// @Observable notifies on every assignment, so only assign real changes.
    private func update<T: Equatable>(_ kp: ReferenceWritableKeyPath<AppModel, T>, _ v: T) {
        if self[keyPath: kp] != v { self[keyPath: kp] = v }
    }

    private func decay(_ peak: Float, _ old: Float, _ k: Float) -> Float {
        let v = max(peak, old * k)
        return v < 0.0005 ? 0 : v
    }

    private func computeWave(_ i: Int, length L: Int, bins: Int = 180) -> [Float] {
        guard let e = engine, L > 0, L <= e.tracks[i].capacity else { return [] }
        let tr = e.tracks[i]
        var out = [Float](repeating: 0, count: bins)
        let step = max(1, L / bins / 64)
        var maxPk: Float = 0.0001
        for b in 0..<bins {
            var k = b * L / bins
            let end = (b + 1) * L / bins
            var pk: Float = 0
            while k < end {
                pk = max(pk, abs(tr.bufL[k]), abs(tr.bufR[k]))
                k += step
            }
            out[b] = pk
            maxPk = max(maxPk, pk)
        }
        let norm = 1 / max(maxPk, 0.25)
        return out.map { sqrt(min(1, $0 * norm)) }
    }

    // MARK: - Actions

    func padDown(_ action: ControlAction, hold: ControlAction?, pressFires: Bool = true) {
        if learnMode {
            beginLearn(action, .press)
            return
        }
        let host = HostClock.now()
        if pressFires { router.perform(action, hostTime: host) }
        mouseHold?.cancel()
        if let hold {
            let w = DispatchWorkItem { [weak self] in self?.router.perform(hold, hostTime: host, viaHold: true) }
            mouseHold = w
            DispatchQueue.main.asyncAfter(deadline: .now() + settings.holdSeconds, execute: w)
        }
    }

    func padUp() {
        mouseHold?.cancel()
        mouseHold = nil
    }

    func select(_ track: Int) {
        router.perform(ControlAction(kind: .select, track: track), hostTime: HostClock.now())
    }

    private func uiAction(_ a: ControlAction) {
        switch a.kind {
        case .toggleClick: settings.clickMode = settings.clickMode == .on ? .off : .on
        case .toggleMonitor: settings.monitorEnabled.toggle()
        case .toggleSync: settings.sync.toggle()
        default: break
        }
    }

    private func continuous(_ a: ControlAction, _ v: Float) {
        let g = Fader.gain(v)
        switch a.kind {
        case .volume:
            let t = a.track < 0 ? selected : a.track
            if t >= 0 && t < settings.tracks.count { settings.tracks[t].volume = g }
        case .masterVolume: settings.masterVolume = g
        case .monitorLevel: settings.monitorLevel = g
        default: break
        }
    }

    private func midiActivity(_ m: MIDIMessage) {
        let ch = Int(m.channel) + 1
        switch m.kind {
        case .noteOn: lastMIDI = "Note \(m.number) on · ch\(ch)"
        case .noteOff: lastMIDI = "Note \(m.number) off · ch\(ch)"
        case .cc: lastMIDI = "CC \(m.number) = \(m.value) · ch\(ch)"
        case .program: lastMIDI = "PC \(m.number) · ch\(ch)"
        }
    }

    // MARK: - Learn

    func toggleLearn() {
        learnMode.toggle()
        if !learnMode { cancelLearnTarget() }
    }

    func beginLearn(_ action: ControlAction, _ gesture: Gesture) {
        learnMode = true
        let t = LearnTarget(action: action, gesture: gesture)
        learnTarget = t
        router.setLearnTarget(t)
    }

    func cancelLearnTarget() {
        learnTarget = nil
        router.setLearnTarget(nil)
    }

    private func bindingLearned(_ b: ControlBinding) {
        var list = settings.bindings
        list.removeAll { $0.trigger == b.trigger && ($0.gesture == b.gesture || b.action.kind.isContinuous) }
        list.append(b)
        settings.bindings = list
        learnTarget = nil
        let g = b.gesture == .hold ? "（長按）" : ""
        showToast("已對應：\(b.trigger.description)\(g) → \(b.action.description)")
    }

    func removeBindings(for action: ControlAction) {
        settings.bindings.removeAll { $0.action == action }
    }

    func bindings(for action: ControlAction) -> [ControlBinding] {
        settings.bindings.filter { $0.action == action }
    }

    /// Short label shown on a control, e.g. "1" or "1 · CC64".
    func hint(_ action: ControlAction) -> String {
        let b = bindings(for: action).filter { $0.gesture == .press }
        let key = b.first { !$0.trigger.isMIDI }?.trigger.shortLabel
        let midi = b.first { $0.trigger.isMIDI }?.trigger.shortLabel
        return [key, midi].compactMap { $0 }.joined(separator: " · ")
    }

    func resetBindings() {
        settings.bindings = DefaultBindings.make()
        showToast("已還原預設對應")
    }

    func showToast(_ s: String) {
        toast = s
        toastWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    // MARK: - Keyboard

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] e in
            guard let self else { return e }
            return MainActor.assumeIsolated { self.handleKey(e) } ? nil : e
        }
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        if let r = NSApp.keyWindow?.firstResponder, r is NSTextView { return false }
        if e.type == .keyUp {
            router.keyUp(code: e.keyCode, mods: e.modifierFlags.rawValue)
            return false
        }
        if e.keyCode == 53 && learnMode {   // Esc
            if learnTarget != nil { cancelLearnTarget() } else { learnMode = false }
            return true
        }
        let host = HostClock.hostTime(fromUptime: e.timestamp)
        return router.keyDown(code: e.keyCode, mods: e.modifierFlags.rawValue, isRepeat: e.isARepeat, hostTime: host)
    }

    // MARK: - Export

    func exportLoops() {
        guard let e = engine else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.message = "選擇匯出 loop 的資料夾（32-bit float WAV）"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = f.string(from: Date())
        var n = 0
        for i in 0..<LoopEngine.trackCount {
            let L = status.tracks[i].length.load(ordering: .relaxed)
            guard L > 0, L <= e.tracks[i].capacity else { continue }
            let url = dir.appendingPathComponent("looper-\(stamp)-track\(i + 1).wav")
            do {
                try WavWriter.write(url: url, left: e.tracks[i].bufL, right: e.tracks[i].bufR,
                                    frames: L, sampleRate: Int(e.sampleRate))
                n += 1
            } catch {
                showToast("匯出失敗：\(error.localizedDescription)")
                return
            }
        }
        showToast(n > 0 ? "已匯出 \(n) 軌到 \(dir.lastPathComponent)" : "沒有可匯出的 loop")
    }
}
