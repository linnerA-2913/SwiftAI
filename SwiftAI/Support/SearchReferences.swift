import Foundation

/// 一条搜索引用来源（网页搜索结果 / 模型打开过的网页）。
///
/// 网页版把来源放在独立的 SEARCH / TOOL_SEARCH / TOOL_OPEN 碎片里，正文只留
/// `[1]` / `【1】` 这类角标。这里把两者在 UI 层重新对上：角标渲染成可点的小标记，
/// 消息底部渲染成「搜索引用块」。
struct SearchSource: Identifiable, Codable, Hashable, Sendable {
    var index: Int
    var title: String
    var url: String
    var site: String
    var snippet: String

    var id: String { "\(index)|\(url)" }

    /// 卡片副标题：优先站点名，其次 URL 的 host。
    var displaySite: String {
        if !site.isEmpty { return site }
        if let host = URL(string: url)?.host {
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        return ""
    }

    var displayTitle: String {
        title.isEmpty ? (displaySite.isEmpty ? url : displaySite) : title
    }

    var link: URL? {
        guard !url.isEmpty else { return nil }
        return URL(string: url)
    }
}

/// 来源在流式文本里的传输与提取。
///
/// 现有的 `AsyncThrowingStream<String, Error>` 只能传字符串，所以来源被编码成一个
/// **内联的不可见片段**随流发出（不带换行，绝不会把正在输出的正文切成两段）；
/// `StreamingBuffer` 把它分离成结构化数据，最终 `ChatMessage.text` 里不含任何控制字符。
enum SearchReferences {

    /// `\u{1E}` / `\u{1D}` 是 ASCII 记录/组分隔符，正常正文里不会出现；
    /// JSON 里的控制字符会被转义成可打印文本，不会与结束符冲突。
    static let marker = "\u{1E}SWIFTAI_REF\u{1F}"
    static let terminator = "\u{1D}"

    /// 递归扫描一帧 SSE JSON，抓出所有像搜索结果的字典。
    /// 不依赖具体路径：DeepSeek 可能放在 `fragments[].results`、BATCH 的 `v`，
    /// 千问可能放在 `extra` / `search_results`——只要同时有 url 和标题类字段就收。
    static func extract(from json: [String: Any]) -> [[String: Any]] {
        var found: [[String: Any]] = []
        var seen = Set<String>()
        scan(json, into: &found, seen: &seen)
        return found
    }

    static func encode(_ payload: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return marker + json + terminator
    }

    /// 解析标记片段里的 JSON；半截（JSON 不完整）返回 nil，调用方照样丢弃该片段。
    static func decode(json: String) -> SearchSource? {
        guard let data = json.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let index = (object["n"] as? Int) ?? Int(object["n"] as? String ?? "")
        guard let index else { return nil }
        return SearchSource(
            index: index,
            title: object["title"] as? String ?? "",
            url: object["url"] as? String ?? "",
            site: object["site"] as? String ?? "",
            snippet: object["snippet"] as? String ?? ""
        )
    }

    private static func scan(_ value: Any, into found: inout [[String: Any]], seen: inout Set<String>) {
        if let dict = value as? [String: Any] {
            if let url = string(dict["url"]), url.hasPrefix("http"), !seen.contains(url) {
                let title = firstString(dict, keys: ["title", "name", "site_name", "page_title", "headline"])
                let site = firstString(dict, keys: ["site_name", "site", "source", "domain", "publisher"])
                let snippet = firstString(dict, keys: ["snippet", "summary", "description", "abstract", "cited_text"])
                if title != nil || site != nil || snippet != nil {
                    seen.insert(url)
                    var item: [String: Any] = ["url": url, "title": title ?? ""]
                    if let site { item["site"] = site }
                    if let snippet { item["snippet"] = String(snippet.prefix(240)) }
                    found.append(item)
                }
            }
            for child in dict.values { scan(child, into: &found, seen: &seen) }
        } else if let array = value as? [Any] {
            for child in array { scan(child, into: &found, seen: &seen) }
        }
    }

    private static func string(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty else { return nil }
        return value
    }

    private static func firstString(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys { if let value = string(dict[key]) { return value } }
        return nil
    }
}

/// 思考流的开关标记：与来源片段同一套控制字符协议。
///
/// 思考内容不能再以 `> 思考：` 引用块混进正文（会把消息本体污染掉），
/// 改成用一对开关标记包住原始思考文本，`StreamingBuffer` 把它分离到
/// `ChatMessage.thinking` 里单独展示，正文彻底不含思考。
enum StreamMarkers {

    /// 思考开始 / 结束。
    static let thinkOn = "\u{1E}SWIFTAI_THINK+\u{1D}"
    static let thinkOff = "\u{1E}SWIFTAI_THINK-\u{1D}"

    /// 标记公共前缀（记录分隔符）。
    static let escape = "\u{1E}"
}

/// 流式来源收集器：按 URL 去重、按出现顺序编号，产出可直接 yield 的标记行。
/// 编号与网页版正文里的 `[1]` / `【1】` 顺序一致。
struct SearchReferenceCollector {
    private var seen = Set<String>()
    private var next = 1

    mutating func ingest(_ json: [String: Any]) -> [String] {
        var lines: [String] = []
        for var item in SearchReferences.extract(from: json) {
            let url = item["url"] as? String ?? ""
            guard !seen.contains(url) else { continue }
            seen.insert(url)
            item["n"] = next
            next += 1
            let line = SearchReferences.encode(item)
            if !line.isEmpty { lines.append(line) }
        }
        return lines
    }
}
