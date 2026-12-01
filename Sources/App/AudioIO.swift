import Foundation
import CoreAudio
import AudioToolbox

struct AudioIOError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct AudioRoute {
    var deviceName: String
    var sampleRate: Double
    var bufferFrames: Int
    var inputLabels: [String]
    var outputLabels: [String]
    var inputOffset: Int        // first channel that belongs to the chosen input device
    var outputOffset: Int       // first channel that belongs to the chosen output device
    var roundTripFrames: Int
    var outputLatencyFrames: Int
}

/// Full-duplex AUHAL on a single (possibly aggregate) device. Input and output are rendered
/// in the same IO cycle, so input frame j and output frame j share one timeline.
final class AudioIO {
    static let maxOutputs = 64

    private var unit: AudioUnit?
    private var aggregateID: AudioDeviceID?
    private(set) var deviceID: AudioDeviceID = 0
    private(set) var inChannels = 0
    private(set) var outChannels = 0
    private(set) var isRunning = false

    private var engine: LoopEngine?
    private var inputABL: UnsafeMutableAudioBufferListPointer
    private let inStorage: UnsafeMutablePointer<Float>
    private let inPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let outPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let scratchOut: UnsafeMutablePointer<Float>
    private var cpuAccum: Float = 0

    init() {
        let maxIn = EngineStatus.maxInputs
        inputABL = AudioBufferList.allocate(maximumBuffers: maxIn)
        inStorage = .allocate(capacity: maxIn * LoopEngine.maxFrames)
        inStorage.initialize(repeating: 0, count: maxIn * LoopEngine.maxFrames)
        inPtrs = .allocate(capacity: maxIn)
        for i in 0..<maxIn { inPtrs[i] = inStorage + i * LoopEngine.maxFrames }
        scratchOut = .allocate(capacity: LoopEngine.maxFrames)
        outPtrs = .allocate(capacity: AudioIO.maxOutputs)
        for i in 0..<AudioIO.maxOutputs { outPtrs[i] = scratchOut }
    }

    deinit {
        stop()
        free(inputABL.unsafeMutablePointer)
        inStorage.deallocate(); inPtrs.deallocate(); outPtrs.deallocate(); scratchOut.deallocate()
    }

