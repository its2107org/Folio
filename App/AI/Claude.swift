import Foundation
import UIKit

import Network

/// Whether there's a usable internet connection right now (no signal, airplane mode and so on).
final class NetworkWatch: @unchecked Sendable {
    static let shared = NetworkWatch()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var _online = true
    var online: Bool { lock.lock(); defer { lock.unlock() }; return _online }
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock(); self._online = path.status == .satisfied; self.lock.unlock()
        }
        monitor.start(queue: DispatchQueue(label: "folio.network"))
    }
}

enum AssistantError: LocalizedError {
    case noKey, badKey, noCredit, busy, offline, dropped, declined, unfinished, unavailable(String), other(String)

    var errorDescription: String? {
        switch self {
        case .noKey: "Add your Claude key in Folio's settings, or turn on Apple Intelligence to use the built-in model."
        case .badKey: "Your Claude key isn't working. Check it in Folio's settings."
        case .noCredit: "Your Claude account is out of credit. Top it up at platform.claude.com."
        case .busy: "Claude is busy right now. Try again in a moment."
        case .offline: "No internet connection. Switch the assistant to \"On this device\" in settings to use it offline."
        case .dropped: "The connection dropped. Try again."
        case .declined: "The assistant wasn't able to answer that one."
        case .unfinished: "The assistant's answer was cut short. Try again."
        case .unavailable(let why): why
        case .other(let m): m
        }
    }

    /// The connection, not Claude, is the problem: the built-in model can take over.
    var isConnection: Bool {
        switch self { case .offline, .dropped: true; default: false }
    }
}

