import SwiftUI
import UIKit

/// 「直播」标签页：按分组列出电视频道，点一个全屏播放；播放时上下键换台。
struct LiveView: View {
    @State private var group = LiveChannelStore.groups.first ?? ""
    @State private var playing: LivePlayback?
    @State private var browsing: LivePlayback?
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
                                        open(index)
                                    }
                                }
                            }
                        }
                        // 整块作为一个焦点区：分组只有一两个频道时，从右边的分组按钮往下也能落到频道上。
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                    }
                    .padding(.horizontal, TVTheme.pageInset)
                    .padding(.bottom, 56)
                }
            }
        }
        .fullScreenCover(item: $playing, onDismiss: afterPlayback) { playback in
            LivePlayerView(channels: channels, index: playback.index)
        }
        .fullScreenCover(item: $browsing, onDismiss: afterPlayback) { playback in
            LivePlaylistView(channel: channels[playback.index])
        }
        .task {
            // 开发验证用：启动参数 -GUOAppLiveChannel N 直接打开第 N 个频道（从 1 数，只对这次启动有效）。
            if let number = Int(UserDefaults.standard.string(forKey: "GUOAppLiveChannel") ?? ""),
               channels.indices.contains(number - 1), playing == nil, browsing == nil {
                open(number - 1)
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
        .focusSection()
    }

    /// 电视频道直接全屏播；点播列表频道先进视频列表。
    private func open(_ index: Int) {
        if channels[index].isPlaylist {
            LiveChannelStore.lastChannelID = channels[index].id
            browsing = LivePlayback(index: index)
        } else {
            playing = LivePlayback(index: index)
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

/// 直播全屏播放：↑ ↓ 换台，← → 换线路，点按显示台名。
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
    @FocusState private var surfaceFocused: Bool

    private static let stallSeconds = 25
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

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
                    case .left: switchLine(by: -1)
                    case .right: switchLine(by: 1)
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
        // 直播流断了（播放列表结束）：原线路重连。
        .onChange(of: controller.endedToken) { _ in start() }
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
                Text(channel.group)
                    .font(.system(size: TVTheme.TextSize.caption))
                    .foregroundColor(TVTheme.textSecondary)
                Spacer()
                Text(hint)
                    .font(.system(size: TVTheme.TextSize.caption))
                    .foregroundColor(TVTheme.textSecondary)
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
        channel.lines.count > 1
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
                TVPrimaryButton(title: "下一个台", icon: "chevron.down") { tune(by: 1) }
                TVSecondaryButton(title: "重试", icon: "arrow.clockwise") { lineIndex = 0; start() }
                TVSecondaryButton(title: "返回", icon: "chevron.left") { dismiss() }
            }
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TVTheme.background.ignoresSafeArea())
    }

    /// 上下键换台只在电视频道之间转，跳过点播列表频道。
    private func tune(by step: Int) {
        guard !channels.isEmpty else { return }
        var next = index
        repeat {
            next = (next + step + channels.count) % channels.count
        } while channels[next].isPlaylist && next != index
        index = next
        lineIndex = 0
        start()
    }

    private func switchLine(by step: Int) {
        let count = channel.lines.count
        guard count > 1 else { showBanner(); return }
        lineIndex = (lineIndex + step + count) % count
        start()
    }

    private func start() {
        failed = false
        generation += 1
        let current = generation
        LiveChannelStore.lastChannelID = channel.id
        let plan = PlaybackPlan(dict: ["url": channel.lines[lineIndex], "local": false, "routeCount": 1])
        DiagnosticLog.record("live: \(channel.name) line \(lineIndex + 1)/\(channel.lines.count)")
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

// MARK: - 点播列表频道

/// 点播列表频道的视频列表：缩略图 + 标题 + 时长，点一个全屏播放。
struct LivePlaylistView: View {
    let channel: LiveChannel

    @Environment(\.dismiss) private var dismiss
    @State private var items: [LivePlaylistItem] = []
    @State private var loading = true
    @State private var playing: LivePlayback?
    @State private var lastIndex: Int?
    @FocusState private var focusedIndex: Int?

    private let columns = [GridItem(.adaptive(minimum: 400), spacing: 36)]

    var body: some View {
        Group {
            if let playing {
                // 播放时列表不在界面里：遥控器按键只会落到播放画面上，不会落回列表里的卡片。
                LiveClipPlayerView(
                    channelName: channel.name, items: items, index: playing.index,
                    onPlay: { lastIndex = $0 },
                    onClose: { self.playing = nil }
                )
            } else if loading {
                TVLoadingView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                VStack(spacing: 28) {
                    TVStatusView(
                        icon: "exclamationmark.triangle.fill",
                        title: "\(channel.name) 打不开",
                        message: "视频清单取不到或是空的，稍后再试。",
                        expands: false
                    )
                    HStack(spacing: 20) {
                        TVPrimaryButton(title: "重试", icon: "arrow.clockwise") { Task { await load() } }
                        TVSecondaryButton(title: "返回", icon: "chevron.left") { dismiss() }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        HStack(alignment: .firstTextBaseline, spacing: 18) {
                            Text(channel.name)
                                .font(.system(size: TVTheme.TextSize.headline, weight: .bold))
                                .foregroundColor(TVTheme.textPrimary)
                            Text("\(items.count) 个视频")
                                .font(.system(size: TVTheme.TextSize.caption))
                                .foregroundColor(TVTheme.textSecondary)
                        }
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 44) {
                            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                                LiveClipCard(item: item, isLast: index == lastIndex) {
                                    playing = LivePlayback(index: index)
                                }
                                .focused($focusedIndex, equals: index)
                            }
                        }
                    }
                    .padding(.horizontal, TVTheme.pageInset)
                    .padding(.top, 50)
                    .padding(.bottom, 56)
                }
                // 从播放回来：滚到刚看的那条并把焦点放上去。
                .onAppear {
                    guard let lastIndex else { return }
                    proxy.scrollTo(lastIndex, anchor: .center)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { focusedIndex = lastIndex }
                }
                }
            }
        }
        .background(TVTheme.background.ignoresSafeArea())
        .task { await load() }
    }

    private func load() async {
        guard let playlist = channel.playlist else { loading = false; return }
        loading = true
        items = await LivePlaylistItem.load(from: playlist, userAgent: LivePlayerView.userAgent)
        DiagnosticLog.record("live: \(channel.name) playlist \(items.count) items")
        loading = false
        // 开发验证用：启动参数 -GUOAppLiveItem N 直接播第 N 条（从 1 数）。
        if let number = Int(UserDefaults.standard.string(forKey: "GUOAppLiveItem") ?? ""),
           items.indices.contains(number - 1), playing == nil, lastIndex == nil {
            playing = LivePlayback(index: number - 1)
        }
    }
}

