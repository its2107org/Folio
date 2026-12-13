import Foundation
import Observation
import UIKit
import os
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

/// Google's Gemma 4 (E4B), an optional free download that answers better offline than Apple's built-in model.
/// Downloaded once from Hugging Face into the app's own storage, then runs entirely on the device.
@MainActor
@Observable
final class GemmaModel: NSObject {
    static let shared = GemmaModel()

    static let repo = "mlx-community/gemma-4-e4b-it-4bit"
    static let approximateBytes: Int64 = 5_200_000_000

    enum State: Equatable {
        case notDownloaded
        case downloading(Double)   // 0...1
        case ready
        case failed(String)
    }

    private(set) var state: State = .notDownloaded

    /// Use Gemma instead of Apple's model whenever the device answers for itself.
    var preferred: Bool {
        get { UserDefaults.standard.bool(forKey: "gemmaPreferred") }
        set { UserDefaults.standard.set(newValue, forKey: "gemmaPreferred") }
    }

    nonisolated static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Models/gemma-4-e4b", isDirectory: true)
    }
    private nonisolated static var completeMarker: URL { directory.appendingPathComponent(".complete") }

    /// Enough memory for a 4-billion-parameter model (recent Pro iPhones and M-series iPads).
    nonisolated static var deviceCanRun: Bool { ProcessInfo.processInfo.physicalMemory >= 7_500_000_000 }

    nonisolated static var isReady: Bool { FileManager.default.fileExists(atPath: completeMarker.path) }

    /// Use it for this answer? Only when chosen, downloaded, and there's memory to spare right now.
    nonisolated static var shouldUse: Bool {
        UserDefaults.standard.bool(forKey: "gemmaPreferred") && isReady
    }

    private override init() {
        super.init()
        state = Self.isReady ? .ready : .notDownloaded
        // Give the memory back when iOS asks or the app goes to the background.
        for name in [UIApplication.didReceiveMemoryWarningNotification, UIApplication.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { await GemmaRunner.shared.unload() }
            }
        }
    }

    // MARK: Download

    private struct RemoteFile: Decodable { let path: String; let size: Int64?; let type: String }
    private var downloadTask: Task<Void, Never>?

    func download() {
        guard downloadTask == nil else { return }
        state = .downloading(0)
        downloadTask = Task { [weak self] in
            do {
                try await self?.fetchAll()
                self?.state = .ready
            } catch is CancellationError {
                self?.state = .notDownloaded
            } catch {
                self?.state = .failed("The download stopped (\(error.localizedDescription)). Try again on Wi-Fi.")
            }
            self?.downloadTask = nil
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    func remove() {
        cancelDownload()
        Task { await GemmaRunner.shared.unload() }
        try? FileManager.default.removeItem(at: Self.directory)
        state = .notDownloaded
        preferred = false
    }

    private func fetchAll() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        var excluded = Self.directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)

        let listURL = URL(string: "https://huggingface.co/api/models/\(Self.repo)/tree/main")!
        let (data, _) = try await URLSession.shared.data(from: listURL)
        let files = try JSONDecoder().decode([RemoteFile].self, from: data)
            .filter { $0.type == "file" && ($0.path.hasSuffix(".json") || $0.path.hasSuffix(".safetensors") || $0.path.hasSuffix(".jinja") || $0.path.hasSuffix(".model") || $0.path.hasSuffix(".txt")) }
        guard files.contains(where: { $0.path.hasSuffix(".safetensors") }) else { throw URLError(.badServerResponse) }
        let total = max(1, files.reduce(Int64(0)) { $0 + ($1.size ?? 0) })
        var done: Int64 = 0

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60 * 3
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config)

        for file in files {
            try Task.checkCancellation()
            let dest = Self.directory.appendingPathComponent(file.path)
            if let size = file.size, let have = (try? fm.attributesOfItem(atPath: dest.path))?[.size] as? Int64, have == size {
                done += size
                continue
            }
            let url = URL(string: "https://huggingface.co/\(Self.repo)/resolve/main/\(file.path)")!
            let before = done
            let (temp, response) = try await Self.fetch(url, session: session) { [weak self] written in
                Task { @MainActor in self?.state = .downloading(Double(before + written) / Double(total)) }
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            try? fm.removeItem(at: dest)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: temp, to: dest)
            done += file.size ?? 0
            state = .downloading(Double(done) / Double(total))
        }
        fm.createFile(atPath: Self.completeMarker.path, contents: Data())
    }

    /// One file, with progress as it arrives; cancelling the task stops it.
    private nonisolated static func fetch(_ url: URL, session: URLSession, progress: @escaping @Sendable (Int64) -> Void) async throws -> (URL, URLResponse) {
        let holder = TaskHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(URL, URLResponse), Error>) in
                let task = session.downloadTask(with: url) { temp, response, error in
                    holder.observation?.invalidate()
                    if let error { cont.resume(throwing: error); return }
                    guard let temp, let response else { cont.resume(throwing: URLError(.badServerResponse)); return }
                    // The system deletes the file when this returns, so keep it somewhere of our own first.
                    let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    do { try FileManager.default.moveItem(at: temp, to: keep); cont.resume(returning: (keep, response)) }
                    catch { cont.resume(throwing: error) }
                }
                holder.task = task
                holder.observation = task.progress.observe(\.completedUnitCount) { p, _ in progress(p.completedUnitCount) }
                task.resume()
            }
        } onCancel: {
            holder.task?.cancel()
        }
    }

    private final class TaskHolder: @unchecked Sendable {
        var task: URLSessionDownloadTask?
        var observation: NSKeyValueObservation?
    }
}

