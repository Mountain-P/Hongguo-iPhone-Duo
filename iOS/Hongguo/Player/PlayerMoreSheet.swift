import AVKit
import HongguoCore
import SwiftUI

/// The player's "更多" bottom panel. It consolidates the lower-frequency
/// controls — quality, AirPlay, screen fill, auto-next, open original page —
/// so the on-screen control bar stays lean. New grouped settings (danmaku,
/// sleep timer) land here in later steps.
@MainActor
struct PlayerMoreSheet: View {
    @ObservedObject var model: PlayerModel
    @Binding var fillsScreen: Bool
    let websiteSeriesURL: URL?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if model.supportsPlaybackQuality {
                    Section("播放畫質") {
                        qualityRow("畫質優先", .automatic)
                        qualityRow("自動流暢", .smooth)
                        qualityRow("省流量", .dataSaver)
                    }
                }

                Section("投放") {
                    HStack {
                        Label("AirPlay 投放到電視", systemImage: "airplayvideo")
                        Spacer()
                        AirPlayRoutePicker()
                            .frame(width: 42, height: 42)
                            .fixedSize()
                    }
                }

                Section("畫面與播放") {
                    Toggle(isOn: $fillsScreen) {
                        Label("填滿螢幕", systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    Toggle(isOn: Binding(get: { model.autoNext }, set: { model.setAutoNext($0) })) {
                        Label("自動播放下一集", systemImage: "forward.end")
                    }
                    Button {
                        model.playNext()
                        dismiss()
                    } label: {
                        Label("播放下一集", systemImage: "forward.end.fill")
                    }
                    .disabled(model.nextEpisode == nil)
                }

                if let websiteSeriesURL {
                    Section {
                        Link(destination: websiteSeriesURL) {
                            Label("在紅果官網開啟劇頁", systemImage: "arrow.up.right.square")
                        }
                    }
                }
            }
            .navigationTitle("更多")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }

    private func qualityRow(_ title: String, _ preference: NativePlaybackQuality) -> some View {
        Button {
            model.switchPlaybackQuality(preference)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if model.playbackQuality == preference {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .disabled(model.isSwitchingQuality || model.isLoading || model.duration <= 0)
    }
}
