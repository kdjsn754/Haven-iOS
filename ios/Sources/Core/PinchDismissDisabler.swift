import SwiftUI
import UIKit

/// 只摘掉系统缩放转场自带的「双指捏合退出」，**完整保留单指下滑退出**。
///
/// 系统缩放转场在 iOS 18+ 上附带了一条私有的 `_UITransformGestureRecognizer`，
/// 会和全屏看图内层的「双指捏合缩小图片」抢手势，导致放大后往里缩时直接退出页面。
/// 通过窗口触摸探针（手指刚落屏立刻清理）+ 250ms 兜底巡检将其移除，
/// 不影响任何其他系统手势。
struct PinchDismissDisabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        PinchGuardHost()
    }

    func updateUIViewController(_ vc: UIViewController, context: Context) {
        PinchDismissGuard.shared.attach(vc)
    }
}

private final class PinchGuardHost: UIViewController {
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        PinchDismissGuard.shared.enforce()
    }
}

@MainActor
final class PinchDismissGuard: NSObject, UIGestureRecognizerDelegate {
    static let shared = PinchDismissGuard()

    private static let targetClassNames: Set<String> = ["_UITransformGestureRecognizer"]
    private static let pollInterval: UInt64 = 250_000_000

    private weak var host: UIViewController?
    private var probe: UIGestureRecognizer?
    private var pollTask: Task<Void, Never>?
    private var sweepQueued = false

    private override init() {
        super.init()
    }

    func attach(_ controller: UIViewController) {
        host = controller
        if pollTask == nil {
            startPolling()
        }
        enforce()
    }

    func enforce() {
        _ = sweep()
    }

    private func startPolling() {
        pollTask = Task { [weak self] in
            while true {
                guard let self else { return }
                guard self.host != nil else {
                    self.pollTask = nil
                    self.teardownProbe()
                    return
                }
                _ = self.sweep()
                do {
                    try await Task.sleep(nanoseconds: Self.pollInterval)
                } catch {
                    return
                }
            }
        }
    }

    // MARK: - 触摸探针

    nonisolated func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        MainActor.assumeIsolated {
            self.sweep()
            guard !self.sweepQueued else { return }
            self.sweepQueued = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.sweepQueued = false
                    _ = self.sweep()
                }
            }
        }
        return false
    }

    private func installProbe(on window: UIWindow) {
        if let probe, probe.view?.window === window { return }
        teardownProbe()
        let recognizer = UIGestureRecognizer(target: nil, action: nil)
        recognizer.delegate = self
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        window.addGestureRecognizer(recognizer)
        probe = recognizer
    }

    private func teardownProbe() {
        if let probe {
            probe.view?.removeGestureRecognizer(probe)
        }
        probe = nil
        sweepQueued = false
    }

    // MARK: - 扫描移除

    @discardableResult
    private func sweep() -> Bool {
        guard let window = resolveWindow() else { return false }
        installProbe(on: window)
        return Self.remove(from: window)
    }

    private func resolveWindow() -> UIWindow? {
        if let window = host?.view.window { return window }
        return UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
    }

    @discardableResult
    private static func remove(from view: UIView) -> Bool {
        var found = false
        if let gestures = view.gestureRecognizers {
            for gesture in gestures where isPinchDismiss(gesture) {
                view.removeGestureRecognizer(gesture)
                found = true
            }
        }
        for subview in view.subviews where remove(from: subview) {
            found = true
        }
        return found
    }

    private static func isPinchDismiss(_ gesture: UIGestureRecognizer) -> Bool {
        let name = String(describing: type(of: gesture))
        if targetClassNames.contains(name) { return true }
        return name.contains("TransformGestureRecognizer")
    }
}
