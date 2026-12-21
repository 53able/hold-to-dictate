import Foundation

/// One learned correction: `wrong` (as recognized) → `right` (as the user wants it).
public struct DictionaryEntry: Codable, Equatable, Sendable {
    public var wrong: String
    public var right: String
    public init(wrong: String, right: String) { self.wrong = wrong; self.right = right }
}
