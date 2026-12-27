import Foundation
import BradOSCore
import Testing
@testable import Brad_OS

@Suite(.serialized)
struct APIClientBarcodePrivacyTests {
    @Test("wallet requests opt out of HTTP and client response caching")
    func walletRequestUsesNoStorePolicy() async throws {
        MockURLProtocol.reset()
        defer { MockURLProtocol.reset() }
        var capturedRequest: URLRequest?
        MockURLProtocol.requestHandler = { request in
            capturedRequest = request
            guard let responseURL = request.url ?? URL(string: "http://test.local") else {
                throw APIClientTestError.invalidResponse
            }
            let response = HTTPURLResponse(
                url: responseURL,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Cache-Control": "public, max-age=3600"]
            )
            guard let response else { throw APIClientTestError.invalidResponse }
            return (response, Data("{\"success\":true,\"data\":[]}".utf8))
        }

        let client = makeClient()
        let barcodes = try await client.getBarcodes()

        #expect(barcodes.isEmpty)
        #expect(capturedRequest?.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(capturedRequest?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(capturedRequest?.url?.query == nil)
    }

    @Test("wallet decode errors do not return card values in diagnostics")
    func walletDecodeFailureUsesGenericDiagnostic() async {
        MockURLProtocol.reset()
        defer { MockURLProtocol.reset() }
        let cardValue = "SYNTHETIC-PRIVATE-CARD-VALUE"
        MockURLProtocol.requestHandler = { request in
            guard let responseURL = request.url ?? URL(string: "http://test.local") else {
                throw APIClientTestError.invalidResponse
            }
            guard let response = HTTPURLResponse(
                url: responseURL,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ) else { throw APIClientTestError.invalidResponse }
            let body = "{\"success\":true,\"data\":\"\(cardValue)\"}"
            return (response, Data(body.utf8))
        }

        do {
            _ = try await makeClient().getBarcodes()
            Issue.record("Expected the malformed barcode response to fail decoding")
        } catch let error as APIError {
            #expect(error.localizedDescription == "Failed to decode barcode response")
            #expect(error.localizedDescription.contains(cardValue) == false)
        } catch {
            Issue.record("Unexpected error type for malformed barcode response")
        }
    }

    private func makeClient() -> APIClient {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.urlCache = nil
        sessionConfiguration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: sessionConfiguration)
        guard let baseURL = URL(string: "http://test.local/api/dev") else {
            preconditionFailure("Could not create API test URL")
        }
        return APIClient(configuration: APIConfiguration(baseURL: baseURL), session: session)
    }
}

private enum APIClientTestError: Error {
    case invalidResponse
}
