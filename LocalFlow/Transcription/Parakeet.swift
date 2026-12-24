import AVFoundation
import Combine
import CoreML
import FluidAudio
import Foundation

/// Where local transcription runs: Whisper (whisper.cpp + Metal) on the GPU, or Parakeet (Core ML) on the Neural Engine.
enum LocalAccelerator: String, CaseIterable, Identifiable {
    case gpu, neuralEngine
    var id: String { rawValue }
    var title: String { self == .gpu ? "GPU" : "Neural Engine" }
}

/// A Parakeet TDT 0.6B build from FluidInference's Core ML conversions. English is v2 (6-bit LUT encoder), the most
/// accurate and fastest on English. Multilingual is Ultra, moondream's full-precision post-training of v3 (int8
/// per-channel encoder): same 25 languages and speed as v3, fewer errors everywhere. Measured on an M4 Max, full
/// LibriSpeech, Neural Engine: v2 2.00 / 3.35 % (clean / other), Ultra 1.98 / 3.56 %, v3 2.15 / 3.71 %.
struct ParakeetModel: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let bytes: Int64
    let version: AsrModelVersion
    let precision: ParakeetEncoderPrecision
    /// ISO 639-1 codes it can transcribe.
    let languages: Set<String>

    static let all: [ParakeetModel] = [
        ParakeetModel(id: "parakeet-tdt-0.6b-v2", title: "English", detail: "Parakeet v2. The most accurate on English.",
                      bytes: 465_000_000, version: .v2, precision: .int8, languages: ["en"]),
        ParakeetModel(id: "parakeet-ultra", title: "Multilingual", detail: "Parakeet Ultra. English and 24 European languages.",
                      bytes: 632_000_000, version: .ultra, precision: .int8,
                      languages: ["en", "es", "fr", "de", "bg", "hr", "cs", "da", "nl", "et", "fi", "el", "hu", "it",
                                  "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "sv", "ru", "uk"]),
    ]

    static let recommended = all[0]

    var sizeText: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    func supports(language: String) -> Bool { language == "auto" || languages.contains(language) }

    /// FluidAudio keeps each version in a folder named after its Hugging Face repo; we root that folder in our own
    /// Models directory so Remove All Data and Delete reach it.
    var directory: URL {
        let base = WhisperModel.directory.appendingPathComponent("Parakeet", isDirectory: true)
        return base.appendingPathComponent(AsrModels.defaultCacheDirectory(for: version).lastPathComponent, isDirectory: true)
    }

    var isDownloaded: Bool { AsrModels.modelsExist(at: directory, version: version, encoderPrecision: precision) }

    static func named(_ id: String) -> ParakeetModel { all.first { $0.id == id } ?? recommended }

    /// The selected model, or the first downloaded one if the selection isn't on disk.
    static var active: ParakeetModel {
        let selected = named(AppSettings.shared.parakeetModelID)
        if selected.isDownloaded { return selected }
        return all.first { $0.isDownloaded } ?? selected
    }
}

/// Downloads a Parakeet model through FluidAudio, which also compiles it for the Neural Engine. That compile is the
/// slow part of a first load, so it happens here rather than on the first dictation.
@MainActor
final class ParakeetDownloader: ObservableObject {
    static let shared = ParakeetDownloader()

    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var phase: [String: String] = [:]
    @Published private(set) var errors: [String: String] = [:]
    @Published var installedVersion = 0

    private var tasks: [String: Task<Void, Never>] = [:]

    func isDownloading(_ model: ParakeetModel) -> Bool { tasks[model.id] != nil }

    func download(_ model: ParakeetModel) {
        guard tasks[model.id] == nil, !model.isDownloaded else { return }
        let id = model.id
        errors[id] = nil
        progress[id] = 0
        phase[id] = "Downloading…"
        tasks[id] = Task {
            do {
                try FileManager.default.createDirectory(at: model.directory, withIntermediateDirectories: true)
                try await AsrModels.download(to: model.directory, version: model.version, encoderPrecision: model.precision,
                                             encoderComputeUnits: .cpuAndNeuralEngine) { update in
                    Task { @MainActor in
                        guard self.tasks[id] != nil else { return }
                        self.progress[id] = update.fractionCompleted
                        if case .compiling = update.phase { self.phase[id] = "Optimizing for the Neural Engine…" }
                    }
                }
                try Task.checkCancellation()
                if !ParakeetModel.named(AppSettings.shared.parakeetModelID).isDownloaded {
                    AppSettings.shared.parakeetModelID = id
                }
                ParakeetEngine.shared.preload()
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: model.directory)
            } catch {
                errors[id] = error.localizedDescription
            }
            tasks[id] = nil
            progress[id] = nil
            phase[id] = nil
            installedVersion += 1
        }
    }

    func cancel(_ model: ParakeetModel) {
        tasks[model.id]?.cancel()
        tasks[model.id] = nil
        progress[model.id] = nil
        phase[model.id] = nil
    }

    func delete(_ model: ParakeetModel) {
        cancel(model)
        Task {
            await ParakeetEngine.shared.unload(model)
            try? FileManager.default.removeItem(at: model.directory)
            installedVersion += 1
            if AppSettings.shared.parakeetModelID == model.id, let next = ParakeetModel.all.first(where: { $0.isDownloaded }) {
                AppSettings.shared.parakeetModelID = next.id
            }
        }
    }
}

