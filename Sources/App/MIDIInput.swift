import Foundation
import CoreMIDI

struct MIDIMessage {
    enum Kind { case noteOn, noteOff, cc, program }
    var kind: Kind
    var channel: UInt8     // 0-15
    var number: UInt8
    var value: UInt8
    var hostTime: UInt64
}

/// Listens to every MIDI source (pedals, controllers) and reconnects when devices come and go.
final class MIDIInput {
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var connected: [MIDIEndpointRef] = []
    private let handler: (MIDIMessage) -> Void
    var onSourcesChanged: (([String]) -> Void)?
    private(set) var sourceNames: [String] = []

    init(handler: @escaping (MIDIMessage) -> Void) {
        self.handler = handler
        let st = MIDIClientCreateWithBlock("Looper" as CFString, &client) { [weak self] _ in
            DispatchQueue.main.async { self?.connectAll() }
        }
        guard st == noErr else { return }
        MIDIInputPortCreateWithProtocol(client, "Looper In" as CFString, ._1_0, &port) { [weak self] list, _ in
            self?.receive(list)
        }
        connectAll()
    }

    func connectAll() {
        for src in connected { MIDIPortDisconnectSource(port, src) }
        connected.removeAll()
        var names: [String] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let src = MIDIGetSource(i)
            if MIDIPortConnectSource(port, src, nil) == noErr {
                connected.append(src)
                var name: Unmanaged<CFString>?
                if MIDIObjectGetStringProperty(src, kMIDIPropertyDisplayName, &name) == noErr, let n = name {
                    names.append(n.takeRetainedValue() as String)
                }
            }
        }
        sourceNames = names
        onSourcesChanged?(names)
    }

    private func receive(_ list: UnsafePointer<MIDIEventList>) {
        let wordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \MIDIEventPacket.words)!
        let packetOffset = MemoryLayout<MIDIEventList>.offset(of: \MIDIEventList.packet)!
        var packet = UnsafeRawPointer(list) + packetOffset
        let now = mach_absolute_time()
        for _ in 0..<list.pointee.numPackets {
            let p = packet.assumingMemoryBound(to: MIDIEventPacket.self)
            let count = Int(p.pointee.wordCount)
            var ts = p.pointee.timeStamp
            if ts == 0 || ts > now { ts = now }
            let words = (packet + wordsOffset).assumingMemoryBound(to: UInt32.self)
            var i = 0
            while i < count {
                let w = words[i]
                let mt = w >> 28
                if mt == 0x2 { parse(w, ts) }
                i += MIDIInput.umpWords(mt)
            }
            packet = packet + wordsOffset + count * MemoryLayout<UInt32>.size
        }
    }

    private func parse(_ w: UInt32, _ ts: UInt64) {
        let status = UInt8((w >> 16) & 0xFF)
        let d1 = UInt8((w >> 8) & 0x7F)
        let d2 = UInt8(w & 0x7F)
        let ch = status & 0x0F
        switch status & 0xF0 {
        case 0x90: handler(MIDIMessage(kind: d2 > 0 ? .noteOn : .noteOff, channel: ch, number: d1, value: d2, hostTime: ts))
        case 0x80: handler(MIDIMessage(kind: .noteOff, channel: ch, number: d1, value: d2, hostTime: ts))
        case 0xB0: handler(MIDIMessage(kind: .cc, channel: ch, number: d1, value: d2, hostTime: ts))
        case 0xC0: handler(MIDIMessage(kind: .program, channel: ch, number: d1, value: 127, hostTime: ts))
        default: break
        }
    }

    private static func umpWords(_ mt: UInt32) -> Int {
        switch mt {
        case 0x0, 0x1, 0x2, 0x6, 0x7: return 1
        case 0x3, 0x4, 0x8, 0x9, 0xA: return 2
        case 0xB, 0xC: return 3
        default: return 4
        }
    }
}
