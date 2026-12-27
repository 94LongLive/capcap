import AppKit
import Foundation

/// Narrow interface used by the AppKit translation panel. The concrete bridge
/// is isolated below because macOS 15-25 only vend TranslationSession through a
/// SwiftUI view modifier; no public AppKit session initializer exists there.
@MainActor
protocol AppleTranslationSessionProviding: AnyObject {
    var hostView: NSView { get }
    /// Returns one translation per text, in order. Throws
    /// `appleLanguageNotInstalled` instead of showing the system download sheet.
    func translate(texts: [String], target: TranslationLanguage) async throws -> [String]
    func cancel()
}

extension AppleTranslationSessionProviding {
    func translate(text: String, target: TranslationLanguage) async throws -> String {
        try await translate(texts: [text], target: target).joined()
    }
}

/// Opens the pane that downloads and removes Apple's translation languages.
enum AppleTranslationLanguageSettings {
    static func open() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.Localization-Settings.extension"
        ) else { return }
        NSWorkspace.shared.open(url)
    }
}

@MainActor
enum AppleTranslationSessionProviderFactory {
    static func makeProvider() -> AppleTranslationSessionProviding? {
#if canImport(Translation) && canImport(SwiftUI)
        guard #available(macOS 15.0, *) else { return nil }
        return AppleTranslationSessionProvider()
#else
        return nil
#endif
    }
}

#if canImport(Translation) && canImport(SwiftUI)
import NaturalLanguage
import SwiftUI
import Translation

@available(macOS 15.0, *)
@MainActor
private final class AppleTranslationSessionProvider: AppleTranslationSessionProviding {
    private let model = AppleTranslationBridgeModel()

    lazy var hostView: NSView = {
        NSHostingView(rootView: AppleTranslationBridgeView(model: model))
    }()

    func translate(texts: [String], target: TranslationLanguage) async throws -> [String] {
        try await model.translate(texts: texts, target: target)
    }

    func cancel() {
        model.cancel()
    }
}

@available(macOS 15.0, *)
@MainActor
private final class AppleTranslationBridgeModel: ObservableObject {
    @Published var configuration: TranslationSession.Configuration?

    private struct PendingRequest {
        let id: UUID
        let texts: [String]
        let continuation: CheckedContinuation<[String], Error>
    }

    private var pendingRequest: PendingRequest?
    /// Kept so a repeated language pair can be invalidated. SwiftUI ignores a
    /// configuration equal to the last one it saw.
    private var lastConfiguration: TranslationSession.Configuration?
    var pendingRequestID: UUID? { pendingRequest?.id }

    func translate(texts: [String], target: TranslationLanguage) async throws -> [String] {
        let source = Self.sourceIdentifier(for: texts.joined(separator: "\n"), target: target)
        // Apple rejects same-language pairs, so that text is already the answer.
        guard source != target.localeIdentifier else { return texts }

        // Starting a session without its language pack makes the system attach a
        // download sheet to our panel. A click on that sheet used to count as an
        // outside click, closing the panel and stranding the sheet on screen.
        let sourceLanguage = Locale.Language(identifier: source)
        let targetLanguage = Locale.Language(identifier: target.localeIdentifier)
        switch await LanguageAvailability().status(from: sourceLanguage, to: targetLanguage) {
        case .installed:
            break
        case .supported:
            throw TranslationServiceError.appleLanguageNotInstalled
        case .unsupported:
            throw TranslationError.unsupportedLanguagePairing
        @unknown default:
            throw TranslationServiceError.appleTranslationUnavailable
        }
        try Task.checkCancellation()

        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pendingRequest?.continuation.resume(throwing: CancellationError())
                pendingRequest = PendingRequest(id: requestID, texts: texts, continuation: continuation)

                var next = TranslationSession.Configuration(source: sourceLanguage, target: targetLanguage)
                if let last = lastConfiguration,
                   last.source == sourceLanguage, last.target == targetLanguage {
                    next = last
                    next.invalidate()
                }
                lastConfiguration = next
                configuration = next
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(requestID: requestID)
            }
        }
    }

    /// Naming the source explicitly also avoids the system's language picker,
    /// which appears when Apple cannot identify short text on its own.
    private static func sourceIdentifier(for text: String, target: TranslationLanguage) -> String {
        let recognized = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue
        if let recognized, recognized.hasPrefix("zh") { return recognized }
        if let detected = TranslationDirectionResolver.detectedLanguage(in: text) {
            return detected.localeIdentifier
        }
        return recognized ?? (target == .english ? "zh-Hans" : "en")
    }

    func performPendingTranslation(using session: TranslationSession, requestID: UUID?) async {
        guard !Task.isCancelled, let request = pendingRequest,
              request.id == requestID else { return }
        do {
            let responses = try await session.translations(
                from: request.texts.map { TranslationSession.Request(sourceText: $0) }
            )
            guard responses.count == request.texts.count else {
                throw TranslationServiceError.badResponse
            }
            finish(requestID: request.id, result: .success(responses.map(\.targetText)))
        } catch {
            finish(requestID: request.id, result: .failure(error))
        }
    }

    func cancel() {
        guard let request = pendingRequest else {
            configuration = nil
            return
        }
        pendingRequest = nil
        configuration = nil
        request.continuation.resume(throwing: CancellationError())
    }

    private func cancel(requestID: UUID) {
        guard pendingRequest?.id == requestID else { return }
        cancel()
    }

    private func finish(requestID: UUID, result: Result<[String], Error>) {
        guard let request = pendingRequest, request.id == requestID else { return }
        pendingRequest = nil
        configuration = nil
        request.continuation.resume(with: result)
    }
}

@available(macOS 15.0, *)
private struct AppleTranslationBridgeView: View {
    @ObservedObject var model: AppleTranslationBridgeModel

    var body: some View {
        let requestID = model.pendingRequestID
        Color.clear
            .allowsHitTesting(false)
            .translationTask(model.configuration) { session in
                await model.performPendingTranslation(using: session, requestID: requestID)
            }
    }
}
#endif
