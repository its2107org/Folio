import Foundation
import FoundationModels

/// The model built into the device (Apple Intelligence). Free, private, works offline, but has a small memory,
/// so long texts are read in pieces.
enum LocalModel {
    /// Roughly how many characters of book text fit comfortably in one request.
    static let chunkCharacters = 6500

    static var isAvailable: Bool { appleAvailable || GemmaModel.shouldUse }

    static var appleAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    /// Which model answers on the device right now.
    static var name: String { GemmaModel.shouldUse ? "Gemma" : "Apple" }

    /// Gemma when chosen and downloaded; if it can't run (say, short of memory), Apple's model takes over.
    private static func gemma(_ instructions: String, _ prompt: String, update: (@MainActor (String) -> Void)?) async throws -> String? {
        guard GemmaModel.shouldUse else { return nil }
        do {
            return try await GemmaRunner.shared.stream(instructions: instructions, prompt: prompt, maxTokens: 900) { s in update?(s) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await GemmaRunner.shared.unload()
            if appleAvailable { return nil }
            throw AssistantError.other("The downloaded model couldn't answer. Try again.")
        }
    }

    static var unavailableReason: String {
        switch SystemLanguageModel.default.availability {
        case .available: return ""
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return "This device can't run the built-in model. Add a Claude key in settings instead."
            case .appleIntelligenceNotEnabled: return "Turn on Apple Intelligence in the Settings app (Apple Intelligence & Siri) to use the built-in model."
            case .modelNotReady: return "The built-in model is still downloading. Try again in a little while."
            @unknown default: return "The built-in model isn't available right now."
            }
        }
    }

    private static var model: SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    static func complete(instructions: String, prompt: String) async throws -> String {
        if let g = try await gemma(instructions, prompt, update: nil) { return g }
        guard appleAvailable else { throw AssistantError.unavailable(unavailableReason) }
        let session = LanguageModelSession(model: model, instructions: instructions)
        do {
            let r = try await session.respond(to: prompt, options: GenerationOptions(temperature: 0.3))
            return r.content
        } catch let e as LanguageModelSession.GenerationError {
            throw map(e)
        }
    }

    static func stream(instructions: String, prompt: String, update: @MainActor @escaping (String) -> Void) async throws -> String {
        if let g = try await gemma(instructions, prompt, update: update) { return g }
        guard appleAvailable else { throw AssistantError.unavailable(unavailableReason) }
        let session = LanguageModelSession(model: model, instructions: instructions)
        var last = ""
        do {
            for try await snapshot in session.streamResponse(to: prompt, options: GenerationOptions(temperature: 0.3)) {
                last = snapshot.content
                let s = last
                await update(s)
            }
        } catch let e as LanguageModelSession.GenerationError {
            if last.isEmpty { throw map(e) }
        }
        return last
    }

    private static func map(_ e: LanguageModelSession.GenerationError) -> AssistantError {
        switch e {
        case .exceededContextWindowSize: return .other("That was too much text for the built-in model. Try Claude in settings for long books.")
        case .guardrailViolation: return .declined
        case .assetsUnavailable: return .unavailable(unavailableReason)
        case .rateLimited: return .busy
        default: return .other("The built-in model couldn't answer. Try again.")
        }
    }
}
