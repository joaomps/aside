import Foundation
import os

/// Preallocated byte ring for moving raw PCM OFF the realtime IO thread. The producer
/// (the Core Audio IO callback) only `memcpy`s under a short os_unfair_lock — never
/// allocates — so it can't stall the realtime thread over a long recording. A consumer
/// drains on its own queue and does the allocating work (buffer reconstruction) there.
final class RawAudioRing: @unchecked Sendable {
    private let capacity: Int
    private let storage: UnsafeMutableRawPointer
    private var writeIdx = 0
    private var available = 0
    private let lock = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)

    init(capacityBytes: Int) {
        capacity = max(capacityBytes, 1)
        storage = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
        lock.initialize(to: os_unfair_lock_s())
    }

    deinit {
        storage.deallocate()
        lock.deallocate()
    }

    /// Producer (IO thread): append `count` bytes, dropping oldest on overflow.
    func write(_ src: UnsafeRawPointer, _ count: Int) {
        guard count > 0, count <= capacity else { return }
        os_unfair_lock_lock(lock)
        let first = min(count, capacity - writeIdx)
        memcpy(storage + writeIdx, src, first)
        if first < count { memcpy(storage, src + first, count - first) }
        writeIdx = (writeIdx + count) % capacity
        available = min(available + count, capacity)
        os_unfair_lock_unlock(lock)
    }

    /// Consumer: copy out all available bytes in FIFO order. nil if empty.
    func drain() -> [UInt8]? {
        os_unfair_lock_lock(lock)
        let n = available
        guard n > 0 else { os_unfair_lock_unlock(lock); return nil }
        let start = ((writeIdx - n) % capacity + capacity) % capacity
        var out = [UInt8](repeating: 0, count: n)
        out.withUnsafeMutableBytes { dst in
            let base = dst.baseAddress!
            let first = min(n, capacity - start)
            memcpy(base, storage + start, first)
            if first < n { memcpy(base + first, storage, n - first) }
        }
        available = 0
        os_unfair_lock_unlock(lock)
        return out
    }
}
