import XCTest
@testable import SuperWhisper

private final class RecoveryURLProtocol: URLProtocol {
    static var replies: [(Int, Data)] = []
    static var failure: Error?
    static var receivedBodies: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let failure = Self.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 2048)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: 2048)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
        }
        Self.receivedBodies.append(String(decoding: body, as: UTF8.self))
        let reply = Self.replies.removeFirst()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.1)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class TranscriptionRecoveryTests: XCTestCase {
    override func setUp() {
        RecoveryURLProtocol.replies = []
        RecoveryURLProtocol.failure = nil
        RecoveryURLProtocol.receivedBodies = []
    }

    private func service() -> TranscriptionService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RecoveryURLProtocol.self]
        return TranscriptionService(session: URLSession(configuration: configuration))
    }

    func testAPIKeySeparatesAuthFailureServiceFailureAndNetworkFailure() async {
        let service = service()
        RecoveryURLProtocol.replies = [(401, Data())]
        let rejected = await service.testAPIKey("fixture")
        XCTAssertEqual(rejected, .rejected)
        RecoveryURLProtocol.replies = [(503, Data())]
        let server = await service.testAPIKey("fixture")
        guard case .inconclusive = server else { return XCTFail("503 must be inconclusive") }
        RecoveryURLProtocol.failure = URLError(.notConnectedToInternet)
        let offline = await service.testAPIKey("fixture")
        guard case .inconclusive = offline else { return XCTFail("Offline must be inconclusive") }
        RecoveryURLProtocol.failure = nil
        RecoveryURLProtocol.replies = [(200, Data())]
        let valid = await service.testAPIKey("fixture")
        XCTAssertEqual(valid, .valid)
    }

    func testFallbackReturnsEffectiveModelAndOriginalLanguage() async throws {
        let audio = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data([0, 1, 2]).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }
        RecoveryURLProtocol.replies = [(200, Data("{}".utf8)), (200, Data(#"{"text":"resposta válida"}"#.utf8))]
        let result = try await service().transcribeResult(audioFileURL: audio, model: .gptTranscribe,
                                                         language: .portuguese, vocabularyTerms: [], apiKey: "fixture")
        XCTAssertEqual(result.model, TranscriptionModel.gpt4oTranscribe.rawValue)
        XCTAssertEqual(result.language, "pt")
        XCTAssertEqual(result.text, "resposta válida")
        XCTAssertEqual(RecoveryURLProtocol.receivedBodies.count, 2)
        XCTAssertTrue(RecoveryURLProtocol.receivedBodies[0].contains("gpt-transcribe"))
        XCTAssertTrue(RecoveryURLProtocol.receivedBodies[1].contains("gpt-4o-transcribe"))
        XCTAssertTrue(RecoveryURLProtocol.receivedBodies[1].contains("\r\npt\r\n"))
    }

    @MainActor func testRetryReservationDeduplicatesAndReleasesAfterFailure() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = PendingTranscriptionService(fileURL: directory.appendingPathComponent("pending.json"))
        pending.addPending(audioFilename: "fixture.wav", durationSeconds: 1, model: "old", language: "old", error: "fixture")
        let id = try XCTUnwrap(pending.entries.first?.id)
        XCTAssertNotNil(pending.reserveRetry(id: id))
        XCTAssertNil(pending.reserveRetry(id: id))
        XCTAssertFalse(pending.retryableIDs.contains(id))
        XCTAssertEqual(pending.entries[0].retryCount, 1)
        pending.updateStatus(id: id, status: .failed, error: "retryable failure")
        XCTAssertNotNil(pending.reserveRetry(id: id))
        XCTAssertEqual(pending.entries[0].retryCount, 2)
        pending.removePending(id: id)
        XCTAssertNil(pending.reserveRetry(id: id))
    }
}
