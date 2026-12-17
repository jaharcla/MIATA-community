import Foundation
import XCTest
@testable import MiataProvider

final class ProviderCooldownTests: XCTestCase {
    func testRateLimitRecoveryAndConcurrentSuccess() async throws {
        let state = ProviderCooldowns()
        let now = Date(timeIntervalSince1970:1000)
        guard case .allowed(let old) = await state.admit("a",now:now) else { return XCTFail("Initial admission") }
        await state.failed("a",error:ProviderError.upstream(status:429,body:"fixture"),now:now)
        await state.succeeded("a",permit:old)
        guard case .blocked(let seconds) = await state.admit("a",now:now) else { return XCTFail("Missing cooldown") }
        XCTAssertEqual(seconds,30)
        guard case .allowed(let recovered) = await state.admit("a",now:now.addingTimeInterval(31)) else { return XCTFail("Did not recover") }
        await state.succeeded("a",permit:recovered)
        guard case .allowed = await state.admit("a",now:now.addingTimeInterval(31)) else { return XCTFail("Recovery blocked") }
    }
    func testCancellationAndQuotaFailureDoNotTripCircuit() async {
        let state = ProviderCooldowns()
        for _ in 0..<4 {
            await state.failed("a",error:CancellationError())
            await state.failed("a",error:CopilotError.overageNotDisabled)
            await state.failed("a",error:URLError(.timedOut))
        }
        guard case .allowed = await state.admit("a") else { return XCTFail("False circuit opening") }
    }
}
