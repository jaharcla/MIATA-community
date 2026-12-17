import XCTest
import Foundation
@testable import MiataCore

final class DesktopLiveBufferTests:XCTestCase {
    private let id=UUID().uuidString
    private let jpg=Data([0xff,0xd8,0xff,0x01]).base64EncodedString()
    func testViewerDemandFreshnessAndClose() {
        var state=DesktopLiveBuffer()
        XCTAssertFalse(state.accept(viewer:id,frameID:1,captured:100,media:"image/jpeg",encoded:jpg,now:100))
        XCTAssertTrue(state.open(id,now:100))
        XCTAssertFalse(state.open(UUID().uuidString,now:100))
        XCTAssertEqual(state.demand(now:101)["viewer"] as? String,id)
        XCTAssertFalse(state.accept(viewer:id,frameID:1,captured:90,media:"image/jpeg",encoded:jpg,now:101))
        XCTAssertTrue(state.accept(viewer:id,frameID:2,captured:101,media:"image/jpeg",encoded:jpg,now:102))
        XCTAssertEqual(state.read(after:0,now:102)["status"] as? String,"recent")
        XCTAssertNil(state.read(after:2,now:102)["image"])
        XCTAssertEqual(state.read(after:2,now:106)["status"] as? String,"delayed")
        state.close(id)
        XCTAssertNil(state.frame)
        XCTAssertEqual(state.demand(now:107)["active"] as? Bool,false)
    }
    func testExpiryAndImageValidation() {
        var state=DesktopLiveBuffer()
        XCTAssertTrue(state.open(id,now:100))
        XCTAssertFalse(state.accept(viewer:id,frameID:1,captured:101,media:"image/png",encoded:jpg,now:101))
        XCTAssertTrue(state.accept(viewer:id,frameID:1,captured:101,media:"image/jpeg",encoded:jpg,now:101))
        XCTAssertFalse(state.accept(viewer:id,frameID:2,captured:101,media:"image/jpeg",encoded:jpg,now:102))
        XCTAssertEqual(state.demand(now:113)["active"] as? Bool,false)
        XCTAssertNil(state.frame)
    }
}