/// On-ANE Silero VAD via FluidAudio (`VadManager`). Trims leading and trailing silence and short-circuits
/// silent hotkey presses before Parakeet runs. Fails open if the VAD model hasn't been fetched yet.
final class ParakeetVAD: @unchecked Sendable {
    static let shared = ParakeetVAD()

    private let loader = Loader()

    static var directory: URL {
        WhisperModel.directory
            .appendingPathComponent("Parakeet", isDirectory: true)
            .appendingPathComponent("VAD", isDirectory: true)
    }

    func preload() {
        Task { _ = try? await loader.manager() }
    }

    /// Returns trimmed samples (preserving internal pauses and 250 ms outer padding), `nil` when VAD
    /// confirms no speech in a clip ≥ 0.5 s, or the original samples if VAD is unavailable.
    func trimSilence(_ samples: [Float]) async -> [Float]? {
        guard samples.count >= VadManager.chunkSize else { return samples }
        guard let vad = try? await loader.manager() else { return samples }
        do {
            let segments = try await vad.segmentSpeech(samples, config: .default)
            guard let first = segments.first, let last = segments.last else {
                // Only drop clips long enough for at least two 256 ms VAD frames.
                return samples.count >= Int(AudioRecorder.sampleRate * 0.5) ? nil : samples
            }
            let pad = Int(AudioRecorder.sampleRate * 0.25)
            let start = max(0, first.startSample(sampleRate: VadManager.sampleRate) - pad)
            let end = min(samples.count, last.endSample(sampleRate: VadManager.sampleRate) + pad)
            guard end > start else { return samples }
            return Array(samples[start..<end])
        } catch {
            return samples
        }
    }

    private actor Loader {
        private var cached: VadManager?
        private var pending: Task<VadManager, Error>?

        func manager() async throws -> VadManager {
            if let cached { return cached }
            if let pending { return try await pending.value }
            let task = Task {
                try FileManager.default.createDirectory(at: ParakeetVAD.directory, withIntermediateDirectories: true)
                let config = VadConfig(defaultThreshold: 0.6, computeUnits: .cpuAndNeuralEngine)
                return try await VadManager(config: config, modelDirectory: ParakeetVAD.directory)
            }
            pending = task
            defer { pending = nil }
            let loaded = try await task.value
            cached = loaded
            return loaded
        }
    }
}

/// Live streaming preview on the Neural Engine using Parakeet EOU (`StreamingEouAsrManager`, 320 ms chunks).
/// Runs while the user is speaking so partial words appear in the pill; releasing the key still runs the active
/// high-accuracy Parakeet model (`v2` / `ultra`) for the final paste.
@MainActor
final class ParakeetStreamingPreview: ObservableObject {
    static let shared = ParakeetStreamingPreview()

    @Published private(set) var progress: Double?
    @Published private(set) var phase: String?
    @Published private(set) var error: String?
    @Published var installedVersion = 0

