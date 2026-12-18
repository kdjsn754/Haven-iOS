import SwiftUI
import UIKit

/// 无侵入地追踪并恢复 SwiftUI `ScrollView` 的纵向滚动偏移（`contentOffset.y`）。
///
/// 实现要点：
/// 1. 放进 `ScrollView` 内部作为 0 高度探针，沿 `superview` 向上定位宿主 `UIScrollView`；
/// 2. 只用 KVO 监听 `contentOffset` 和 `contentSize`，绝不替换 `scrollView.delegate`，
///    因此不会干扰系统 `.refreshable`、侧滑返回或液态玻璃底栏收起；
/// 3. 恢复时等待 `LazyVStack` 撑开 `contentSize`（带超时上限），一旦用户手指触碰立即放弃自动恢复，
///    绝不和用户抢手势。
struct ScrollPositionBridge: UIViewRepresentable {
    let key: String
    var isActive: Bool = true
    var hasContent: Bool = true
    var persist: Bool = true
    var resetToken: Int = 0
    var memory: ScrollMemoryStore? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onAttach = { [weak coordinator = context.coordinator] probe in
            coordinator?.attachIfNeeded(from: probe)
        }
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.update(with: self, probe: uiView)
    }

    // MARK: - 探针视图

    final class ProbeView: UIView {
        var onAttach: ((ProbeView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onAttach?(self) }
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            if superview != nil { onAttach?(self) }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            onAttach?(self)
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject {
        private var parent: ScrollPositionBridge
        private weak var scrollView: UIScrollView?
        private var offsetObservation: NSKeyValueObservation?
        private var sizeObservation: NSKeyValueObservation?

        private var lastKey: String
        private var lastResetToken: Int
        private var hasRestored = false
        private var isApplyingOffset = false
        private var pendingTargetY: CGFloat?
        private var restoreDeadline: Date?
        private var settleDeadline: Date?

        init(_ parent: ScrollPositionBridge) {
            self.parent = parent
            self.lastKey = parent.key
            self.lastResetToken = parent.resetToken
        }

        func update(with newParent: ScrollPositionBridge, probe: ProbeView) {
            let keyChanged = newParent.key != lastKey
            let resetChanged = newParent.resetToken != lastResetToken
            let contentJustArrived = !parent.hasContent && newParent.hasContent

            parent = newParent

            if keyChanged {
                lastKey = newParent.key
                hasRestored = false
                pendingTargetY = nil
                restoreDeadline = nil
                settleDeadline = nil
            }

            if resetChanged {
                lastResetToken = newParent.resetToken
                hasRestored = true
                pendingTargetY = nil
                restoreDeadline = nil
                settleDeadline = nil
            }

            attachIfNeeded(from: probe)

            if newParent.isActive && newParent.hasContent && (!hasRestored || contentJustArrived) {
                beginRestoreIfNeeded()
            }
        }

        func attachIfNeeded(from probe: ProbeView) {
            guard scrollView == nil else {
                if parent.isActive && parent.hasContent && !hasRestored {
                    beginRestoreIfNeeded()
                }
                return
            }
            guard let found = findVerticalScrollView(from: probe) else { return }
            scrollView = found
            observe(found)
            if parent.isActive && parent.hasContent && !hasRestored {
                beginRestoreIfNeeded()
            }
        }

        private func findVerticalScrollView(from view: UIView) -> UIScrollView? {
            var cursor = view.superview
            while let current = cursor {
                if let sv = current as? UIScrollView {
                    // 跳过只做横向滚动的内层 ScrollView
                    if sv.bounds.height >= 120 || !sv.alwaysBounceHorizontal {
                        return sv
                    }
                }
                cursor = current.superview
            }
            return nil
        }

        private func observe(_ sv: UIScrollView) {
            offsetObservation?.invalidate()
            sizeObservation?.invalidate()

            offsetObservation = sv.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
                Task { @MainActor [weak self] in
                    self?.handleOffsetChange(in: scrollView)
                }
            }

            sizeObservation = sv.observe(\.contentSize, options: [.new]) { [weak self] scrollView, _ in
                Task { @MainActor [weak self] in
                    self?.handleContentSizeChange(in: scrollView)
                }
            }
        }

        @MainActor
        private func beginRestoreIfNeeded() {
            guard !hasRestored, let sv = scrollView else { return }
            let store = parent.memory ?? .shared
            let saved = store.offset(for: parent.key)
            if saved <= 1 {
                hasRestored = true
                pendingTargetY = nil
                return
            }
            if pendingTargetY == nil {
                pendingTargetY = saved
                restoreDeadline = Date().addingTimeInterval(1.8)
            }
            applyPendingRestore(on: sv)
        }

        @MainActor
        private func handleContentSizeChange(in sv: UIScrollView) {
            guard pendingTargetY != nil else { return }
            applyPendingRestore(on: sv)
        }

        @MainActor
        private func handleOffsetChange(in sv: UIScrollView) {
            if isApplyingOffset { return }

            // 用户开始手动滑动：立即让权，停止一切自动恢复
            if sv.isTracking || sv.isDragging {
                if pendingTargetY != nil {
                    pendingTargetY = nil
                    restoreDeadline = nil
                    settleDeadline = nil
                    hasRestored = true
                }
            }

            // 恢复窗口尚未结束前不覆盖已存位置
            if pendingTargetY != nil {
                if let settle = settleDeadline, Date() <= settle {
                    applyPendingRestore(on: sv)
                }
                return
            }

            guard parent.isActive, parent.hasContent, hasRestored else { return }
            // 下拉刷新时 contentOffset.y 可能小于 -adjustedContentInset.top，统一钳位到 >= 0
            let y = max(0, sv.contentOffset.y)
            let store = parent.memory ?? .shared
            store.record(y, for: parent.key, persist: parent.persist)
        }

        @MainActor
        private func applyPendingRestore(on sv: UIScrollView) {
            guard let targetY = pendingTargetY else { return }

            if sv.isTracking || sv.isDragging {
                finishRestore()
                return
            }

            let now = Date()
            if let deadline = restoreDeadline, now > deadline {
                finishRestore()
                return
            }

            let viewportHeight = sv.bounds.height
            guard viewportHeight > 0 else { return }

            let maxScrollableY = max(0, sv.contentSize.height - viewportHeight + sv.adjustedContentInset.bottom)
            guard maxScrollableY > 0 else { return }

            let desiredY = min(targetY, maxScrollableY)
            if abs(sv.contentOffset.y - desiredY) > 1.0 {
                isApplyingOffset = true
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: desiredY), animated: false)
                isApplyingOffset = false
            }

            // 如果 contentSize 已经足够撑到目标位置，再留一小段稳定期吸收 LazyVStack 的布局微调
            if maxScrollableY >= targetY - 2 {
                if settleDeadline == nil {
                    settleDeadline = now.addingTimeInterval(0.32)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in
                        self?.finishRestore()
                    }
                } else if let settle = settleDeadline, now >= settle {
                    finishRestore()
                }
            }
        }

        @MainActor
        private func finishRestore() {
            pendingTargetY = nil
            restoreDeadline = nil
            settleDeadline = nil
            hasRestored = true
        }
    }
}
