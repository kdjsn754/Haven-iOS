import SwiftUI
import UIKit

/// 详情页全屏看图器（移植自 SMB-IOS 的原生 UIKit 缩放方案）：
/// - 原生 `ZoomScrollView`（1x ~ 6x 捏合缩放、橡皮筋回弹、惯性拖动、边缘严格钳制）
/// - 双击以手指点击点为锚点放大到 2.5x / 缩回 1x；单击等待双击失败后切换浮层显隐
/// - 1x 下无多余可滚内容，直接放行给系统缩放转场的「单指下滑退出」
/// - `PinchDismissDisabler` 精准移除系统「捏合退出」，防止缩小时误关页面
/// - 缩略图无闪铺底 + 原图平滑淡入，不闪黑屏
@MainActor
struct FullscreenViewer: View {
    let item: Wallpaper
    let zoomNamespace: Namespace.ID?

    @Environment(\.dismiss) private var dismiss

    /// 走系统缩放转场时初值隐藏浮层，等画面长到位再淡入，关闭前先收掉避免跟着缩放变形。
    @State private var chromeVisible: Bool
    @State private var chromeTouched = false

    init(item: Wallpaper, zoomNamespace: Namespace.ID? = nil) {
        self.item = item
        self.zoomNamespace = zoomNamespace
        let usesZoomTransition: Bool
        if #available(iOS 18.0, *), zoomNamespace != nil {
            usesZoomTransition = true
        } else {
            usesZoomTransition = false
        }
        _chromeVisible = State(initialValue: !usesZoomTransition)
    }

    private var subtitleText: String {
        let parts = [item.resolutionLabel, item.fileSizeLabel].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        ZStack {
            // 黑底放在 GeometryReader 外层，确保首帧即满屏黑，不透底闪一下
            Color.black
                .ignoresSafeArea()

            GeometryReader { proxy in
                let width = max(proxy.size.width, 1)
                let height = max(proxy.size.height, 1)

                ZoomableSinglePhoto(
                    fullUrl: item.path,
                    previewUrl: item.previewUrl,
                    onTap: { toggleChrome() }
                )
                .frame(width: width, height: height)
            }

            if chromeVisible {
                FullscreenChromeLayer(
                    subtitle: subtitleText,
                    onClose: close
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .background {
            PinchDismissDisabler()
                .frame(width: 0, height: 0)
        }
        .statusBarHidden(!chromeVisible)
        .presentationBackground(Color.clear)
        .zoomDestination(id: item.id, in: zoomNamespace)
        .task {
            guard !chromeVisible else { return }
            try? await Task.sleep(nanoseconds: 420_000_000)
            guard !Task.isCancelled, !chromeTouched, !chromeVisible else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                chromeVisible = true
            }
        }
    }

    private func toggleChrome() {
        chromeTouched = true
        withAnimation(.easeInOut(duration: 0.2)) {
            chromeVisible.toggle()
        }
    }

    private func close() {
        chromeVisible = false
        dismiss()
    }
}

// MARK: - 浮层

private struct FullscreenChromeLayer: View {
    let subtitle: String
    let onClose: () -> Void

    var body: some View {
        VStack {
            HStack {
                Button(action: onClose) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.black.opacity(0.45), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                .padding(.leading, 8)

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            Spacer()

            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 24)
            }
        }
    }
}

// MARK: - UIKit 原生单图缩放容器

private struct ZoomableSinglePhoto: UIViewRepresentable {
    let fullUrl: String
    let previewUrl: String
    let onTap: () -> Void

    func makeUIView(context: Context) -> SinglePhotoZoomContainer {
        let view = SinglePhotoZoomContainer(fullUrl: fullUrl, previewUrl: previewUrl)
        view.onTap = onTap
        return view
    }

    func updateUIView(_ uiView: SinglePhotoZoomContainer, context: Context) {
        uiView.onTap = onTap
    }
}

@MainActor
private final class SinglePhotoZoomContainer: UIView, UIScrollViewDelegate {
    private let scrollView = ZoomScrollView()
    private let zoomView = UIView()
    private let placeholderView = UIImageView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let failureView = UILabel()

    private let fullUrl: String
    private let previewUrl: String
    var onTap: (() -> Void)?

    private var fullImage: UIImage?
    private var loadTask: Task<Void, Never>?
    private var laidOutSize: CGSize = .zero

