import Foundation
import DictationCore

/// Deterministic, offline, rule-based cleanup for Japanese-centric dictation.
/// Conservative: only clear fillers are removed; anything ambiguous is kept.
public struct RuleCleaner: Cleaner {
    public init() {}

    public func clean(_ text: String) async throws -> String {
        Self.cleanSync(text)
    }

    // MARK: - Pipeline

    static func cleanSync(_ input: String) -> String {
        var s = collapseHorizontalWhitespace(input).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "" }

        s = removeFillers(s)
        s = tidyCommas(s)

        if containsJapanese(s) {
            s = removeSpacesAroundJapanese(s)
            s = normalizePunctuation(s)
            s = removeSpacesAroundJapanese(s)
        }
        s = trimSpacesAroundNewlines(s).trimmingCharacters(in: .whitespacesAndNewlines)

        // Nothing but punctuation left: the input was entirely fillers.
        guard s.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else { return "" }

        return addTerminalPunctuation(s)
    }

    /// Removes clear fillers and nothing else, for text whose punctuation and line breaks are
    /// decided elsewhere. Text without a filler is returned as it is, and text that was only
    /// fillers becomes empty.
    static func removingFillers(_ input: String) -> String {
        let removed = removeFillers(input)
        guard removed != input else { return input }
        // The input can hold several sentences. One that was only fillers goes with its mark.
        var kept = ""
        var sentence = ""
        func keepSentence() {
            if sentence.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) { kept += sentence }
            sentence = ""
        }
        for character in tidyCommas(removed) {
            sentence.append(character)
            if "。？！?!".contains(character) { keepSentence() }
        }
        keepSentence()
        return kept.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Whitespace

    private static func collapseHorizontalWhitespace(_ s: String) -> String {
        replace(s, pattern: "[ \\t\\x{3000}\\x{00A0}]+", with: " ")
    }

    private static func trimSpacesAroundNewlines(_ s: String) -> String {
        replace(s, pattern: " *\\n *", with: "\n")
    }

    /// Japanese text takes no spaces around it. Removes a space when either neighbour is Japanese.
    private static func removeSpacesAroundJapanese(_ s: String) -> String {
        let scalars = Array(s.unicodeScalars)
        var out = String.UnicodeScalarView()
        for (i, sc) in scalars.enumerated() {
            if sc == " " {
                let prev = i > 0 ? scalars[i - 1] : nil
                let next = i + 1 < scalars.count ? scalars[i + 1] : nil
                if (prev.map(isJapanese) ?? false) || (next.map(isJapanese) ?? false) { continue }
            }
            out.append(sc)
        }
        return String(out)
    }

    // MARK: - Fillers

    /// Position after a filler that marks it as a standalone word: punctuation, space, newline or end.
    private static let boundary = "(?=[、，,。！？!?\\n ]|$)"
    /// Start of a clause: beginning of text or just after sentence/clause punctuation.
    private static let clauseStart = "(^|[。！？!?\\n、，,])[ ]*"

    /// Fillers that are never the prefix of a real word; dropped wherever they appear.
    /// The lookbehinds keep the tail of a longer word (ええっと, へえーと, ううーん) from being
    /// matched on its own.
    private static let alwaysFiller = "(?<![えへ])(?:えーっと|えーと|えっと)|(?<!う)うーん(?!と)"
    /// Fillers that can be the prefix of real words (あのうちに, ええとても, うーんと高い, そのーつ ...):
    /// only dropped when followed by a boundary.
    private static let boundaryFiller =
        "(?:ええっと|ええと|あのー+|あのう|そのー+|うーんと)\(boundary)"
    private static let anywhereFillerPattern =
        "(?:\(alwaysFiller)|\(boundaryFiller))(?:ですね\(boundary))?[、，,]?"

    /// Clause-start fillers followed by a comma. 「まあ、」「えー、」 are sometimes real
    /// interjections, so they are only removed when stuttered or followed by another filler.
    private static let clauseFillerToken = "(?:あの|まあ|まぁ|えー+|んー+)[、，,][ ]*"

    private static func removeFillers(_ input: String) -> String {
        let weakBeforeFiller = clauseStart + "(?:まあ|まぁ|えー+)[、，,][ ]*"
            + "(?=(?:\(anywhereFillerPattern)|(?:あの|まあ|まぁ|えー+|んー+)[、，,]))"
        let stutteredRun = clauseStart + "(?:\(clauseFillerToken)){2,}"
        // あの、 / んー、 on their own are fillers; んー followed by a space or end of text too.
        let strongClauseFillers = [
            clauseStart + "(?:あの|んー+)[、，,][ ]*",
            clauseStart + "んー+(?: +|$)",
        ]

        var s = input
        for _ in 0..<10 {
            var next = replace(s, pattern: stutteredRun, with: "$1")
            next = replace(next, pattern: weakBeforeFiller, with: "$1")
            next = replace(next, pattern: anywhereFillerPattern, with: "")
            for p in strongClauseFillers {
                next = replace(next, pattern: p, with: "$1")
            }
            if next == s { break }
            s = collapseHorizontalWhitespace(next)
        }
        return s
    }

    /// Cleans comma debris left by filler removal.
    private static func tidyCommas(_ s: String) -> String {
        var r = s
        r = replace(r, pattern: "[、，,]{2,}", with: "、")
        r = replace(r, pattern: "[、，,]+([。！？])", with: "$1")
        r = replace(r, pattern: "(^|\\n)[ ]*[、，,]+[ ]*", with: "$1")
        return r
    }

    // MARK: - Punctuation

    private static func normalizePunctuation(_ s: String) -> String {
        let scalars = Array(s.unicodeScalars)
        var out = String.UnicodeScalarView()
        for (i, sc) in scalars.enumerated() {
            let prev = i > 0 ? scalars[i - 1] : nil
            let next = i + 1 < scalars.count ? scalars[i + 1] : nil
            let afterJapanese = prev.map(isJapanese) ?? false
            let beforeAsciiAlnum = next.map(isAsciiAlnum) ?? false
            switch sc {
            case "，":
                out.append("、")
            case "．":
                out.append("。")
            case ",":
                out.append(afterJapanese ? "、" : sc)
            case ".":
                out.append(afterJapanese && !beforeAsciiAlnum ? "。" : sc)
            case "?":
                out.append(afterJapanese ? "？" : sc)
            case "!":
                out.append(afterJapanese ? "！" : sc)
            default:
                out.append(sc)
            }
        }
        return String(out)
    }

    /// Appends 。 when the text ends on a Japanese sentence character; ASCII sentences and very
    /// short (up to 2 characters) replies such as 「はい」 are left alone.
    private static func addTerminalPunctuation(_ s: String) -> String {
        guard let last = s.unicodeScalars.last, s.count > 2 else { return s }
        if last == "、" { return String(s.dropLast()) + "。" }
        return isSentenceChar(last) ? s + "。" : s
    }

    // MARK: - Character classes

    private static func containsJapanese(_ s: String) -> Bool {
        s.unicodeScalars.contains(where: isJapanese)
    }

    private static func isJapanese(_ sc: Unicode.Scalar) -> Bool {
        switch sc.value {
        case 0x3000...0x303F,   // CJK punctuation
             0x3040...0x30FF,   // hiragana, katakana, ー
             0x31F0...0x31FF,   // katakana extensions
             0x3400...0x4DBF,   // CJK ext A
             0x4E00...0x9FFF,   // CJK unified
             0xFF00...0xFFEF:   // full-width forms, half-width katakana
            return true
        default:
            return false
        }
    }

    private static func isSentenceChar(_ sc: Unicode.Scalar) -> Bool {
        switch sc.value {
        case 0x3041...0x3096, 0x30A1...0x30FA, 0x30FC, 0x3005,
             0x3400...0x4DBF, 0x4E00...0x9FFF:
            return true
        default:
            return false
        }
    }

    private static func isAsciiAlnum(_ sc: Unicode.Scalar) -> Bool {
        switch sc.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        default: return false
        }
    }

    // MARK: - Regex helper

    private static func replace(_ s: String, pattern: String, with template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let range = NSRange(s.startIndex..., in: s)
        return re.stringByReplacingMatches(in: s, range: range, withTemplate: template)
    }
}
