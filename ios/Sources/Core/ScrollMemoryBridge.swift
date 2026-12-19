import SwiftUI
import UIKit

/// 命令式纵向滚动指令（强制锁定 `x = 0`，避免双列瀑布流用 `ScrollViewReader` 时发生横向偏移）。
struct ScrollCommand: Equatable {
    let targetY: CGFloat
    let animated: Bool
    let token: Int
}

/// 无侵入地追踪并恢复 SwiftUI `ScrollView` 的纵向滚动偏移（`contentOffset.y`），
/// 同时支持精确锚点反算、命令式纵向定位（死锁 `x = 0`）与可靠的 `UIScrollView` 触底加载检测。
struct ScrollPositionBridge: UIViewRepresentable {
    let key: String
    var isActive: Bool = true
    var hasContent: Bool = true
    var persist: Bool = true
    var resetToken: Int = 0
    var scrollCommand: ScrollCommand? = nil
    var memory: ScrollMemoryStore? = nil
    /// 可选：从已保存的锚点壁纸 ID 反算当前屏幕宽度下的精确目标 Y。
    var resolveTargetY: ((ScrollMemoryStore) -> CGFloat)? = nil
    /// 可选：根据当前滚动 Y 计算最靠近顶部的锚点壁纸 ID 及卡片内相对偏移。
    var resolveAnchor: ((CGFloat) -> (String, CGFloat)?)? = nil
    /// 可选：距底部不足阈值时回调（作为 `LazyVStack` `.onAppear` 触底加载的双保险）。
    var onNearBottom: (() -> Void)? = nil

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
        private var lastCommandToken: Int?
        private var hasRestored = false
        private var isApplyingOffset = false
        private var pendingTargetY: CGFloat?
        private var pendingAnimated = false
        private var restoreDeadline: Date?
        private var settleDeadline: Date?
        private var lastNearBottomTrigger = Date.distantPast

        init(_ parent: ScrollPositionBridge) {
            self.parent = parent
            self.lastKey = parent.key
            self.lastResetToken = parent.resetToken
            self.lastCommandToken = parent.scrollCommand?.token
        }

        func update(with newParent: ScrollPositionBridge, probe: ProbeView) {
            let keyChanged = newParent.key != lastKey
            let resetChanged = newParent.resetToken != lastResetToken
            let contentJustArrived = !parent.hasContent && newParent.hasContent
            let newCommand = newParent.scrollCommand
            let commandChanged = newCommand != nil && newCommand?.token != lastCommandToken

            parent = newParent

            if keyChanged {
                lastKey = newParent.key
                hasRestored = false
                pendingTargetY = nil
                pendingAnimated = false
                restoreDeadline = nil
                settleDeadline = nil
            }

            if resetChanged {
                lastResetToken = newParent.resetToken
                hasRestored = true
                pendingTargetY = nil
                pendingAnimated = false
                restoreDeadline = nil
                settleDeadline = nil
            }

            attachIfNeeded(from: probe)

            if commandChanged, let cmd = newCommand {
                lastCommandToken = cmd.token
                hasRestored = false
                pendingTargetY = max(0, cmd.targetY)
                pendingAnimated = cmd.animated
                restoreDeadline = Date().addingTimeInterval(2.2)
                settleDeadline = nil
                if let sv = scrollView {
                    applyPendingRestore(on: sv)
                }
                return
            }

            if newParent.isActive && newParent.hasContent && (!hasRestored || contentJustArrived) {
                beginRestoreIfNeeded()
            }
        }

        func attachIfNeeded(from probe: ProbeView) {
            guard scrollView == nil else {
                if let sv = scrollView, pendingTargetY != nil {
                    applyPendingRestore(on: sv)
                } else if parent.isActive && parent.hasContent && !hasRestored {
                    beginRestoreIfNeeded()
                }
                return
            }
            guard let found = findVerticalScrollView(from: probe) else { return }
            scrollView = found
            observe(found)
            if pendingTargetY != nil {
                applyPendingRestore(on: found)
            } else if parent.isActive && parent.hasContent && !hasRestored {
                beginRestoreIfNeeded()
            }
        }