    /// Opens the devices and returns routing info. Call `run(engine:)` afterwards.
    func open(input: AudioDeviceInfo, output: AudioDeviceInfo, bufferFrames: Int) throws -> AudioRoute {
        stop()
        var dev = output.id
        var inputOffset = 0
        var inLabels: [String] = []
        var outLabels: [String] = []
        if input.id != output.id {
            guard let agg = AudioSystem.createAggregate(input: input, output: output) else {
                throw AudioIOError(message: "無法建立 aggregate device（\(input.name) + \(output.name)）")
            }
            aggregateID = agg
            dev = agg
            // aggregate channel order: output device first, then input device
            inputOffset = output.inputChannels
            inLabels = (0..<output.inputChannels).map { "\(output.name) In \($0 + 1)" }
                + (0..<input.inputChannels).map { "\(input.name) In \($0 + 1)" }
            outLabels = (0..<output.outputChannels).map { "Out \($0 + 1)" }
                + (0..<input.outputChannels).map { "\(input.name) Out \($0 + 1)" }
            // a freshly created aggregate needs a moment before its streams are published
            for _ in 0..<20 where AudioSystem.channelCount(agg, input: false) == 0 { usleep(25_000) }
        } else {
            inLabels = (0..<input.inputChannels).map { "In \($0 + 1)" }
            outLabels = (0..<output.outputChannels).map { "Out \($0 + 1)" }
        }
        deviceID = dev
        inChannels = min(AudioSystem.channelCount(dev, input: true), EngineStatus.maxInputs)
        outChannels = min(AudioSystem.channelCount(dev, input: false), AudioIO.maxOutputs)
        guard outChannels > 0 else { throw AudioIOError(message: "輸出裝置沒有可用的聲道") }
        inLabels = Array(inLabels.prefix(inChannels))
        while inLabels.count < inChannels { inLabels.append("In \(inLabels.count + 1)") }
        outLabels = Array(outLabels.prefix(outChannels))
        while outLabels.count < outChannels { outLabels.append("Out \(outLabels.count + 1)") }

        AudioSystem.setBufferSize(dev, bufferFrames)
        let sr = AudioSystem.sampleRate(dev)
        guard sr > 0 else { throw AudioIOError(message: "無法讀取取樣率") }

        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw AudioIOError(message: "找不到 AUHAL") }
        var au: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &au), "AudioComponentInstanceNew")
        guard let au else { throw AudioIOError(message: "AUHAL 建立失敗") }
        unit = au

        var enableIn: UInt32 = inChannels > 0 ? 1 : 0
        var enableOut: UInt32 = 1
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                       &enableIn, UInt32(MemoryLayout<UInt32>.size)), "EnableIO input")
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                       &enableOut, UInt32(MemoryLayout<UInt32>.size)), "EnableIO output")
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "CurrentDevice")

        if inChannels > 0 {
            var fmt = AudioIO.format(sr, inChannels)
            try check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                           &fmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "input format")
        }
        var ofmt = AudioIO.format(sr, outChannels)
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                       &ofmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "output format")
        var maxSlice = UInt32(LoopEngine.maxFrames)
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                       &maxSlice, UInt32(MemoryLayout<UInt32>.size)), "MaximumFramesPerSlice")
        var cb = AURenderCallbackStruct(inputProc: audioRenderCallback,
                                        inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "render callback")
        try check(AudioUnitInitialize(au), "AudioUnitInitialize")

        let buf = AudioSystem.bufferSize(dev)
        let inLat = inChannels > 0 ? AudioSystem.latency(dev, input: true) : 0
        let outLat = AudioSystem.latency(dev, input: false)
        let name = input.id == output.id ? output.name : "\(input.name) → \(output.name)"
        return AudioRoute(deviceName: name, sampleRate: sr, bufferFrames: buf,
                          inputLabels: inLabels, outputLabels: outLabels,
                          inputOffset: inputOffset, outputOffset: 0,
                          roundTripFrames: inLat + outLat + 2 * buf,
                          outputLatencyFrames: outLat + buf)
    }

    func run(engine: LoopEngine) throws {
        guard let au = unit else { throw AudioIOError(message: "音訊裝置尚未開啟") }
        self.engine = engine
        try check(AudioOutputUnitStart(au), "AudioOutputUnitStart")
        isRunning = true
        engine.status.running.store(true, ordering: .relaxed)
    }

    func stop() {
        if let au = unit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
        }
        unit = nil
        engine?.status.running.store(false, ordering: .relaxed)
        engine = nil
        isRunning = false
        if let agg = aggregateID {
            AudioSystem.destroyAggregate(agg)
            aggregateID = nil
        }
    }

    private func check(_ st: OSStatus, _ what: String) throws {
        if st != noErr { throw AudioIOError(message: "\(what) 失敗（OSStatus \(st)）") }
    }

    private static func format(_ sr: Double, _ ch: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: sr, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                                    mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                    mChannelsPerFrame: UInt32(ch), mBitsPerChannel: 32, mReserved: 0)
    }

    // MARK: realtime

    /// Points the input buffer list at our per-channel storage. The buffer count must be set
    /// before touching entries: it still holds the previous device's channel count after a
    /// device switch (e.g. 1-channel built-in mic -> 2-input interface).
    func prepareInputList(channels: Int, frames: Int) {
        let ch = min(channels, EngineStatus.maxInputs)
        inputABL.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(ch)
        for i in 0..<ch {
            inputABL[i].mNumberChannels = 1
            inputABL[i].mDataByteSize = UInt32(frames * MemoryLayout<Float>.size)
            inputABL[i].mData = UnsafeMutableRawPointer(inPtrs[i])
        }
    }

    fileprivate func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                            _ ts: UnsafePointer<AudioTimeStamp>,
                            _ frames: UInt32,
                            _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        let start = mach_absolute_time()
        let n = min(Int(frames), LoopEngine.maxFrames)
        guard let ioData, let au = unit, let engine else { return noErr }
        if inChannels > 0 {
            prepareInputList(channels: inChannels, frames: n)
            if AudioUnitRender(au, flags, ts, 1, frames, inputABL.unsafeMutablePointer) != noErr {
                for i in 0..<inChannels { inPtrs[i].update(repeating: 0, count: n) }
            }
        }
        let out = UnsafeMutableAudioBufferListPointer(ioData)
        let oc = min(out.count, AudioIO.maxOutputs)
        for i in 0..<oc {
            if let d = out[i].mData { outPtrs[i] = d.assumingMemoryBound(to: Float.self) } else { outPtrs[i] = scratchOut }
        }
        engine.process(frames: n, inputs: inPtrs, inputCount: inChannels, outputs: outPtrs, outputCount: oc,
                       hostNow: start)
        let elapsed = Double(mach_absolute_time() - start) / HostClock.ticksPerSecond
        let budget = Double(n) / engine.sampleRate
        engine.status.cpuLoad.raise(Float(elapsed / budget))
        return noErr
    }
}

private let audioRenderCallback: AURenderCallback = { refCon, flags, ts, _, frames, ioData in
    Unmanaged<AudioIO>.fromOpaque(refCon).takeUnretainedValue().render(flags, ts, frames, ioData)
}
