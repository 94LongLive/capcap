import Foundation

/// Key-free web translation used by Google Translate and Microsoft Edge.
///
/// Neither endpoint is a documented public API, so either can change or be rate
/// limited without notice. Both accept several texts per request and return
/// results in order, which keeps screenshot text blocks matched to their boxes.
enum FreeTranslationProvider {
    private static let timeout: TimeInterval = 15

    /// Sends one request and returns exactly one translation per input text, in
    /// the same order. `TranslationBatcher` keeps requests within size limits.
    static func translate(
        texts: [String],
        target: TranslationLanguage,
        kind: TranslationProviderKind
    ) async throws -> [String] {
        let request = kind == .google
            ? try googleRequest(texts: texts, target: target)
            : try microsoftRequest(texts: texts, target: target)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TranslationServiceError.badResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            // Rate limiting answers with an HTML page that is no use to read.
            throw TranslationServiceError.http(http.statusCode, "")
        }
        let translated = kind == .google ? parseGoogle(data) : parseMicrosoft(data)
        guard let translated, translated.count == texts.count else {
            throw TranslationServiceError.badResponse
        }
        return translated
    }

    /// Opens the connection early. A new TLS connection can take far longer
    /// than the translation itself, and URLSession reuses this one. The request
    /// carries no text, and only contacts a service the user has enabled.
    static func prewarmConnection() {
        guard let kind = TranslationConfigStore.usableKinds().first(where: \.isFreeWebService),
              let url = URL(string: kind == .google
                ? "https://translate.googleapis.com/"
                : "https://edge.microsoft.com/translate/translatetext") else { return }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "HEAD"
        URLSession.shared.dataTask(with: request).resume()
    }

    // MARK: Google

    private static func googleRequest(texts: [String], target: TranslationLanguage) throws -> URLRequest {
        let language = target == .chinese ? "zh-CN" : target.rawValue
        guard let url = URL(
            string: "https://translate.googleapis.com/translate_a/t?client=gtx&sl=auto&tl=\(language)"
        ) else { throw TranslationServiceError.badEndpoint }

        // URLComponents leaves "+" unescaped, which form decoding reads as a space.
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        let body = texts
            .map { "q=" + ($0.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "") }
            .joined(separator: "&")

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        return request
    }

    /// `[["translation", "detected language"], …]`
    private static func parseGoogle(_ data: Data) -> [String]? {
        guard let items = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else { return nil }
        let texts = items.compactMap { $0.first as? String }
        return texts.count == items.count ? texts : nil
    }

    // MARK: Microsoft

    private static func microsoftRequest(texts: [String], target: TranslationLanguage) throws -> URLRequest {
        guard let url = URL(
            string: "https://edge.microsoft.com/translate/translatetext?from=&to=\(target.localeIdentifier)&isEnterpriseClient=false"
        ) else { throw TranslationServiceError.badEndpoint }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: texts)
        return request
    }

    /// `[{"translations": [{"text": "…"}]}, …]`
    private static func parseMicrosoft(_ data: Data) -> [String]? {
        guard let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        let texts = items.compactMap { ($0["translations"] as? [[String: Any]])?.first?["text"] as? String }
        return texts.count == items.count ? texts : nil
    }
}
