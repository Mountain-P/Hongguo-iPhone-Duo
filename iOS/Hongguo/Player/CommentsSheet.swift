import SwiftUI
import HongguoCore

/// The episode comment wall, plus a 相關作品 rail. Presented from the player as a sheet.
@MainActor
struct CommentsSheet: View {
    @ObservedObject var controller: CommentsController
    let related: [Series]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !related.isEmpty { relatedRail }
                    if controller.isLoading {
                        loadingRow
                    } else if controller.failed && controller.comments.isEmpty {
                        emptyState(icon: "wifi.slash", title: "評論載入失敗", subtitle: "請稍後再試")
                    } else if controller.comments.isEmpty {
                        emptyState(icon: "bubble.left", title: "還沒有評論", subtitle: "快來搶頭香")
                    } else {
                        ForEach(controller.comments) { comment in
                            commentRow(comment)
                            Divider().overlay(Color.white.opacity(0.06)).padding(.leading, 60)
                        }
                        footer
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            .background(Theme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Label("關閉", systemImage: "xmark") }
                }
            }
            .navigationDestination(for: Series.self) { series in
                DetailView(series: series).toolbar(.visible, for: .navigationBar)
            }
        }
        .preferredColorScheme(.dark)
    }

    private var title: String {
        controller.total > 0 ? "評論 · \(CommentsSheet.compact(controller.total))" : "評論"
    }

    // MARK: Related works

    private var relatedRail: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("相關作品").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(related) { work in
                        NavigationLink(value: work) {
                            SeriesCard(series: work)
                                .frame(width: 118)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 2)
            }
        }
        .padding(.bottom, 18)
    }

    // MARK: Comment rows

    private func commentRow(_ comment: EpisodeComment) -> some View {
        HStack(alignment: .top, spacing: 12) {
            avatar(comment)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(comment.author.isEmpty ? "紅果用戶" : comment.author)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if comment.createdAt > 0 {
                        Text(CommentsSheet.timeAgo(comment.createdAt))
                            .font(.caption2).foregroundStyle(Theme.muted.opacity(0.7))
                    }
                }
                Text(comment.text)
                    .font(.body)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                if comment.likes > 0 {
                    Label(CommentsSheet.compact(comment.likes), systemImage: "heart")
                        .font(.caption).foregroundStyle(Theme.muted)
                        .padding(.top, 1)
                }
            }
        }
        .padding(.vertical, 12)
    }

    private func avatar(_ comment: EpisodeComment) -> some View {
        ZStack {
            Circle().fill(Theme.surface)
            Image(systemName: "person.fill").foregroundStyle(Theme.muted)
            if let url = URL(string: comment.avatar), url.scheme == "https" {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: { Color.clear }
                .clipShape(Circle())
            }
        }
        .frame(width: 36, height: 36)
        .accessibilityHidden(true)
    }

    private var loadingRow: some View {
        HStack { Spacer(); ProgressView().tint(.white); Spacer() }
            .padding(.vertical, 40)
    }

    @ViewBuilder private var footer: some View {
        if controller.hasMore {
            HStack { Spacer(); ProgressView().tint(Theme.muted); Spacer() }
                .padding(.vertical, 18)
                .onAppear { controller.loadMore() }
        } else {
            Text("沒有更多評論了")
                .font(.caption).foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
        }
    }

    private func emptyState(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 34)).foregroundStyle(Theme.muted)
            Text(title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    // MARK: Formatting

    /// 8480 → "8480", 12_000 → "1.2萬", 1_2345_6789 → "1.2億".
    static func compact(_ value: Int) -> String {
        if value >= 100_000_000 {
            return String(format: "%.1f億", Double(value) / 100_000_000)
        } else if value >= 10_000 {
            return String(format: "%.1f萬", Double(value) / 10_000)
        }
        return String(value)
    }

    static func timeAgo(_ seconds: Int, now: Date = Date()) -> String {
        let diff = Int(now.timeIntervalSince1970) - seconds
        guard diff >= 0 else { return "" }
        switch diff {
        case ..<60: return "剛剛"
        case ..<3600: return "\(diff / 60) 分鐘前"
        case ..<86400: return "\(diff / 3600) 小時前"
        case ..<(86400 * 30): return "\(diff / 86400) 天前"
        default:
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
        }
    }
}
