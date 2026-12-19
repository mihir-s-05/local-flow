import Foundation

struct TranscriptionRequest {
    let samples: [Float]          // 16 kHz mono
    let wav: Data                 // same audio as 16-bit WAV, for HTTP uploads
    let vocabulary: Vocabulary
    let language: String          // "auto" or an ISO 639-1 code
    var duration: Double { Double(samples.count) / AudioRecorder.sampleRate }
}

struct TranscriptionResult {
    let text: String
    let engine: String
}

enum TranscriptionError: LocalizedError {
    case noAPIKey(String)
    case http(status: Int, body: String)
    case network(Error)
    case badResponse(String)
    case modelMissing(String)
    case neuralEngineModelMissing
    case modelFailed(String)
    case cancelled
    case allFailed(primary: Error, fallback: Error?)

    /// Whether another attempt at the same provider could succeed. A 429 for an exhausted key is final: retrying
    /// only delays the fallback (three tries cost ~4.5 s per dictation).
    var isRetryable: Bool {
        switch self {
        case .network: return true
        case .http(let status, _): return status == 408 || status == 409 || status == 425 || (status == 429 && !isOutOfCredits) || status >= 500
        case .badResponse: return true
        default: return false
        }
    }

    /// OpenAI: 429 + `insufficient_quota`; other services word it as quota/billing/credits.
    var isOutOfCredits: Bool {
        guard case .http(let status, let body) = self, status == 429 || status == 402 else { return false }
        let text = body.lowercased()
        return status == 402 || text.contains("insufficient_quota") || text.contains("quota") || text.contains("billing")
            || text.contains("credit")
    }

    var errorDescription: String? {
        switch self {
        case .noAPIKey(let provider): return "No API key for \(provider). Add one in Settings → Transcription."
        case .http(let status, let body):
            // Bodies are usually JSON or an HTML error page; neither belongs in the bar.
            var detail = String(body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
            if detail.hasPrefix("{") || detail.hasPrefix("<") || detail.hasPrefix("[") { detail = "" }
            // Gemini answers a bad key with 400 + "API key not valid" / API_KEY_INVALID rather than 401.
            if status == 401 || status == 403 || body.contains("API_KEY_INVALID")
                || body.localizedCaseInsensitiveContains("api key not valid")
                || body.localizedCaseInsensitiveContains("invalid api key") {
                return "the API key was rejected"
            }
            if isOutOfCredits { return "the key is out of credits" }
            if status == 429 { return "rate limited" }
            if status >= 500 { return "the service is down (HTTP \(status))" }
            return "server error \(status)" + (detail.isEmpty ? "" : ": \(detail)")
        case .network(let error):
            switch (error as? URLError)?.code {
            case .notConnectedToInternet?, .networkConnectionLost?, .cannotFindHost?, .cannotConnectToHost?,
                 .dnsLookupFailed?, .internationalRoamingOff?, .dataNotAllowed?:
                return "no internet connection"
            case .timedOut?: return "the request timed out"
            default: return error.localizedDescription
            }
        case .badResponse(let why): return "Unexpected response: \(why)"
        case .modelMissing(let title):
            if WhisperModel.allIncludingCustom.contains(where: { $0.isDownloaded }) {
                return "Whisper \(title) isn't downloaded. Pick a downloaded model in Settings → Transcription."
            }
            return "No local Whisper model downloaded yet. Pick one in Settings → Transcription."
        case .neuralEngineModelMissing:
            return "No Neural Engine model downloaded yet. Download one in Settings → Transcription, or switch Run on to GPU."
        case .modelFailed(let why): return "Local model failed: \(why)"
        case .cancelled: return "Cancelled"
        case .allFailed(let primary, let fallback):
            if let fallback { return "\(primary.localizedDescription) Fallback also failed: \(fallback.localizedDescription)" }
            return primary.localizedDescription
        }
    }
}

/// Anything that turns audio into text. Add a provider by conforming to this and registering it in `CloudProviderID`.
protocol TranscriptionProvider {
    var name: String { get }
    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult
}

/// Shared HTTP helpers for cloud providers.
enum HTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300  // a 5-minute part of a long file takes a while to upload and transcribe
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw TranscriptionError.badResponse("not HTTP") }
            if !(200..<300).contains(http.statusCode) {
                throw TranscriptionError.http(status: http.statusCode, body: String(decoding: data.prefix(2000), as: UTF8.self))
            }
            return (data, http)
        } catch let error as TranscriptionError {
            throw error
        } catch {
            if (error as? URLError)?.code == .cancelled { throw TranscriptionError.cancelled }
            throw TranscriptionError.network(error)
        }
    }

    static func json(_ data: Data) throws -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranscriptionError.badResponse("not JSON")
        }
        return obj
    }

    struct Multipart {
        let boundary = "LocalFlow-\(UUID().uuidString)"
        private var body = Data()

        mutating func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }

        mutating func file(_ name: String, filename: String, mime: String, data: Data) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
            body.append(data)
            body.append("\r\n".data(using: .utf8)!)
        }

        func finish() -> Data {
            var out = body
            out.append("--\(boundary)--\r\n".data(using: .utf8)!)
            return out
        }

        var contentType: String { "multipart/form-data; boundary=\(boundary)" }
    }
}
