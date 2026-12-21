import XCTest
@testable import DictationCore
@testable import VoiceInputCore

/// Tests the Adapters-side mapping `CleanupMode+Cleaner.swift`.
final class CleanupModeCleanerTests: XCTestCase {
    func testOffHasNoCleanerStyle() {
        XCTAssertNil(CleanupMode.off.cleanerStyle)
        XCTAssertEqual(CleanupMode.prose.cleanerStyle, .prose)
    }

    /// `usesModel` (Domain) and `cleanerStyle` (Adapters) define the same predicate twice.
    func testUsesModelMatchesCleanerStyle() {
        for mode in CleanupMode.allCases {
            XCTAssertEqual(mode.usesModel, mode.cleanerStyle != nil, "\(mode)")
        }
    }

    func testMakeCleanerPassesPolicyModelTimeout() throws {
        for mode in CleanupMode.allCases where mode.usesModel {
            let cleaner = try XCTUnwrap(mode.makeCleaner() as? LocalCleaner, "\(mode)")
            XCTAssertEqual(cleaner.timeout, CleanupPolicy.modelTimeout(mode), "\(mode)")
            XCTAssertEqual(cleaner.style, mode.cleanerStyle, "\(mode)")
        }
        // `.off` keeps building a filler cleaner, as before the policy existed.
        let off = try XCTUnwrap(CleanupMode.off.makeCleaner() as? LocalCleaner)
        XCTAssertEqual(off.style, .filler)
        XCTAssertEqual(off.timeout, CleanupPolicy.modelTimeout(.filler))
    }
}
