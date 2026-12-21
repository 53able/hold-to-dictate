import Foundation

// LocalCleaner and UserDefaults are only mentioned in comments here.
/* NSMenuItem */
struct DictationMetric { let name: String }

protocol MetricsSink { func record(_ metric: DictationMetric) }

final class Guarded {
    private let lock = NSLock()
    func failure() -> NSError { NSError(domain: "x", code: 1) }
    func range() -> NSRange { NSRange(location: 0, length: 0) }
}
