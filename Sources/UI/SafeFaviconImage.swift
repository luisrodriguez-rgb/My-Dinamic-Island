import AppKit
import Darwin
import Foundation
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
            let lower = trimmed.lowercased()
            guard allowedDataImagePrefixes.contains(where: { lower.hasPrefix($0) }) else {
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

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
}

@MainActor
private final class SafeFaviconCache {
    static let shared = SafeFaviconCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()

    private let sessionDelegate = NoRedirectSessionDelegate()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5.0
        config.timeoutIntervalForResource = 5.0
        return URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)
    }()

    func image(for url: URL) async -> NSImage? {
        let key = url.absoluteString as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        if url.scheme?.lowercased() == "data" {
            guard let data = try? Data(contentsOf: url),
                  data.count <= SafeFaviconValidator.maxDataFaviconBytes,
                  let image = NSImage(data: data) else {
                return nil
            }
            cache.setObject(image, forKey: key)
            return image
        }

        guard let host = url.host else { return nil }
        let isPublic = await Task.detached(priority: .utility) {
            SafeFaviconValidator.resolvesOnlyToPublicAddresses(host: host)
        }.value
        guard isPublic else { return nil }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.0)
        request.httpShouldHandleCookies = false

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return nil
            }
            if let mime = http.mimeType?.lowercased(), !mime.hasPrefix("image/") {
                return nil
            }
            let maxBytes = SafeFaviconValidator.maxDownloadedBytes
            if http.expectedContentLength > Int64(maxBytes) {
                return nil
            }

            var data = Data()
            if http.expectedContentLength > 0 {
                data.reserveCapacity(Int(http.expectedContentLength))
            }
            for try await byte in bytes {
                if data.count >= maxBytes {
                    return nil
                }
                data.append(byte)
            }

            guard let image = NSImage(data: data) else {
                return nil
            }
            cache.setObject(image, forKey: key)
            return image
        } catch {
            return nil
        }
    }
}

/// Safe SwiftUI favicon view backed by `SafeFaviconValidator` and `SafeFaviconCache`.
struct SafeFaviconImage<Fallback: View>: View {
    let url: URL?
    @ViewBuilder let fallback: () -> Fallback

    @State private var loadedImage: NSImage?

    var body: some View {
        Group {
            if let loadedImage {
                Image(nsImage: loadedImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                fallback()
            }
        }
        .task(id: url) {
            loadedImage = nil
            guard let url else { return }
            loadedImage = await SafeFaviconCache.shared.image(for: url)
        }
    }
}
