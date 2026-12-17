import XCTest
@testable import MiataProvider

final class KiroStreamingTests: XCTestCase {
    private func word(_ value: Int) -> Data {
        Data([UInt8((value >> 24) & 255), UInt8((value >> 16) & 255),
              UInt8((value >> 8) & 255), UInt8(value & 255)])
    }

    private func frame() throws -> Data {
        let key = Array(":event-type".utf8), value = Array("assistantResponseEvent".utf8)
        let headers = Data([UInt8(key.count)] + key + [7, 0, UInt8(value.count)] + value)
        let payload = try JSONSerialization.data(withJSONObject: ["content": "hello"])
        let prelude = word(16 + headers.count + payload.count) + word(headers.count)
        let body = prelude + word(Int(KiroFrameDecoder.crc32(prelude))) + headers + payload
        return body + word(Int(KiroFrameDecoder.crc32(body)))
    }

    func testSharedAccumulatorHandlesTopLevelAndNestedEvents() throws {
        var decoder = KiroFrameDecoder()
        var accumulator = KiroResponseAccumulator()
        for (type, object) in try decoder.append(frame()) {
            XCTAssertEqual(try accumulator.consume(type:type,object:object),"hello")
        }
        XCTAssertEqual(try accumulator.consume(type:"",object:["assistantResponseEvent":["content":" world"]])," world")
        XCTAssertEqual(accumulator.text,"hello world")
        XCTAssertTrue(accumulator.hasOutput)
        XCTAssertFalse(KiroResponseAccumulator().hasOutput)
    }

    func testToolFragmentsAreCombined() throws {
        var accumulator = KiroResponseAccumulator()
        _ = try accumulator.consume(type:"toolUseEvent",object:["toolUseId":"1","name":"lookup","input":"{"])
        _ = try accumulator.consume(type:"toolUseEvent",object:["toolUseId":"1","input":"}"])
        let tools = try accumulator.completedTools()
        XCTAssertEqual(tools.count,1)
        XCTAssertEqual((tools[0]["function"] as? [String:Any])?["arguments"] as? String,"{}")
    }

    func testFragmentedFramesAndChecksum() throws {
        let data = try frame()
        var decoder = KiroFrameDecoder()
        XCTAssertTrue(try decoder.append(Data(data.prefix(7))).isEmpty)
        let events = try decoder.append(Data(data.dropFirst(7)))
        XCTAssertEqual(events.first?.0, "assistantResponseEvent")
        XCTAssertEqual(events.first?.1["content"] as? String, "hello")
        XCTAssertTrue(decoder.complete)
        var corrupt = data
        corrupt[corrupt.count - 1] ^= 1
        XCTAssertThrowsError(try decoder.append(corrupt))
    }
}
