import Foundation

/// Grammatical rules that recognize the end of a Japanese sentence without a model.
package enum SentenceEnding {
    /// Whether the text unambiguously ends a sentence, given the words that follow it.
    package static func isClear(_ text: String, before next: String?) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        // Recognition may add punctuation even to a filler such as 「まずですね」.
        guard !stem.hasSuffix("ですね") else { return false }
        // Plain forms such as 「話した」 may modify the next noun, so they need punctuation.
        let polite = "(です(か|よ|よね)?|(ます|でした|ました|ません|ください|ましょう|でしょう)(か|よ|ね|よね)?)[。？！?!]?$"
        guard text.range(of: polite, options: .regularExpression) != nil
                || (text.last.map("。？！?!".contains) == true && hasTerminalEnding(text)) else { return false }
        guard let next = next?.trimmingCharacters(in: .whitespacesAndNewlines) else { return true }
        // These start a new sentence although their first letters look like a particle.
        if ["ところで", "とりあえず", "とにかく", "かしこまり", "がんば"].contains(where: next.hasPrefix) { return true }
        // A quotation or conjunction can still attach to the sentence.
        if stem.hasSuffix("か") && next.hasPrefix("どうか") { return false }
        return !["と", "って", "か", "けど", "けれど", "が", "ので"].contains(where: next.hasPrefix)
    }

    /// Words that open a sentence and never continue a polite ending. 「ところで」 and 「最後に」 are
    /// left out: 「確認しましたところ」 and 「いつでしたか最後に会ったのは」 are single sentences.
    package static let transitions = ["次に", "次は", "続いて", "続きまして", "それでは", "さて"]

    /// Candidate boundaries for the model can include punctuation after an
    /// interjection. Rule-based formatting accepts only clear endings.
    package static func split(_ text: String, includeUncertainEndings: Bool = false) -> [String] {
        var sentences: [String] = []
        var start = text.startIndex
        for index in text.indices {
            let end = text.index(after: index)
            guard "。？！?!".contains(text[index]) else {
                // Recognition can omit the punctuation between 「同じです」 and 「次に」.
                let rest = text[end...]
                // 「発表しますか次は」 is one inverted sentence, so more words must follow.
                if let word = transitions.first(where: rest.hasPrefix),
                   rest.dropFirst(word.count).contains(where: \.isLetter), isClear(String(text[start..<end]), before: String(rest)) {
                    sentences.append(text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines))
                    start = end
                }
                continue
            }
            // A closing mark or more punctuation must not start the next line.
            guard end < text.endIndex, !"。、？！?!…」』）)】］〉》｣”\"".contains(text[end]) else { continue }
            let sentence = text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = text[end...].trimmingCharacters(in: .whitespacesAndNewlines)
            let hasWords = !sentence.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)).isEmpty
            guard !rest.isEmpty, isClear(sentence, before: rest) || (includeUncertainEndings && hasWords)
            else { continue }
            sentences.append(sentence)
            start = end
        }
        let last = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { sentences.append(last) }
        return sentences
    }

    // A grammatical cue, not a decision by itself: some of these endings also modify a noun.
    package static func hasTerminalEnding(_ text: String) -> Bool {
        let stem = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        // A filler following a connective does not complete the main clause.
        if ["てですね", "でですね", "がですね", "をですね", "はですね", "にですね"]
            .contains(where: stem.hasSuffix) { return false }
        return ["です", "ます", "でした", "ました", "ません", "ませんでした", "ください",
            "ですか", "ますか", "ましたか", "でしょうか", "ましょう", "ですよ", "ですね",
            "だ", "だった", "った", "いた", "した", "れた", "ない", "たい", "ていい",
            "よう", "ろう", "かな", "よね", "する", "せる", "やす", "える", "いる", "ある"]
            .contains(where: stem.hasSuffix)
    }
}
