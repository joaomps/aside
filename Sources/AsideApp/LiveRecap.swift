import AVFoundation
import FluidAudio
import Foundation
import AsideCore

/// Thread-safe handoff from the tap's IO queue to the streaming-ASR pump task.
/// Bounded so a stalled pump can't grow memory without limit over a long meeting.
final class PCMQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AVAudioPCMBuffer] = []
    private let maxItems = 250

    func enqueue(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        if items.count < maxItems { items.append(buffer) }
    }

    func drainAll() -> [AVAudioPCMBuffer] {
        lock.lock(); defer { lock.unlock() }
        let out = items
        items.removeAll(keepingCapacity: true)
        return out
    }
}

/// Live recap (Stage 7): a low-latency streaming ASR over the system track. Diarization
/// stays OFF the live path (offline pass at stop). Off the hot path — feed() is cheap and
/// nonisolated; a pump task drains the queue and runs the model.
@MainActor
final class LiveRecap {
    let queue = PCMQueue()                  // tap's onPCM enqueues here (Sendable)
    var onText: ((String) -> Void)?

    private var manager: (any StreamingAsrManager)?
    private var pumpTask: Task<Void, Never>?

    func start() {
        guard manager == nil else { return }
        let mgr = StreamingModelVariant.parakeetEou160ms.createManager() // 120M, ~160ms latency
        manager = mgr
        let queue = self.queue
        pumpTask = Task { [weak self] in
            do { try await mgr.loadModels() }
            catch { DebugLog.log("recap: model load failed \(error)"); return }
            await mgr.setPartialTranscriptCallback { text in
                Task { @MainActor in self?.onText?(text) }
            }
            DebugLog.log("recap: streaming started")
            while !Task.isCancelled {
                let buffers = queue.drainAll()
                for b in buffers { try? await mgr.appendAudio(b) }
                if !buffers.isEmpty { try? await mgr.processBufferedAudio() }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    func stop() {
        pumpTask?.cancel()
        pumpTask = nil
        _ = queue.drainAll()
        let mgr = manager
        manager = nil
        Task { await mgr?.cleanup() }
        DebugLog.log("recap: stopped")
    }
}