    private var downloadTask: Task<Void, Never>?
    private var downloadGeneration: UInt64 = 0
    private let session = Session()

    nonisolated static var directory: URL {
        WhisperModel.directory
            .appendingPathComponent("Parakeet", isDirectory: true)
            .appendingPathComponent("EOU", isDirectory: true)
    }

    nonisolated private static var modelDirectory: URL {
        directory.appendingPathComponent(Repo.parakeetEou320.folderName, isDirectory: true)
    }

    var isDownloaded: Bool {
        let dir = Self.modelDirectory
        return ModelNames.ParakeetEOU.requiredModels.allSatisfy {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    func preload() {
        guard isDownloaded else { return }
        Task { await session.preload() }
    }

    func download() {
        guard downloadTask == nil, !isDownloaded else { return }
        downloadGeneration &+= 1
        let gen = downloadGeneration
        error = nil
        progress = 0
        phase = "Downloading…"
        downloadTask = Task {
            do {
                try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
                let config = MLModelConfiguration()
                config.computeUnits = .cpuAndNeuralEngine
                let manager = StreamingEouAsrManager(configuration: config, chunkSize: .ms320)
                try await manager.loadModels(to: Self.directory, configuration: config) { update in
                    Task { @MainActor in
                        guard self.downloadGeneration == gen, self.downloadTask != nil else { return }
                        self.progress = update.fractionCompleted
                        if case .compiling = update.phase { self.phase = "Optimizing for the Neural Engine…" }
                    }
                }
                try Task.checkCancellation()
                guard self.downloadGeneration == gen else { return }
                await session.install(manager)
            } catch is CancellationError {
                if self.downloadGeneration == gen {
                    try? FileManager.default.removeItem(at: Self.directory)
                }
            } catch {
                if self.downloadGeneration == gen {
                    self.error = error.localizedDescription
                }
            }
            if self.downloadGeneration == gen {
                downloadTask = nil
                progress = nil
                phase = nil
                installedVersion += 1
            }
        }
    }

    func cancel() {
        downloadTask?.cancel()
        downloadTask = nil
        progress = nil
        phase = nil
    }

    func delete() {
        downloadGeneration &+= 1
        cancel()
        Task {
            await session.unload()
            try? FileManager.default.removeItem(at: Self.directory)
            installedVersion += 1
        }
    }

    func startSession(onPartial: @escaping @MainActor @Sendable (String) -> Void) {
        guard isDownloaded else { return }
        let stream = session.beginStream(onPartial: onPartial)
        _ = stream
    }

    nonisolated func feed(_ buffer: AVAudioPCMBuffer) {
        session.yield(buffer)
    }

    func stopSession() {
        session.endStream()
    }

    /// Serializes EOU model lifecycle and FIFO audio buffer streaming off the main actor.
    private final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var continuation: AsyncStream<AVAudioPCMBuffer>.Continuation?
        private var consumer: Task<Void, Never>?
        private let store = ManagerStore()

        private func isCurrent(_ gen: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return generation == gen
        }

        func preload() async {
            _ = try? await store.manager()
        }

        func install(_ manager: StreamingEouAsrManager) async {
            await store.install(manager)
        }

        func unload() async {
            lock.lock()
            generation &+= 1
            let cont = continuation
            let task = consumer
            continuation = nil
            consumer = nil
            lock.unlock()
            cont?.finish()
            task?.cancel()
            await task?.value
            await store.unload()
        }

        @discardableResult
        func beginStream(onPartial: @escaping @MainActor @Sendable (String) -> Void) -> Bool {
            lock.lock()
            generation &+= 1
            let gen = generation
            let prevCont = continuation
            let prevTask = consumer
            var cont: AsyncStream<AVAudioPCMBuffer>.Continuation?
            let stream = AsyncStream<AVAudioPCMBuffer>(bufferingPolicy: .bufferingNewest(32)) { cont = $0 }
            let task = Task { [store, weak self] in
                await prevTask?.value
                guard !Task.isCancelled, self?.isCurrent(gen) == true else { return }
                guard let manager = try? await store.manager() else { return }
                guard !Task.isCancelled, self?.isCurrent(gen) == true else { return }
                await manager.reset()
                await manager.setPartialCallback { [weak self] text in
                    guard self?.isCurrent(gen) == true else { return }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    Task { @MainActor in onPartial(trimmed) }
                }
                await manager.setEouCallback { [weak self] _ in
                    guard self?.isCurrent(gen) == true else { return }
                    Task { try? await manager.rearm(keepTranscript: true) }
                }
                for await buffer in stream {
                    if Task.isCancelled || self?.isCurrent(gen) != true { break }
                    _ = try? await manager.process(audioBuffer: buffer)
                }
                await manager.reset()
            }
            continuation = cont
            consumer = task
            lock.unlock()
            prevCont?.finish()
            prevTask?.cancel()
            return true
        }

        func yield(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            let cont = continuation
            lock.unlock()
            cont?.yield(buffer)
        }

        func endStream() {
            lock.lock()
            generation &+= 1
            let cont = continuation
            let task = consumer
            continuation = nil
            // Keep `consumer` tracked so an immediate `beginStream()` awaits its reset before starting a new session.
            lock.unlock()
            cont?.finish()
            task?.cancel()
        }

        private actor ManagerStore {
            private var cached: StreamingEouAsrManager?
            private var pending: Task<StreamingEouAsrManager, Error>?

            func install(_ manager: StreamingEouAsrManager) {
                cached = manager
            }

            func unload() async {
                pending?.cancel()
                pending = nil
                if let cached { await cached.cleanup() }
                cached = nil
            }

            func manager() async throws -> StreamingEouAsrManager {
                if let cached { return cached }
                if let pending { return try await pending.value }
                let task = Task {
                    let config = MLModelConfiguration()
                    config.computeUnits = .cpuAndNeuralEngine
                    let m = StreamingEouAsrManager(configuration: config, chunkSize: .ms320)
                    try await m.loadModels(from: ParakeetStreamingPreview.modelDirectory)
                    return m
                }
                pending = task
                defer { pending = nil }
                let loaded = try await task.value
                cached = loaded
                return loaded
            }
        }
    }
}

/// Parakeet TDT on the Neural Engine via FluidAudio. Every Core ML component except the CPU-only mel preprocessor is
/// pinned to `.cpuAndNeuralEngine`, so nothing is dispatched to the GPU.
final class ParakeetEngine: TranscriptionProvider, @unchecked Sendable {  // mutable state is behind readyLock or the Loader actor
    static let shared = ParakeetEngine()

