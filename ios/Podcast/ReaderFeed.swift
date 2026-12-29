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
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // 阅读器导出的地址也可能是 feed:// 或 feed:https://。查询参数里的 URL 不代表地址本身带协议。
        if value.prefix(5).lowercased() == "feed:" {
            let rest = value.dropFirst(5).prefix(8).lowercased()
            if rest.hasPrefix("//") || rest.hasPrefix("https://") || rest.hasPrefix("http://") { value.removeFirst(5) }
        }
        let raw: String
        if value.hasPrefix("//") { raw = "https:" + value }
        else if value.prefix(while: { !"/?#".contains($0) }).hasSuffix(":") { raw = value }
        else { raw = "https://" + value }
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
              url.hasWebAddress, url.user == nil, url.password == nil else { return nil }
        return url
    }

    // 无原文链接时保留实际文档路径，让离线正文中的相对链接仍可用。去掉重定向的临时查询参数。
    static func contentBase(_ url: URL?) -> URL? {
        guard let url = webURL(url?.absoluteString),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.query = nil
        parts.fragment = nil
        return parts.url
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
        try Task.checkCancellation()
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
        var remaining: [RSOPMLItem] = [document]
        while let item = remaining.popLast() {
            try Task.checkCancellation()
            if let raw = item.feedSpecifier?.feedURL, let url = try? address(raw), seen.insert(url).inserted {
                urls.append(url)
            }
            if let children = item.children { remaining.append(contentsOf: children.reversed()) }
        }
        guard !urls.isEmpty else { throw Failure("文件中没有可用的订阅地址。") }
        return urls
    }

    static func fetch(_ url: URL, discover: Bool) async throws -> ReaderFeed {
        try await fetch(url, discover: discover) { try await download($0, using: session) }
    }

    // 单独保留订阅地址和重定向后的实际地址，后者仅用于解析相对链接。
    static func fetch(_ url: URL, discover: Bool, load: (URL) async throws -> (Data, URL)) async throws -> ReaderFeed {
        try Task.checkCancellation()
        guard webURL(url.absoluteString) != nil else { throw Failure("只支持 HTTP 或 HTTPS 地址。") }
        let (data, base) = try await load(url)
        try Task.checkCancellation()
        guard webURL(base.absoluteString) != nil else { throw Failure("订阅源跳转到了无效地址。") }
        let input = try parserData(data, url: base)
        // RSParser 会在整个文档中查找 <feed。网页的 <feed-list> 等自定义元素也可能命中。
        let start = String(decoding: data.prefix(4096), as: UTF8.self)
        if Self.htmlStart.firstMatch(in: start, range: NSRange(start.startIndex..., in: start)) == nil,
           let feed = try? FeedParser.parse(input), !feed.items.isEmpty || feed.title != nil {
            return try convert(feed, url: url, base: base)
        }
        // 网页只发现一次，刷新时始终使用保存的订阅地址。
        if discover, let link = FeedDiscovery.find(in: data, source: url, base: base) {
            return try await fetch(link, discover: false, load: load)
        }
        throw Failure("未找到可用的订阅源，请检查 RSS、Atom 或 JSON Feed 地址。")
    }

    private static let htmlStart = try! NSRegularExpression(
        pattern: #"(?is)\A(?:[\s\uFEFF]|<\?.*?\?>|<!--.*?-->)*+<(?:!doctype\s+html|html|head|body|title|meta|link)\b"#)

    static func download(_ url: URL, using session: URLSession) async throws -> (Data, URL) {
        do {
            let (bytes, response) = try await session.bytes(from: url)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw Failure("服务器响应无效。") }
            guard (200...299).contains(http.statusCode) else {
                throw Failure("无法获取订阅内容（HTTP \(http.statusCode)）。")
            }
            guard !http.isPartialDocument else { throw Failure("订阅内容不完整（HTTP \(http.statusCode)）。") }
            return (try await bytes.read(upTo: limit), http.url ?? url)
        } catch URLError.dataLengthExceedsMaximum {
            throw Failure("订阅内容超过 8 MB。")
        } catch URLError.appTransportSecurityRequiresSecureConnection {
            throw Failure("系统阻止了不安全的连接，请尝试 HTTPS 地址。")
        }
    }

    private static func parserData(_ data: Data, url: URL) throws -> ParserData {
        guard !data.isEmpty else { throw Failure("没有可读取的内容。") }
        guard data.count <= limit else { throw Failure("文件超过 8 MB。") }
        // RSParser 的 XML 解析会展开实体，不接受自定义实体和含空字节的编码。
        let hasNull = data.withUnsafeBytes { memchr($0.baseAddress, 0, $0.count) != nil }
        guard !hasNull, data.range(of: Data("<!ENTITY".utf8)) == nil else {
            throw Failure("不支持这种文件格式或编码。")
        }
        // RSParser 的自动类型检测至少需要 128 字节。
        var content = data
        if data.count < 128 { content.append(Data(repeating: 32, count: 128 - data.count)) }
        return ParserData(url: url.absoluteString, data: content)
    }

    private static func convert(_ feed: ParsedFeed, url: URL, base: URL) throws -> ReaderFeed {
        // RSParser 返回无序集合。同一 GUID 优先选最近更新的版本，无日期时优先保留较完整的正文。
        func rank(_ item: ParsedItem) -> (Date, Int, String, String, String) {
            let body = item.contentHTML ?? item.contentText ?? item.summary ?? ""
            return (item.dateModified ?? item.datePublished ?? .distantPast, body.utf8.count,
                    item.title ?? "", item.url ?? item.externalURL ?? "", body)
        }
        let latest = Dictionary(feed.items.lazy.map { ($0.uniqueID, $0) }, uniquingKeysWith: {
            rank($0) >= rank($1) ? $0 : $1
        })
        // 相同批次使用同一接收时间，合并旧条目时由 ReaderFeed.merge 统一排序。
        let received = Date()
        let documentBase = contentBase(base)
        let items = try latest.values.map { item -> ReaderArticle in
            try Task.checkCancellation()
            let link = webURL(item.url, relativeTo: base) ?? webURL(item.externalURL, relativeTo: base)
            let body = ReaderBody(html: item.contentHTML, plain: item.contentText ?? item.summary, base: link ?? documentBase,
                                  image: item.imageURL ?? item.bannerImageURL,
                                  enclosures: item.attachments?.sorted { $0.url < $1.url }.map { ($0.url, $0.mimeType) } ?? [])
            var title = ReaderText.plain(item.title ?? "")
            if title.isEmpty { title = String(body.text.prefix(60)) }
            if title.isEmpty { title = link?.host ?? "无标题" }
            let authors = (item.authors ?? feed.authors ?? []).compactMap { author -> String? in
                let name = ReaderText.plain(author.name ?? "")
                return name.isEmpty ? nil : name
            }.sorted()
            return ReaderArticle(feedURL: url, guid: item.uniqueID, title: title, text: body.text,
                                 link: link, date: item.datePublished ?? item.dateModified, html: body.html,
                                 thumbnail: body.thumbnail, hasVideo: body.hasVideo, authors: authors,
                                 contentBase: link == nil ? documentBase : nil, received: received)
        }
        let name = ReaderText.plain(feed.title ?? "")
        let icon = siteIcon(feed.iconURL, favicon: feed.faviconURL, homepage: feed.homePageURL)
        return ReaderFeed(url: url, title: name.isEmpty ? (url.host ?? "未命名订阅") : name,
                          articles: items, iconURL: icon)
    }
}

