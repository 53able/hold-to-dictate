import XCTest
@testable import DictationCore
@testable import VoiceInputCore

final class TimeoutRaceTests: XCTestCase {
    func testCancellingCallerCancelsOperationAndThrowsCancellation() async {
        let operationCancelled = expectation(description: "operation saw cancellation")
        let caller = Task { () -> String in
            do {
                _ = try await raceWithTimeout(seconds: 30) { () -> Int in
                    do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { operationCancelled.fulfill() }
                    return 1
                }
                return "finished"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "other"
            }
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        caller.cancel()
        let result = await caller.value
        XCTAssertEqual(result, "cancelled")
        await fulfillment(of: [operationCancelled], timeout: 5)
    }

    func testAlreadyCancelledCallerDoesNotWaitForTheOperation() async {
        let caller = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await raceWithTimeout(seconds: 30) { () -> Int in
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    return 1
                }
                return false
            } catch {
                return error is CancellationError
            }
        }
        let threwCancellation = await caller.value
        XCTAssertTrue(threwCancellation)
    }
}
