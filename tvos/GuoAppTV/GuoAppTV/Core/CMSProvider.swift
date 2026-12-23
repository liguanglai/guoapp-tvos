import CryptoKit
import Foundation

/// 用户自己添加的采集接口（苹果 CMS 的 `api.php/provide/vod` 这一类，返回 JSON）。
/// 不经过 Go 核心：列表、详情由这里直接请求接口，播放地址就是接口给的 m3u8 直链。
struct CMSSite: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var url: String
    /// 只看接口里的这一个分类（type_id）。内置的短剧站源用：这些接口是综合影视站，只取它的短剧分类。
    var type: String?

    /// 作为站源时的 id（Drama.source、AppState.selectedSource 里用）。
    var sourceID: String { CMSSiteStore.sourcePrefix + id }
    var host: String { URL(string: url)?.host ?? url }
}

/// 采集接口列表存在 UserDefaults（JSON 字符串）：与追剧、进度不同，不放 Caches，系统清缓存时不会丢。
enum CMSSiteStore {
    static let sourcePrefix = "cms-"
    private static let key = "cmsSites"

    static func load() -> [CMSSite] {
        guard let text = UserDefaults.standard.string(forKey: key), let data = text.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([CMSSite].self, from: data)) ?? []
    }

    static func save(_ sites: [CMSSite]) {
        guard let data = try? JSONEncoder().encode(sites) else { return }
        UserDefaults.standard.set(String(decoding: data, as: UTF8.self), forKey: key)
    }

    /// 随 App 内置的短剧采集接口：公开的影视资源站，只取短剧分类。
    /// 2026-12-23 在日本出口实测，各抽 6 集都能播、下载速度够实时播放。
    /// 如意、大众按集分开；魔都、U酷多是整部合成一个文件。
    static let builtin: [CMSSite] = [
        CMSSite(id: "dj-ruyi", name: "如意短剧", url: "https://cj.rycjapi.com/api.php/provide/vod", type: "46"),
        CMSSite(id: "dj-dazhong", name: "大众短剧", url: "https://cdn.dzzyapi.com/api.php/provide/vod", type: "22"),
        CMSSite(id: "dj-modu", name: "魔都短剧", url: "https://www.mdzyapi.com/api.php/provide/vod", type: "38"),
        CMSSite(id: "dj-uku", name: "U酷短剧", url: "https://api.ukuapi88.com/api.php/provide/vod", type: "32"),
        CMSSite(id: "dj-ikun", name: "iKun短剧", url: "https://ikunzyapi.com/api.php/provide/vod", type: "45"),
    ]

    static func isCustom(_ source: String) -> Bool { source.hasPrefix(sourcePrefix) }

    static func site(forSource source: String) -> CMSSite? {
        guard isCustom(source) else { return nil }
        return (builtin + load()).first { $0.sourceID == source }
    }
}

enum CMSProvider {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    // MARK: - 接口

    static func categories(site: CMSSite) async throws -> [Category] {
        if site.type != nil { return [Category.all] }
        let data = try await request(site: site, query: ["ac": "list"])
        let rows = data["class"] as? [Any] ?? []
        let items: [Category] = rows.compactMap { row in
            guard let row = row as? [String: Any] else { return nil }
            let id = text(row["type_id"]), name = text(row["type_name"])
            return id.isEmpty || name.isEmpty ? nil : Category(id: id, name: name)
        }
        return [Category.all] + items
    }

