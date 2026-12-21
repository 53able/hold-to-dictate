import XCTest
@testable import DictationCore
@testable import VoiceInputCore

final class CleanupPolicyTests: XCTestCase {
    /// `.off` runs no model and is excluded: it has no model timeout.
    func testModelTimeoutStaysBelowPipelineTimeoutForEveryModelMode() throws {
        let modelModes = CleanupMode.allCases.filter(\.usesModel)
        XCTAssertFalse(modelModes.isEmpty)
        for mode in modelModes {
            let model = try XCTUnwrap(CleanupPolicy.modelTimeout(mode), "\(mode)")
            XCTAssertLessThan(model, CleanupPolicy.pipelineTimeout(mode), "\(mode)")
            XCTAssertLessThan(model, mode.pipelineTimeout, "\(mode)")
        }
        XCTAssertNil(CleanupPolicy.modelTimeout(.off))
    }

    func testProseStyleGetsLongerModelTimeoutThanFiller() throws {
        let prose = try XCTUnwrap(CleanupPolicy.modelTimeout(.prose))
        let filler = try XCTUnwrap(CleanupPolicy.modelTimeout(.filler))
        XCTAssertGreaterThan(prose, filler)
    }

    func testOffDoesNotUseModel() {
        XCTAssertFalse(CleanupMode.off.usesModel)
        XCTAssertTrue(CleanupMode.filler.usesModel)
        XCTAssertTrue(CleanupMode.prose.usesModel)
    }

    func testMenuOrder() {
        XCTAssertEqual(CleanupMode.allCases, [.off, .filler, .prose])
    }
}
