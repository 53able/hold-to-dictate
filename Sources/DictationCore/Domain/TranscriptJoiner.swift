import Foundation

/// Joins transcribed text parts. Engine-independent: used to join one engine's output segments
/// and to join separately processed dictation segments.
public enum TranscriptJoiner {
    static func separator(after previous: String, before next: String) -> String {
        previous.last?.isASCII == true && next.first?.isASCII == true ? " " : ""
    }

    /// Trims each part, skips empty ones, and joins with a space only between two ASCII-adjacent
    /// characters. Also used to join incrementally processed dictation segments.
    public static func join(_ parts: [String]) -> String {
        var result = ""
        for part in parts {
            let cleaned = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            result += separator(after: result, before: cleaned)
            result += cleaned
        }
        return result
    }

    /// Joins text from separately processed dictation segments. A segment boundary is a pause of
    /// `pauseDuration` or more, so when neither side carries punctuation at a non-ASCII junction a
    /// "、" is inserted: without it two clauses would run together ("共有しますリリースは").
    static func joinDictationSegments(_ parts: [String]) -> String {
        var result = ""
        for part in parts {
            let cleaned = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if let last = result.last, let first = cleaned.first {
                if last.isASCII, first.isASCII {
                    result += " "
                } else if !last.isPunctuation, !first.isPunctuation, !last.isASCII, !first.isASCII {
                    result += "、"
                }
            }
            result += cleaned
        }
        return result
    }
}
