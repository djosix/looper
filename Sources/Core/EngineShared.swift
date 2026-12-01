import Foundation
import Synchronization
import os

// Shared, lock-free state between UI / MIDI threads and the realtime audio thread.

enum TrackPhase: Int {
    case empty = 0
    case waitRec      // armed, waiting for quantized record start (or count-in)
    case recording    // first pass, length not final yet
    case playing      // playing (overdubbing is a sub-state: see dubbing flag)
    case stopped
    case waitPlay     // armed, waiting for quantized play start
}

enum CommandKind: UInt8 {
    case primary       // REC -> DUB/PLAY -> DUB <-> PLAY, stopped -> PLAY
    case stop
    case mute
    case undoRedo      // single-button undo/redo toggle (hardware style)
    case undo
    case redo
    case clear
    case select
    case selectNext
    case selectPrev
    case allStartStop
    case clearAll
}

struct EngineCommand {
    var kind: CommandKind
    var track: Int          // -1 = currently selected track
    var hostTime: UInt64    // mach_absolute_time of the physical press
    var viaHold: Bool       // fired by a long-press gesture (hostTime is the press-down time)
}

enum RecAction: Int, Codable, CaseIterable { case recToDub = 0, recToPlay = 1 }
enum DubMode: Int, Codable, CaseIterable { case overdub = 0, replace = 1 }
enum StopMode: Int, Codable, CaseIterable { case immediate = 0, loopEnd = 1, fadeOut = 2 }
enum TempoMode: Int, Codable, CaseIterable { case free = 0, fixed = 1 }
enum QuantizeGrid: Int, Codable, CaseIterable { case cycle = 0, beat = 1 }
enum ClickMode: Int, Codable, CaseIterable { case off = 0, countInOnly = 1, on = 2 }
enum MonitorMode: Int, Codable, CaseIterable { case off = 0, auto = 1, on = 2 }

final class AtomicFloat: @unchecked Sendable {
    private let bits: Atomic<UInt32>
    init(_ v: Float) { bits = Atomic(v.bitPattern) }
    @inline(__always) func load() -> Float { Float(bitPattern: bits.load(ordering: .relaxed)) }
    @inline(__always) func store(_ v: Float) { bits.store(v.bitPattern, ordering: .relaxed) }
    /// Returns the current value and resets it to 0 (used for peak meters).
    func take() -> Float { Float(bitPattern: bits.exchange(0, ordering: .relaxed)) }
    /// Max-accumulate (single writer: the audio thread).
    @inline(__always) func raise(_ v: Float) { if v > load() { store(v) } }
}

final class TrackParams: @unchecked Sendable {
    let volume = AtomicFloat(1)
    let pan = AtomicFloat(0)          // -1 ... 1 (balance)
    let inputL = Atomic<Int>(0)       // device input channel index
    let inputR = Atomic<Int>(-1)      // -1 = mono source
    let monitor = Atomic<Int>(MonitorMode.auto.rawValue)
}

final class EngineParams: @unchecked Sendable {
    let sync = Atomic<Bool>(true)
    let grid = Atomic<Int>(QuantizeGrid.cycle.rawValue)
    let recAction = Atomic<Int>(RecAction.recToDub.rawValue)
    let dubMode = Atomic<Int>(DubMode.overdub.rawValue)
    let stopMode = Atomic<Int>(StopMode.immediate.rawValue)
    let fadeOutMs = Atomic<Int>(2000)
    let tempoMode = Atomic<Int>(TempoMode.free.rawValue)
    let bpmMilli = Atomic<Int>(120_000)
    let beatsPerBar = Atomic<Int>(4)
    let barsPerCycle = Atomic<Int>(1)
    let countIn = Atomic<Bool>(true)
    let clickMode = Atomic<Int>(ClickMode.countInOnly.rawValue)
    let clickLevel = AtomicFloat(0.5)
    let lateToleranceMs = Atomic<Int>(120)
    let latencyOffsetMicros = Atomic<Int>(0)  // user calibration added to the round trip
    let masterVolume = AtomicFloat(1)
    let monitorLevel = AtomicFloat(1)
    let monitorEnabled = Atomic<Bool>(true)
    let mainOutL = Atomic<Int>(0)
    let mainOutR = Atomic<Int>(1)
    let clickOutL = Atomic<Int>(-1)   // -1 = mixed into main out
    let clickOutR = Atomic<Int>(-1)
    let tracks: [TrackParams]

