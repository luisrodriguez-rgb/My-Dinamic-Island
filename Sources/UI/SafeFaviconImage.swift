import AppKit
import Darwin
import Foundation
import ImageIO
import SwiftUI

/// Hardened favicon URL validator, DNS/IP-literal SSRF guard, and no-redirect loader.
enum SafeFaviconValidator {
    static let maxDataFaviconBytes = 65_536
    static let maxHTTPSFaviconChars = 2_048
    static let maxDownloadedBytes = 256 * 1024

    private static let allowedDataImagePrefixes = [
        "data:image/png;",
        "data:image/jpeg;",
        "data:image/jpg;",
        "data:image/webp;",
        "data:image/gif;",
        "data:image/x-icon;",
        "data:image/vnd.microsoft.icon;"
    ]

    static func sanitizedURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased() else {
            return nil
        }

        if scheme == "data" {
            guard trimmed.utf8.count <= maxDataFaviconBytes else { return nil }
            let lowerPrefix = trimmed.prefix(40).lowercased()
            guard allowedDataImagePrefixes.contains(where: { lowerPrefix.hasPrefix($0) }) else {
                return nil
            }
            return url
        }

        guard scheme == "https",
              trimmed.utf8.count <= maxHTTPSFaviconChars,
              url.user == nil,
              url.password == nil,
              let host = url.host,
              !host.isEmpty,
              !isDisallowedHost(host) else {
            return nil
        }

        return url
    }

    static func isDisallowedHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return true }

        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") {
            return true
        }

        let unbracketed = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))

        // Check IPv6 literal via canonical inet_pton.
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, unbracketed, &ipv6) == 1 {
            return isDisallowedIPv6(ipv6)
        }

        // Check IPv4 literal via canonical inet_pton and BSD inet_aton (catches octal/shorthand/leading-zero ambiguity).
        let labels = unbracketed.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count <= 1 {
            return true
        }
        if let lastLabel = labels.last, isNumericOrPrefixedToken(lastLabel) {
            if labels.count != 4 {
                return true
            }
            if labels.contains(where: { $0.count > 1 && $0.hasPrefix("0") }) {
                return true
            }
        }
        if labels.allSatisfy(isNumericOrPrefixedToken) {
            if labels.count != 4 || labels.contains(where: { $0.count > 1 && $0.hasPrefix("0") }) {
                return true
            }
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, unbracketed, &ipv4) == 1 {
            return isDisallowedIPv4(UInt32(bigEndian: ipv4.s_addr))
        }
        if inet_aton(unbracketed, &ipv4) != 0 {
            return isDisallowedIPv4(UInt32(bigEndian: ipv4.s_addr))
        }
        if let lastLabel = labels.last, isNumericOrPrefixedToken(lastLabel) {
            return true
        }
        if labels.allSatisfy(isNumericOrPrefixedToken) {
            return true
        }

        return false
    }

    static func resolvesOnlyToPublicAddresses(host: String) -> Bool {
        var cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while cleanHost.hasSuffix(".") {
            cleanHost.removeLast()
        }
        cleanHost = cleanHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !cleanHost.isEmpty, !isDisallowedHost(cleanHost) else {
            return false
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(cleanHost, nil, &hints, &result)
        guard status == 0, let head = result else {
            return false
        }
        defer { freeaddrinfo(head) }

        var cursor: UnsafeMutablePointer<addrinfo>? = head
        var sawAddress = false
        while let current = cursor {
            guard let addr = current.pointee.ai_addr else {
                cursor = current.pointee.ai_next
                continue
            }
            sawAddress = true
            switch Int32(addr.pointee.sa_family) {
            case AF_INET:
                let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                if isDisallowedIPv4(UInt32(bigEndian: sin.sin_addr.s_addr)) {
                    return false
                }
            case AF_INET6:
                let sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                if isDisallowedIPv6(sin6.sin6_addr) {
                    return false
                }
            default:
                return false
            }
            cursor = current.pointee.ai_next
        }
        return sawAddress
    }

    private static func isNumericOrPrefixedToken(_ token: Substring) -> Bool {
        guard !token.isEmpty else { return false }
        let lower = token.lowercased()
        if lower.hasPrefix("0x") {
            return lower.dropFirst(2).allSatisfy(\.isHexDigit)
        }
        return lower.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isDisallowedIPv4(_ ip: UInt32) -> Bool {
        // 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8
        if (ip & 0xFF00_0000) == 0x0000_0000 { return true }
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true }
        if (ip & 0xFFC0_0000) == 0x6440_0000 { return true }
        if (ip & 0xFF00_0000) == 0x7F00_0000 { return true }
        // 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.0.2.0/24, 192.168.0.0/16
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return true }
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true }
        if (ip & 0xFFFF_FF00) == 0xC000_0000 { return true }
        if (ip & 0xFFFF_FF00) == 0xC000_0200 { return true }
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true }
        // 198.18.0.0/15, 198.51.100.0/24, 203.0.113.0/24
        if (ip & 0xFFFE_0000) == 0xC612_0000 { return true }
        if (ip & 0xFFFF_FF00) == 0xC633_6400 { return true }
        if (ip & 0xFFFF_FF00) == 0xCB00_7100 { return true }
        // 224.0.0.0/4+ (multicast, reserved, broadcast)
        if ip >= 0xE000_0000 { return true }
        return false
    }

    private static func isDisallowedIPv6(_ address: in6_addr) -> Bool {
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        guard bytes.count == 16 else { return true }

        // Unspecified :: or loopback ::1
        let leadingZeroCount = bytes.prefix(15).filter { $0 == 0 }.count
        if leadingZeroCount == 15 && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }
        // ULA fc00::/7
        if (bytes[0] & 0xFE) == 0xFC {
            return true
        }
        // Link-local fe80::/10
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return true
        }
        // Multicast ff00::/8
        if bytes[0] == 0xFF {
            return true
        }
        // IPv4-mapped ::ffff:0:0/96 or IPv4-compatible ::/96
        let firstTenZero = bytes[0..<10].allSatisfy { $0 == 0 }
        let isMapped = firstTenZero && bytes[10] == 0xFF && bytes[11] == 0xFF
        let isCompatible = firstTenZero && bytes[10] == 0x00 && bytes[11] == 0x00
        if isMapped || isCompatible {
            let embeddedIPv4 =
                (UInt32(bytes[12]) << 24) |
                (UInt32(bytes[13]) << 16) |
                (UInt32(bytes[14]) << 8) |
                UInt32(bytes[15])
            return isDisallowedIPv4(embeddedIPv4)
        }
        return false
    }
}