/// 视频卡片：16:9 缩略图（竖屏视频居中裁切），下面两行标题。
private struct LiveClipCard: View {
    let item: LivePlaylistItem
    let isLast: Bool
    let action: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        AsyncImage(url: item.cover.flatMap(URL.init(string:))) { phase in
                            if let image = phase.image {
                                image.resizable().aspectRatio(contentMode: .fill)
                            } else {
                                ZStack {
                                    TVTheme.surface
                                    Image(systemName: "play.rectangle")
                                        .font(.system(size: 40, weight: .medium))
                                        .foregroundColor(TVTheme.textTertiary)
                                }
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: TVTheme.posterRadius, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if item.seconds > 0 {
                            Text(liveTimecode(Double(item.seconds)))
                                .font(.system(size: TVTheme.TextSize.caption2, weight: .semibold).monospacedDigit())
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(.black.opacity(0.7)))
                                .padding(10)
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: TVTheme.posterRadius, style: .continuous)
                            .stroke(TVTheme.textPrimary, lineWidth: focused ? 5 : 0)
                    )
                Text(item.title)
                    .font(.system(size: TVTheme.TextSize.caption))
                    .foregroundColor(focused ? TVTheme.textPrimary : TVTheme.textSecondary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                if isLast {
                    Text("上次看到")
                        .font(.system(size: TVTheme.TextSize.caption2))
                        .foregroundColor(TVTheme.accent)
                }
            }
        }
        .buttonStyle(TVPressButtonStyle())
        .focused($focused)
        .scaleEffect(focused ? 1.06 : 1)
        .zIndex(focused ? 1 : 0)
        .animation(TVTheme.focusAnimation, value: focused)
    }
}

private func liveTimecode(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    return total >= 3600
        ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        : String(format: "%d:%02d", total / 60, total % 60)
}

