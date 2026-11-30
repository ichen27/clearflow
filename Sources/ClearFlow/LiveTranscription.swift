import Foundation
import ClearFlowCore

/// Follow the recorder's durable PCM file. A slow connection cannot overrun an in-memory audio queue.
@MainActor final class LiveTranscription {
    private let socket: URLSessionWebSocketTask
    private let file: URL
    private var stopped = false
    private var transfer: Task<String, Error>?
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: config, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
    }()

    init?(file: URL, endpoint: String, token: String, language: String, vocabulary: String) {
        guard let base = Endpoint.validated(endpoint), !token.isEmpty,
              var parts = URLComponents(url: base.appendingPathComponent("v1/listen"), resolvingAgainstBaseURL: false) else { return nil }
        parts.scheme = base.scheme == "https" ? "wss" : "ws"
        guard let url = parts.url, let hints = try? JSONEncoder().encode(["language": language, "vocabulary": vocabulary]) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(hints.base64EncodedString(), forHTTPHeaderField: "X-ClearFlow-Hints")
        self.file = file
        socket = Self.session.webSocketTask(with: request)
        socket.resume()
        transfer = Task { try await self.stream() }
    }

    func cancel() {
        transfer?.cancel()
        socket.cancel(with: .goingAway, reason: nil)
    }

    func finish() async -> String? {
        stopped = true
        // A stalled or partial stream must yield to the complete recorded WAV.
        let deadline = Task {
            try await Task.sleep(nanoseconds: 4_000_000_000)
            cancel()
        }
        defer { deadline.cancel(); cancel() }
        return try? await transfer?.value
    }

    private func stream() async throws -> String {
        let reader = Task { try await self.receiveFinalTranscript() }
        defer { reader.cancel(); socket.cancel(with: .normalClosure, reason: nil) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var start: UInt64?
        var sent: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let final = stopped ? try WAVChunks(url: file) : nil
            if start == nil { start = try final?.dataOffset ?? Self.pcmStart(in: handle) }
            if let start {
                if let final, start != final.dataOffset { throw WAVChunks.Failure.invalid }
                let available: UInt64
                if let final { available = UInt64(final.frames) * 2 }
                else {
                    let size = try handle.seekToEnd()
                    available = size > start ? (size - start) / 2 * 2 : 0
                }
                guard sent <= available else { throw WAVChunks.Failure.invalid }
                if available > sent {
                    try handle.seek(toOffset: start + sent)
                    let count = Int(min(available - sent, 32000))
                    guard let pcm = try handle.read(upToCount: count), pcm.count == count else { throw WAVChunks.Failure.invalid }
                    try await socket.send(.data(pcm))
                    sent += UInt64(count)
                    continue
                }
                if final != nil { break }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await socket.send(.string(#"{"type":"CloseStream"}"#))
        let (text, duration) = try await reader.value
        // Metadata acknowledges the audio processed. Never insert a partial prefix on disconnect.
        guard !text.isEmpty, abs(duration - Double(sent) / 32000) < 0.1 else { throw WAVChunks.Failure.invalid }
        return text
    }

    /// RIFF lengths may be placeholders until AVAudioRecorder closes the file.
    private static func pcmStart(in handle: FileHandle) throws -> UInt64? {
        try handle.seek(toOffset: 0)
        guard let data = try handle.read(upToCount: 8192), data.count >= 12,
              data.prefix(4) == Data("RIFF".utf8), data[8..<12] == Data("WAVE".utf8) else { return nil }
        var offset = 12
        while offset + 8 <= data.count {
            if data[offset..<offset+4] == Data("data".utf8) { return UInt64(offset + 8) }
            let length = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))) }
            offset += 8 + length + length % 2
        }
        return nil
    }

    private func receiveFinalTranscript() async throws -> (String, Double) {
        var segments: [String] = []
        while true {
            let data: Data
            switch try await socket.receive() {
            case .string(let message): data = Data(message.utf8)
            case .data(let message): data = message
            @unknown default: throw WAVChunks.Failure.invalid
            }
            let event = try JSONDecoder().decode(Event.self, from: data)
            if event.type == "Results", event.is_final == true, let words = event.channel?.alternatives.first?.transcript, !words.isEmpty {
                segments.append(words)
            } else if event.type == "Metadata", let duration = event.duration {
                return (segments.joined(separator: " "), duration)
            } else if event.type == "Error" { throw WAVChunks.Failure.invalid }
        }
    }

    private struct Event: Decodable {
        struct Channel: Decodable {
            struct Alternative: Decodable { let transcript: String }
            let alternatives: [Alternative]
        }
        let type: String
        let is_final: Bool?
        let channel: Channel?
        let duration: Double?
    }
}