    static func catalog(site: CMSSite, page: Int, query: String, category: String) async throws -> CatalogPage {
        var parameters = ["ac": "detail", "pg": "\(max(page, 1))"]
        if !query.isEmpty { parameters["wd"] = query }
        if let type = site.type {
            parameters["t"] = type
        } else if !category.isEmpty {
            parameters["t"] = category
        }
        let data = try await request(site: site, query: parameters)
        let rows = (data["list"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
            // 有的接口搜索时不理会分类参数：把别的分类的结果去掉。
            .filter { site.type == nil || text($0["type_id"]) == site.type }
        let current = Int(text(data["page"])) ?? page
        let total = Int(text(data["pagecount"])) ?? current
        return CatalogPage(dict: [
            "items": rows.map { dramaDict(site: site, row: $0) }.filter { !text($0["sourceId"]).isEmpty },
            "hasMore": current < total,
            "page": current,
            "fresh": true,
        ])
    }

    static func detail(site: CMSSite, drama: Drama) async throws -> DramaDetail {
        let data = try await request(site: site, query: ["ac": "detail", "ids": drama.sourceId])
        guard let row = (data["list"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }).first else {
            throw CoreError.message("采集接口没有返回这部剧的详情")
        }
        let episodes = playlist(row: row)
        guard !episodes.isEmpty else { throw CoreError.message("这部剧没有可直接播放的地址（接口只给了网页播放器）") }
        return DramaDetail(dict: [
            "drama": dramaDict(site: site, row: row),
            "chapters": episodes.enumerated().map { index, episode in
                [
                    "id": "\(drama.id)#\(index + 1)",
                    "title": episode.title,
                    "currentEpisode": index + 1,
                    "url": episode.url,
                ] as [String: Any]
            },
        ])
    }

    /// 播放计划：分集里带着接口给的直链，原样交给播放器。
    static func plan(episode: Episode) throws -> PlaybackPlan {
        let url = text(episode.requestJSON()["url"])
        guard url.hasPrefix("http") else { throw CoreError.message("这一集没有可播放的地址") }
        return PlaybackPlan(dict: ["url": url, "local": false, "routeCount": 1])
    }

    /// 海报下载到 Caches/cms-covers，返回本地路径（与核心的海报缓存用法一致）。
    static func coverPath(for drama: Drama) async throws -> String {
        guard let url = URL(string: drama.cover), url.scheme?.hasPrefix("http") == true else {
            throw CoreError.message("海报暂不可用")
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = caches.appendingPathComponent("cms-covers", isDirectory: true)
        let digest = SHA256.hash(data: Data(drama.cover.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent(digest)
        if FileManager.default.fileExists(atPath: file.path) { return file.path }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty, data.count < 8 << 20 else {
            throw CoreError.message("海报暂不可用")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return file.path
    }

    // MARK: - 解析

    private static func request(site: CMSSite, query: [String: String]) async throws -> [String: Any] {
        guard var components = URLComponents(string: site.url.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "http" || components.scheme == "https", components.host != nil
        else { throw CoreError.message("采集接口地址无效，应以 http:// 或 https:// 开头") }
        var items = (components.queryItems ?? []).filter { query[$0.name] == nil }
        items += query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.queryItems = items
        guard let url = components.url else { throw CoreError.message("采集接口地址无效") }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            DiagnosticLog.record("cms \(url.host ?? "-") failed: \((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)")
            throw CoreError.transport("连不上采集接口：\(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw CoreError.transport("采集接口返回 HTTP \(status)") }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CoreError.message("采集接口返回的不是 JSON（只支持 JSON 格式的接口，XML 接口请换成 JSON 地址）")
        }
        return object
    }

    private static func dramaDict(site: CMSSite, row: [String: Any]) -> [String: Any] {
        let id = text(row["vod_id"])
        let remarks = text(row["vod_remarks"])
        var tags = [text(row["vod_year"]), text(row["vod_area"]), remarks].filter { !$0.isEmpty && $0 != "0" }
        if tags.count > 3 { tags = Array(tags.prefix(3)) }
        let description = plain(text(row["vod_content"]).isEmpty ? text(row["vod_blurb"]) : text(row["vod_content"]))
        return [
            "id": id.isEmpty ? "" : "\(site.sourceID):\(id)",
            "source": site.sourceID,
            "sourceId": id,
            "title": text(row["vod_name"]),
            "description": description,
            "cover": text(row["vod_pic"]),
            "episodes": playlist(row: row).count,
            "category": text(row["type_name"]),
            "tags": tags,
            "releaseStatus": remarks.contains("完结") || remarks.contains("全") ? "finished" : "",
        ]
    }

    /// 接口的播放地址：多条线路用 `$$$` 隔开，每条线路里各集用 `#` 隔开，每集是「标题$地址」。
    /// 取第一条给 m3u8 / mp4 直链的线路；只有网页播放器地址的线路播不了，跳过。
    private static func playlist(row: [String: Any]) -> [(title: String, url: String)] {
        let groups = text(row["vod_play_url"]).components(separatedBy: "$$$")
        let parsed = groups.map { group -> [(title: String, url: String)] in
            group.components(separatedBy: "#").enumerated().compactMap { index, entry in
                let parts = entry.split(separator: "$", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                let url = (parts.last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard url.hasPrefix("http") else { return nil }
                let title = parts.count > 1 ? parts[0].trimmingCharacters(in: .whitespaces) : ""
                return (title.isEmpty ? "第\(index + 1)集" : title, url)
            }
        }
        func direct(_ url: String) -> Bool {
            let path = url.lowercased().split(separator: "?").first.map(String.init) ?? ""
            return path.hasSuffix(".m3u8") || path.hasSuffix(".mp4")
        }
        return parsed.first { !$0.isEmpty && $0.allSatisfy { direct($0.url) } } ?? []
    }

    private static func text(_ value: Any?) -> String {
        switch value {
        case let value as String: return value
        case let value as NSNumber: return value.stringValue
        default: return ""
        }
    }

    /// 简介里常带 HTML 标签和实体，去掉。
    private static func plain(_ html: String) -> String {
        var result = html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, character) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"] {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
