import SwiftUI

/// iOS 18 起提供的系统「缩放转场」：点开大图时从原图位置长出来，
/// 关闭或单指下滑退出时顺着缩回原图位置，和苹果「照片」App 完全同一套系统动画。
///
/// iOS 17 没有这套 API，两个入口原样返回自己，保持普通 `fullScreenCover` 行为。
extension View {
    /// 标记缩放起点（挂在详情页大图上）。
    @ViewBuilder
    func zoomSource(id: String?, in namespace: Namespace.ID?, cornerRadius: CGFloat = 0) -> some View {
        if #available(iOS 18.0, *), let id, let namespace {
            matchedTransitionSource(id: id, in: namespace) { source in
                source.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        } else {
            self
        }
    }

    /// 声明用缩放转场呈现（挂在全屏看图页最外层）。
    @ViewBuilder
    func zoomDestination(id: String?, in namespace: Namespace.ID?) -> some View {
        if #available(iOS 18.0, *), let id, let namespace {
            navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            self
        }
    }
}
