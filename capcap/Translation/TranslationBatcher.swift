import Foundation

/// Splits translation work into requests each service accepts, sends them in
/// parallel, and puts the results back in order.
enum TranslationBatcher {
    /// Part of a longer text. Joining every piece restores the text exactly, so
    /// whitespace at a cut survives even though services trim it.
    struct Piece {
        let leading: String
        let body: String
        let trailing: String
    }

    struct Outcome {
        /// One entry per input text. Nil marks a text that failed.
        var texts: [String?]
        /// The first failure, if any request failed.
        var error: Error?
    }

    private struct Unit {
        let textIndex: Int
        let piece: Piece
    }

    private static let maxTextsPerRequest = 40
    private static let maxConcurrentRequests = 3
    private static let retryDelay: Duration = .milliseconds(700)

    /// A failed request only loses its own texts, not the rest of the result.
    static func translate(
        _ texts: [String],
        target: TranslationLanguage,
        kind: TranslationProviderKind,
        config: TranslationConfig
    ) async -> Outcome {
        let units = texts.enumerated().flatMap { index, text in
            pieces(of: text, limit: kind.maxCharactersPerRequest).map { Unit(textIndex: index, piece: $0) }
        }
        let pending = units.indices.filter { !units[$0].piece.body.isEmpty }
        let batches = batches(of: pending, limit: kind.maxCharactersPerRequest) { units[$0].piece.body.count }

        var translated: [Int: String] = [:]
        var firstError: Error?
        await withTaskGroup(of: ([Int], Result<[String], Error>).self) { group in
            var remaining = batches.makeIterator()
            func addNext() {
                guard let batch = remaining.next() else { return }
                group.addTask {
                    do {
                        return (batch, .success(try await send(
                            batch.map { units[$0].piece.body }, target: target, kind: kind, config: config
                        )))
                    } catch {
                        return (batch, .failure(error))
                    }
                }
            }
            for _ in 0..<maxConcurrentRequests { addNext() }
            for await (batch, result) in group {
                switch result {
                case .success(let results):
                    for (unit, text) in zip(batch, results) { translated[unit] = text }
                case .failure(let error):
                    if firstError == nil { firstError = error }
                }
                addNext()
            }
        }

        var output: [String?] = texts.map { _ in "" }
        for (index, unit) in units.enumerated() {
            let body = unit.piece.body.isEmpty ? "" : translated[index]
            if let body, let existing = output[unit.textIndex] {
                output[unit.textIndex] = existing + unit.piece.leading + body + unit.piece.trailing
            } else {
                output[unit.textIndex] = nil
            }
        }
        return Outcome(texts: output, error: firstError)
    }

    /// Retries a brief failure once, and halves a request the service rejected,
    /// in case it was too large or its results could not be matched up.
    private static func send(
        _ texts: [String],
        target: TranslationLanguage,
        kind: TranslationProviderKind,
        config: TranslationConfig,
        splitsLeft: Int = 2
    ) async throws -> [String] {
        func request() async throws -> [String] {
            try await TranslationService.translateRequest(texts, target: target, kind: kind, config: config)
        }
        do {
            do {
                return try await request()
            } catch where isTemporary(error) {
                try await Task.sleep(for: retryDelay)
                return try await request()
            }
        } catch where splitsLeft > 0 && texts.count > 1 && isRejection(error) {
            let middle = texts.count / 2
            let first = try await send(Array(texts[..<middle]), target: target, kind: kind,
                                       config: config, splitsLeft: splitsLeft - 1)
            let second = try await send(Array(texts[middle...]), target: target, kind: kind,
                                        config: config, splitsLeft: splitsLeft - 1)
            return first + second
        }
    }

    private static func isTemporary(_ error: Error) -> Bool {
        // A timeout is not retried: the wait is long, and another service can
        // take over sooner.
        if let error = error as? URLError { return error.code == .networkConnectionLost }
        if case TranslationServiceError.http(let code, _) = error { return code == 429 || code >= 500 }
        return false
    }

    private static func isRejection(_ error: Error) -> Bool {
        switch error {
        case TranslationServiceError.badResponse: return true
        case TranslationServiceError.http(let code, _): return [400, 413, 414].contains(code)
        default: return false
        }
    }

    private static func batches(of units: [Int], limit: Int, length: (Int) -> Int) -> [[Int]] {
        var result: [[Int]] = []
        var current: [Int] = []
        var count = 0
        for unit in units {
            // Counts the line break that joins texts for some services.
            let next = length(unit) + 1
            if !current.isEmpty, current.count == maxTextsPerRequest || count + next > limit {
                result.append(current)
                current = []
                count = 0
            }
            current.append(unit)
            count += next
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    // MARK: Splitting

    /// Cuts at the last line break, sentence end, or space that fits, and in
    /// the middle of a run only when it has none of these.
    static func pieces(of text: String, limit: Int) -> [Piece] {
        var pieces: [Piece] = []
        var rest = text[...]
        while let end = rest.index(rest.startIndex, offsetBy: limit, limitedBy: rest.endIndex),
              end < rest.endIndex {
            let cut = cutIndex(in: rest[..<end])
            pieces.append(piece(rest[..<cut]))
            rest = rest[cut...]
        }
        pieces.append(piece(rest))
        return pieces
    }

    private static func cutIndex(in window: Substring) -> String.Index {
        // Ignores very early cuts, which would produce many tiny requests.
        let earliest = window.index(window.startIndex, offsetBy: window.count / 3)
        let tail = window[earliest...]
        if let line = tail.lastIndex(where: \.isNewline) { return window.index(after: line) }

        let wideStops: Set<Character> = ["。", "！", "？", "；"]
        let stops: Set<Character> = [".", "!", "?", ";"]
        let sentence = tail.indices.last { index in
            if wideStops.contains(window[index]) { return true }
            // Requires a following space, so "3.14" and URLs stay whole.
            let next = window.index(after: index)
            return stops.contains(window[index]) && next < window.endIndex && window[next].isWhitespace
        }
        if let sentence { return window.index(after: sentence) }
        if let space = tail.lastIndex(where: \.isWhitespace) { return window.index(after: space) }
        return window.endIndex
    }

    private static func piece(_ text: Substring) -> Piece {
        guard let first = text.firstIndex(where: { !$0.isWhitespace }),
              let last = text.lastIndex(where: { !$0.isWhitespace }) else {
            return Piece(leading: String(text), body: "", trailing: "")
        }
        let end = text.index(after: last)
        return Piece(leading: String(text[..<first]), body: String(text[first..<end]),
                     trailing: String(text[end...]))
    }
}
