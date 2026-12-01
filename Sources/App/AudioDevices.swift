import Foundation
import CoreAudio
import AudioToolbox

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let sampleRate: Double
}

enum AudioSystem {
    static let aggregatePrefix = "tw.trapa.looper.aggregate"

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func devices() -> [AudioDeviceInfo] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            let uid = string(id, kAudioDevicePropertyDeviceUID) ?? ""
            if uid.hasPrefix(aggregatePrefix) { return nil }
            let info = AudioDeviceInfo(id: id, uid: uid,
                                       name: string(id, kAudioObjectPropertyName) ?? "Device \(id)",
                                       inputChannels: channelCount(id, input: true),
                                       outputChannels: channelCount(id, input: false),
                                       sampleRate: sampleRate(id))
            return (info.inputChannels + info.outputChannels) > 0 ? info : nil
        }
    }

    static func defaultDevice(input: Bool) -> AudioDeviceID {
        var addr = address(input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ref) == noErr, let r = ref else { return nil }
        return r.takeRetainedValue() as String
    }

    static func channelCount(_ id: AudioDeviceID, input: Bool) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration,
                           input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func sampleRate(_ id: AudioDeviceID) -> Double {
        var addr = address(kAudioDevicePropertyNominalSampleRate)
        var sr: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &sr)
        return sr
    }

    static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
        var addr = address(selector, scope)
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v)
        return v
    }

    @discardableResult
    static func setBufferSize(_ id: AudioDeviceID, _ frames: Int) -> Bool {
        var addr = address(kAudioDevicePropertyBufferFrameSize)
        var v = UInt32(frames)
        return AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v) == noErr
    }

    static func bufferSize(_ id: AudioDeviceID) -> Int {
        Int(uint32(id, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal))
    }

    /// Device + safety offset + first stream latency for one direction, in frames.
    static func latency(_ id: AudioDeviceID, input: Bool) -> Int {
        let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
        var total = Int(uint32(id, kAudioDevicePropertyLatency, scope))
        total += Int(uint32(id, kAudioDevicePropertySafetyOffset, scope))
        var addr = address(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioStreamID>.size) {
            var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &streams) == noErr, let s = streams.first {
                total += Int(uint32(s, kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal))
            }
        }
        return total
    }

    /// Combines separate input / output devices into one private, drift-compensated device.
    static func createAggregate(input: AudioDeviceInfo, output: AudioDeviceInfo) -> AudioDeviceID? {
        let desc: [String: Any] = [
            "name": "Looper (\(input.name) + \(output.name))",
            "uid": "\(aggregatePrefix).\(UUID().uuidString)",
            "private": 1,
            "subdevices": [
                ["uid": output.uid],
                ["uid": input.uid, "drift": 1],
            ],
            "master": output.uid,
        ]
        var id = AudioDeviceID(0)
        let st = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id)
        return st == noErr ? id : nil
    }

    static func destroyAggregate(_ id: AudioDeviceID) {
        AudioHardwareDestroyAggregateDevice(id)
    }

    /// True when the device currently plays through the laptop's internal speakers (feedback risk with a mic).
    static func isInternalSpeaker(_ id: AudioDeviceID) -> Bool {
        let transport = uint32(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal)
        guard transport == kAudioDeviceTransportTypeBuiltIn else { return false }
        let source = uint32(id, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
        return source == 0x6973706B   // 'ispk'
    }
}
