import SwiftUI

/// 「直播」标签页：按分组列出电视频道，点一个全屏播放；播放时上下键换台。
struct LiveView: View {
    @State private var group = LiveChannelStore.groups.first ?? ""
    @State private var playing: LivePlayback?
    @State private var lastID = LiveChannelStore.lastChannelID

    private let channels = LiveChannelStore.channels
    private let columns = [GridItem(.adaptive(minimum: 330), spacing: 24)]

    var body: some View {
        Group {
            if channels.isEmpty {
                TVStatusView(icon: "tv", title: "没有频道", message: "这个版本没有带上频道表。")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        groupRow
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                            ForEach(Array(channels.enumerated()), id: \.element.id) { index, channel in
                                if channel.group == group {
                                    LiveChannelCard(
                                        number: index + 1,
                                        channel: channel,
                                        isLast: channel.id == lastID
                                    ) {
                                        playing = LivePlayback(index: index)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, TVTheme.pageInset)
                    .padding(.bottom, 56)
                }
            }
        }
        .fullScreenCover(item: $playing, onDismiss: afterPlayback) { playback in
            LivePlayerView(channels: channels, index: playback.index)
        }
        .task {
            // 开发验证用：启动参数 -GUOAppLiveChannel N 直接打开第 N 个频道（从 1 数，只对这次启动有效）。
            if let number = Int(UserDefaults.standard.string(forKey: "GUOAppLiveChannel") ?? ""),
               channels.indices.contains(number - 1), playing == nil {
                playing = LivePlayback(index: number - 1)
            }
        }
    }

    private var groupRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(LiveChannelStore.groups, id: \.self) { name in
                    TVChip(title: name, isSelected: name == group) { group = name }
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 2)
        }
    }

    /// 看完回来：分组跟到最后看的那个频道。
    private func afterPlayback() {
        lastID = LiveChannelStore.lastChannelID
        if let channel = channels.first(where: { $0.id == lastID }) {
            group = channel.group
        }
    }
}

struct LivePlayback: Identifiable {
    let index: Int
    var id: Int { index }
}

/// 频道卡片：台号 + 台名；上次看的那个标出来。
private struct LiveChannelCard: View {
    let number: Int
    let channel: LiveChannel
    let isLast: Bool
    let action: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 18) {
                Text(String(format: "%03d", number))
                    .font(.system(size: TVTheme.TextSize.caption, weight: .semibold).monospacedDigit())
                    .foregroundColor(focused ? TVTheme.ink.opacity(0.55) : TVTheme.textTertiary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(channel.name)
                        .font(.system(size: TVTheme.TextSize.body, weight: .medium))
                        .foregroundColor(focused ? TVTheme.ink : TVTheme.textPrimary)
                        .lineLimit(1)
                    if isLast {
                        Text("上次看到")
                            .font(.system(size: TVTheme.TextSize.caption2))
                            .foregroundColor(focused ? TVTheme.ink.opacity(0.6) : TVTheme.accent)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .frame(height: 96)
            .background(
                RoundedRectangle(cornerRadius: TVTheme.posterRadius, style: .continuous)
                    .fill(focused ? TVTheme.textPrimary : TVTheme.surface)
            )
        }
        .buttonStyle(TVPressButtonStyle())
        .focused($focused)
        .scaleEffect(focused ? 1.05 : 1)
        .zIndex(focused ? 1 : 0)
        .animation(TVTheme.focusAnimation, value: focused)
    }
}

/// 直播全屏播放：↑ ↓ 换台，← → 换线路（点播列表频道是换一条），点按显示台名。
/// 线路播不了自动换下一条，都不行才报错。
struct LivePlayerView: View {
    let channels: [LiveChannel]
    @State var index: Int

    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = PlayerController()
    @State private var lineIndex = 0
    @State private var failed = false
    @State private var bannerVisible = true
    /// 每次起播加一：晚到的计时器据此知道自己过期了。
    @State private var generation = 0
    /// 点播列表频道：清单里的各条、正在播第几条、连续播不了的条数。
    @State private var items: [LivePlaylistItem] = []
    @State private var itemIndex = 0
    @State private var itemFailures = 0
    @FocusState private var surfaceFocused: Bool

    private static let stallSeconds = 25
    /// 点播列表连续这么多条播不了就不再往下跳，报错。
    private static let maxItemFailures = 5
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private var channel: LiveChannel { channels[index] }
    private var isLoading: Bool { !failed && controller.videoSize == nil && controller.progress.position <= 0 }