    var name: String { "Parakeet \(ParakeetModel.active.title) (Neural Engine)" }
    /// Called on the main thread with `true` while a dictation waits for the model to load, then `false`.
    var onModelLoading: ((Bool) -> Void)?

    private let loader = Loader()
    private let readyLock = NSLock()
    private var readyModelID: String?
    fileprivate func setReady(_ id: String?) { readyLock.lock(); readyModelID = id; readyLock.unlock() }
    func isReady(_ model: ParakeetModel) -> Bool { readyLock.lock(); defer { readyLock.unlock() }; return readyModelID == model.id }

    func preload() {
        let model = ParakeetModel.active
        guard model.isDownloaded else { return }
        Task { _ = try? await loader.manager(for: model, engine: self) }
    }

    func unload(_ model: ParakeetModel) async {
        await loader.unload(model.id, engine: self)
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        let model = ParakeetModel.active
        guard model.isDownloaded else { throw TranscriptionError.neuralEngineModelMissing }
        let needsLoad = !isReady(model)
        if needsLoad { DispatchQueue.main.async { self.onModelLoading?(true) } }
        let manager: AsrManager
        do {
            manager = try await loader.manager(for: model, engine: self)
            if needsLoad { DispatchQueue.main.async { self.onModelLoading?(false) } }
        } catch {
            if needsLoad { DispatchQueue.main.async { self.onModelLoading?(false) } }
            throw TranscriptionError.modelFailed(error.localizedDescription)
        }

        // Optional on-ANE Silero VAD trims dead air and short-circuits silent presses before running the encoder.
        var samples = request.samples
        if AppSettings.shared.parakeetVadEnabled {
            guard let trimmed = await ParakeetVAD.shared.trimSilence(samples) else {
                return TranscriptionResult(text: "", engine: "Parakeet \(model.title) (Neural Engine)")
            }
            samples = trimmed
        }

        // FluidAudio rejects clips under a second; pad short ones with silence like the Whisper path does.
        let minimum = Int(AudioRecorder.sampleRate * 1.1)
        if samples.count < minimum { samples.append(contentsOf: [Float](repeating: 0, count: minimum - samples.count)) }

        // v3 and Ultra bias decoding toward the dictionary words (v2 has no such hook; the spelling pass still runs after).
        // `Vocabulary.terms` already includes each rule's target spelling; avoid passing `rule.heard` as aliases since
        // FluidAudio's TDT vocabulary bias boosts aliases as emitted surface forms.
        var language: Language?
        if model.version.isV3Family {
            await manager.setCustomVocabulary(request.vocabulary.terms.map { CustomVocabularyTerm(text: $0) })
            language = Language(rawValue: request.language)
        }
        var state = TdtDecoderState.make(decoderLayers: model.version.decoderLayers)
        do {
            let result = try await manager.transcribe(samples, decoderState: &state, language: language)
            return TranscriptionResult(text: result.text, engine: "Parakeet \(model.title) (Neural Engine)")
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
            throw TranscriptionError.modelFailed(error.localizedDescription)
        }
    }