/// Hands MLX our already-downloaded folder instead of fetching anything.
private struct LocalFolder: Downloader {
    func download(id: String, revision: String?, matching patterns: [String], useLatest: Bool,
                  progressHandler: @Sendable @escaping (Progress) -> Void) async throws -> URL {
        GemmaModel.directory
    }
}

/// Reads the model's tokenizer from the downloaded folder (what MLX's helper macro would write for us).
private struct TransformersLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(try await Tokenizers.AutoTokenizer.from(modelFolder: directory))
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer
    init(_ upstream: any Tokenizers.Tokenizer) { self.upstream = upstream }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { upstream.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

enum GemmaError: Error { case lowMemory }

/// Keeps the model in memory between answers, and lets it go when the app is in the background.
actor GemmaRunner {
    static let shared = GemmaRunner()
    private var container: ModelContainer?
    /// The load in progress, so two answers at once share it instead of loading the model twice (4.5 GB each).
    private var loading: Task<ModelContainer, Error>?

    func load() async throws -> ModelContainer {
        if let container { return container }
        if let existing = loading {
            let c: ModelContainer
            do { c = try await existing.value } catch is CancellationError { throw GemmaError.lowMemory }
            guard loading == existing || container != nil else { throw GemmaError.lowMemory }
            return c
        }
        let task = Task { try await Self.loadContainer() }
        loading = task
        do {
            let c = try await task.value
            // Only keep it if nobody let the model go while it was loading (memory warning, background).
            guard loading == task else {
                MLX.Memory.clearCache()
                // Let Apple's model answer instead (the usual reason is a memory warning).
                throw GemmaError.lowMemory
            }
            container = c
            loading = nil
            return c
        } catch {
            if loading == task { loading = nil; throw error }
            // Let go mid-load: hand over to Apple's model rather than giving no answer.
            throw GemmaError.lowMemory
        }
    }

    private static func loadContainer() async throws -> ModelContainer {
        // The model needs about 4.5 GB; if iOS won't give us that right now, let Apple's model answer.
        guard os_proc_available_memory() > 4_700_000_000 else { throw GemmaError.lowMemory }
        MLX.Memory.cacheLimit = 64 * 1024 * 1024
        let c = try await LLMModelFactory.shared.loadContainer(
            from: LocalFolder(), using: TransformersLoader(),
            configuration: LLMRegistry.gemma4_e4b_it_4bit)
        return c
    }

    func unload() {
        guard container != nil || loading != nil else { return }
        container = nil
        loading?.cancel()
        loading = nil
        MLX.Memory.clearCache()
    }

    func stream(instructions: String, prompt: String, maxTokens: Int, update: @MainActor @escaping (String) -> Void) async throws -> String {
        let c = try await load()
        let session = ChatSession(c, instructions: instructions,
                                  generateParameters: GenerateParameters(maxTokens: maxTokens, temperature: 0.3))
        var out = ""
        for try await chunk in session.streamResponse(to: prompt) {
            try Task.checkCancellation()
            out += chunk
            let s = out
            await update(s)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
