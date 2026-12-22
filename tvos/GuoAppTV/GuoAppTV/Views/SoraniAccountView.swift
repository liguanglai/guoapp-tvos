import SwiftUI
import UIKit

// MARK: - 模型

/// 青空账号的登录状态。
struct SoraniAccount: Equatable {
    var loggedIn = false
    var name = ""

    init() {}

    init(dict: [String: Any]) {
        loggedIn = dict["loggedIn"] as? Bool == true
        name = dict["name"] as? String ?? ""
    }
}

/// 滑块验证码：背景图 + 拼图块（核心给的是 data: 地址，这里解成图片数据）。
struct SoraniCaptcha: Identifiable {
    let id: String
    let background: Data
    let template: Data
    let backgroundSize: CGSize
    let templateSize: CGSize

    init?(dict: [String: Any]) {
        func number(_ key: String) -> CGFloat { CGFloat((dict[key] as? NSNumber)?.doubleValue ?? 0) }
        func image(_ key: String) -> Data? {
            guard let text = dict[key] as? String, let comma = text.firstIndex(of: ",") else { return nil }
            return Data(base64Encoded: String(text[text.index(after: comma)...]), options: .ignoreUnknownCharacters)
        }
        guard let id = dict["id"] as? String, !id.isEmpty,
              let background = image("backgroundImage"), let template = image("templateImage")
        else { return nil }
        let backgroundSize = CGSize(width: number("backgroundWidth"), height: number("backgroundHeight"))
        let templateSize = CGSize(width: number("templateWidth"), height: number("templateHeight"))
        guard backgroundSize.width > 0, backgroundSize.height > 0, templateSize.width > 0, templateSize.height > 0
        else { return nil }
        self.id = id
        self.background = background
        self.template = template
        self.backgroundSize = backgroundSize
        self.templateSize = templateSize
    }
}

/// 滑块轨迹：与上游电视模式（方向键移动拼图块）上报的一致——按 300 宽的画面换算，
/// 每按一下挪 4 个单位，记下每一步的位置和时间。
struct SliderTrack: Sendable {
    /// 上报用的画面宽度（上游界面里验证码就是 300 宽）；屏幕上实际画多大与它无关。
    static let reportWidth: CGFloat = 300
    static let step: CGFloat = 4

    let backgroundSize: CGSize
    let templateSize: CGSize
    private(set) var offset: CGFloat = 0
    private struct Point: Sendable {
        let x: Int
        let type: String
        let t: Int
    }
    private var points: [Point] = []
    private var started: Date?
    private var stopped: Date?

    init(captcha: SoraniCaptcha) {
        let scale = Self.reportWidth / captcha.backgroundSize.width
        backgroundSize = CGSize(width: Self.reportWidth, height: captcha.backgroundSize.height * scale)
        templateSize = CGSize(width: captcha.templateSize.width * scale, height: captcha.templateSize.height * scale)
    }

    /// 拼图块最多能挪到哪。
    var limit: CGFloat { max(backgroundSize.width - templateSize.width, 0) }
    var hasMoved: Bool { offset >= 2 && points.count >= 2 }

    mutating func move(by delta: CGFloat) {
        if started == nil {
            started = Date()
            record("down")
        }
        offset = min(max(offset + delta, 0), limit)
        record("move")
    }

    mutating func finish() {
        guard started != nil, stopped == nil else { return }
        record("up")
        stopped = Date()
    }

    private mutating func record(_ type: String) {
        guard let started, points.count < 4000 || type == "up" else { return }
        points.append(Point(x: Int(offset.rounded()), type: type, t: Int(Date().timeIntervalSince(started) * 1000)))
    }

    func requestJSON() -> [String: Any] {
        let start = started ?? Date()
        return [
            "bgImageWidth": Int(backgroundSize.width.rounded()),
            "bgImageHeight": Int(backgroundSize.height.rounded()),
            "templateImageWidth": Int(templateSize.width.rounded()),
            "templateImageHeight": Int(templateSize.height.rounded()),
            "startTime": Int(start.timeIntervalSince1970 * 1000),
            "stopTime": Int((stopped ?? Date()).timeIntervalSince1970 * 1000),
            "trackList": points.map { ["x": $0.x, "y": 0, "type": $0.type, "t": $0.t] as [String: Any] },
        ]
    }
}

// MARK: - 登录页

/// 青空账号登录（全屏）：先填用户名和密码，再用遥控器左右键把拼图块挪到缺口上、按确定提交。
/// 青空要登录才能播放；注册只能在浏览器里做，电视上不提供。
struct SoraniLoginView: View {
    /// 登录成功后回传账号状态。
    let onLoggedIn: (SoraniAccount) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var identifier = ""
    @State private var password = ""
    @State private var verifying = false
    @State private var busy = false
    @State private var captcha: SoraniCaptcha?
    @State private var track: SliderTrack?
    @State private var error: String?
    @FocusState private var focus: Field?

    private enum Field: Hashable { case identifier, password, next, slider }

    /// 验证码在屏幕上画多宽（上报仍按 SliderTrack.reportWidth 换算）。
    private static let displayWidth: CGFloat = 780