    /// Loads one model at a time and keeps it warm; a second request for the same model waits on the first load.
    private actor Loader {
        private var manager: AsrManager?
        private var modelID: String?
        private var pending: (id: String, task: Task<AsrManager, Error>)?

        func manager(for model: ParakeetModel, engine: ParakeetEngine) async throws -> AsrManager {
            if let manager, modelID == model.id { return manager }
            if let pending, pending.id == model.id { return try await pending.task.value }
            if let old = manager { await old.cleanup() }
            manager = nil
            modelID = nil
            engine.setReady(nil)
            let task = Task { try await Self.load(model) }
            pending = (model.id, task)
            defer { if pending?.id == model.id { pending = nil } }
            let loaded = try await task.value
            manager = loaded
            modelID = model.id
            engine.setReady(model.id)
            return loaded
        }

        func unload(_ id: String, engine: ParakeetEngine) async {
            guard modelID == id, let manager else { return }
            await manager.cleanup()
            self.manager = nil
            modelID = nil
            engine.setReady(nil)
        }

        private static func load(_ model: ParakeetModel) async throws -> AsrManager {
            let configuration = AsrModels.defaultConfiguration()
            configuration.computeUnits = .cpuAndNeuralEngine
            // loadLocal never touches the network (AsrModels.load can re-check the Hugging Face repo).
            let models = try AsrModels.loadLocal(from: model.directory, version: model.version, configuration: configuration,
                                                 encoderPrecision: model.precision, encoderComputeUnits: .cpuAndNeuralEngine)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return manager
        }
    }
}

/// The local engine the settings pick: Whisper on the GPU or Parakeet on the Neural Engine.
enum LocalEngine {
    static var accelerator: LocalAccelerator { AppSettings.shared.localAccelerator }

    static var current: TranscriptionProvider {
        accelerator == .neuralEngine ? ParakeetEngine.shared : LocalWhisper.shared
    }

    /// "Whisper Best" / "Parakeet English".
    static var modelTitle: String {
        accelerator == .neuralEngine ? "Parakeet \(ParakeetModel.active.title)" : "Whisper \(WhisperModel.active.title)"
    }

    static var isDownloaded: Bool {
        accelerator == .neuralEngine ? ParakeetModel.active.isDownloaded : WhisperModel.active.isDownloaded
    }

    static var isReady: Bool {
        accelerator == .neuralEngine ? ParakeetEngine.shared.isReady(ParakeetModel.active) : LocalWhisper.shared.isReady(WhisperModel.active)
    }

    static func preload() {
        if accelerator == .neuralEngine {
            ParakeetEngine.shared.preload()
            if AppSettings.shared.parakeetVadEnabled { ParakeetVAD.shared.preload() }
            if AppSettings.shared.parakeetLivePreview {
                Task { @MainActor in ParakeetStreamingPreview.shared.preload() }
            }
        } else {
            LocalWhisper.shared.preload()
        }
    }
}
