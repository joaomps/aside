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

/// Live recap (Stage 7): a low-latency streaming ASR over the system track, plus streaming
/// Sortformer (4 speakers, ~1 s latency) for a live "who's talking" label. The transcript's
/// speaker labels still come from the offline pass at stop. Off the hot path — the tap only
/// enqueues; a pump task drains the queue and runs the models.
@MainActor
final class LiveRecap {
    let queue = PCMQueue()                  // tap's onPCM enqueues here (Sendable)
    var onText: ((String) -> Void)?

    private var manager: (any StreamingAsrManager)?
    private var pumpTask: Task<Void, Never>?
    private var speaker: Int?               // Sortformer index of the latest active speaker
    private var lastText = ""

    /// "Speaker 2 · …tail" — the bar shows the last 72 chars, so keep the label inside them.
    private func emit() {
        guard !lastText.isEmpty else { return }
        onText?((speaker.map { "Speaker \($0 + 1) · " } ?? "") + lastText.suffix(60))
    }

    func start() {
        guard manager == nil else { return }
        let mgr: any StreamingAsrManager = SpeechEngines.key().hasPrefix("nemotron")
            ? StreamingUnifiedAsrManager(config: NemotronEngine.config(language: SpeechEngines.language),
                                         encoderPrecision: .fp16)       // multilingual, ~2 s latency
            : StreamingModelVariant.parakeetEou160ms.createManager()   // English, 120M, ~160 ms
        manager = mgr
        let queue = self.queue
        pumpTask = Task { [weak self] in
            do { try await mgr.loadModels() }
            catch { DebugLog.log("recap: model load failed \(error)"); return }
            await mgr.setPartialTranscriptCallback { text in
                Task { @MainActor in self?.lastText = text; self?.emit() }
            }
            let diar = await Self.loadSortformer()
            let converter = AudioConverter()
            DebugLog.log("recap: streaming started (speakers: \(diar != nil))")
            while !Task.isCancelled {
                let buffers = queue.drainAll()
                for b in buffers {
                    try? await mgr.appendAudio(b)
                    if let diar, let samples = try? converter.resampleBuffer(b),
                       let u = try? diar.process(samples: samples, sourceSampleRate: 16_000),
                       let latest = (u.finalizedSegments + u.tentativeSegments).max(by: { $0.endFrame < $1.endFrame }) {
                        await MainActor.run {
                            guard let self, self.speaker != latest.speakerIndex else { return }
                            self.speaker = latest.speakerIndex
                            self.emit()
                        }
                    }
                }
                if !buffers.isEmpty { try? await mgr.processBufferedAudio() }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    /// Optional: on failure the recap keeps working without the speaker label.
    private nonisolated static func loadSortformer() async -> SortformerDiarizer? {
        do {
            let d = SortformerDiarizer(config: .balancedV2_1)  // best AMI quality at ~1 s latency
            d.initialize(models: try await SortformerModels.loadFromHuggingFace(config: .balancedV2_1))
            return d
        } catch {
            DebugLog.log("recap: sortformer load failed \(error)")
            return nil
        }
    }

    /// Returns the model-cleanup task so callers can wait for its memory to be freed
    /// before loading the batch engine.
    @discardableResult
    func stop() -> Task<Void, Never> {
        pumpTask?.cancel()
        pumpTask = nil
        _ = queue.drainAll()
        let mgr = manager
        manager = nil
        speaker = nil; lastText = ""
        DebugLog.log("recap: stopped")
        return Task { await mgr?.cleanup() }
    }
}

// StreamingUnifiedAsrManager already has every StreamingAsrManager requirement.
extension StreamingUnifiedAsrManager: @retroactive StreamingAsrManager {}
