import ClipCore
import ClipStorage
import Foundation

public struct ParsedHTMLMetadata: Sendable, Equatable {
    public let title: String?
    public let ogImageURL: URL?
    public let faviconURL: URL?

    public init(title: String?, ogImageURL: URL?, faviconURL: URL?) {
        self.title = title
        self.ogImageURL = ogImageURL
        self.faviconURL = faviconURL
    }
}

public final class LinkMetadataWorker: LinkMetadataServiceProtocol, @unchecked Sendable {
    private let storage: any ClipStorageProtocol
    private let session: URLSession
    private let isEnabled: @Sendable () -> Bool
    public var onMetadataUpdated: (@Sendable (String) -> Void)?

    public init(
        storage: any ClipStorageProtocol,
        configuration: URLSessionConfiguration = .ephemeral,
        isEnabled: @escaping @Sendable () -> Bool = { false }
    ) {
        self.storage = storage
        self.isEnabled = isEnabled
        let config = configuration
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 8
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Clio/1.0"
        ]
        self.session = URLSession(configuration: config)
    }

    public func enqueueLinkMetadata(for item: ClipItem, url: URL) {
        guard isEnabled() else { return }
        let itemID = item.id
        let existingMeta = item.previewMeta

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.fetchAndPersist(itemID: itemID, url: url, existingMeta: existingMeta)
        }
    }

    public func cancelPendingRequests() {
        session.getAllTasks { tasks in
            guard !self.isEnabled() else { return }
            tasks.forEach { $0.cancel() }
        }
    }

    private func fetchAndPersist(itemID: String, url: URL, existingMeta: PreviewMetadata) async {
        do {
            guard let (data, response) = try await download(from: url, maxBytes: 256 * 1024, allowPrefix: true),
                  let html = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .isoLatin1) else {
                return
            }
            let parsed = Self.parseHTMLMetadata(html: html, baseURL: response.url ?? url)
            var updatedMeta = existingMeta
            if let title = parsed.title, !title.isEmpty {
                updatedMeta.linkTitle = title
            }

            // Fetch OG thumbnail if available
            if let ogURL = parsed.ogImageURL,
               let (imgData, _) = try? await download(from: ogURL, maxBytes: 2 * 1024 * 1024),
               let thumb = ThumbnailGenerator.generateThumbnail(from: imgData, maxPixelSize: 480) {
                let filename = "link-\(itemID).jpg"
                if let saved = try? storage.saveThumbnailData(thumb.jpegData, filename: filename) {
                    updatedMeta.linkThumbnailPath = saved
                }
            }

            // Fetch Favicon if available
            if let favURL = parsed.faviconURL,
               let (favData, _) = try? await download(from: favURL, maxBytes: 256 * 1024),
               let thumb = ThumbnailGenerator.generateThumbnail(from: favData, maxPixelSize: 64) {
                let filename = "fav-\(itemID).jpg"
                if let saved = try? storage.saveThumbnailData(thumb.jpegData, filename: filename) {
                    updatedMeta.linkFaviconPath = saved
                }
            }

            guard isEnabled() else { return }
            try storage.updateLinkMetadata(
                itemID: itemID,
                title: parsed.title,
                previewMeta: updatedMeta
            )
            onMetadataUpdated?(itemID)
        } catch {
            // Network timeout or offline: keep original domain preview silently
        }
    }

    private func download(
        from url: URL,
        maxBytes: Int,
        allowPrefix: Bool = false
    ) async throws -> (Data, HTTPURLResponse)? {
        guard isEnabled(), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil else { return nil }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            bytes.task.cancel()
            return nil
        }
        if !allowPrefix && response.expectedContentLength > Int64(maxBytes) {
            bytes.task.cancel()
            return nil
        }

        var data = Data()
        for try await byte in bytes {
            if data.count == maxBytes {
                bytes.task.cancel()
                return allowPrefix && isEnabled() ? (data, http) : nil
            }
            data.append(byte)
        }
        guard !data.isEmpty, isEnabled() else { return nil }
        return (data, http)
    }

    public static func parseHTMLMetadata(html: String, baseURL: URL) -> ParsedHTMLMetadata {
        let ogTitle = extractMetaContent(in: html, attrName: "property", attrValue: "og:title")
            ?? extractMetaContent(in: html, attrName: "name", attrValue: "twitter:title")
        let htmlTitle = extractTagInnerText(in: html, tag: "title")
        let resolvedTitle = decodeHTMLEntities((ogTitle ?? htmlTitle)?.trimmingCharacters(in: .whitespacesAndNewlines))

        let ogImageRaw = extractMetaContent(in: html, attrName: "property", attrValue: "og:image")
            ?? extractMetaContent(in: html, attrName: "name", attrValue: "twitter:image")
        let ogImageURL = ogImageRaw.flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }

        let iconHref = extractLinkIconHref(in: html)
        let faviconURL = iconHref.flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
            ?? URL(string: "/favicon.ico", relativeTo: baseURL)?.absoluteURL

        return ParsedHTMLMetadata(
            title: resolvedTitle?.isEmpty == true ? nil : resolvedTitle,
            ogImageURL: ogImageURL,
            faviconURL: faviconURL
        )
    }

    private static func extractTagInnerText(in html: String, tag: String) -> String? {
        let pattern = "<\(tag)[^>]*>([\\s\\S]*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return String(html[range])
    }

    private static func extractMetaContent(in html: String, attrName: String, attrValue: String) -> String? {
        let escapedVal = NSRegularExpression.escapedPattern(for: attrValue)
        let patterns = [
            "<meta[^>]*\\b\(attrName)\\s*=\\s*[\"']\(escapedVal)[\"'][^>]*\\bcontent\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>",
            "<meta[^>]*\\bcontent\\s*=\\s*[\"']([^\"']+)[\"'][^>]*\\b\(attrName)\\s*=\\s*[\"']\(escapedVal)[\"'][^>]*>"
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                return String(html[range])
            }
        }
        return nil
    }

    private static func extractLinkIconHref(in html: String) -> String? {
        let patterns = [
            "<link[^>]*\\brel\\s*=\\s*[\"'][^\"']*icon[^\"']*[\"'][^>]*\\bhref\\s*=\\s*[\"']([^\"']+)[\"'][^>]*>",
            "<link[^>]*\\bhref\\s*=\\s*[\"']([^\"']+)[\"'][^>]*\\brel\\s*=\\s*[\"'][^\"']*icon[^\"']*[\"'][^>]*>"
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                return String(html[range])
            }
        }
        return nil
    }

    private static func decodeHTMLEntities(_ input: String?) -> String? {
        guard var s = input else { return nil }
        let entities: [(String, String)] = [
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&nbsp;", " ")
        ]
        for (entity, replacement) in entities {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        return s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
