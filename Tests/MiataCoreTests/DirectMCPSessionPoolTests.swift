import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import MiataCore

final class DirectMCPSessionPoolTests: XCTestCase {
    func testConcurrentInitializationAndIdentityIsolation() async throws {
        let pool = DirectMCP.SessionPool()
        let factory = SessionFactory()
        async let a = pool.acquire("a") { try await factory.create() }
        async let b = pool.acquire("a") { try await factory.create() }
        let (first,second) = try await (a,b)
        XCTAssertEqual(first.generation,second.generation)
        let calls = await factory.calls
        XCTAssertEqual(calls,1)
        let third = try await pool.acquire("b") { try await factory.create() }
        XCTAssertNotEqual(first.generation,third.generation)
        await pool.invalidate("a",generation:first.generation)
        let fourth = try await pool.acquire("a") { try await factory.create() }
        XCTAssertNotEqual(first.generation,fourth.generation)
        await pool.invalidate("a",generation:first.generation)
        let fifth = try await pool.acquire("a") { try await factory.create() }
        XCTAssertEqual(fourth.generation,fifth.generation)
        let entry = DirectMCP.Entry(name:"fixture",endpoint:"https://example.test/mcp",authentication:"bearer")
        XCTAssertNotEqual(DirectMCP.poolKey(entry:entry,bearer:"one"),DirectMCP.poolKey(entry:entry,bearer:"two"))
        XCTAssertFalse(DirectMCP.poolKey(entry:entry,bearer:"secret-fixture").contains("secret-fixture"))
    }

    func testWireReuseAndNoToolReplay() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PoolMockProtocol.self]
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        let pool = DirectMCP.SessionPool()
        let entry = DirectMCP.Entry(name:"fixture",endpoint:"https://example.test/mcp",authentication:"bearer")
        PoolMockProtocol.reset()
        func call(_ method:String) async throws -> [String:Any] {
            try await DirectMCP.executePooled(server:"fixture",method:method,params:[:],bearer:"fixture",
                session:session,entryOverride:entry,pool:pool)
        }
        _ = try await call("tools/list")
        _ = try await call("tools/list")
        XCTAssertEqual(PoolMockProtocol.methods,["initialize","notifications/initialized","tools/list","tools/list"])
        PoolMockProtocol.failNext = true
        _ = try await call("tools/list")
        XCTAssertEqual(PoolMockProtocol.methods.suffix(4),["tools/list","initialize","notifications/initialized","tools/list"])
        PoolMockProtocol.failNext = true
        do { _ = try await call("tools/call"); XCTFail("Expected expired session") }
        catch DirectMCP.Failure.rejected(let status) { XCTAssertEqual(status,404) }
        XCTAssertEqual(PoolMockProtocol.methods.last,"tools/call")
        XCTAssertEqual(PoolMockProtocol.methods.filter{$0 == "tools/call"}.count,1)
        _ = try await call("tools/list")
        XCTAssertEqual(PoolMockProtocol.methods.suffix(3),["initialize","notifications/initialized","tools/list"])
    }
}

private actor SessionFactory {
    var calls = 0
    func create() async throws -> DirectMCP.ProtocolSession {
        calls += 1
        try await Task.sleep(nanoseconds:20_000_000)
        return .init(id:"session",version:"2025-03-26")
    }
}

private final class PoolMockProtocol: URLProtocol {
    static var methods = [String]()
    static var failNext = false
    static var sessionNumber = 0
    static func reset() { methods = []; failNext = false; sessionNumber = 0 }
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let body = try XCTUnwrap(request.httpBody)
            let rpc = try XCTUnwrap(try JSONSerialization.jsonObject(with:body) as? [String:Any])
            let method = try XCTUnwrap(rpc["method"] as? String)
            Self.methods.append(method)
            var status = 200
            var headers = ["Content-Type":"application/json"]
            var data = Data()
            if method == "initialize" {
                Self.sessionNumber += 1
                headers["Mcp-Session-Id"] = "session-\(Self.sessionNumber)"
                XCTAssertNil(request.value(forHTTPHeaderField:"Mcp-Session-Id"))
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField:"Mcp-Session-Id"),"session-\(Self.sessionNumber)")
                XCTAssertEqual(request.value(forHTTPHeaderField:"MCP-Protocol-Version"),"2025-03-26")
            }
            if Self.failNext && method.hasPrefix("tools/") {
                status = 404
                Self.failNext = false
            } else if let id = rpc["id"] as? String {
                let result: [String:Any] = method == "initialize" ? ["protocolVersion":"2025-03-26"] : ["tools":[]]
                data = try JSONSerialization.data(withJSONObject:["jsonrpc":"2.0","id":id,"result":result])
            } else { status = 202 }
            let response = HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:nil,headerFields:headers)!
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    override func stopLoading() {}
}
