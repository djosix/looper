import Foundation

/// A span of transport time the writer must record into a track.
/// The writer runs `latency` frames behind the playhead, reading from the input history,
/// so every segment is latency compensated and may start in the past (late-press snap).
struct WriterSeg {
    enum Kind: Int { case firstPass = 0, overdub = 1, replace = 2 }
    var kind: Kind
    var startT: Int
    var endT: Int           // Int.max while open
    var trackStartT: Int    // transport time of loop position 0
    var length: Int         // loop length (dub segments)
    var inL: Int
    var inR: Int
    var undoBuf: Int        // -1 = no undo capture
    var count: Int
}

struct UndoEntry {
    var buf: Int
    var start: Int
    var len: Int
}

enum TrackOp: Int {
    case undo = 1, redo, toggle, cancelTop
}

final class LoopTrack {
    static let undoSlots = 3
    static let maxSegs = 8
    static let maxOps = 8

    let index: Int
    let capacity: Int
    let bufL: UnsafeMutablePointer<Float>
    let bufR: UnsafeMutablePointer<Float>
    let undoL: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    let undoR: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    let preL: UnsafeMutablePointer<Float>
    let preR: UnsafeMutablePointer<Float>
    let xfade: Int

    // transport / playback state (audio thread only)
    var phase: TrackPhase = .empty
    var dubbing = false
    var dubAfterRec = false
    var muted = false
    var stopping = false
    var length = 0
    var startT = 0
    var recEndT = Int.max
    var stopAtT = Int.max
    var eventT = Int.max
    var gate: Float = 0
    var gateTarget: Float = 0
    var gateStep: Float = 0
    var volL: Float = 0
    var volR: Float = 0
    var peak: Float = 0
    var contentVersion = 0

    // fade-out tail after clear
    var tailGate: Float = 0
    var tailLen = 0
    var tailStartT = 0

    // writer
    let segs: UnsafeMutablePointer<WriterSeg>
    var segHead = 0
    var segCount = 0
    var wNextT = 0

    // undo / redo
    let undoStack: UnsafeMutablePointer<UndoEntry>
    var undoTop = 0
    let redoStack: UnsafeMutablePointer<UndoEntry>
    var redoTop = 0
    var toggleRedoNext = false
    let ops: UnsafeMutablePointer<TrackOp>
    var opsCount = 0

    // incremental undo/redo swap
    var swapActive = false
    var swapEntry = UndoEntry(buf: 0, start: 0, len: 0)
    var swapDone = 0
    var swapRot = 0
    var swapThen = 0   // 1 = push to redo, 2 = push to undo, 3 = discard

    init(index: Int, capacity: Int, xfade: Int) {
        self.index = index
        self.capacity = capacity
        self.xfade = xfade
        // calloc of large blocks maps lazily-zeroed pages: only what is recorded becomes resident.
        func alloc(_ n: Int) -> UnsafeMutablePointer<Float> {
            guard let p = calloc(n, MemoryLayout<Float>.size) else { fatalError("out of memory") }
            return p.assumingMemoryBound(to: Float.self)
        }
        bufL = alloc(capacity)
        bufR = alloc(capacity)
        undoL = .allocate(capacity: LoopTrack.undoSlots)
        undoR = .allocate(capacity: LoopTrack.undoSlots)
        for i in 0..<LoopTrack.undoSlots {
            undoL[i] = alloc(capacity)
            undoR[i] = alloc(capacity)
        }
        preL = alloc(max(1, xfade))
        preR = alloc(max(1, xfade))
        segs = .allocate(capacity: LoopTrack.maxSegs)
        undoStack = .allocate(capacity: LoopTrack.undoSlots)
        redoStack = .allocate(capacity: LoopTrack.undoSlots)
        ops = .allocate(capacity: LoopTrack.maxOps)
    }

    deinit {
        free(bufL); free(bufR)
        for i in 0..<LoopTrack.undoSlots { free(undoL[i]); free(undoR[i]) }
        undoL.deallocate(); undoR.deallocate()
        free(preL); free(preR)
        segs.deallocate(); undoStack.deallocate(); redoStack.deallocate(); ops.deallocate()
    }

    // MARK: writer segments

    @inline(__always) var lastSegIndex: Int { (segHead + segCount - 1) % LoopTrack.maxSegs }

    var hasOpenSeg: Bool {
        segCount > 0 && segs[lastSegIndex].endT == Int.max
    }

    @discardableResult
    func pushSeg(_ s: WriterSeg) -> Bool {
        if segCount >= LoopTrack.maxSegs { return false }
        let idx = (segHead + segCount) % LoopTrack.maxSegs
        segs[idx] = s
        if segCount == 0 { wNextT = s.startT }
        segCount += 1
        return true
    }

    func popSeg() {
        segHead = (segHead + 1) % LoopTrack.maxSegs
        segCount -= 1
        if segCount > 0 { wNextT = segs[segHead].startT }
    }

    func dropLastSeg() {
        if segCount > 0 { segCount -= 1 }
    }

    // MARK: undo bookkeeping

    func pushOp(_ op: TrackOp) {
        if opsCount < LoopTrack.maxOps { ops[opsCount] = op; opsCount += 1 }
    }

    func popOp() -> TrackOp {
        let op = ops[0]
        for i in 1..<max(1, opsCount) { ops[i - 1] = ops[i] }
        opsCount -= 1
        return op
    }

    /// Picks an undo slot for a new overdub pass, evicting the oldest undo level if needed.
    func allocUndoBuf() -> Int {
        var segUsed = 0
        for k in 0..<segCount {
            let b = segs[(segHead + k) % LoopTrack.maxSegs].undoBuf
            if b >= 0 { segUsed |= 1 << b }
        }
        if swapActive { segUsed |= 1 << swapEntry.buf }
        var used = segUsed
        for i in 0..<undoTop { used |= 1 << undoStack[i].buf }
        for i in 0..<redoTop { used |= 1 << redoStack[i].buf }
        for b in 0..<LoopTrack.undoSlots where used & (1 << b) == 0 { return b }
        if undoTop > 0 {
            let b = undoStack[0].buf
            if segUsed & (1 << b) != 0 { return -1 }
            for i in 1..<undoTop { undoStack[i - 1] = undoStack[i] }
            undoTop -= 1
            return b
        }
        return -1
    }

    func pushUndo(_ e: UndoEntry) {
        if undoTop >= LoopTrack.undoSlots {
            for i in 1..<undoTop { undoStack[i - 1] = undoStack[i] }
            undoTop -= 1
        }
        undoStack[undoTop] = e
        undoTop += 1
    }

    func pushRedo(_ e: UndoEntry) {
        if redoTop >= LoopTrack.undoSlots {
            for i in 1..<redoTop { redoStack[i - 1] = redoStack[i] }
            redoTop -= 1
        }
        redoStack[redoTop] = e
        redoTop += 1
    }

    func resetContentState() {
        segCount = 0
        segHead = 0
        undoTop = 0
        redoTop = 0
        opsCount = 0
        swapActive = false
        toggleRedoNext = false
        dubbing = false
        dubAfterRec = false
        recEndT = Int.max
        stopAtT = Int.max
        eventT = Int.max
        stopping = false
    }
}
