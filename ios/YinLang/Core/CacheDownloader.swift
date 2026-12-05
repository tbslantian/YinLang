import Foundation

enum CacheDownloadScope: Sendable {
    case online, navidrome
}

enum CacheDownloadSettings {
    static let key = "music-cache-threads"
    static let navidromeKey = "nav-cache-threads"
    static let defaultThreads = 3
    static let threadRange = 1...5

    static func clamp(_ count: Int) -> Int {
        min(threadRange.upperBound, max(threadRange.lowerBound, count))
    }

    static func threads(for scope: CacheDownloadScope = .online, defaults: UserDefaults = .standard) -> Int {
        let preference = scope == .navidrome ? navidromeKey : key
        return clamp(defaults.object(forKey: preference) as? Int ?? defaultThreads)
    }
}

// Current-track and next-track transfers share the limit for their source.
// AVPlayer's own streaming requests are independent of offline cache workers.
private actor CacheTransferGate {
    static let shared = CacheTransferGate()
    private var active: [UUID: CacheDownloadScope] = [:]
    private var waiting: [(id: UUID, scope: CacheDownloadScope, continuation: CheckedContinuation<Void, Error>)] = []

    func acquire(_ id: UUID, scope: CacheDownloadScope) async throws {
        try Task.checkCancellation()
        if canStart(scope) {
            active[id] = scope
            return
        }
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation {
                waiting.append((id, scope, $0))
                advance()
            }
        }, onCancel: { Task { await self.cancel(id) } })
    }

    func release(_ id: UUID) {
        active.removeValue(forKey: id)
        advance()
    }

    private func cancel(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func canStart(_ scope: CacheDownloadScope) -> Bool {
        let online = CacheDownloadSettings.threads(for: .online)
        let navidrome = CacheDownloadSettings.threads(for: .navidrome)
        let limit = scope == .navidrome ? navidrome : online
        return active.count < max(online, navidrome) && active.values.filter { $0 == scope }.count < limit
    }

    private func advance() {
        while let index = waiting.firstIndex(where: { canStart($0.scope) }) {
            let (id, scope, continuation) = waiting.remove(at: index)
            active[id] = scope
            continuation.resume()
        }
    }
}

enum CacheDownloader {
    private struct RangeInfo {
        let start: Int64, end: Int64, total: Int64
        init?(_ response: HTTPURLResponse) {
            guard let text = response.value(forHTTPHeaderField: "Content-Range"), text.hasPrefix("bytes ") else { return nil }
            let fields = text.dropFirst(6).split(whereSeparator: { $0 == "-" || $0 == "/" })
            guard fields.count == 3, let start = Int64(fields[0]), let end = Int64(fields[1]), let total = Int64(fields[2]),
                  start >= 0, end >= start, total > end else { return nil }
            self.start = start; self.end = end; self.total = total
        }
    }
    static func download(_ url: URL, headers: [String: String], maximumBytes: Int64,
                         scope: CacheDownloadScope = .online, allowsRanges: Bool = true,
                         beforeTransfer: (@Sendable () async throws -> Void)? = nil) async throws -> (URL, HTTPURLResponse) {
        let threads = allowsRanges ? CacheDownloadSettings.threads(for: scope) : 1
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 90; config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = threads
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var base = URLRequest(url: url); base.allHTTPHeaderFields = headers
        base.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if threads == 1 { return try await transfer(base, session: session, scope: scope, beforeTransfer: beforeTransfer) }
        var probe = base; probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (sample, response) = try await transfer(probe, session: session, scope: scope, beforeTransfer: beforeTransfer)
        // A server that ignores Range already returned the complete file.
        if response.statusCode == 200 { return (sample, response) }
        defer { try? FileManager.default.removeItem(at: sample) }
        guard response.statusCode == 206, let size = RangeInfo(response), size.start == 0, size.end == 0 else {
            return try await transfer(base, session: session, scope: scope, beforeTransfer: beforeTransfer)
        }
        guard size.total <= maximumBytes else { throw AppFailure.message("音频超过缓存上限") }
        let mime = response.mimeType ?? ""
        guard !mime.contains("text"), !mime.contains("json"), !mime.contains("mpegurl") else { throw AppFailure.message("缓存地址没有返回音频") }
        if size.total < 262144 { return try await transfer(base, session: session, scope: scope, beforeTransfer: beforeTransfer) }
        let result = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cache-download")
        FileManager.default.createFile(atPath: result.path, contents: nil)
        do {
            let output = try FileHandle(forWritingTo: result)
            defer { try? output.close() }
            try output.truncate(atOffset: UInt64(size.total))
            let etag = response.value(forHTTPHeaderField: "ETag")
            let validator = etag.flatMap { $0.hasPrefix("W/") ? nil : $0 } ?? response.value(forHTTPHeaderField: "Last-Modified")
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<threads {
                    let start = size.total * Int64(index) / Int64(threads)
                    let end = size.total * Int64(index + 1) / Int64(threads) - 1
                    group.addTask {
                        var request = base; request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                        if let validator { request.setValue(validator, forHTTPHeaderField: "If-Range") }
                        let (part, reply) = try await transfer(request, session: session, scope: scope, beforeTransfer: beforeTransfer)
                        defer { try? FileManager.default.removeItem(at: part) }
                        guard reply.statusCode == 206, let range = RangeInfo(reply), range.start == start, range.end == end, range.total == size.total,
                              (try part.resourceValues(forKeys: [.fileSizeKey])).fileSize == Int(end - start + 1),
                              etag == nil || reply.value(forHTTPHeaderField: "ETag") == etag else { throw AppFailure.message("服务器分段响应不完整") }
                        // Each worker writes to its own handle at a disjoint offset.
                        let input = try FileHandle(forReadingFrom: part), writer = try FileHandle(forWritingTo: result)
                        defer { try? input.close(); try? writer.close() }
                        try writer.seek(toOffset: UInt64(start))
                        while let data = try input.read(upToCount: 131072), !data.isEmpty {
                            try Task.checkCancellation(); try writer.write(contentsOf: data)
                        }
                    }
                }
                try await group.waitForAll()
            }
            try Task.checkCancellation()
            var fields: [String: String] = ["Content-Length": String(size.total), "Content-Type": mime]
            if let etag { fields["ETag"] = etag }
            let complete = HTTPURLResponse(url: response.url ?? url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: fields)!
            return (result, complete)
        } catch {
            try? FileManager.default.removeItem(at: result)
            try Task.checkCancellation()
            // A changed file or a server with broken range support is retried
            // as one complete response, never assembled from inconsistent parts.
            return try await transfer(base, session: session, scope: scope, beforeTransfer: beforeTransfer)
        }
    }
    private static func transfer(_ request: URLRequest, session: URLSession, scope: CacheDownloadScope,
                                 beforeTransfer: (@Sendable () async throws -> Void)?) async throws -> (URL, HTTPURLResponse) {
        let id = UUID()
        try await CacheTransferGate.shared.acquire(id, scope: scope)
        do {
            try await beforeTransfer?()
            try Task.checkCancellation()
            let (file, response) = try await session.download(for: request)
            guard let http = response as? HTTPURLResponse else { try? FileManager.default.removeItem(at: file); throw AppFailure.message("无效缓存响应") }
            await CacheTransferGate.shared.release(id)
            return (file, http)
        } catch { await CacheTransferGate.shared.release(id); throw error }
    }
}
