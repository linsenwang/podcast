import Foundation
import RSParser

enum ReaderSource {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    private static let limit = 8 * 1024 * 1024
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        return URLSession(configuration: config)
    }()

    static func address(_ input: String) throws -> URL {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = value.contains("://") ? value : "https://" + value
        guard !value.isEmpty, let url = webURL(raw),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw Failure("请输入有效的网站或订阅源地址。")
        }
        parts.fragment = nil
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if parts.path.isEmpty { parts.path = "/" }
        guard let result = parts.url else { throw Failure("无法识别这个地址。") }
        return result
    }

    static func webURL(_ string: String?, relativeTo base: URL? = nil) -> URL? {
        guard let value = string?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
              let url = URL(string: value, relativeTo: base)?.absoluteURL,
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    // 只使用来源声明的主页解析图标，不沿用订阅代理地址、查询参数或锚点。
    static func siteIcon(_ icon: String?, favicon: String? = nil, homepage: String?) -> URL? {
        let home = webURL(homepage)
        if let declared = webURL(icon, relativeTo: home) ?? webURL(favicon, relativeTo: home) {
            return declared
        }
        guard let home else { return nil }
        return webURL("/favicon.ico", relativeTo: home)
    }

    static func importOPML(_ file: URL) async throws -> [URL] {
        guard file.isFileURL else { throw Failure("请选择 OPML 文件。") }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        let input = try parserData(data, url: file)
        guard let document = try? RSOPMLParser.parseOPML(with: input) else {
            throw Failure("无法解析文件，请选择从阅读器导出的 OPML 订阅列表。")
        }
        var seen = Set<URL>()
        var urls: [URL] = []
        func collect(_ item: RSOPMLItem) {
            if let raw = item.feedSpecifier?.feedURL, let url = try? address(raw), seen.insert(url).inserted {
                urls.append(url)
            }
            item.children?.forEach(collect)
        }
        collect(document)
        guard !urls.isEmpty else { throw Failure("文件中没有可用的订阅地址。") }
        return urls
    }

    static func fetch(_ url: URL, discover: Bool) async throws -> ReaderFeed {
        guard webURL(url.absoluteString) != nil else { throw Failure("只支持 HTTP 或 HTTPS 地址。") }
        let input: ParserData
        do {
            let (bytes, response) = try await session.bytes(from: url)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw Failure("服务器响应无效。") }
            guard (200...299).contains(http.statusCode) else {
                throw Failure("无法获取订阅内容（HTTP \(http.statusCode)）。")
            }
            guard http.expectedContentLength <= limit else { throw Failure("订阅内容超过 8 MB。") }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw Failure("订阅内容超过 8 MB。") }
                data.append(byte)
            }
            input = try parserData(data, url: http.url ?? url)
        } catch URLError.appTransportSecurityRequiresSecureConnection {
            throw Failure("系统阻止了不安全的连接，请尝试 HTTPS 地址。")
        }
        try Task.checkCancellation()
        let base = URL(string: input.url) ?? url
        if let feed = try? FeedParser.parse(input), !feed.items.isEmpty || feed.title != nil {
            return convert(feed, url: url, base: base)
        }
        // 网页只发现一次，刷新时始终使用保存的订阅地址。
        if discover, let link = discoverFeed(in: input, base: base), link != url {
            return try await fetch(link, discover: false)
        }
        throw Failure("未找到可用的订阅源，请检查 RSS、Atom 或 JSON Feed 地址。")
    }

    private static func parserData(_ data: Data, url: URL) throws -> ParserData {
        guard !data.isEmpty else { throw Failure("没有可读取的内容。") }
        guard data.count <= limit else { throw Failure("文件超过 8 MB。") }
        // RSParser 的 XML 解析会展开实体，不接受自定义实体和含空字节的编码。
        guard !data.contains(0), data.range(of: Data("<!ENTITY".utf8)) == nil else {
            throw Failure("不支持这种文件格式或编码。")
        }
        // RSParser 的自动类型检测至少需要 128 字节。
        var content = data
        if data.count < 128 { content.append(Data(repeating: 32, count: 128 - data.count)) }
        return ParserData(url: url.absoluteString, data: content)
    }

    private static func discoverFeed(in input: ParserData, base: URL) -> URL? {
        let types = ["application/rss+xml", "application/atom+xml", "application/feed+json", "application/json"]
        for tag in RSHTMLMetadataParser.htmlMetadata(with: input).tags where tag.type == .link {
            guard let rel = tag.attributes["rel"] as? String, rel.lowercased() == "alternate",
                  let type = tag.attributes["type"] as? String,
                  types.contains(type.lowercased().components(separatedBy: ";")[0]),
                  let url = webURL(tag.attributes["href"] as? String, relativeTo: base),
                  let address = try? address(url.absoluteString) else { continue }
            return address
        }
        return nil
    }

    private static func convert(_ feed: ParsedFeed, url: URL, base: URL) -> ReaderFeed {
        var seen = Set<String>()
        let items = feed.items.compactMap { item -> ReaderArticle? in
            guard seen.insert(item.uniqueID).inserted else { return nil }
            let link = webURL(item.url, relativeTo: base) ?? webURL(item.externalURL, relativeTo: base)
            let body = ReaderBody(html: item.contentHTML, plain: item.contentText ?? item.summary, base: link ?? base,
                                  image: item.imageURL ?? item.bannerImageURL,
                                  enclosures: item.attachments?.map { ($0.url, $0.mimeType) } ?? [])
            var title = ReaderText.plain(item.title ?? "")
            if title.isEmpty { title = String(body.text.prefix(60)) }
            if title.isEmpty { title = link?.host ?? "无标题" }
            let authors = (item.authors ?? feed.authors ?? []).compactMap { author -> String? in
                let name = ReaderText.plain(author.name ?? "")
                return name.isEmpty ? nil : name
            }.sorted()
            return ReaderArticle(feedURL: url, guid: item.uniqueID, title: title, text: body.text,
                                 link: link, date: item.datePublished ?? item.dateModified, html: body.html,
                                 thumbnail: body.thumbnail, hasVideo: body.hasVideo, authors: authors)
        }
        let name = ReaderText.plain(feed.title ?? "")
        let icon = siteIcon(feed.iconURL, favicon: feed.faviconURL, homepage: feed.homePageURL)
        return ReaderFeed(url: url, title: name.isEmpty ? (url.host ?? "未命名订阅") : name,
                          articles: items, iconURL: icon)
    }
}

