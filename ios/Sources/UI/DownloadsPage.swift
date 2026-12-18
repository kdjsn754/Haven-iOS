import SwiftUI

/// 下载记录：按保存时间倒序的瀑布流，点卡片进详情页，长按可删掉单条记录。
struct DownloadsPage: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var history: DownloadHistoryStore
    @EnvironmentObject private var toasts: ToastCenter
    @Environment(\.colorScheme) private var scheme

    let onOpenDetail: (String) -> Void

    /// 两个确认框共用一套状态：UIKit 上同一个视图挂两个 confirmationDialog 时
    /// 只有最后一个生效，所以这里用枚举区分「删一条」和「清空」。
    private enum Ask: Identifiable {
        case remove(DownloadRecord)
        case clearAll

        var id: String {
            switch self {
            case .remove(let record): return "remove-\(record.id)"
            case .clearAll: return "clear-all"
            }
        }
    }

    @State private var ask: Ask?

    private var palette: Palette { Palette(dark: scheme == .dark) }

    private var summary: String {
        guard let first = history.items.first else { return "" }
        return "\(history.count) 张 · 最近 \(first.dateLabel)"
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ScrollPositionBridge(
                        key: "downloads",
                        isActive: true,
                        hasContent: !history.isEmpty,
                        persist: true
                    )
                    .frame(height: 0)

                    if history.isEmpty {
                        EmptyStateView(
                            systemImage: "arrow.down.circle",
                            title: "还没有下载记录",
                            subtitle: "在详情页点「下载」，保存过的壁纸会按时间排在这里"
                        )
                        .frame(minHeight: max(geo.size.height * 0.65, 240))
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(summary)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.textTertiary)
                                .padding(.horizontal, M.gridInset)

                            MasonryColumns(
                                items: history.items.map { $0.wallpaper },
                                columns: settings.columns,
                                width: geo.size.width - M.gridInset * 2,
                                showMeta: settings.showMeta,
                                downloadedIds: settings.downloadedIds,
                                enableLoadMore: false,
                                onOpen: { onOpenDetail($0.id) },
                                onLongPress: { item in
                                    if let record = history.items.first(where: { $0.id == item.id }) {
                                        ask = .remove(record)
                                    }
                                },
                                onReachEnd: {}
                            )
                            .padding(.horizontal, M.gridInset)

                            Text("记录只保存在本机，删掉记录不会删除相册里的图片。")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textTertiary)
                                .padding(.horizontal, M.gridInset + 2)
                                .padding(.top, 6)
                        }
                        .padding(.top, 12)
                        .padding(.bottom, 40)
                    }
                }
            }
        }
        .background(SettingsBackground())
        .navigationTitle("下载记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !history.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空", role: .destructive) { ask = .clearAll }
                }
            }
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(
                get: { ask != nil },
                set: { if !$0 { ask = nil } }
            ),
            titleVisibility: .visible,
            presenting: ask
        ) { item in
            switch item {
            case .remove(let record):
                Button("移除记录", role: .destructive) {
                    history.remove(record.id)
                    toasts.show("已移除这条记录")
                }
                Button("取消", role: .cancel) {}
            case .clearAll:
                Button("清空记录", role: .destructive) {
                    history.clear()
                    toasts.show("下载记录已清空")
                }
                Button("取消", role: .cancel) {}
            }
        } message: { item in
            switch item {
            case .remove:
                Text("只是删掉这条记录，相册里的图片还在")
            case .clearAll:
                Text("共 \(history.count) 条，相册里的图片不会被删除")
            }
        }
    }

    private var dialogTitle: String {
        switch ask {
        case .remove: return "从下载记录里移除？"
        case .clearAll: return "清空全部下载记录？"
        case .none: return ""
        }
    }
}
