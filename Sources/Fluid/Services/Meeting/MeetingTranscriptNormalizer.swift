import Foundation

/// Format completed speaker turns only. Raw word evidence and partial captions stay verbatim.
nonisolated enum MeetingTranscriptNormalizer {
    static func normalize(
        _ segments: [MeetingTranscriptSegment],
        languageCode: String,
        dictionaryEntries: [SettingsStore.CustomDictionaryEntry] = []
    ) async throws -> [MeetingTranscriptSegment] {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility) {
            // No emoji catalog: discussing "fire emoji" in a meeting is not a dictation command.
            let normalizer = FluidTextNormalizer()
            let rules = DictionaryReplacementRule.compile(for: dictionaryEntries)
            var formatted = segments
            for index in formatted.indices {
                try Task.checkCancellation()
                guard formatted[index].status == .final,
                      !formatted[index].text.contains("\0"),
                      formatted[index].text.utf8.count <= FluidTextNormalizer.maximumUTF8Length else { continue }
                formatted[index].text = Self.removingUnknownTokens(from: formatted[index].text, languageCode: languageCode)
                for rule in rules {
                    try Task.checkCancellation()
                    formatted[index].text = DictionaryReplacementProtection.replacingMatches(
                        in: formatted[index].text,
                        regex: rule.regex,
                        template: rule.template,
                        canonical: rule.canonical
                    )
                }
                // Match dictation ordering: saved rules first, then quantity formatting.
                formatted[index].text = normalizer.normalize(
                    formatted[index].text, phase: .afterCleanup, languageCode: languageCode
                )
            }
            return formatted
        }
        let formatted = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        return formatted
    }

    /// Last resort for `<unk>` that `ParakeetUnknownTokenDecoder` left undecided. Parakeet has no token for
    /// `ё` or quotation marks. Only a letter can stand between two letters, so that one is restored;
    /// anywhere else the marker could be either and is dropped.
    static func removingUnknownTokens(from text: String, languageCode: String) -> String {
        let marker = "<unk>"
        guard text.contains(marker) else { return text }
        var result = text
        if languageCode.lowercased().hasPrefix("ru") {
            for (pattern, letter) in [
                ("(?<=[А-ЯЁ])\(marker)(?=[А-ЯЁ])", "Ё"),
                ("(?<=[А-Яа-яЁё])\(marker)(?=[А-Яа-яЁё])", "ё"),
            ] {
                result = result.replacingOccurrences(of: pattern, with: letter, options: .regularExpression)
            }
        }
        return result
            .replacingOccurrences(of: marker, with: "")
            .replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[ \\t]+(?=[.,!?;:…])", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
