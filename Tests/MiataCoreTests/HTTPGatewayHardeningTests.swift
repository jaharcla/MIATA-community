import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import FlyingFox
import XCTest
@testable import MiataCore
import MiataProvider

final class HTTPGatewayHardeningTests: XCTestCase {
    func testProviderStatusMapping() throws {
        XCTAssertEqual(try MiataServer.providerErrorResponse(ProviderError.upstream(status:429,body:"private data")).statusCode.code,429)
        XCTAssertEqual(try MiataServer.providerErrorResponse(CopilotError.stage("inference",503)).statusCode.code,503)
        XCTAssertEqual(try MiataServer.providerErrorResponse(CopilotError.overageNotDisabled).statusCode.code,403)
        XCTAssertEqual(try MiataServer.providerErrorResponse(ProviderError.invalidConfiguration("fixture")).statusCode.code,400)
        XCTAssertEqual(try MiataServer.providerErrorResponse(URLError(.timedOut)).statusCode.code,504)
    }

    func testLocalCooldownRetryAfter() throws {
        let response = try MiataServer.providerErrorResponse(ProviderCoolingDown(retryAfter:17))
        XCTAssertEqual(response.statusCode.code,429)
        XCTAssertEqual(response.headers[HTTPHeader("Retry-After")],"17")
    }

    func testInferenceSizeLimits() {
        let max = MiataServer.inferenceBodyLimit
        XCTAssertTrue(MiataServer.inferenceBodyAllowed(declaredLength:String(max),actualLength:max))
        XCTAssertFalse(MiataServer.inferenceBodyAllowed(declaredLength:String(max+1)))
        XCTAssertFalse(MiataServer.inferenceBodyAllowed(declaredLength:nil,actualLength:max+1))
        XCTAssertFalse(MiataServer.inferenceBodyAllowed(declaredLength:"-1"))
        XCTAssertFalse(MiataServer.inferenceBodyAllowed(declaredLength:"invalid"))
        XCTAssertTrue(MiataServer.inferenceBodyAllowed(declaredLength:nil,actualLength:1))
    }

    func testRealHTTPDelayedHandlerAndRateLimit() async throws {
        let server = MiataServer.makeHTTPServer(port:0)
        await server.appendRoute("GET /delayed") { _ in
            try await Task.sleep(nanoseconds:16_000_000_000)
            return HTTPResponse(statusCode:.ok,body:Data("done".utf8))
        }
        await server.appendRoute("GET /limited") { _ in
            try MiataServer.providerErrorResponse(ProviderError.upstream(status:429,body:"private fixture"))
        }
        let task = Task { try await server.run() }
        defer { task.cancel() }
        do {
            try await server.waitUntilListening(timeout:5)
            let listening = await server.listeningAddress
            let address = try XCTUnwrap(listening)
            let port: UInt16
            switch address {
            case .ip4(_,let p),.ip6(_,let p): port = p
            default: throw URLError(.badURL)
            }
            let root = "http://127.0.0.1:\(port)"
            let (data, response) = try await URLSession.shared.data(from:URL(string:root+"/limited")!)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,429)
            XCTAssertFalse(String(decoding:data,as:UTF8.self).contains("private fixture"))
            var request = URLRequest(url:URL(string:root+"/delayed")!)
            request.timeoutInterval = 30
            let (result, delayed) = try await URLSession.shared.data(for:request)
            XCTAssertEqual((delayed as? HTTPURLResponse)?.statusCode,200)
            XCTAssertEqual(String(decoding:result,as:UTF8.self),"done")
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }

    func testStatelessTransportDoesNotFollowRedirectsOrRetainCookies() async throws {
        let server = MiataServer.makeHTTPServer(port:0)
        await server.appendRoute("GET /redirect") { _ in
            HTTPResponse(statusCode:HTTPStatusCode(302,phrase:"Found"),headers:[HTTPHeader("Location"):"/sink"],body:Data())
        }
        await server.appendRoute("GET /sink") { _ in
            HTTPResponse(statusCode:.ok,body:Data("redirect followed".utf8))
        }
        await server.appendRoute("GET /set") { request in
            XCTAssertEqual(request.headers[.authorization],"Bearer fixture-one")
            return HTTPResponse(statusCode:.ok,headers:[HTTPHeader("Set-Cookie"):"session=fixture; Path=/"],body:Data())
        }
        await server.appendRoute("GET /check") { request in
            XCTAssertNil(request.headers[HTTPHeader("Cookie")])
            XCTAssertNil(request.headers[.authorization])
            return HTTPResponse(statusCode:.ok,body:Data())
        }
        let task = Task { try await server.run() }
        defer { task.cancel() }
        do {
            try await server.waitUntilListening(timeout:5)
            let listening = await server.listeningAddress
            let address = try XCTUnwrap(listening)
            let port:UInt16
            switch address {
            case .ip4(_,let p),.ip6(_,let p): port = p
            default: throw URLError(.badURL)
            }
            let root = "http://127.0.0.1:\(port)"
            let transport = ProviderHTTPTransport.inference
            var request = URLRequest(url:URL(string:root+"/redirect")!)
            request.setValue("Bearer fixture-one",forHTTPHeaderField:"Authorization")
            let (_,redirect) = try await transport.data(for:request)
            XCTAssertEqual((redirect as? HTTPURLResponse)?.statusCode,302)
            request.url = URL(string:root+"/set")!
            let (_,set) = try await transport.data(for:request)
            XCTAssertEqual((set as? HTTPURLResponse)?.statusCode,200)
            let (_,check) = try await transport.data(from:URL(string:root+"/check")!)
            XCTAssertEqual((check as? HTTPURLResponse)?.statusCode,200)
            XCTAssertFalse(transport.configuration.httpShouldSetCookies)
            XCTAssertNil(transport.configuration.urlCredentialStorage)
            XCTAssertNil(transport.configuration.urlCache)
            await server.stop()
        } catch { await server.stop(); throw error }
    }

    func testFallbackNeverBypassesQuotaGuard() {
        XCTAssertTrue(UpstreamFailure.classify(CopilotError.stage("inference",429)).mayFallback)
        XCTAssertFalse(UpstreamFailure.classify(CopilotError.overageNotDisabled).mayFallback)
        XCTAssertFalse(UpstreamFailure.classify(CopilotError.quotaUnavailable).mayFallback)
        XCTAssertFalse(UpstreamFailure.classify(URLError(.timedOut)).mayFallback)
        XCTAssertFalse(UpstreamFailure.classify(CancellationError()).mayFallback)
    }
}