    init(trackCount: Int) {
        tracks = (0..<trackCount).map { _ in TrackParams() }
    }
}

final class TrackStatus: @unchecked Sendable {
    let phase = Atomic<Int>(0)
    let dubbing = Atomic<Bool>(false)
    let muted = Atomic<Bool>(false)
    let stopping = Atomic<Bool>(false)
    let length = Atomic<Int>(0)
    let position = Atomic<Int>(0)      // playhead (or elapsed frames while recording)
    let waitFrames = Atomic<Int>(0)    // frames until a scheduled transition
    let undoCount = Atomic<Int>(0)
    let redoCount = Atomic<Int>(0)
    let contentVersion = Atomic<Int>(0)
    let peak = AtomicFloat(0)
}

final class EngineStatus: @unchecked Sendable {
    static let maxInputs = 32
    let tracks: [TrackStatus]
    let running = Atomic<Bool>(false)
    let sampleRate = Atomic<Int>(48000)
    let cycleLength = Atomic<Int>(0)
    let cyclePosition = Atomic<Int>(0)
    let beatIndex = Atomic<Int>(-1)       // beat within cycle, -1 = none
    let beatsPerCycle = Atomic<Int>(4)
    let countingIn = Atomic<Bool>(false)
    let transportActive = Atomic<Bool>(false)
    let selected = Atomic<Int>(0)
    let roundTripFrames = Atomic<Int>(0)
    let bufferFrames = Atomic<Int>(0)
    let cpuLoad = AtomicFloat(0)
    let outPeakL = AtomicFloat(0)
    let outPeakR = AtomicFloat(0)
    let inputPeaks: [AtomicFloat]

    init(trackCount: Int) {
        tracks = (0..<trackCount).map { _ in TrackStatus() }
        inputPeaks = (0..<EngineStatus.maxInputs).map { _ in AtomicFloat(0) }
    }
}

/// Multi-producer (serialized by a lock), single-consumer (audio thread, lock-free) command queue.
final class CommandQueue: @unchecked Sendable {
    private let capacity = 512
    private let buffer: UnsafeMutablePointer<EngineCommand>
    private let head = Atomic<Int>(0)   // consumer
    private let tail = Atomic<Int>(0)   // producer
    private let producerLock = OSAllocatedUnfairLock()

    init() {
        buffer = .allocate(capacity: capacity)
        buffer.initialize(repeating: EngineCommand(kind: .select, track: 0, hostTime: 0, viaHold: false), count: capacity)
    }

    deinit { buffer.deallocate() }

    @discardableResult
    func push(_ cmd: EngineCommand) -> Bool {
        producerLock.withLock {
            let t = tail.load(ordering: .relaxed)
            let h = head.load(ordering: .acquiring)
            if t - h >= capacity { return false }
            buffer[t & (capacity - 1)] = cmd
            tail.store(t + 1, ordering: .releasing)
            return true
        }
    }

    /// Audio thread only.
    @inline(__always) func pop() -> EngineCommand? {
        let h = head.load(ordering: .relaxed)
        let t = tail.load(ordering: .acquiring)
        if h == t { return nil }
        let c = buffer[h & (capacity - 1)]
        head.store(h + 1, ordering: .releasing)
        return c
    }
}

enum HostClock {
    static let ticksPerSecond: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()

    @inline(__always) static func now() -> UInt64 { mach_absolute_time() }

    /// Converts an event timestamp expressed as system uptime (NSEvent.timestamp) to host ticks.
    static func hostTime(fromUptime uptime: TimeInterval) -> UInt64 {
        let nowUp = ProcessInfo.processInfo.systemUptime
        let age = max(0, min(0.5, nowUp - uptime))
        let n = mach_absolute_time()
        let d = UInt64(age * ticksPerSecond)
        return d < n ? n - d : n
    }
}