    init(fullUrl: String, previewUrl: String) {
        self.fullUrl = fullUrl
        self.previewUrl = previewUrl
        super.init(frame: .zero)

        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true

        zoomView.backgroundColor = .clear
        placeholderView.contentMode = .scaleAspectFit
        placeholderView.backgroundColor = .clear
        placeholderView.isOpaque = false

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.alpha = 0

        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 6
        scrollView.bouncesZoom = true
        scrollView.bounces = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delaysContentTouches = false

        addSubview(scrollView)
        scrollView.addSubview(zoomView)
        zoomView.addSubview(placeholderView)
        zoomView.addSubview(imageView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        addSubview(spinner)

        failureView.text = "图片加载失败"
        failureView.textColor = UIColor.white.withAlphaComponent(0.7)
        failureView.font = .preferredFont(forTextStyle: .footnote)
        failureView.textAlignment = .center
        failureView.isHidden = true
        addSubview(failureView)

        // 双击以点击点为锚点缩放；单击等双击失败再切浮层
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        preloadAndLoad()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: 布局

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }
        let resized = laidOutSize != .zero && laidOutSize != bounds.size
        laidOutSize = bounds.size
        scrollView.frame = bounds
        if resized {
            scrollView.zoomScale = 1
            scrollView.contentInset = .zero
        }
        layoutContentIfPossible()
        centerContent()
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        failureView.frame = CGRect(x: 0, y: bounds.midY - 12, width: bounds.width, height: 24)
    }

    private func layoutContentIfPossible() {
        guard scrollView.zoomScale <= 1.001 else { return }
        let container = scrollView.bounds.size
        guard container.width > 1, container.height > 1 else { return }

        var fitted = container
        if let size = displayedImageSize, size.width > 1, size.height > 1 {
            let factor = min(container.width / size.width, container.height / size.height)
            fitted = CGSize(width: max(1, size.width * factor), height: max(1, size.height * factor))
        }
        zoomView.transform = .identity
        zoomView.frame = CGRect(origin: .zero, size: fitted)
        scrollView.contentSize = fitted
        placeholderView.frame = zoomView.bounds
        imageView.frame = zoomView.bounds
    }

    private func centerContent() {
        let scale = scrollView.zoomScale
        let scaled = CGSize(
            width: zoomView.bounds.width * scale,
            height: zoomView.bounds.height * scale
        )
        let slackX = max(0, (scrollView.bounds.width - scaled.width) / 2)
        let slackY = max(0, (scrollView.bounds.height - scaled.height) / 2)
        let inset = UIEdgeInsets(top: slackY, left: slackX, bottom: slackY, right: slackX)
        if scrollView.contentInset != inset {
            scrollView.contentInset = inset
        }
    }

    private var displayedImageSize: CGSize? {
        (imageView.image ?? placeholderView.image)?.size
    }

    // MARK: 手势

    @objc private func handleSingleTap() {
        onTap?()
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1, animated: true)
            return
        }
        let point = gesture.location(in: zoomView)
        let target: CGFloat = 2.5
        let width = max(1, scrollView.bounds.width / target)
        let height = max(1, scrollView.bounds.height / target)
        let rect = CGRect(
            x: point.x - width / 2,
            y: point.y - height / 2,
            width: width,
            height: height
        )
        scrollView.zoom(to: rect, animated: true)
    }

    // MARK: 缩放代理

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { zoomView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scrollView.zoomScale <= 1.001 {
            layoutContentIfPossible()
            centerContent()
        }
    }

    // MARK: 缩略图无闪铺底 + 原图淡入

    private func preloadAndLoad() {
        if let cachedFull = ImageCache.shared.cached(fullUrl) {
            fullImage = cachedFull
            imageView.image = cachedFull
            imageView.alpha = 1
            return
        }

        if let cachedPreview = ImageCache.shared.cached(previewUrl) {
            placeholderView.image = cachedPreview
        } else {
            spinner.startAnimating()
        }

        let targetUrl = fullUrl
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let loaded = await ImageCache.shared.load(targetUrl)
            guard !Task.isCancelled, let self else { return }
            self.spinner.stopAnimating()
            if let loaded {
                self.apply(full: loaded, animated: self.placeholderView.image != nil)
            } else if self.placeholderView.image == nil {
                self.failureView.isHidden = false
            }
        }
    }

    private func apply(full image: UIImage, animated: Bool) {
        fullImage = image
        imageView.image = image
        failureView.isHidden = true
        layoutContentIfPossible()
        centerContent()

        guard animated else {
            imageView.alpha = 1
            return
        }
        imageView.alpha = 0
        UIView.animate(withDuration: 0.18) { [weak self] in
            self?.imageView.alpha = 1
        } completion: { [weak self] _ in
            guard let self, self.fullImage != nil else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard let self, self.fullImage != nil else { return }
                self.placeholderView.image = nil
            }
        }
    }
}

// MARK: - 1x 放行手势的内层缩放滚动

/// 1x 下没有任何多余可滚动内容时，直接拒绝自己的 pan 手势，
/// 让系统缩放转场的「单指下滑退出」丝滑接管。
private final class ZoomScrollView: UIScrollView {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, zoomScale <= 1.001 {
            let reachable = CGSize(
                width: contentSize.width + contentInset.left + contentInset.right,
                height: contentSize.height + contentInset.top + contentInset.bottom
            )
            if reachable.width <= bounds.width + 0.5, reachable.height <= bounds.height + 0.5 {
                return false
            }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}