final class FaviconMemoryCache: @unchecked Sendable {
    static let shared = FaviconMemoryCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    func image(for url: URL) -> NSImage? {
        cache.object(forKey: url.absoluteString as NSString)
    }

    func insert(_ image: NSImage, for url: URL, cost: Int) {
        cache.setObject(image, forKey: url.absoluteString as NSString, cost: max(1, cost))
    }
}

private final class BoundedDownloadDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private struct Transfer {
        let maxBytes: Int
        var buffer = Data()
        var continuation: CheckedContinuation<Data?, Never>?
        var completed = false
    }

    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]

    func start(
        task: URLSessionDataTask,
        maxBytes: Int,
        continuation: CheckedContinuation<Data?, Never>
    ) {
        lock.lock()
        transfers[task.taskIdentifier] = Transfer(
            maxBytes: maxBytes,
            buffer: Data(),
            continuation: continuation,
            completed: false
        )
        lock.unlock()
        task.resume()
    }

    private func finishTask(_ task: URLSessionTask, with data: Data?) {
        lock.lock()
        guard var transfer = transfers.removeValue(forKey: task.taskIdentifier),
              !transfer.completed else {
            lock.unlock()
            return
        }
        transfer.completed = true
        let cont = transfer.continuation
        transfer.continuation = nil
        lock.unlock()
        cont?.resume(returning: data)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Refuse all HTTP redirects to prevent public URLs from bouncing into local/internal targets.
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode) else {
            completionHandler(.cancel)
            finishTask(dataTask, with: nil)
            return
        }
        if let mime = http.mimeType?.lowercased(), !mime.hasPrefix("image/") {
            completionHandler(.cancel)
            finishTask(dataTask, with: nil)
            return
        }

        lock.lock()
        let maxBytes = transfers[dataTask.taskIdentifier]?.maxBytes ?? SafeFaviconValidator.maxDownloadedBytes
        if http.expectedContentLength > Int64(maxBytes) {
            lock.unlock()
            completionHandler(.cancel)
            finishTask(dataTask, with: nil)
            return
        }
        if http.expectedContentLength > 0 {
            transfers[dataTask.taskIdentifier]?.buffer.reserveCapacity(Int(http.expectedContentLength))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        guard var transfer = transfers[dataTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        if transfer.buffer.count + data.count > transfer.maxBytes {
            transfers[dataTask.taskIdentifier] = nil
            transfer.completed = true
            let cont = transfer.continuation
            lock.unlock()
            dataTask.cancel()
            cont?.resume(returning: nil)
            return
        }
        transfer.buffer.append(data)
        transfers[dataTask.taskIdentifier] = transfer
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard error == nil else {
            finishTask(task, with: nil)
            return
        }
        lock.lock()
        guard var transfer = transfers.removeValue(forKey: task.taskIdentifier),
              !transfer.completed else {
            lock.unlock()
            return
        }
        transfer.completed = true
        let resultData = transfer.buffer.isEmpty ? nil : transfer.buffer
        let cont = transfer.continuation
        lock.unlock()
        cont?.resume(returning: resultData)
    }
}