    var body: some View {
        ZStack {
            PlayerHostView(controller: controller)
                .ignoresSafeArea()
                .focusable(!failed)
                .focused($surfaceFocused)
                .onAppear { surfaceFocused = true }
                .onMoveCommand { direction in
                    switch direction {
                    case .up: tune(by: -1)
                    case .down: tune(by: 1)
                    case .left: channel.isPlaylist ? switchItem(by: -1) : switchLine(by: -1)
                    case .right: channel.isPlaylist ? switchItem(by: 1) : switchLine(by: 1)
                    default: break
                    }
                }
                .onTapGesture { showBanner() }
            if isLoading {
                ProgressView().allowsHitTesting(false)
            }
            if bannerVisible && !failed {
                banner.transition(.opacity)
            }
            if failed {
                failureOverlay
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .animation(.easeInOut(duration: 0.25), value: bannerVisible)
        .onPlayPauseCommand { showBanner() }
        .onAppear {
            controller.userAgent = Self.userAgent
            start()
        }
        .onDisappear { controller.stop() }
        .onChange(of: controller.failedToken) { _ in lineFailed("error \(controller.lastError)") }
        // 直播流断了（播放列表结束）：原线路重连。点播列表：这条播完接下一条。
        .onChange(of: controller.endedToken) { _ in
            if channel.isPlaylist, !items.isEmpty {
                itemFailures = 0
                itemIndex = (itemIndex + 1) % items.count
                playItem()
            } else {
                start()
            }
        }
    }

    private var banner: some View {
        VStack {
            Spacer()
            HStack(alignment: .firstTextBaseline, spacing: 22) {
                Text(String(format: "%03d", index + 1))
                    .font(.system(size: TVTheme.TextSize.headline, weight: .bold).monospacedDigit())
                    .foregroundColor(TVTheme.accent)
                Text(channel.name)
                    .font(.system(size: TVTheme.TextSize.headline, weight: .semibold))
                    .fixedSize()
                Text(channel.isPlaylist && items.indices.contains(itemIndex) ? items[itemIndex].title : channel.group)
                    .font(.system(size: TVTheme.TextSize.caption))
                    .foregroundColor(TVTheme.textSecondary)
                    .lineLimit(1)
                Spacer()
                Text(hint)
                    .font(.system(size: TVTheme.TextSize.caption))
                    .foregroundColor(TVTheme.textSecondary)
                    .fixedSize()
            }
            .foregroundColor(TVTheme.textPrimary)
            .padding(.horizontal, TVTheme.pageInset)
            .padding(.top, 90)
            .padding(.bottom, 54)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var hint: String {
        if channel.isPlaylist {
            return items.isEmpty ? "" : "\(itemIndex + 1)/\(items.count)　←→ 换一条"
        }
        return channel.lines.count > 1
            ? "线路 \(lineIndex + 1)/\(channel.lines.count)　↑↓ 换台　←→ 换线路"
            : "↑↓ 换台"
    }

    private var failureOverlay: some View {
        VStack(spacing: 28) {
            TVStatusView(
                icon: "exclamationmark.triangle.fill",
                title: "\(channel.name) 播不了",
                message: "这个频道的线路现在都连不上，可以换个台或稍后再试。",
                expands: false
            )
            HStack(spacing: 20) {
                if !channel.isPlaylist {
                    TVPrimaryButton(title: "下一个台", icon: "chevron.down") { tune(by: 1) }
                }
                TVSecondaryButton(title: "重试", icon: "arrow.clockwise") { lineIndex = 0; items = []; start() }
                TVSecondaryButton(title: "返回", icon: "chevron.left") { dismiss() }
            }
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TVTheme.background.ignoresSafeArea())
    }

    /// 上下键换台只在电视频道之间转，不会转进点播列表频道；在点播列表频道里上下键不换台。
    private func tune(by step: Int) {
        guard !channels.isEmpty, !channel.isPlaylist else { showBanner(); return }
        var next = index
        repeat {
            next = (next + step + channels.count) % channels.count
        } while channels[next].isPlaylist && next != index
        index = next
        lineIndex = 0
        start()
    }

    private func switchItem(by step: Int) {
        guard items.count > 1 else { showBanner(); return }
        itemFailures = 0
        itemIndex = (itemIndex + step + items.count) % items.count
        playItem()
    }

    private func switchLine(by step: Int) {
        let count = channel.lines.count
        guard count > 1 else { showBanner(); return }
        lineIndex = (lineIndex + step + count) % count
        start()
    }

    private func start() {
        LiveChannelStore.lastChannelID = channel.id
        guard let playlist = channel.playlist else {
            DiagnosticLog.record("live: \(channel.name) line \(lineIndex + 1)/\(channel.lines.count)")
            play(url: channel.lines[lineIndex])
            return
        }
        // 点播列表：每次进频道重新取清单（内容每天换），从第一条播起。
        failed = false
        generation += 1
        let current = generation
        items = []
        itemIndex = 0
        itemFailures = 0
        controller.halt()
        Task {
            let loaded = await LivePlaylistItem.load(from: playlist, userAgent: Self.userAgent)
            guard current == generation else { return }
            DiagnosticLog.record("live: \(channel.name) playlist \(loaded.count) items")
            if loaded.isEmpty {
                failed = true
            } else {
                items = loaded
                playItem()
            }
        }
    }

    private func playItem() {
        guard items.indices.contains(itemIndex) else { return }
        DiagnosticLog.record("live: \(channel.name) item \(itemIndex + 1)/\(items.count)")
        play(url: items[itemIndex].url)
    }

    private func play(url: String) {
        failed = false
        generation += 1
        let current = generation
        let plan = PlaybackPlan(dict: ["url": url, "local": false, "routeCount": 1])
        controller.play(plan: plan, start: 0, danmakuEnabled: false)
        showBanner()
        DispatchQueue.main.async { surfaceFocused = true }
        // 连上了却一直不出画面（源站不回数据）：当作这条线路失败。
        Task {
            try? await Task.sleep(for: .seconds(Self.stallSeconds))
            if current == generation, isLoading { lineFailed("stalled") }
        }
    }

    private func lineFailed(_ reason: String) {
        guard !failed else { return }
        if channel.isPlaylist {
            DiagnosticLog.record("live failed: \(channel.name) item \(itemIndex + 1) \(reason)")
            itemFailures += 1
            if items.count > 1, itemFailures < Self.maxItemFailures {
                itemIndex = (itemIndex + 1) % items.count
                playItem()
            } else {
                generation += 1
                controller.halt()
                failed = true
            }
            return
        }
        DiagnosticLog.record("live failed: \(channel.name) line \(lineIndex + 1) \(reason)")
        if lineIndex + 1 < channel.lines.count {
            lineIndex += 1
            start()
        } else {
            generation += 1
            controller.halt()
            failed = true
        }
    }

    private func showBanner() {
        bannerVisible = true
        let current = generation
        Task {
            try? await Task.sleep(for: .seconds(5))
            if current == generation { bannerVisible = false }
        }
    }
}
