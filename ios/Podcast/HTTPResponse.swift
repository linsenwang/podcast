import Foundation

extension URL {
    var hasWebAddress: Bool {
        guard let scheme = scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host, !host.isEmpty else { return false }
        return port.map { (1...65535).contains($0) } ?? true
    }
}

extension HTTPURLResponse {
    var isPartialDocument: Bool {
        statusCode == 206 || value(forHTTPHeaderField: "Content-Range") != nil
    }

    var isCompleteDocument: Bool {
        statusCode == 200 && !isPartialDocument
    }

    var allowsCaching: Bool {
        value(forHTTPHeaderField: "Cache-Control")?.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == "no-store"
        } != true
    }
}

extension URLSession.AsyncBytes {
    // 分块和压缩响应可能没有可靠的 Content-Length。按实际读取的字节数限流，超限立即取消。
    func read(upTo limit: Int) async throws -> Data {
        do {
            try Task.checkCancellation()
            let expected = task.response?.expectedContentLength ?? -1
            guard limit >= 0, expected <= limit else { throw URLError(.dataLengthExceedsMaximum) }
            var data = Data(capacity: Int(Swift.max(0, expected)))
            let blockSize = Swift.min(16 * 1024, limit)
            var buffer = [UInt8]()
            buffer.reserveCapacity(blockSize)
            for try await byte in self {
                guard data.count + buffer.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                buffer.append(byte)
                if buffer.count == blockSize {
                    try Task.checkCancellation()
                    data.append(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            try Task.checkCancellation()
            data.append(contentsOf: buffer)
            return data
        } catch {
            task.cancel()
            throw error
        }
    }
}
