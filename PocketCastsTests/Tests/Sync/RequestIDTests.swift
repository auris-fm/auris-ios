import XCTest
@testable import PocketCastsServer

/// cloud-api.md request conventions: every Auris request sends X-Request-Id
/// and logs it, so an app log line matches the server's. The sync and
/// up-next requests — foreground (`ApiBaseTask.createRequest`) and
/// background — all carry the header on the request itself.
final class RequestIDTests: XCTestCase {
    private final class RequestRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [URLRequest] = []
        func append(_ request: URLRequest) { lock.lock(); stored.append(request); lock.unlock() }
        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private func recorderConnection(_ recorder: RequestRecorder) -> URLConnection {
        URLConnection(mockHandler: { request in
            recorder.append(request)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
        })
    }

    func test_foregroundSyncPost_carriesARequestID() {
        let recorder = RequestRecorder()
        let task = SyncTask(urlConnection: recorderConnection(recorder))

        _ = task.postToServer(url: ServerConstants.Urls.api() + "api/v1/sync", token: "token", data: Data())

        let sent = recorder.requests.first
        XCTAssertEqual(sent?.url?.path, "/api/v1/sync")
        let id = sent?.value(forHTTPHeaderField: AurisRequestID.headerName)
        XCTAssertNotNil(id, "the sync request itself carries X-Request-Id, not just a log line")
        XCTAssertFalse(id?.isEmpty ?? true)
    }

    func test_foregroundUpNextPost_carriesARequestID() {
        let recorder = RequestRecorder()
        let task = UpNextSyncTask(urlConnection: recorderConnection(recorder))

        _ = task.postToServer(url: ServerConstants.Urls.api() + "api/v1/sync/up-next", token: "token", data: Data())

        let sent = recorder.requests.first
        XCTAssertEqual(sent?.url?.path, "/api/v1/sync/up-next")
        XCTAssertNotNil(sent?.value(forHTTPHeaderField: AurisRequestID.headerName),
                        "the up-next request itself carries X-Request-Id, not just a log line")
    }

    func test_backgroundSyncRequests_carryARequestID() throws {
        let sync = try XCTUnwrap(SyncTask().incrementalSyncRequest(token: "token"))
        XCTAssertNotNil(sync.value(forHTTPHeaderField: AurisRequestID.headerName))
        let upNext = try XCTUnwrap(UpNextSyncTask().createUpNextUrlRequest(token: "token")?.urlRequest)
        XCTAssertNotNil(upNext.value(forHTTPHeaderField: AurisRequestID.headerName))
    }
}
