import Foundation

/// 电视直播频道：一个频道可以有几条线路，按实测速度从快到慢排好，前一条播不了换下一条。
struct LiveChannel: Identifiable, Decodable, Hashable {
    let group: String
    let name: String
    let lines: [String]
    /// 点播列表频道：地址是一份 M3U 清单（每条一个视频文件），点进去是视频列表。
    let playlist: String?

    var id: String { group + "/" + name }
    var isPlaylist: Bool { playlist != nil }

    private enum CodingKeys: String, CodingKey { case group, name, lines, playlist }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        group = try box.decode(String.self, forKey: .group)
        name = try box.decode(String.self, forKey: .name)
        lines = try box.decodeIfPresent([String].self, forKey: .lines) ?? []
        playlist = try box.decodeIfPresent(String.self, forKey: .playlist)
    }
}

/// 点播列表里的一条。
struct LivePlaylistItem: Hashable {
    let title: String
    let url: String
    /// 缩略图地址（清单里的 tvg-logo）。
    let cover: String?
    /// 时长（秒），清单没写就是 0。
    let seconds: Int

    /// 取回并解析 M3U 清单：`#EXTINF:时长 属性,标题` 下一行是地址。
    static func load(from address: String, userAgent: String) async -> [LivePlaylistItem] {
        guard let url = URL(string: address) else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8)
        else { return [] }
        return parse(text)
    }

    static func parse(_ text: String) -> [LivePlaylistItem] {
        var items: [LivePlaylistItem] = []
        var title = ""
        var cover: String?
        var seconds = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF") {
                title = Self.title(ofInfoLine: line)
                cover = Self.attribute("tvg-logo", in: line)
                seconds = Int(line.dropFirst("#EXTINF:".count).prefix { $0.isNumber }) ?? 0
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if line.hasPrefix("http") {
                    items.append(LivePlaylistItem(
                        title: title.isEmpty ? "第 \(items.count + 1) 条" : title,
                        url: line, cover: cover, seconds: seconds
                    ))
                }
                title = ""
                cover = nil
                seconds = 0
            }
        }
        return items
    }

    private static func attribute(_ name: String, in line: String) -> String? {
        guard let start = line.range(of: name + "=\"")?.upperBound,
              let end = line[start...].firstIndex(of: "\"")
        else { return nil }
        let value = String(line[start..<end])
        return value.isEmpty ? nil : value
    }

    /// 标题在第一个不在引号里的逗号之后（属性值里可能有逗号）。
    private static func title(ofInfoLine line: String) -> String {
        var quoted = false
        for index in line.indices {
            let character = line[index]
            if character == "\"" { quoted.toggle() }
            if character == ",", !quoted {
                return line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }
}

/// 随 App 打包的频道表（LiveChannels.json）。
enum LiveChannelStore {
    static let channels: [LiveChannel] = {
        guard let url = Bundle.main.url(forResource: "LiveChannels", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([LiveChannel].self, from: data)
        else { return [] }
        return list.filter { !$0.lines.isEmpty || $0.isPlaylist }
    }()

    /// 分组，按频道表里出现的先后。
    static let groups: [String] = {
        var seen = Set<String>()
        return channels.map(\.group).filter { seen.insert($0).inserted }
    }()

    private static let lastKey = "liveLastChannel"

    static var lastChannelID: String? {
        get { UserDefaults.standard.string(forKey: lastKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastKey) }
    }
}
