import SwiftUI

struct SettingsScreen: View {
    @EnvironmentObject private var model: MatchListModel
    @EnvironmentObject private var preferences: Preferences
    @ObservedObject private var recordings = RecordingCenter.shared
    #if targetEnvironment(macCatalyst)
    @ObservedObject private var privacy = PrivacyGuard.shared
    @ObservedObject private var review = PrivacyReview.shared
    @Environment(\.openWindow) private var openWindow
    #endif
    @State private var clearedHistory = false

    var body: some View {
        Form {
            #if targetEnvironment(macCatalyst)
            Section {
                Toggle("摄像头防窥", isOn: privacy.binding)
                Toggle("仅本人可见", isOn: privacy.ownerBinding)
                Button(privacy.hasTemplate ? "重新录入面容" : "录入面容并开启") { privacy.beginEnrollment() }
                if privacy.hasTemplate {
                    Button("删除面容并改为仅检测人数", role: .destructive) { privacy.deleteOwner() }
                }
                Toggle("记录误判画面", isOn: Binding(get: { review.enabled }, set: { review.setEnabled($0) }))
                Button("查看防窥记录") { openWindow(id: PrivacyReview.sceneID, value: "review") }
                if let issue = privacy.issue { Text(issue).foregroundStyle(.secondary) }
            } footer: {
                Text("只在检测到旁边有其他人时遮挡，窗口换成终端画面；你自己转头、离开不会遮挡。点一下画面就恢复，旁边的人还在的话会马上再遮上。本人模式将面容特征保存在本机钥匙串，不保存或上传照片。「记录误判画面」默认关闭，打开后每次遮挡会把当时的摄像头画面存在本机，7 天后自动删除，不上传。普通摄像头可能误判，无法防范视频仿冒。遮挡时耳机继续播放，外放静音。开启防窥期间停用画中画和外部播放。")
            }
            .scoreboardRow()
            #endif
            Section {
                NavigationLink {
                    AccountScreen()
                } label: {
                    AccountSummaryRow()
                }
            } header: {
                Text("账号")
            }
            .scoreboardRow()

            Section {
                Toggle(isOn: $preferences.autoNextChannel) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("线路失效时自动换线")
                        Text("无画面或恢复失败时自动换线，正常暂停不受影响。")
                            .font(.caption)
                            .foregroundStyle(Palette.secondaryText)
                    }
                }
                Toggle(isOn: $preferences.autoRefresh) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("自动刷新赛程与比分")
                        Text("赛程每 5 分钟、比分每 30 秒检查；回到前台也会检查。")
                            .font(.caption)
                            .foregroundStyle(Palette.secondaryText)
                    }
                }
            } header: {
                Text("播放与刷新")
            }
            .scoreboardRow()

            #if !targetEnvironment(macCatalyst)
            Section {
                Button {
                    Disguise.shared.set(true)
                } label: {
                    Label("试一下一键伪装", systemImage: "terminal")
                }
                // Back Tap is an iPhone feature.
                if UIDevice.current.userInterfaceIdiom == .phone {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("敲两下手机背面就伪装")
                        Text("设置 › 辅助功能 › 触控 › 轻点背面 › 轻点两下，选「伪装 / 恢复」（在「快捷指令」里也能找到它）。伪装时球赛照常播放、声音不停；在伪装画面上双击，或再敲两下背面，就切回来。离开 App 时也会自动盖上，多任务界面里看不到比赛。")
                            .font(.caption)
                            .foregroundStyle(Palette.secondaryText)
                    }
                }
                AlternateIconToggle()
            } header: {
                Text("一键伪装")
            }
            .scoreboardRow()

            #endif
            Section {
                NavigationLink {
                    RecordingsScreen()
                } label: {
                    LabeledContent {
                        Text(recordingsSummary)
                    } label: {
                        Label("录像", systemImage: "record.circle")
                    }
                }
            }
            .scoreboardRow()

            Section {
                if preferences.favoriteTeams.isEmpty {
                    Text("还没有关注球队，在比赛详情里点「关注」添加。")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondaryText)
                } else {
                    ForEach(preferences.favoriteTeams.sorted(), id: \.self) { team in
                        Label(team, systemImage: "star.fill")
                    }
                    .onDelete { offsets in
                        let sorted = preferences.favoriteTeams.sorted()
                        for offset in offsets { preferences.toggleFavorite(sorted[offset]) }
                    }
                }
                Button(role: .destructive) {
                    preferences.clearHistory()
                    model.filter = .all
                    clearedHistory = true
                } label: {
                    Label(clearedHistory ? "已清除" : "清除关注与观看记录", systemImage: "trash")
                }
                .disabled(!preferences.hasHistory)
            } header: {
                Text("关注与记录")
            } footer: {
                if !preferences.favoriteTeams.isEmpty { Text("左滑可移除单个关注球队。") }
            }
            .scoreboardRow()

            Section {
                infoRow("内容来源", "应用只读取公开网页上的赛程与线路，不托管、不重新分发任何视频，也不绕过登录、DRM、付费墙或地域限制。线路由第三方维护，可能随时失效。")
                infoRow("隐私", "不登录也能使用。登录是可选的，只用于会员权益：账号中心保存你的邮箱与登录方式。不接入分析或广告 SDK，关注与观看记录仅存于本机。")
            } header: {
                Text("关于")
            } footer: {
                Text("leeguoo sports · 版本 \(Self.versionText)")
                    .padding(.top, 8)
            }
            .scoreboardRow()
        }
        .scrollContentBackground(.hidden)
        .background(TouchBackground())
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
    }

    private var recordingsSummary: String {
        if !recordings.active.isEmpty { return "\(recordings.active.count) 个正在录制" }
        if recordings.recordings.isEmpty { return "无" }
        return "\(recordings.recordings.count) 个 · \(RecordingsScreen.byteText(recordings.totalBytes))"
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(value).font(.caption).foregroundStyle(Palette.secondaryText)
        }
        .padding(.vertical, 2)
    }

    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }
}

#if !targetEnvironment(macCatalyst)
/// Swaps the home-screen icon for a plain grey {} that reads as a code tool.
/// iOS confirms the change with its own alert.
private struct AlternateIconToggle: View {
    @State private var plain = UIApplication.shared.alternateIconName == "AppIconCode"
    @State private var failed: String?

    var body: some View {
        Toggle(isOn: Binding(get: { plain }, set: { apply($0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text("换成不起眼的图标")
                Text(failed ?? "主屏上显示灰底 { } 图标，名字不变。")
                    .font(.caption)
                    .foregroundStyle(failed == nil ? Palette.secondaryText : Palette.live)
            }
        }
        .disabled(!UIApplication.shared.supportsAlternateIcons)
    }

    private func apply(_ on: Bool) {
        UIApplication.shared.setAlternateIconName(on ? "AppIconCode" : nil) { error in
            Task { @MainActor in
                if let error {
                    failed = "没换成：\(error.localizedDescription)"
                } else {
                    failed = nil
                    plain = on
                }
            }
        }
    }
}
#endif