        private func findVerticalScrollView(from view: UIView) -> UIScrollView? {
            var cursor = view.superview
            while let current = cursor {
                if let sv = current as? UIScrollView {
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
            let saved = parent.resolveTargetY?(store) ?? store.offset(for: parent.key)
            if saved <= 1 {
                hasRestored = true
                pendingTargetY = nil
                return
            }
            if pendingTargetY == nil {
                pendingTargetY = saved
                pendingAnimated = false
                restoreDeadline = Date().addingTimeInterval(2.4)
            }
            applyPendingRestore(on: sv)
        }

        @MainActor
        private func handleContentSizeChange(in sv: UIScrollView) {
            if pendingTargetY != nil {
                applyPendingRestore(on: sv)
                return
            }
            checkNearBottom(in: sv)
        }

        @MainActor
        private func handleOffsetChange(in sv: UIScrollView) {
            if isApplyingOffset { return }

            // 保险：纵向 ScrollView 绝不允许出现横向漂移
            if abs(sv.contentOffset.x) > 0.5 && !sv.isTracking && !sv.isDragging {
                isApplyingOffset = true
                sv.setContentOffset(CGPoint(x: 0, y: sv.contentOffset.y), animated: false)
                isApplyingOffset = false
            }

            // 用户开始手动滑动：立即让权，停止一切自动恢复
            if sv.isTracking || sv.isDragging {
                if pendingTargetY != nil {
                    finishRestore(checkBottomIn: nil)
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
            let y = max(0, sv.contentOffset.y)
            let store = parent.memory ?? .shared
            if let anchor = parent.resolveAnchor?(y) {
                store.record(y, anchorId: anchor.0, anchorDeltaY: anchor.1, for: parent.key, persist: parent.persist)
            } else {
                store.record(y, for: parent.key, persist: parent.persist)
            }

            checkNearBottom(in: sv)
        }

        @MainActor
        private func checkNearBottom(in sv: UIScrollView) {
            guard parent.isActive, parent.hasContent, hasRestored, pendingTargetY == nil else { return }
            guard let onNearBottom = parent.onNearBottom else { return }
            let viewportHeight = sv.bounds.height
            guard viewportHeight > 0, sv.contentSize.height > viewportHeight * 0.4 else { return }

            let visibleBottom = sv.contentOffset.y + viewportHeight
            let remaining = sv.contentSize.height - visibleBottom
            guard remaining < 650 else { return }

            let now = Date()
            guard now.timeIntervalSince(lastNearBottomTrigger) >= 0.45 else { return }
            lastNearBottomTrigger = now
            onNearBottom()
        }

        @MainActor
        private func applyPendingRestore(on sv: UIScrollView) {
            guard let targetY = pendingTargetY else { return }

            if sv.isTracking || sv.isDragging {
                finishRestore(checkBottomIn: sv)
                return
            }

            let now = Date()
            if let deadline = restoreDeadline, now > deadline {
                finishRestore(checkBottomIn: sv)
                return
            }

            let viewportHeight = sv.bounds.height
            guard viewportHeight > 0 else { return }

            let maxScrollableY = max(0, sv.contentSize.height - viewportHeight + sv.adjustedContentInset.bottom)
            guard maxScrollableY > 0 else { return }

            let desiredY = min(targetY, maxScrollableY)
            if abs(sv.contentOffset.y - desiredY) > 1.0 || abs(sv.contentOffset.x) > 0.5 {
                isApplyingOffset = true
                let animate = pendingAnimated
                pendingAnimated = false
                // 永远强制 x = 0，杜绝双列瀑布流横向偏移
                sv.setContentOffset(CGPoint(x: 0, y: desiredY), animated: animate)
                isApplyingOffset = false
            }

            // 如果 contentSize 已经足够撑到目标位置，再留一小段稳定期吸收 LazyVStack 的布局微调
            if maxScrollableY >= targetY - 2 {
                if settleDeadline == nil {
                    settleDeadline = now.addingTimeInterval(0.45)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        guard let self else { return }
                        self.finishRestore(checkBottomIn: self.scrollView)
                    }
                } else if let settle = settleDeadline, now >= settle {
                    finishRestore(checkBottomIn: sv)
                }
            }
        }

        @MainActor
        private func finishRestore(checkBottomIn sv: UIScrollView?) {
            pendingTargetY = nil
            pendingAnimated = false
            restoreDeadline = nil
            settleDeadline = nil
            hasRestored = true
            if let sv {
                checkNearBottom(in: sv)
            }
        }
    }
}