/// Talks to Claude directly from the device with the owner's own key.
enum Claude {
    static let answerModel = "claude-sonnet-5-6"
    static let notesModel = "claude-haiku-5-5"
    private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30 // a dead plane or café Wi-Fi shouldn't leave you waiting
        c.timeoutIntervalForResource = 300
        return URLSession(configuration: c)
    }()

    private static func request(_ body: [String: Any], key: String, stream: Bool) throws -> URLRequest {
        var r = URLRequest(url: endpoint)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.setValue(key, forHTTPHeaderField: "x-api-key")
        r.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        var b = body
        if (b["model"] as? String) == answerModel {
            // If Claude declines, let the service retry on a suitable model instead of failing.
            r.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            b["fallbacks"] = "default"
        }
        if stream { b["stream"] = true }
        r.httpBody = try JSONSerialization.data(withJSONObject: b)
        return r
    }

    private static func body(model: String, system: String, prompt: String, maxTokens: Int, effort: String) -> [String: Any] {
        [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": [["role": "user", "content": prompt]],
            "output_config": ["effort": effort]
        ]
    }

    /// One complete answer. An empty one, or one cut off at `maxTokens`, is an error, never returned as if finished.
    static func complete(model: String, system: String, prompt: String, maxTokens: Int = 1200, effort: String = "low") async throws -> String {
        guard let key = KeyStore.claudeKey else { throw AssistantError.noKey }
        var req = try request(body(model: model, system: system, prompt: prompt, maxTokens: maxTokens, effort: effort), key: key, stream: false)
        // Nothing comes back until the whole answer is written, so the 30-second "no news" limit is too short
        // for a long one (such as the roomier second try at chapter notes).
        req.timeoutInterval = max(30, Double(maxTokens) / 50)
        for attempt in 0..<3 {
            let (data, response): (Data, URLResponse)
            do { (data, response) = try await session.data(for: req) } catch { try mapNetwork(error, attempt: attempt); continue }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                if (json["stop_reason"] as? String) == "refusal" { throw AssistantError.declined }
                let blocks = json["content"] as? [[String: Any]] ?? []
                let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
                guard json["stop_reason"] as? String == "end_turn",
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AssistantError.unfinished }
                return text
            }
            if try await shouldRetry(status: status, json: json, attempt: attempt) { continue }
        }
        throw AssistantError.busy
    }

    /// An answer that appears as it's written. Calls `update` with the text so far.
    static func stream(model: String, system: String, prompt: String, maxTokens: Int = 1500, effort: String = "low",
                       update: @MainActor @escaping (String) -> Void) async throws -> String {
        guard let key = KeyStore.claudeKey else { throw AssistantError.noKey }
        let req = try request(body(model: model, system: system, prompt: prompt, maxTokens: maxTokens, effort: effort), key: key, stream: true)
        let background = await MainActor.run { UIApplication.shared.beginBackgroundTask(withName: "Folio assistant") }
        defer { Task { @MainActor in UIApplication.shared.endBackgroundTask(background) } }
        for attempt in 0..<3 {
            let bytes: URLSession.AsyncBytes, response: URLResponse
            do { (bytes, response) = try await session.bytes(for: req) } catch { try mapNetwork(error, attempt: attempt); continue }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status != 200 {
                var raw = Data()
                for try await b in bytes { raw.append(b); if raw.count > 20_000 { break } }
                let json = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] ?? [:]
                if try await shouldRetry(status: status, json: json, attempt: attempt) { continue }
                throw AssistantError.busy
            }
            var text = ""
            var stopReason: String?
            var lastPush = Date.distantPast
            do {
                for try await line in bytes.lines {
                    guard line.hasPrefix("data:") else { continue }
                    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    guard let d = payload.data(using: .utf8), let event = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
                    switch event["type"] as? String {
                    case "content_block_delta":
                        if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta", let t = delta["text"] as? String {
                            text += t
                            if Date().timeIntervalSince(lastPush) > 0.05 {
                                lastPush = Date()
                                let snapshot = text
                                await update(snapshot)
                            }
                        }
                    case "message_delta":
                        if let reason = (event["delta"] as? [String: Any])?["stop_reason"] as? String { stopReason = reason }
                        if stopReason == "refusal", text.isEmpty { throw AssistantError.declined }
                    case "error":
                        let message = ((event["error"] as? [String: Any])?["message"] as? String) ?? ""
                        if text.isEmpty { throw AssistantError.other(message.isEmpty ? "Claude stopped unexpectedly." : message) }
                    default: break
                    }
                }
            } catch let e as AssistantError { throw e } catch {
                if Task.isCancelled { throw CancellationError() }
                if text.isEmpty { try mapNetwork(error, attempt: attempt); continue }
            }
            if Task.isCancelled { throw CancellationError() }
            if text.isEmpty { throw stopReason == nil ? AssistantError.dropped : AssistantError.unfinished }
            // Say so when it stops early, rather than looking finished.
            let final = stopReason == "end_turn" ? text : text + "\n\n**This answer was cut short.** Ask again for all of it."
            await update(final)
            return final
        }
        throw AssistantError.busy
    }

    private static func mapNetwork(_ error: Error, attempt: Int) throws {
        guard let e = error as? URLError else { throw AssistantError.other(error.localizedDescription) }
        switch e.code {
        case .cancelled: throw CancellationError()
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .cannotFindHost, .dnsLookupFailed, .appTransportSecurityRequiresSecureConnection: throw AssistantError.offline
        case .networkConnectionLost, .timedOut, .cannotConnectToHost, .secureConnectionFailed, .serverCertificateUntrusted:
            // With the built-in model to fall back on, don't keep a reader waiting on a bad connection.
            if attempt >= 2 || LocalModel.isAvailable { throw AssistantError.dropped }
        default: throw AssistantError.other(e.localizedDescription)
        }
    }

    private static func shouldRetry(status: Int, json: [String: Any], attempt: Int) async throws -> Bool {
        let message = ((json["error"] as? [String: Any])?["message"] as? String) ?? ""
        switch status {
        case 401, 403: throw AssistantError.badKey
        case 400 where message.localizedCaseInsensitiveContains("credit"): throw AssistantError.noCredit
        case 429, 500...599, 529:
            if attempt >= 2 { throw AssistantError.busy }
            try await Task.sleep(for: .seconds(Double(attempt + 1) * 2))
            return true
        default:
            throw AssistantError.other(message.isEmpty ? "Claude returned an error (\(status))." : message)
        }
    }
}
