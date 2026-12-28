import Foundation
import XCTest
@testable import ShadowNotesUI

/// Intercept every request in this session. No sockets or global protocol registration.
private final class TitleResponseStub: URLProtocol, @unchecked Sendable {
    static let stopped = Notification.Name("ShadowNotesTests.TitleResponseStubStopped")

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-262143")
        let status = url.path == "/short" ? 206 : 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let title = Data("<title>Small &amp; clear</title>".utf8)
        if status == 206 {
            client?.urlProtocol(self, didLoad: title)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        // Ignore Range, omit Content-Length and leave the transfer open at the limit.
        let padding = Data(repeating: 32, count: 131_072)
        client?.urlProtocol(self, didLoad: padding)
        client?.urlProtocol(self, didLoad: Data(repeating: 32, count: padding.count - title.count))
        client?.urlProtocol(self, didLoad: title)
    }

    override func stopLoading() {
        NotificationCenter.default.post(name: Self.stopped, object: request.url)
    }
}

extension NoteEditorModelTests {
    func testLinkTitleCancelsOpenResponseAtByteLimitWhenRangeIgnored() async throws {
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid/\(UUID().uuidString)"))
        let stopped = expectation(forNotification: TitleResponseStub.stopped, object: nil) { note in
            (note.object as? URL) == url
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TitleResponseStub.self]
        config.timeoutIntervalForResource = 5
        let result = await LinkMetadataFetcher.fetch(url, configuration: config)
        XCTAssertEqual(result?.title, "Small & clear")
        await fulfillment(of: [stopped], timeout: 2)
    }

    func testLinkTitleAcceptsCompletedShortPartialResponse() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TitleResponseStub.self]
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid/short"))
        let result = await LinkMetadataFetcher.fetch(url, configuration: config)
        XCTAssertEqual(result?.title, "Small & clear")
    }
}
