import Foundation

struct TrackSettings: Codable, Equatable {
    var volume: Float = 1          // linear gain
    var pan: Float = 0
    var inputL: Int = 0
    var inputR: Int = 1            // -1 = mono
    var monitor: MonitorMode = .on
}

struct AppSettings: Codable, Equatable {
    var inputUID: String?
    var outputUID: String?
    var bufferFrames = 128
    var tracks: [TrackSettings] = Array(repeating: TrackSettings(), count: LoopEngine.trackCount)

    var sync = true
    var grid: QuantizeGrid = .cycle
    var recAction: RecAction = .recToDub
    var dubMode: DubMode = .overdub
    var stopMode: StopMode = .immediate
    var fadeOutMs = 2000
    var lateToleranceMs = 120

    var tempoMode: TempoMode = .free
    var bpm: Double = 120
    var beatsPerBar = 4
    var barsPerCycle = 1
    var countIn = true
    var clickMode: ClickMode = .countInOnly
    var clickLevel: Float = 0.5

    var latencyOffsetMs: Double = 0
    var masterVolume: Float = 1
    var monitorLevel: Float = 1
    var monitorEnabled = true
    var mainOut = 0                // left channel of the main stereo pair
    var clickOut = -1              // left channel of the click pair, -1 = main mix
    var holdSeconds = 0.6
    var maxLoopSeconds = 240
    var bindings: [ControlBinding] = DefaultBindings.make()

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Looper", isDirectory: true)
    }

    static var fileURL: URL { directory.appendingPathComponent("settings.json") }

    /// Loads saved settings on top of the defaults, so fields added later keep their default value.
    static func load() -> AppSettings {
        guard let data = try? Data(contentsOf: fileURL),
              let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let defData = try? JSONEncoder().encode(AppSettings()),
              var base = try? JSONSerialization.jsonObject(with: defData) as? [String: Any] else {
            return AppSettings()
        }
        base.merge(saved) { _, new in new }
        guard let merged = try? JSONSerialization.data(withJSONObject: base),
              var s = try? JSONDecoder().decode(AppSettings.self, from: merged) else {
            return AppSettings()
        }
        while s.tracks.count < LoopEngine.trackCount { s.tracks.append(TrackSettings()) }
        return s
    }

    func save() {
        do {
            try FileManager.default.createDirectory(at: AppSettings.directory, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(self).write(to: AppSettings.fileURL, options: .atomic)
        } catch {
            NSLog("Looper: failed to save settings: \(error)")
        }
    }

    func apply(to p: EngineParams) {
        p.sync.store(sync, ordering: .relaxed)
        p.grid.store(grid.rawValue, ordering: .relaxed)
        p.recAction.store(recAction.rawValue, ordering: .relaxed)
        p.dubMode.store(dubMode.rawValue, ordering: .relaxed)
        p.stopMode.store(stopMode.rawValue, ordering: .relaxed)
        p.fadeOutMs.store(fadeOutMs, ordering: .relaxed)
        p.lateToleranceMs.store(lateToleranceMs, ordering: .relaxed)
        p.tempoMode.store(tempoMode.rawValue, ordering: .relaxed)
        p.bpmMilli.store(Int((bpm * 1000).rounded()), ordering: .relaxed)
        p.beatsPerBar.store(beatsPerBar, ordering: .relaxed)
        p.barsPerCycle.store(barsPerCycle, ordering: .relaxed)
        p.countIn.store(countIn, ordering: .relaxed)
        p.clickMode.store(clickMode.rawValue, ordering: .relaxed)
        p.clickLevel.store(clickLevel)
        p.latencyOffsetMicros.store(Int(latencyOffsetMs * 1000), ordering: .relaxed)
        p.masterVolume.store(masterVolume)
        p.monitorLevel.store(monitorLevel)
        p.monitorEnabled.store(monitorEnabled, ordering: .relaxed)
        p.mainOutL.store(mainOut, ordering: .relaxed)
        p.mainOutR.store(mainOut + 1, ordering: .relaxed)
        p.clickOutL.store(clickOut, ordering: .relaxed)
        p.clickOutR.store(clickOut < 0 ? -1 : clickOut + 1, ordering: .relaxed)
        for (i, t) in tracks.enumerated() where i < p.tracks.count {
            let tp = p.tracks[i]
            tp.volume.store(t.volume)
            tp.pan.store(t.pan)
            tp.inputL.store(t.inputL, ordering: .relaxed)
            tp.inputR.store(t.inputR, ordering: .relaxed)
            tp.monitor.store(t.monitor.rawValue, ordering: .relaxed)
        }
    }
}

enum WavWriter {
    /// 32-bit float stereo WAV.
    static func write(url: URL, left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int, sampleRate: Int) throws {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let dataBytes = UInt32(frames * 2 * 4)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(3); u16(2); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 8)); u16(8); u16(32)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        d.reserveCapacity(d.count + Int(dataBytes))
        var interleaved = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            interleaved[2 * i] = left[i]
            interleaved[2 * i + 1] = right[i]
        }
        interleaved.withUnsafeBytes { d.append(contentsOf: $0) }
        try d.write(to: url, options: .atomic)
    }
}