/// 点播视频全屏播放：← → 快退 / 快进 10 秒，点按暂停 / 继续，↑ ↓ 上一条 / 下一条；播完自动接下一条。
struct LiveClipPlayerView: View {
    let channelName: String
    let items: [LivePlaylistItem]
    @State var index: Int
    let onPlay: (Int) -> Void
    let onClose: () -> Void

    @StateObject private var controller = PlayerController()
    @State private var failed = false
    @State private var barVisible = true
    @State private var generation = 0
    /// 每次操作加一：晚到的隐藏计时据此知道自己过期了。
    @State private var barToken = 0

    private var item: LivePlaylistItem { items[index] }
    private var isLoading: Bool { !failed && controller.videoSize == nil && controller.progress.position <= 0 }

    var body: some View {
        ZStack {
            PlayerHostView(controller: controller)
                .ignoresSafeArea()
            // 遥控器按键直接按「按下 / 松开」收，不靠点按手势：手指在触控面上稍有滑动，点按手势就不认。
            // 触控面上的滑动也认（快进快退、换条），但按确定键前后的滑动不算。
            RemotePressCatcher(enabled: !failed) { key in
                switch key {
                case .select, .playPause: togglePause()
                case .left: seek(by: -10)
                case .right: seek(by: 10)
                case .up: step(by: -1)
                case .down: step(by: 1)
                case .menu: onClose()
                }
            }
            .ignoresSafeArea()
            if isLoading {
                ProgressView().allowsHitTesting(false)
            }
            // 信息条一直留在界面里，只改透明度：出现 / 消失时界面结构不变，画面不会因此丢焦点。
            if !failed {
                bar.opacity(barVisible || controller.isPaused ? 1 : 0)
            }
            if failed {
                failureOverlay
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .animation(.easeInOut(duration: 0.25), value: barVisible)
        .onExitCommand { onClose() }
        .onAppear {
            controller.userAgent = LivePlayerView.userAgent
            start()
        }
        .onDisappear { controller.stop() }
        .onChange(of: controller.failedToken) { _ in fail("error \(controller.lastError)") }
        .onChange(of: controller.endedToken) { _ in
            if index + 1 < items.count { step(by: 1) } else { onClose() }
        }
    }

    private var bar: some View {
        let progress = controller.progress
        let fraction = progress.duration > 0 ? min(1, max(0, progress.position / progress.duration)) : 0
        return VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text(item.title)
                .font(.system(size: TVTheme.TextSize.headline, weight: .semibold))
                .lineLimit(2)
            TVProgressBar(fraction: fraction)
                .frame(height: 8)
            HStack(spacing: 14) {
                Image(systemName: controller.isPaused ? "pause.fill" : "play.fill")
                Text(liveTimecode(progress.position))
                Text("/ " + liveTimecode(progress.duration))
                Spacer()
                Text("\(index + 1)/\(items.count)　←→ 快退快进　↑↓ 换一条　点按暂停")
            }
            .font(.system(size: TVTheme.TextSize.caption, weight: .medium).monospacedDigit())
            .foregroundColor(TVTheme.textSecondary)
        }
        .foregroundColor(TVTheme.textPrimary)
        .padding(.horizontal, TVTheme.pageInset)
        .padding(.top, 120)
        .padding(.bottom, 54)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .background(
            LinearGradient(colors: [.clear, .clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
        )
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var failureOverlay: some View {
        VStack(spacing: 28) {
            TVStatusView(
                icon: "exclamationmark.triangle.fill",
                title: "这个视频播不了",
                message: "视频地址现在连不上，可以看下一条或稍后再试。",
                expands: false
            )
            HStack(spacing: 20) {
                if items.count > 1 {
                    TVPrimaryButton(title: "下一条", icon: "chevron.down") { step(by: 1) }
                }
                TVSecondaryButton(title: "重试", icon: "arrow.clockwise") { start() }
                TVSecondaryButton(title: "返回", icon: "chevron.left") { onClose() }
            }
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TVTheme.background.ignoresSafeArea())
    }

    private func seek(by seconds: Double) {
        guard !isLoading, !failed else { return }
        controller.seek(by: seconds)
        showBar()
    }

    private func togglePause() {
        controller.togglePause()
        DiagnosticLog.record("live: clip pause toggled, paused=\(controller.isPaused)")
        showBar()
    }

    private func step(by offset: Int) {
        guard items.count > 1 else { showBar(); return }
        index = (index + offset + items.count) % items.count
        start()
    }

    private func start() {
        failed = false
        generation += 1
        let current = generation
        onPlay(index)
        DiagnosticLog.record("live: \(channelName) item \(index + 1)/\(items.count)")
        let plan = PlaybackPlan(dict: ["url": item.url, "local": false, "routeCount": 1])
        controller.play(plan: plan, start: 0, danmakuEnabled: false)
        showBar()
        Task {
            try? await Task.sleep(for: .seconds(25))
            if current == generation, isLoading { fail("stalled") }
        }
    }

    private func fail(_ reason: String) {
        guard !failed else { return }
        DiagnosticLog.record("live failed: \(channelName) item \(index + 1) \(reason)")
        generation += 1
        controller.halt()
        failed = true
    }

    private func showBar() {
        barVisible = true
        barToken += 1
        let current = barToken
        Task {
            try? await Task.sleep(for: .seconds(5))
            if current == barToken { barVisible = false }
        }
    }
}

// MARK: - 遥控器按键

enum RemoteKey: String {
    case select, playPause, left, right, up, down, menu
}

/// 铺满全屏、能拿焦点的透明层：遥控器的按键在松开时报给 onPress。
struct RemotePressCatcher: UIViewRepresentable {
    let enabled: Bool
    let onPress: (RemoteKey) -> Void

    func makeUIView(context: Context) -> RemotePressView {
        let view = RemotePressView()
        view.onPress = onPress
        view.enabled = enabled
        return view
    }

    func updateUIView(_ view: RemotePressView, context: Context) {
        view.onPress = onPress
        if view.enabled != enabled {
            view.enabled = enabled
            view.setNeedsFocusUpdate()
            view.updateFocusIfNeeded()
        }
    }
}

final class RemotePressView: UIView {
    var onPress: ((RemoteKey) -> Void)?
    var enabled = true

    /// 确定键正按着 / 刚松开的时刻：这前后的滑动是按键时手指带出来的，不算数。
    private var selectDown = false
    private var lastSelect = Date.distantPast
    private var pendingSwipe: DispatchWorkItem?
    private static let swipeDelay = 0.25
    private static let swipeQuietAfterSelect = 0.5

    override init(frame: CGRect) {
        super.init(frame: frame)
        for direction in [UISwipeGestureRecognizer.Direction.left, .right, .up, .down] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            addGestureRecognizer(swipe)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var canBecomeFocused: Bool { enabled }

    /// 触控面上的滑动：等一小会儿再算数，这期间按下了确定键就作废。
    @objc private func swiped(_ swipe: UISwipeGestureRecognizer) {
        guard enabled, !selectDown, Date().timeIntervalSince(lastSelect) > Self.swipeQuietAfterSelect else { return }
        let key: RemoteKey
        switch swipe.direction {
        case .left: key = .left
        case .right: key = .right
        case .up: key = .up
        default: key = .down
        }
        pendingSwipe?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.selectDown else { return }
            DiagnosticLog.record("remote: swipe \(key.rawValue)")
            self.onPress?(key)
        }
        pendingSwipe = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.swipeDelay, execute: work)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.setNeedsFocusUpdate()
            self?.updateFocusIfNeeded()
        }
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        if context.nextFocusedView === self {
            DiagnosticLog.record("remote: catcher focused")
        } else if context.previouslyFocusedView === self {
            DiagnosticLog.record("remote: catcher lost focus")
        }
    }

    private func key(for press: UIPress) -> RemoteKey? {
        switch press.type {
        case .select: return .select
        case .playPause: return .playPause
        case .leftArrow: return .left
        case .rightArrow: return .right
        case .upArrow: return .up
        case .downArrow: return .down
        case .menu: return .menu
        default: return nil
        }
    }

    // 认得的键自己收下（不往上传，免得系统再处理一遍），松开时才算数。
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.type == .select }) {
            selectDown = true
            pendingSwipe?.cancel()
        }
        if presses.contains(where: { key(for: $0) == nil }) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let keys = presses.compactMap(key(for:))
        if keys.contains(.select) {
            selectDown = false
            lastSelect = Date()
        }
        if keys.count < presses.count { super.pressesEnded(presses, with: event) }
        for key in keys {
            DiagnosticLog.record("remote: \(key.rawValue)")
            onPress?(key)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.type == .select }) {
            selectDown = false
            lastSelect = Date()
        }
        if presses.contains(where: { key(for: $0) == nil }) { super.pressesCancelled(presses, with: event) }
    }
}
