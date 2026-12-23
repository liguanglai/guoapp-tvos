import Foundation

/// 电视直播频道：一个频道可以有几条线路，按实测速度从快到慢排好，前一条播不了换下一条。
struct LiveChannel: Identifiable, Decodable, Hashable {
    let group: String
    let name: String
    let lines: [String]

    var id: String { group + "/" + name }
}

/// 随 App 打包的频道表（LiveChannels.json）。
enum LiveChannelStore {
    static let channels: [LiveChannel] = {
        guard let url = Bundle.main.url(forResource: "LiveChannels", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([LiveChannel].self, from: data)
        else { return [] }
        return list.filter { !$0.lines.isEmpty }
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
