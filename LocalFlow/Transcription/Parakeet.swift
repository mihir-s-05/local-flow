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

/// A Parakeet TDT 0.6B build from FluidInference's Core ML conversions. English is v2 (6-bit encoder), the most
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

        // FluidAudio rejects clips under a second; pad short ones with silence like the Whisper path does.
        var samples = request.samples
        let minimum = Int(AudioRecorder.sampleRate * 1.1)
        if samples.count < minimum { samples.append(contentsOf: [Float](repeating: 0, count: minimum - samples.count)) }

        // v3 and Ultra bias decoding toward the dictionary words (v2 has no such hook; the spelling pass still runs after).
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
        if accelerator == .neuralEngine { ParakeetEngine.shared.preload() } else { LocalWhisper.shared.preload() }
    }
}
