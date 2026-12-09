import Foundation
@testable import SnipZLCore
import Testing

struct OnlineTranslationTests {
    @Test(arguments: [
        ("https://api.deepseek.com", "https://api.deepseek.com/chat/completions"),
        ("https://api.deepseek.com/v1/", "https://api.deepseek.com/v1/chat/completions"),
        ("https://example.com", "https://example.com/v1/chat/completions"),
        ("https://example.com/api/v1", "https://example.com/api/v1/chat/completions"),
        ("https://example.com/v1/chat/completions", "https://example.com/v1/chat/completions"),
        ("https://example.com/custom-translation", "https://example.com/custom-translation")
    ])
    func resolvesCompatibleEndpoints(configured: String, expected: String) throws {
        let endpoint = try OnlineTranslation.endpoint(provider: .openAI, override: configured)
        #expect(endpoint.absoluteString == configured)
        #expect(OnlineTranslation.requestEndpoint(for: endpoint, provider: .openAI).absoluteString == expected)
    }

    @Test func routesDeepSeekBaseURLThroughChatCompletions() async throws {
        let endpoint = try OnlineTranslation.endpoint(provider: .openAI, override: "https://api.deepseek.com")
        let results = try await OnlineTranslation.translate(
            ["Good morning"], source: nil, target: "zh-Hans", provider: .openAI,
            endpoint: endpoint, model: "deepseek-flash", key: "mock-key", session: makeSession()
        )
        #expect(results == ["早上好"])
    }

    @Test func identifiesModelNotFoundResponse() async throws {
        let endpoint = try OnlineTranslation.endpoint(provider: .openAI, override: "https://example.com/v1")
        await #expect(throws: OnlineTranslationError.self) {
            do {
                _ = try await OnlineTranslation.translate(
                    ["Good morning"], source: nil, target: "zh-Hans", provider: .openAI,
                    endpoint: endpoint, model: "unavailable", key: "mock-key", session: makeSession()
                )
            } catch {
                guard case OnlineTranslationError.modelNotFound("unavailable") = error else {
                    Issue.record("Expected model_not_found, received \(error)")
                    throw error
                }
                throw error
            }
        }
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockChatEndpoint.self]
        return URLSession(configuration: configuration)
    }
}

private final class MockChatEndpoint: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let body: String
        if request.httpMethod == "POST", request.value(forHTTPHeaderField: "Authorization") == "Bearer mock-key",
           url.absoluteString == "https://api.deepseek.com/chat/completions" {
            status = 200
            body = #"{"choices":[{"message":{"content":"[\"早上好\"]"}}]}"#
        } else if url.absoluteString == "https://example.com/v1/chat/completions" {
            status = 404
            body = #"{"error":{"code":"model_not_found"}}"#
        } else {
            status = 404
            body = "Not Found"
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