    var body: some View {
        ZStack {
            TVTheme.background.ignoresSafeArea()
            VStack(spacing: 28) {
                Text(verifying ? "安全验证" : "登录青空")
                    .font(.system(size: TVTheme.TextSize.title2, weight: .bold))
                if verifying { verification } else { form }
                if let error {
                    Text(error)
                        .font(.system(size: TVTheme.TextSize.caption))
                        .foregroundColor(TVTheme.accent)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 900)
                }
            }
            .padding(60)
        }
        .onAppear {
            DispatchQueue.main.async { focus = .identifier }
        }
    }

    // MARK: 第一步：用户名和密码

    private var form: some View {
        VStack(spacing: 24) {
            TextField("用户名或邮箱", text: $identifier)
                .textContentType(.username)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focus, equals: .identifier)
            SecureField("密码", text: $password)
                .textContentType(.password)
                .focused($focus, equals: .password)
            Text("没有账号？请先用手机或电脑的浏览器到青空次元注册。")
                .font(.system(size: TVTheme.TextSize.caption2))
                .foregroundColor(TVTheme.textTertiary)
            HStack(spacing: 24) {
                TVSecondaryButton(title: "取消") { dismiss() }
                TVPrimaryButton(title: "下一步", icon: "arrow.right") { next() }
                    .focused($focus, equals: .next)
            }
            .padding(.top, 12)
        }
        .frame(width: 820)
    }

    private func next() {
        guard !identifier.trimmingCharacters(in: .whitespaces).isEmpty, !password.isEmpty else {
            error = "请输入用户名或邮箱和密码"
            return
        }
        error = nil
        verifying = true
        reload()
    }

    // MARK: 第二步：滑块验证

    private var verification: some View {
        VStack(spacing: 24) {
            Text("按左右方向键移动拼图块，对齐缺口后按确定键")
                .font(.system(size: TVTheme.TextSize.body))
                .foregroundColor(TVTheme.textSecondary)
            if let captcha, let track {
                slider(captcha: captcha, track: track)
            } else if error == nil {
                ProgressView()
                    .frame(width: Self.displayWidth, height: 420)
            }
            HStack(spacing: 24) {
                TVSecondaryButton(title: "返回") {
                    verifying = false
                    error = nil
                }
                TVSecondaryButton(title: "换一张", icon: "arrow.clockwise") { reload() }
            }
            .disabled(busy)
        }
    }

    private func slider(captcha: SoraniCaptcha, track: SliderTrack) -> some View {
        let scale = Self.displayWidth / SliderTrack.reportWidth
        let height = track.backgroundSize.height * scale
        let pieceWidth = track.templateSize.width * scale
        let focused = focus == .slider
        return Button {
            submit()
        } label: {
            VStack(spacing: 16) {
                ZStack(alignment: .topLeading) {
                    if let image = UIImage(data: captcha.background) {
                        Image(uiImage: image).resizable()
                    }
                    if let image = UIImage(data: captcha.template) {
                        Image(uiImage: image).resizable()
                            .frame(width: pieceWidth, height: track.templateSize.height * scale)
                            .offset(x: track.offset * scale)
                    }
                    if busy {
                        Color.black.opacity(0.45)
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: Self.displayWidth, height: height)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                ZStack(alignment: .leading) {
                    Capsule().fill(TVTheme.surface)
                    Capsule().fill(TVTheme.accent.opacity(0.35))
                        .frame(width: track.offset * scale + pieceWidth)
                    Capsule().fill(focused ? TVTheme.textPrimary : TVTheme.accent)
                        .frame(width: pieceWidth)
                        .overlay {
                            Image(systemName: "arrow.left.and.right")
                                .font(.system(size: TVTheme.TextSize.caption, weight: .bold))
                                .foregroundColor(focused ? TVTheme.ink : TVTheme.textPrimary)
                        }
                        .offset(x: track.offset * scale)
                }
                .frame(width: Self.displayWidth, height: 56)
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(focused ? TVTheme.textPrimary : .clear, lineWidth: TVTheme.focusRing)
            )
        }
        .buttonStyle(TVPressButtonStyle())
        .focused($focus, equals: .slider)
        .onMoveCommand { direction in
            guard !busy else { return }
            switch direction {
            case .left: self.track?.move(by: -SliderTrack.step)
            case .right: self.track?.move(by: SliderTrack.step)
            default: break
            }
        }
        .disabled(busy)
    }

    private func reload() {
        captcha = nil
        track = nil
        Task {
            do {
                let fresh = try await CoreClient.shared.soraniCaptcha()
                captcha = fresh
                track = SliderTrack(captcha: fresh)
                DispatchQueue.main.async { focus = .slider }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func submit() {
        guard !busy, let captcha, var finished = track, finished.hasMoved else { return }
        finished.finish()
        track = finished
        busy = true
        error = nil
        let identifier = identifier.trimmingCharacters(in: .whitespaces)
        let password = password
        Task {
            do {
                let account = try await CoreClient.shared.soraniLogin(
                    identifier: identifier, password: password, captchaId: captcha.id, track: finished)
                busy = false
                onLoggedIn(account)
                dismiss()
            } catch {
                let message = error.localizedDescription
                busy = false
                self.error = message
                // 滑块没对准：换一张再来；账号或密码不对：回到第一步。
                if message.contains("安全验证") {
                    reload()
                } else {
                    verifying = false
                    DispatchQueue.main.async { focus = .password }
                }
            }
        }
    }
}
