import Foundation
import zlib

/// A URLProtocol stub that stands in for Sentry's ingest host: it records every envelope the
/// SDK posts and answers 200 so the SDK treats it as delivered.
final class SentryEnvelopeStub: URLProtocol {
    struct Item {
        let header: [String: Any]
        let payload: Data
    }

    struct Envelope {
        let header: [String: Any]
        let items: [Item]
    }

    private static let lock = NSLock()
    private static var captured: [Envelope] = []

    static var envelopes: [Envelope] {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        captured = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let body = Self.body(of: request), let envelope = Self.parse(body) {
            Self.lock.lock()
            Self.captured.append(envelope)
            Self.lock.unlock()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// The request body as the SDK wrote it: the transport gzips every envelope it posts.
    private static func body(of request: URLRequest) -> Data? {
        guard var data = readBody(from: request) else { return nil }
        if request.value(forHTTPHeaderField: "Content-Encoding") == "gzip" {
            guard let inflated = gunzip(data) else { return nil }
            data = inflated
        }
        return data
    }

    private static func gunzip(_ data: Data) -> Data? {
        var stream = z_stream()
        // 15 window bits + 16 for the gzip wrapper.
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        var output = Data()
        let status: Int32 = data.withUnsafeBytes { input -> Int32 in
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var result: Int32 = Z_OK
            while true {
                let written = buffer.withUnsafeMutableBufferPointer { out -> Int in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunk)
                    result = inflate(&stream, Z_NO_FLUSH)
                    return chunk - Int(stream.avail_out)
                }
                if written > 0 {
                    output.append(buffer, count: written)
                }
                if result == Z_STREAM_END || result != Z_OK { return result }
            }
        }
        return status == Z_STREAM_END ? output : nil
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    /// Splits a Sentry envelope into its header and items: a JSON header line, then for each
    /// item a JSON header line and its payload (the `length` bytes when given, else up to the
    /// next newline).
    static func parse(_ data: Data) -> Envelope? {
        var index = data.startIndex
        func readLine() -> Data? {
            guard index < data.endIndex else { return nil }
            guard let newline = data[index...].firstIndex(of: UInt8(ascii: "\n")) else { return nil }
            let line = data[index..<newline]
            index = data.index(after: newline)
            return Data(line)
        }
        func json(_ line: Data) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        }

        guard let headerLine = readLine(), let header = json(headerLine) else { return nil }
        var items: [Item] = []
        while let itemHeaderLine = readLine() {
            guard let itemHeader = json(itemHeaderLine) else { break }
            let payload: Data
            if let length = itemHeader["length"] as? Int {
                let end = data.index(index, offsetBy: length, limitedBy: data.endIndex) ?? data.endIndex
                payload = Data(data[index..<end])
                index = end
                if index < data.endIndex, data[index] == UInt8(ascii: "\n") {
                    index = data.index(after: index)
                }
            } else if let line = readLine() {
                payload = line
            } else {
                payload = Data()
            }
            items.append(Item(header: itemHeader, payload: payload))
        }
        return Envelope(header: header, items: items)
    }
}
