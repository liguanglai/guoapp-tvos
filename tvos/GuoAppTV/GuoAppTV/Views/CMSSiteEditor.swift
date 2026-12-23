import SwiftUI

/// 添加采集接口（全屏）：填名称和接口地址，保存前先请求一次，确认接口能用、返回的是 JSON。
struct CMSSiteEditor: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focus: Field?

    private enum Field: Hashable { case name, url }

    var body: some View {
        ZStack {
            TVTheme.background.ignoresSafeArea()
            VStack(spacing: 24) {
                Text("添加采集接口")
                    .font(.system(size: TVTheme.TextSize.title2, weight: .bold))
                TextField("名称（显示在站源里）", text: $name)
                    .focused($focus, equals: .name)
                TextField("接口地址，如 https://…/api.php/provide/vod/", text: $url)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($focus, equals: .url)
                Text("支持返回 JSON 的苹果 CMS 采集接口，且播放地址是 m3u8 / mp4 直链。用 iPhone 当键盘输入地址更方便。")
                    .font(.system(size: TVTheme.TextSize.caption2))
                    .foregroundColor(TVTheme.textTertiary)
                    .multilineTextAlignment(.center)
                if let error {
                    Text(error)
                        .font(.system(size: TVTheme.TextSize.caption))
                        .foregroundColor(TVTheme.accent)
                        .multilineTextAlignment(.center)
                }
                HStack(spacing: 24) {
                    TVSecondaryButton(title: "取消") { dismiss() }
                    TVPrimaryButton(title: "测试并保存", icon: "checkmark", isLoading: busy) { save() }
                }
                .padding(.top, 12)
                .disabled(busy)
            }
            .frame(width: 1100)
            .padding(60)
        }
        .onAppear {
            DispatchQueue.main.async { focus = .name }
        }
    }

    private func save() {
        let address = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.hasPrefix("http://") || address.hasPrefix("https://") else {
            error = "接口地址应以 http:// 或 https:// 开头"
            return
        }
        var site = CMSSite(id: String(UUID().uuidString.prefix(8)).lowercased(), name: name.trimmingCharacters(in: .whitespaces), url: address)
        if site.name.isEmpty { site.name = site.host }
        busy = true
        error = nil
        Task {
            do {
                let page = try await CMSProvider.catalog(site: site, page: 1, query: "", category: "")
                busy = false
                guard !page.items.isEmpty else {
                    error = "接口能连上，但第一页没有内容"
                    return
                }
                appState.addCustomSite(site)
                dismiss()
            } catch {
                busy = false
                self.error = error.localizedDescription
            }
        }
    }
}