// 只扫描页面头部。普通 JSON 往往是文章接口，优先使用明确声明的订阅类型。
private final class FeedDiscovery: NSObject, RSSAXHTMLParserDelegate {
    private var baseHref: String?
    private var links: [String] = []
    private var json: [String] = []
    private var scanBody = false

    static func find(in data: Data, source: URL, base: URL) -> URL? {
        let discovery = FeedDiscovery()
        // 保留 RSParser 对 YouTube 将订阅链接放进 body 的兼容处理。
        let host = base.host?.lowercased() ?? ""
        discovery.scanBody = host == "youtube.com" || host.hasSuffix(".youtube.com")
        let parser = RSSAXHTMLParser(delegate: discovery)
        // 未声明编码的网页，libxml 默认按 Latin-1 解析，会破坏含中文的地址。
        parser.parseData(Data("<meta charset=utf-8>".utf8))
        parser.parseData(data.starts(with: [0xef, 0xbb, 0xbf]) ? data.dropFirst(3) : data)
        parser.finishParsing()

        let documentBase = ReaderSource.webURL(discovery.baseHref, relativeTo: base) ?? base
        let current = (try? ReaderSource.address(base.absoluteString)) ?? base
        for href in discovery.links + discovery.json {
            guard !href.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#"),
                  let url = ReaderSource.webURL(href, relativeTo: documentBase),
                  let link = try? ReaderSource.address(url.absoluteString),
                  link != source, link != current else { continue }
            return link
        }
        return nil
    }

