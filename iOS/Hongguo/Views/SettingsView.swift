import SwiftUI
import HongguoCore

@MainActor
struct SettingsView: View {
    var isSetupSheet = false
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var playbackCacheBytes = 0
    @State private var isClearingPlaybackCache = false

    private var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "開發版" }

    var body: some View {
        Form {
            appSection
            playbackSection
            playbackCacheSection
            watchingSection
            projectSection
        }
        .scrollContentBackground(.hidden).background(Theme.background).navigationTitle(isSetupSheet ? "播放設定" : "設定")
        .toolbar {
            if isSetupSheet { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
        .task { playbackCacheBytes = await NativeProgressiveMedia.shared.cachedPlaybackBytes() }
    }

    private var appSection: some View {
    Section {
        HStack(spacing: 15) {
            Image(systemName: "play.square.stack.fill").font(.system(size: 34)).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 5) {
                Text("紅果 · 隨身短劇").font(.headline)
                Text("iPhone 原生版 \(appVersion)").font(.caption).foregroundStyle(Theme.muted)
            }
        }.padding(.vertical, 8)
    }
    }

    private var playbackSection: some View {
    Section("播放方式") {
        Label("直接在 iPhone 播放", systemImage: "iphone")
        Text("影片直接在這部 iPhone 取源與播放，不需設定網址或啟動電腦服務。回到劇集選一集，即可開始準備影片。")
            .font(.footnote).foregroundStyle(.secondary)
        Picker("畫質與流量", selection: Binding(get: { model.nativePlaybackQuality },
                                                set: { model.setNativePlaybackQuality($0) })) {
            ForEach(NativePlaybackQuality.allCases) { Text($0.title).tag($0) }
        }
        Text("下次取源時生效，不會即時切換目前影片。省流量優先選較低畫質；來源沒有較低版本時，仍使用可播放畫質。")
            .font(.footnote).foregroundStyle(.secondary)
    }
    }

    private var playbackCacheSection: some View {
        Section("播放快取") {
            LabeledContent("已使用", value: ByteCountFormatter.string(fromByteCount: Int64(playbackCacheBytes), countStyle: .file))
            Text("播放快取用來減少觀看時的卡頓，強制關閉 App 後會重新取源。要斷網觀看，請到「我的 → 離線下載」。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("快取最多使用約 0.5 GB，空間不足會自動回收。主動預讀會依網路與電量狀態調整。")
                .font(.footnote).foregroundStyle(.secondary)
            Button(isClearingPlaybackCache ? "正在清除…" : "清除播放快取") {
                isClearingPlaybackCache = true
                Task {
                    await NativeProgressiveMedia.shared.clearPlaybackDiskCache()
                    playbackCacheBytes = await NativeProgressiveMedia.shared.cachedPlaybackBytes()
                    isClearingPlaybackCache = false
                }
            }.disabled(isClearingPlaybackCache)
        }
    }

    private var watchingSection: some View {
    Section("觀看體驗") {
        NavigationLink { RecommendationPreferencesView() } label: {
                Label("推薦偏好", systemImage: "slider.horizontal.3")
            }
            NavigationLink { PlaybackDiagnosticsView() } label: {
                Label("播放診斷", systemImage: "waveform.path.ecg")
            }
        Label("直向觀看與橫向全螢幕", systemImage: "rotate.right")
        Label("倍速、快轉與自動下一集", systemImage: "forward.end")
        Text("長按影片暫時 2 倍速；上滑鎖定。鎖定時長按下滑解除，回到原先速度。")
            .font(.footnote).foregroundStyle(.secondary)
        Text("試看頁長按只暫時加速，上下滑用來換劇。")
            .font(.footnote).foregroundStyle(.secondary)
        Label("收藏與進度先保存在這部 iPhone", systemImage: "iphone")
        Text("在「我的」登入紅果帳號後，可查看帳號片庫與同步狀態；本機片庫仍會保留。")
            .font(.footnote).foregroundStyle(.secondary)
    }
    }

    private var projectSection: some View {
    Section("專案與授權") {
        Link("hongguoTV · 取源與官網解析參考", destination: URL(string: "https://github.com/N3urda/hongguoTV")!)
        Link("hongguo-drama · 取源與官網解析參考", destination: URL(string: "https://github.com/jackotom/hongguo-drama")!)
        Link("hongguo-tv · 新版取源流程參考", destination: URL(string: "https://github.com/aston314/hongguo-tv")!)
        Link("hongguo-player · 功能參考", destination: URL(string: "https://github.com/yangbin1322/hongguo-player")!)
        Link("hongguo-tv-releases · 功能參考", destination: URL(string: "https://github.com/aston314/hongguo-tv-releases")!)
        Text("本專案採 GPL-3.0。這是第三方用戶端，與紅果官方無隸屬關係。")
            .font(.footnote).foregroundStyle(.secondary)
    }
    }
}