private actor SafeFaviconLoader {
    static let shared = SafeFaviconLoader()

    private static let negativeCacheTTL: Duration = .seconds(300)
    private static let maxNegativeEntries = 200
    private static let maxThumbnailPixelSize = 96

    private let sessionDelegate = BoundedDownloadDelegate()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5.0
        config.timeoutIntervalForResource = 5.0
        return URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
    }()

    private var inFlight: [String: Task<NSImage?, Never>] = [:]
    private var failedAt: [String: ContinuousClock.Instant] = [:]

    func image(for url: URL) async -> NSImage? {
        if let cached = FaviconMemoryCache.shared.image(for: url) {
            return cached
        }

        let key = url.absoluteString
        let now = ContinuousClock.now
        if let failedTime = failedAt[key] {
            if now - failedTime < Self.negativeCacheTTL {
                return nil
            }
            failedAt.removeValue(forKey: key)
        }

        if let existingTask = inFlight[key] {
            return await existingTask.value
        }

        let task = Task<NSImage?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.fetchAndDecode(url: url)
        }
        inFlight[key] = task
        let image = await task.value
        inFlight.removeValue(forKey: key)

        if let image {
            failedAt.removeValue(forKey: key)
            FaviconMemoryCache.shared.insert(image, for: url, cost: Self.estimatedByteCost(for: image))
        } else {
            if failedAt.count >= Self.maxNegativeEntries {
                failedAt.removeAll(keepingCapacity: true)
            }
            failedAt[key] = ContinuousClock.now
        }

        return image
    }

    private func fetchAndDecode(url: URL) async -> NSImage? {
        if url.scheme?.lowercased() == "data" {
            guard let data = try? Data(contentsOf: url),
                  data.count <= SafeFaviconValidator.maxDataFaviconBytes else {
                return nil
            }
            return Self.decodeDownsampledImage(from: data)
        }

        guard let host = url.host,
              SafeFaviconValidator.resolvesOnlyToPublicAddresses(host: host) else {
            return nil
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.0)
        request.httpShouldHandleCookies = false

        let data = await downloadBounded(request: request)
        guard let data else { return nil }
        return Self.decodeDownsampledImage(from: data)
    }

    private func downloadBounded(request: URLRequest) async -> Data? {
        let task = session.dataTask(with: request)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                sessionDelegate.start(
                    task: task,
                    maxBytes: SafeFaviconValidator.maxDownloadedBytes,
                    continuation: continuation
                )
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static func decodeDownsampledImage(from data: Data) -> NSImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        if let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxThumbnailPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
        }
        return NSImage(data: data)
    }

    private static func estimatedByteCost(for image: NSImage) -> Int {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return rep.pixelsWide * rep.pixelsHigh * 4
        }
        return max(1024, Int(image.size.width * image.size.height) * 4)
    }
}

/// Safe SwiftUI favicon view backed by `SafeFaviconValidator` and `FaviconMemoryCache` / `SafeFaviconLoader`.
struct SafeFaviconImage<Fallback: View>: View {
    let url: URL?
    @ViewBuilder let fallback: () -> Fallback

    @State private var loadedImage: NSImage?

    var body: some View {
        let immediateHit = url.flatMap { FaviconMemoryCache.shared.image(for: $0) }
        let displayImage = immediateHit ?? loadedImage
        Group {
            if let displayImage {
                Image(nsImage: displayImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                fallback()
            }
        }
        .task(id: url) {
            guard let url else {
                loadedImage = nil
                return
            }
            if let cached = FaviconMemoryCache.shared.image(for: url) {
                loadedImage = cached
                return
            }
            loadedImage = nil
            let fetched = await SafeFaviconLoader.shared.image(for: url)
            guard !Task.isCancelled else { return }
            loadedImage = fetched
        }
    }
}