// 只提取文字，保留段落边界，不加载图片、脚本等外部资源。
final class ReaderText: NSObject, RSSAXHTMLParserDelegate {
    private static let blocks: Set<String> = [
        "p", "div", "br", "section", "article", "li", "blockquote", "pre", "tr", "td",
        "h1", "h2", "h3", "h4", "h5", "h6", "hr", "figcaption"
    ]
    private static let hidden: Set<String> = ["head", "script", "style", "noscript", "template", "iframe", "svg"]
    private var hiddenDepth = 0
    private var bytes = Data()

    static func plain(_ value: String) -> String {
        guard value.contains("<") else {
            return value.rsparser_stringByDecodingHTMLEntities().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let text = ReaderText()
        let parser = RSSAXHTMLParser(delegate: text)
        parser.parseData(Data("<meta charset=utf-8><body>\(value)</body>".utf8))
        parser.finishParsing()
        return String(decoding: text.bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func saxParser(_ parser: RSSAXHTMLParser, xmlStartElement name: UnsafePointer<UInt8>?,
                   attributes: UnsafeMutablePointer<UnsafePointer<UInt8>?>?) {
        guard let name else { return }
        let tag = String(cString: name)
        if Self.hidden.contains(tag) { hiddenDepth += 1 }
        if hiddenDepth == 0 && Self.blocks.contains(tag) { bytes.append(10) }
    }

    func saxParser(_ parser: RSSAXHTMLParser, xmlEndElement name: UnsafePointer<UInt8>?) {
        guard let name else { return }
        let tag = String(cString: name)
        if Self.hidden.contains(tag) { hiddenDepth = max(0, hiddenDepth - 1) }
        if hiddenDepth == 0 && Self.blocks.contains(tag) { bytes.append(10) }
    }

    func saxParser(_ parser: RSSAXHTMLParser, xmlCharactersFound chars: UnsafePointer<UInt8>?, length: UInt) {
        if hiddenDepth == 0, let chars { bytes.append(chars, count: Int(length)) }
    }
}

// 仅整理媒体地址。HTML 仍是来自订阅源的不可信内容，交给受限的阅读视图渲染。
struct ReaderBody {
    let text: String
    private(set) var html = ""
    private(set) var thumbnail: URL?
    private(set) var hasVideo = false
    private var embedded = Set<URL>()

    init(html raw: String?, plain: String? = nil, base: URL?, image: String? = nil,
         enclosures: [(String, String?)] = []) {
        let content = raw ?? ""
        let extracted = ReaderText.plain(content)
        text = extracted.isEmpty ? (plain?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : extracted
        thumbnail = Self.imageURL(image, base: base)
        if content.range(of: #"<[a-zA-Z][\w:-]*(?:\s[^>]*)?/?>"#, options: .regularExpression) != nil {
            // 只替换媒体起始标签，保留正文格式、链接和播放器的其他属性。
            let original = content as NSString
            var position = 0
            for match in Self.media.matches(in: content, range: NSRange(location: 0, length: original.length)) {
                let name = match.range(at: 1)
                guard name.location != NSNotFound else { continue }
                html += original.substring(with: NSRange(location: position, length: match.range.location - position))
                html += normalize(original.substring(with: match.range),
                                  tag: original.substring(with: name).lowercased(), base: base)
                position = NSMaxRange(match.range)
            }
            html += original.substring(from: position)
        }
        if embedded.isEmpty, let thumbnail {
            embedded.insert(thumbnail)
            append("<img src=\"\(Self.escape(thumbnail.absoluteString))\">")
        }
        for (rawURL, mime) in enclosures {
            guard let url = ReaderSource.webURL(rawURL, relativeTo: base) else { continue }
            let kind = mime?.lowercased().split(separator: "/").first
            let ext = url.pathExtension.lowercased()
            if kind == "image" || ["png", "jpg", "jpeg", "gif", "webp", "avif", "heic"].contains(ext) {
                guard let image = Self.imageURL(rawURL, base: base), embedded.insert(image).inserted else { continue }
                if thumbnail == nil { thumbnail = image }
                append("<img src=\"\(Self.escape(image.absoluteString))\">")
            } else if kind == "video" || ["mp4", "mov", "webm", "m4v", "m3u8"].contains(ext) {
                guard embedded.insert(url).inserted else { continue }
                hasVideo = true
                append("<video controls playsinline preload=\"metadata\" src=\"\(Self.escape(url.absoluteString))\"></video>")
            }
        }
    }

    static func plainHTML(_ text: String) -> String {
        "<p>" + escape(text).replacingOccurrences(of: "\n", with: "<br>") + "</p>"
    }

    private mutating func append(_ tag: String) {
        if html.isEmpty && !text.isEmpty {
            html = Self.plainHTML(text)
        }
        html += tag
    }

    private static let media = try! NSRegularExpression(
        pattern: #"(?is)<!--.*?-->|<script\b.*?</script\s*>|<(img|video|iframe|source)\b(?:[^<>"']|"[^"]*"|'[^']*')*>"#)
    private static let attribute = try! NSRegularExpression(
        pattern: #"\s+([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)

    private static func values(in original: NSString, matches: [NSTextCheckingResult]) -> [String: String] {
        var values: [String: String] = [:]
        for match in matches {
            let key = original.substring(with: match.range(at: 1)).lowercased()
            for i in 2...4 where match.range(at: i).location != NSNotFound {
                values[key] = original.substring(with: match.range(at: i)).rsparser_stringByDecodingHTMLEntities()
            }
        }
        return values
    }

    // 缓存里保存的是已规范化的正文。只为可见行挑选候选图，旧文章也无需重新同步。
    static func coverCandidates(preferred: URL, html: String?) -> [URL] {
        guard let html, !html.isEmpty else { return [preferred] }
        let original = html as NSString
        var images: [URL] = []
        var seen = Set<URL>()
        var excluded = Set<URL>()
        var poster: URL?
        media.enumerateMatches(in: html, range: NSRange(location: 0, length: original.length)) { result, _, stop in
            guard let result, result.range(at: 1).location != NSNotFound else { return }
            let tag = original.substring(with: result.range(at: 1)).lowercased()
            let markup = original.substring(with: result.range)
            let matches = attribute.matches(in: markup, range: NSRange(location: 0, length: markup.utf16.count))
            let info = values(in: markup as NSString, matches: matches)
            if tag == "iframe" || tag == "video" {
                poster = poster ?? imageURL(info["poster"] ?? info["data-bili-cover"], base: nil)
            }
            guard tag == "img", let url = imageURL(info["src"], base: nil), seen.insert(url).inserted else { return }
            if isDecoration(info) { excluded.insert(url) } else { images.append(url) }
            if images.count >= 6 || seen.count >= 24 { stop.pointee = true }
        }
        if !excluded.contains(preferred) {
            images.removeAll { $0 == preferred }
            images.insert(preferred, at: 0)
        }
        // 微信公众号常把栏目动画放在照片之前。没有静态配图时，保留正常比例的动图。
        func animated(_ url: URL) -> Bool {
            url.pathExtension.lowercased() == "gif" ||
                url.query?.lowercased().split(separator: "&").contains("wx_fmt=gif") == true
        }
        var ordered = images.filter { !animated($0) } + images.filter(animated)
        if let poster {
            ordered.removeAll { $0 == poster }
            ordered.insert(poster, at: 0)
        }
        return Array(ordered.prefix(4))
    }

    static func isCoverSize(width: Double, height: Double) -> Bool {
        let short = min(width, height)
        return short >= 72 && max(width, height) <= short * 3
    }

    private static func isDecoration(_ info: [String: String]) -> Bool {
        let labels = ["class", "id", "alt", "role"].compactMap { info[$0]?.lowercased() }
        let decoration: Set<String> = ["emoji", "avatar", "divider", "separator", "spacer", "logo",
                                      "qrcode", "presentation", "头像", "二维码", "分割线", "装饰图"]
        if labels.contains(where: { !decoration.isDisjoint(with: $0.components(separatedBy: .alphanumerics.inverted)) }) {
            return true
        }
        func pixels(_ value: String?) -> Double? {
            guard var value = value?.lowercased() else { return nil }
            if value.hasSuffix("px") { value.removeLast(2) }
            return Double(value)
        }
        let width = pixels(info["width"]), height = pixels(info["height"])
        if let width, let height { return !isCoverSize(width: width, height: height) }
        return (width ?? 72) < 72 || (height ?? 72) < 72
    }

    private mutating func normalize(_ markup: String, tag: String, base: URL?) -> String {
        let original = markup as NSString
        let matches = Self.attribute.matches(in: markup, range: NSRange(location: 0, length: original.length))
        let values = Self.values(in: original, matches: matches)
        var replacements: [String: String] = [:]
        let isImage = tag == "img"
        let keys = ["data-src", "data-original", "data-lazy-src", "data-actualsrc", "data-url", "src"]
        for key in keys {
            let url = isImage ? Self.imageURL(values[key], base: base) : ReaderSource.webURL(values[key], relativeTo: base)
            if let url {
                embedded.insert(url)
                replacements["src"] = url.absoluteString
                if isImage && thumbnail == nil { thumbnail = url }
                break
            }
        }
        for key in ["poster", "data-bili-cover"] {
            if let url = Self.imageURL(values[key], base: base) {
                embedded.insert(url)
                replacements[key] = url.absoluteString
                if thumbnail == nil { thumbnail = url }
            }
        }
        if let set = values["data-srcset"] ?? values["srcset"], !set.contains("data:") {
            let candidates = set.split(separator: ",").compactMap { candidate -> String? in
                var parts = candidate.split(whereSeparator: \.isWhitespace).map(String.init)
                guard let url = Self.imageURL(parts.first, base: base) else { return nil }
                embedded.insert(url)
                if thumbnail == nil { thumbnail = url }
                parts[0] = url.absoluteString
                return parts.joined(separator: " ")
            }
            if !candidates.isEmpty { replacements["srcset"] = candidates.joined(separator: ", ") }
        }
        if tag == "video" || tag == "iframe" { hasVideo = true }

        let result = NSMutableString(string: markup)
        for match in matches.reversed() {
            let key = original.substring(with: match.range(at: 1)).lowercased()
            if let value = replacements.removeValue(forKey: key) {
                result.replaceCharacters(in: match.range, with: " \(key)=\"\(Self.escape(value))\"")
            }
        }
        for (key, value) in replacements {
            result.insert(" \(key)=\"\(Self.escape(value))\"", at: 1 + tag.count)
        }
        return result as String
    }

    private static func imageURL(_ value: String?, base: URL?) -> URL? {
        guard let url = ReaderSource.webURL(value, relativeTo: base) else { return nil }
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased(),
              host != "localhost", !host.hasSuffix(".local"), !host.contains(":"),
              !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return url }
        return URL(string: "https" + url.absoluteString.dropFirst(4)) ?? url
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