    func saxParser(_ parser: RSSAXHTMLParser, xmlStartElement name: UnsafePointer<UInt8>?,
                   attributes: UnsafeMutablePointer<UnsafePointer<UInt8>?>?) {
        guard let name else { return }
        let tag = String(cString: name)
        if tag == "body", !scanBody { parser.cancel(); return }
        guard tag == "link" || tag == "base", let info = parser.attributesDictionary(attributes),
              let href = info["href"] as? String else { return }
        if tag == "base" { baseHref = baseHref ?? href; return }
        guard let rel = info["rel"] as? String, rel.lowercased().split(whereSeparator: \.isWhitespace).contains("alternate"),
              let raw = info["type"] as? String else { return }
        let type = raw.prefix { $0 != ";" }.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch type {
        case "application/rss+xml", "application/atom+xml", "application/feed+json": links.append(href)
        case "application/json": json.append(href)
        default: break
        }
    }
}

// 只提取文字，保留段落边界，不加载图片、脚本等外部资源。
final class ReaderText: NSObject, RSSAXHTMLParserDelegate {
    private static let markup = try! NSRegularExpression(pattern: #"<[a-zA-Z][\w:-]*(?=\s|/?>)|<!--"#)
    private static let literalLessThan = try! NSRegularExpression(pattern: #"<(?![a-zA-Z/!?])"#)
    private static let blocks: Set<String> = [
        "p", "div", "br", "section", "article", "li", "blockquote", "pre", "tr", "td",
        "h1", "h2", "h3", "h4", "h5", "h6", "hr", "figcaption"
    ]
    private static let hidden: Set<String> = [
        "head", "script", "style", "noscript", "template", "iframe", "svg", "object", "form"
    ]
    private var hiddenDepth = 0
    private var bytes = Data()

    static func plain(_ value: String) -> String {
        extract(value).text
    }

    fileprivate static func extract(_ value: String) -> (text: String, isHTML: Bool) {
        // 比较表达式中的小于号不是标签。没有标记或实体时，跳过 HTML 解析和实体扫描。
        guard value.utf8.contains(UInt8(ascii: "<")),
              markup.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil else {
            let decoded = value.utf8.contains(UInt8(ascii: "&")) ? value.rsparser_stringByDecodingHTMLEntities() : value
            return (decoded.trimmingCharacters(in: .whitespacesAndNewlines), false)
        }
        let text = ReaderText()
        let parser = RSSAXHTMLParser(delegate: text)
        // libxml 会把段落中未转义的 “1 < 2” 当作残缺的标签，并吞掉后面的文字。
        let range = NSRange(value.startIndex..., in: value)
        let content = literalLessThan.firstMatch(in: value, range: range) == nil ? value
            : literalLessThan.stringByReplacingMatches(in: value, range: range, withTemplate: "&lt;")
        parser.parseData(Data("<meta charset=utf-8><body>\(content)</body>".utf8))
        parser.finishParsing()
        let paragraphs = String(decoding: text.bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        return (paragraphs, true)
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
        let (extracted, isHTML) = ReaderText.extract(content)
        text = extracted.isEmpty ? (plain?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : extracted
        thumbnail = Self.imageURL(image, base: base)
        var hasVisualMedia = false
        if isHTML {
            // 只替换媒体起始标签，保留正文格式、链接和播放器的其他属性。
            let original = content as NSString
            var position = 0
            for match in Self.media.matches(in: content, range: NSRange(location: 0, length: original.length)) {
                let name = match.range(at: 1)
                guard name.location != NSNotFound else { continue }
                let tag = original.substring(with: name).lowercased()
                if tag == "img" || tag == "video" || tag == "iframe" { hasVisualMedia = true }
                html += original.substring(with: NSRange(location: position, length: match.range.location - position))
                html += normalize(original.substring(with: match.range), tag: tag, base: base)
                position = NSMaxRange(match.range)
            }
            // 仅有注释、隐藏标签、空段落时使用纯文本兜底，避免非空的 HTML 让详情页显示为空白。
            if !extracted.isEmpty || position > 0 { html += original.substring(from: position) }
        }
        if let thumbnail, embedded.isEmpty || (!hasVisualMedia && !embedded.contains(thumbnail)) {
            embedded.insert(thumbnail)
            append("<img src=\"\(Self.escape(thumbnail.absoluteString))\">")
        }
        for (rawURL, mime) in enclosures {
            guard let url = ReaderSource.webURL(rawURL, relativeTo: base) else { continue }
            switch Self.mediaType(mime, url: url) {
            case "image":
                let image = Self.normalizedImage(url)
                guard embedded.insert(image).inserted else { continue }
                if thumbnail == nil { thumbnail = image }
                append("<img src=\"\(Self.escape(image.absoluteString))\">")
            case "audio":
                guard embedded.insert(url).inserted else { continue }
                append("<audio controls preload=\"metadata\" src=\"\(Self.escape(url.absoluteString))\"></audio>")
            case "video":
                guard embedded.insert(url).inserted else { continue }
                hasVideo = true
                append("<video controls playsinline preload=\"metadata\" src=\"\(Self.escape(url.absoluteString))\"></video>")
            default: continue
            }
        }
    }

    // MP4、OGG 等容器可能只有音频，优先采用订阅源声明的媒体类型。
    private static func mediaType(_ mime: String?, url: URL) -> String? {
        if let kind = mime?.prefix(while: { $0 != "/" }).trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["image", "audio", "video"].contains(kind) { return kind }
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "avif", "heic": return "image"
        case "mp3", "m4a", "aac", "wav", "oga", "ogg", "opus", "flac": return "audio"
        case "mp4", "mov", "webm", "m4v", "m3u8", "ogv": return "video"
        default: return nil
        }
    }

    static func plainHTML(_ text: String) -> String {
        let lines = escape(text).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return "<p>" + lines.joined(separator: "<br>") + "</p>"
    }

    private mutating func append(_ tag: String) {
        if html.isEmpty && !text.isEmpty {
            html = Self.plainHTML(text)
        }
        html += tag
    }

    // 第 1 组是可见媒体标签。跳过注释和详情页会移除的区域，避免误用模板内的封面。
    private static let media = try! NSRegularExpression(pattern: #"""
        (?isx)
        <(img|audio|video|iframe|source)(?=[\s/>])(?:[^<>"']++|"[^"]*"|'[^']*')*+>
        |<!--.*?(?:-->|\z)
        |<(script|style|noscript|template|svg|object|form)\b[^>]*?(?:/\s*>|>.*?(?:</\2\s*>|\z))
        """#)
    private static let attribute = try! NSRegularExpression(
        pattern: #"(?<!\s)\s+([\w:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)

    private static func values(in original: NSString, matches: [NSTextCheckingResult]) -> [String: String] {
        var values: [String: String] = [:]
        for match in matches {
            let key = original.substring(with: match.range(at: 1)).lowercased()
            for i in 2...4 where match.range(at: i).location != NSNotFound {
                let value = original.substring(with: match.range(at: i))
                values[key] = value.utf8.contains(UInt8(ascii: "&")) ? value.rsparser_stringByDecodingHTMLEntities() : value
            }
        }
        return values
    }

    // 缓存里保存的是已规范化的正文。只为可见行挑选候选图，旧文章也无需重新同步。
    static func coverCandidates(preferred: URL, html: String?) -> [URL] {
        guard let html, !html.isEmpty else { return [preferred] }
        let original = html as NSString
        var images: [URL] = []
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
            guard tag == "img" else { return }
            let image = imageURL(info["src"], base: nil) ?? info["srcset"].flatMap { sourceSet($0, base: nil).first?.url }
            guard let url = image, !images.contains(url) else { return }
            if isDecoration(info) { excluded.insert(url) }
            else {
                // 同一张图有时会先以小图、再以完整尺寸出现。
                excluded.remove(url)
                images.append(url)
            }
            if images.count >= 6 || images.count + excluded.count >= 24 { stop.pointee = true }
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

    private static let decoration: Set<String> = [
        "emoji", "avatar", "divider", "separator", "spacer", "logo", "qrcode", "presentation",
        "头像", "二维码", "分割线", "装饰图"
    ]

    private static func isDecoration(_ info: [String: String]) -> Bool {
        let labels = ["class", "id", "alt", "role"].compactMap { info[$0]?.lowercased() }
        if labels.contains(where: { !decoration.isDisjoint(with: $0.components(separatedBy: .alphanumerics.inverted)) }) {
            return true
        }
        func pixels(_ value: String?) -> Double? {
            guard var value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
            if value.hasSuffix("px") { value.removeLast(2) }
            return Double(value)
        }
        var width = pixels(info["width"]), height = pixels(info["height"])
        if let style = info["style"] {
            for rule in style.split(separator: ";") {
                let pair = rule.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let property = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = pair[1].prefix { $0 != "!" }.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if property == "display" && value == "none" || property == "visibility" && value == "hidden" {
                    return true
                }
                if property == "width" { width = pixels(value) ?? width }
                if property == "height" { height = pixels(value) ?? height }
            }
        }
        if let width, let height { return !isCoverSize(width: width, height: height) }
        return (width ?? 72) < 72 || (height ?? 72) < 72
    }

    // srcset 的 URL 本身可以包含逗号（CDN 裁切参数、data: 占位图）。先取 URL，再读取其描述符。
    private static func sourceSet(_ value: String, base: URL?) -> [(url: URL, descriptor: String)] {
        var remaining = value[...]
        var result: [(URL, String)] = []
        while !remaining.isEmpty {
            remaining = remaining.drop { $0.isWhitespace || $0 == "," }
            var token = remaining.prefix { !$0.isWhitespace }
            remaining = remaining[token.endIndex...]
            var descriptor = ""
            if token.last == "," {
                while token.last == "," { token.removeLast() }
            } else {
                let suffix = remaining.prefix { $0 != "," }
                remaining = remaining[suffix.endIndex...]
                descriptor = suffix.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let url = imageURL(String(token), base: base) else { continue }
            result.append((url, descriptor))
        }
        return result
    }

    private mutating func normalize(_ markup: String, tag: String, base: URL?) -> String {
        let original = markup as NSString
        let matches = Self.attribute.matches(in: markup, range: NSRange(location: 0, length: original.length))
        let values = Self.values(in: original, matches: matches)
        var replacements: [String: String] = [:]
        let isImage = tag == "img"
        let canBeCover = thumbnail == nil && (!isImage || !Self.isDecoration(values))
        let keys = ["data-src", "data-original", "data-lazy-src", "data-actualsrc", "data-url", "src"]
        for key in keys {
            let url = isImage ? Self.imageURL(values[key], base: base) : ReaderSource.webURL(values[key], relativeTo: base)
            if let url {
                embedded.insert(url)
                replacements["src"] = url.absoluteString
                if isImage && canBeCover { thumbnail = url }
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
        for key in ["data-srcset", "srcset"] {
            guard let set = values[key] else { continue }
            let candidates = Self.sourceSet(set, base: base).map { url, descriptor in
                embedded.insert(url)
                if canBeCover && thumbnail == nil { thumbnail = url }
                if isImage && replacements["src"] == nil { replacements["src"] = url.absoluteString }
                return descriptor.isEmpty ? url.absoluteString : url.absoluteString + " " + descriptor
            }
            if !candidates.isEmpty {
                replacements["srcset"] = candidates.joined(separator: ", ")
                break
            }
        }
        if tag == "video" || tag == "iframe" { hasVideo = true }

        let result = NSMutableString(string: markup)
        for match in matches.reversed() {
            let key = original.substring(with: match.range(at: 1)).lowercased()
            if let value = replacements.removeValue(forKey: key) {
                result.replaceCharacters(in: match.range, with: " \(key)=\"\(Self.escape(value))\"")
            }
        }
        // 每次都在标签名之后插入。固定属性顺序，避免相同的正文因字典顺序变化反复更新。
        for (key, value) in replacements.sorted(by: { $0.key > $1.key }) {
            result.insert(" \(key)=\"\(Self.escape(value))\"", at: 1 + tag.count)
        }
        return result as String
    }

    private static func imageURL(_ value: String?, base: URL?) -> URL? {
        guard let value, value.prefix(5).lowercased() != "data:" else { return nil }
        return ReaderSource.webURL(value, relativeTo: base).map(normalizedImage)
    }

    private static func normalizedImage(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http", let host = url.host?.lowercased(),
              host != "localhost", !host.hasSuffix(".local"), !host.contains(":"),
              !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return url }
        return URL(string: "https" + url.absoluteString.dropFirst(4)) ?? url
    }

    private static func escape(_ text: String) -> String {
        guard text.utf8.contains(where: {
            $0 == UInt8(ascii: "&") || $0 == UInt8(ascii: "<") || $0 == UInt8(ascii: ">") || $0 == UInt8(ascii: "\"")
        }) else { return text }
        return text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
