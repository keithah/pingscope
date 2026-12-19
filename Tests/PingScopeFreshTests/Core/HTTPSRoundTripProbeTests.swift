import XCTest
@testable import PingScopeCore

final class HTTPSRoundTripProbeClassificationTests: XCTestCase {
    private let host = HostConfig(displayName: "Cloudflare", address: "1.1.1.1", method: .https, port: 443)

    private func measure(throwing error: any Error) async -> PingResult {
        await HTTPSRoundTripProbe(fetcher: ThrowingFetcher(error: error)).measure(host)
    }

    func testSuccessfulRoundTripReportsLatencyAndMetadata() async {
        let result = await HTTPSRoundTripProbe(fetcher: SucceedingFetcher()).measure(host)

        XCTAssertTrue(result.isSuccess)
        XCTAssertNotNil(result.latency)
        XCTAssertEqual(result.metadata.note, "HTTPS response received")
        XCTAssertEqual(result.address, "1.1.1.1")
        XCTAssertEqual(result.port, 443)
    }

    func testTimedOutClassifiesAsTimeout() async {
        let result = await measure(throwing: URLError(.timedOut))
        XCTAssertEqual(result.failureReason, .timeout)
    }

    func testDNSErrorsClassifyAsDNSFailure() async {
        let cannotFind = await measure(throwing: URLError(.cannotFindHost))
        let lookupFailed = await measure(throwing: URLError(.dnsLookupFailed))
        XCTAssertEqual(cannotFind.failureReason, .dnsFailure)
        XCTAssertEqual(lookupFailed.failureReason, .dnsFailure)
    }

    func testConnectivityErrorsClassifyAsNetworkUnavailable() async {
        let cannotConnect = await measure(throwing: URLError(.cannotConnectToHost))
        let connectionLost = await measure(throwing: URLError(.networkConnectionLost))
        XCTAssertEqual(cannotConnect.failureReason, .networkUnavailable)
        XCTAssertEqual(connectionLost.failureReason, .networkUnavailable)
    }

    func testCancelledURLErrorClassifiesAsCancelled() async {
        let result = await measure(throwing: URLError(.cancelled))
        XCTAssertEqual(result.failureReason, .cancelled)
    }

    func testSwiftCancellationClassifiesAsCancelled() async {
        let result = await measure(throwing: CancellationError())
        XCTAssertEqual(result.failureReason, .cancelled)
    }

    func testUnrecognizedErrorClassifiesAsUnknownWithNotePreserved() async {
        let result = await measure(throwing: NSError(domain: "test", code: -1))
        XCTAssertEqual(result.failureReason, .unknown)
        XCTAssertNotNil(result.metadata.note)
    }
}

final class HTTPSRoundTripFetcherValidationTests: XCTestCase {
    private func response(statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "https://example.com/")!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
    }

    func testReachableStatusCodesPassValidation() {
        for code in [200, 204, 301, 399, 400, 404, 429] {
            XCTAssertNoThrow(
                try URLSessionHTTPSRoundTripFetcher.validate(response(statusCode: code)),
                "HTTP \(code) proves the host responded and must count as healthy"
            )
        }
    }

    func testServerErrorStatusCodesThrowWithCode() {
        for code in [500, 503] {
            XCTAssertThrowsError(
                try URLSessionHTTPSRoundTripFetcher.validate(response(statusCode: code))
            ) { error in
                XCTAssertEqual(error as? HTTPSRoundTripError, .httpStatus(code))
            }
        }
    }

    func testFetcherSessionIsEphemeralAndCookieFree() {
        let configuration = URLSessionHTTPSRoundTripFetcher.makeSessionConfiguration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
    }

    func testRedirectDelegateRefusesRedirect() {
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: URL(string: "https://example.com/")!)
        let redirect = HTTPURLResponse(
            url: URL(string: "https://example.com/")!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        let expectation = expectation(description: "redirect completion")
        URLSessionHTTPSRoundTripFetcher.RedirectRefusingDelegate.shared.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: redirect,
            newRequest: URLRequest(url: URL(string: "https://internal.example/")!)
        ) { request in
            XCTAssertNil(request, "redirects must be refused")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 1)
        task.cancel()
    }

    func testNonHTTPResponseThrows() {
        let plain = URLResponse(
            url: URL(string: "https://example.com/")!,
            mimeType: nil,
            expectedContentLength: 0,
            textEncodingName: nil
        )
        XCTAssertThrowsError(try URLSessionHTTPSRoundTripFetcher.validate(plain)) { error in
            XCTAssertEqual(error as? HTTPSRoundTripError, .nonHTTPResponse)
        }
    }
}

final class HTTPSRoundTripStatusFailureTests: XCTestCase {
    private let host = HostConfig(displayName: "Site", address: "example.com", method: .https, port: 443)

    func testHTTPStatusFailureKeepsCodeInNote() async {
        let result = await HTTPSRoundTripProbe(
            fetcher: ThrowingFetcher(error: HTTPSRoundTripError.httpStatus(500))
        ).measure(host)

        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.failureReason, .unknown)
        XCTAssertEqual(result.metadata.note, "HTTP 500 response")
    }

    func testNonHTTPResponseFailureNoteIsDescriptive() async {
        let result = await HTTPSRoundTripProbe(
            fetcher: ThrowingFetcher(error: HTTPSRoundTripError.nonHTTPResponse)
        ).measure(host)

        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.metadata.note, "Non-HTTP response")
    }
}

private struct ThrowingFetcher: HTTPSRoundTripFetching {
    let error: any Error

    func fetch(_ request: URLRequest) async throws {
        throw error
    }
}

private struct SucceedingFetcher: HTTPSRoundTripFetching {
    func fetch(_ request: URLRequest) async throws {}
}
