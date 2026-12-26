import XCTest

@testable import NanoTeams

final class URLRequestLLMServerBearerTests: XCTestCase {

    private let url = URL(string: "http://localhost:1234/api/v1/chat")!

    // MARK: - Resolver-driven path

    func testApplyBearer_withResolverHit_setsHeader() {
        var request = URLRequest(url: url)
        let resolver = StubLLMTokenResolver(["http://localhost:1234": "secret-token"])
        request.applyLLMServerBearer(baseURL: "http://localhost:1234", resolver: resolver)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret-token")
    }

    func testApplyBearer_withResolverMiss_doesNotSetHeader() {
        var request = URLRequest(url: url)
        let resolver = StubLLMTokenResolver(["http://other:9999": "x"])
        request.applyLLMServerBearer(baseURL: "http://localhost:1234", resolver: resolver)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testApplyBearer_resolverNormalizesURLs() {
        var request = URLRequest(url: url)
        // Stub stored under one form, lookup uses another (case + trailing slash).
        let resolver = StubLLMTokenResolver(["http://LOCALHOST:1234/": "tok"])
        request.applyLLMServerBearer(baseURL: "http://localhost:1234", resolver: resolver)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
    }

    // MARK: - Literal path (used by Test Connection / Fetch Models)

    func testApplyBearer_literal_setsHeader() {
        var request = URLRequest(url: url)
        request.applyLLMServerBearer(literal: "abc")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer abc")
    }

    func testApplyBearer_literalNil_doesNotSetHeader() {
        var request = URLRequest(url: url)
        request.applyLLMServerBearer(literal: nil)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testApplyBearer_literalEmpty_doesNotSetHeader() {
        var request = URLRequest(url: url)
        request.applyLLMServerBearer(literal: "")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testApplyBearer_literalWhitespaceOnly_doesNotSetHeader() {
        var request = URLRequest(url: url)
        request.applyLLMServerBearer(literal: "   \n\t  ")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testApplyBearer_literalTrimsWhitespace() {
        var request = URLRequest(url: url)
        request.applyLLMServerBearer(literal: "  abc  ")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer abc")
    }
}
