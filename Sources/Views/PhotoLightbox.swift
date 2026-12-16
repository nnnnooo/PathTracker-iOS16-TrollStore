import SwiftUI
import UIKit
import Photos

// MARK: - Zero-Flash Fullscreen Photo Lightbox (Native UIScrollView Zoom + Zero-Conflict Horizontal Paging + Swipe-Down Dismiss)

struct PhotoPreviewItem: Identifiable, Hashable {
    let id: String
    let assetID: String?
    let thumbnail: UIImage
    let caption: String?

    static func == (lhs: PhotoPreviewItem, rhs: PhotoPreviewItem) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

@MainActor
enum PhotoLightboxPresenter {
    private static var currentWindow: UIWindow?
    private static weak var previousKeyWindow: UIWindow?
    private static var isDismissing = false

    static var isDismissingNow: Bool { isDismissing }

    static func present(items: [PhotoPreviewItem], startIndex: Int = 0) {
        guard !items.isEmpty else { return }
        guard currentWindow == nil, !isDismissing else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }

        Haptics.light()

        let safeIndex = min(max(0, startIndex), items.count - 1)
        let dismissAction: () -> Void = {
            dismiss()
        }
        let wrapped = PhotoLightboxView(
            items: items,
            initialIndex: safeIndex,
            onDismiss: dismissAction
        )
        let hosting = UIHostingController(rootView: wrapped)
        hosting.view.backgroundColor = .clear
        hosting.view.alpha = 0

        let activeMainWindow = scene.windows.first { $0.isKeyWindow && !$0.isHidden }
            ?? scene.windows.first { !$0.isHidden && $0.windowLevel == .normal }
        previousKeyWindow = activeMainWindow
        let overlayWindow = UIWindow(windowScene: scene)
        overlayWindow.windowLevel = .normal + 1
        overlayWindow.backgroundColor = .clear
        overlayWindow.rootViewController = hosting
        overlayWindow.makeKeyAndVisible()
        currentWindow = overlayWindow

        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) {
            hosting.view.alpha = 1
        }
    }

    private static func dismiss() {
        guard let window = currentWindow, !isDismissing else { return }
        isDismissing = true
        window.isUserInteractionEnabled = false

        var finalized = false
        let finalizeDismiss: () -> Void = {
            guard !finalized else { return }
            finalized = true
            let scene = window.windowScene
                ?? UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first { $0.activationState == .foregroundActive }
                ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

            // 暂存旧 UIHostingController 并延迟到下一轮 RunLoop 再释放，
            // 避免 iOS 16 在 UIView.animate / autoreleasePoolPop 同步销毁 ViewGraph 时触发 AGGraphInvalidate 闪退
            let detachedRoot = window.rootViewController
            window.alpha = 0
            window.isHidden = true
            window.rootViewController = nil
            window.windowScene = nil
            if currentWindow === window {
                currentWindow = nil
            }
            isDismissing = false

            if let detachedRoot {
                DispatchQueue.main.async {
                    _ = detachedRoot
                }
            }

            // 优先恢复原 KeyWindow；若其已失效或隐藏，自动兜底查找主场景中的正常层级应用窗口重新激活
            let targetWindow: UIWindow? = {
                if let prev = previousKeyWindow, prev !== window, !prev.isHidden, prev.windowScene != nil {
                    return prev
                }
                return scene?.windows.first { $0 !== window && !$0.isHidden && $0.windowLevel == .normal }
                    ?? scene?.windows.first { $0 !== window && !$0.isHidden }
            }()
            previousKeyWindow = nil
            targetWindow?.makeKeyAndVisible()
        }

        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
            window.rootViewController?.view.alpha = 0
        } completion: { _ in
            finalizeDismiss()
        }

        // 超时兜底：即便动画被系统打断或未触发 completion，也强制拆除覆盖窗口并恢复主窗口焦点
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            finalizeDismiss()
        }
    }
}

private struct PhotoLightboxView: View {
    let items: [PhotoPreviewItem]
    let onDismiss: () -> Void

    @State private var currentIndex: Int
    @State private var dragOffset: CGFloat = 0
    /// 当前这张照片的拍摄时间文字（按相册标记现查）
    @State private var takenAtText: String?
    @State private var takenAtTask: Task<Void, Never>?

    init(items: [PhotoPreviewItem], initialIndex: Int, onDismiss: @escaping () -> Void) {
        self.items = items
        self.onDismiss = onDismiss
        _currentIndex = State(initialValue: initialIndex)
    }

    private var backdropOpacity: Double {
        let progress = min(1.0, abs(dragOffset) / 260.0)
        return max(0.0, 1.0 - progress * 0.85)
    }

    var body: some View {
        ZStack {
            Color.black
                .opacity(backdropOpacity)
                .ignoresSafeArea()

            TabView(selection: $currentIndex) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    ZoomablePhotoPage(
                        item: item,
                        dragOffset: $dragOffset,
                        onDismiss: onDismiss
                    )
                    .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .offset(y: dragOffset)
            .ignoresSafeArea()

            VStack {
                HStack {
                    if items.count > 1 {
                        Text("\(currentIndex + 1) / \(items.count)")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.55), in: Capsule())
                    }
                    Spacer()
                    HStack(spacing: 10) {
                        Button {
                            Haptics.selection()
                            AppOrientationLock.toggleOrientation()
                        } label: {
                            Image(systemName: "rotate.right")
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.black.opacity(0.55), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("切换横竖屏")

                        Button {
                            Haptics.selection()
                            onDismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.subheadline.weight(.bold))
                                .foregroundColor(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.black.opacity(0.55), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)

                Spacer()

                VStack(spacing: 8) {
                    if let caption = items[safe: currentIndex]?.caption, !caption.isEmpty {
                        Text(caption)
                            .font(.footnote.weight(.medium))
                            .foregroundColor(.white.opacity(0.92))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.black.opacity(0.55), in: Capsule())
                    }
                    if let takenAtText {
                        Text("拍摄时间 \(takenAtText)")
                            .font(.footnote.monospacedDigit())
                            .foregroundColor(.white.opacity(0.92))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.black.opacity(0.55), in: Capsule())
                    }
                }
                .padding(.bottom, 22)
            }
            .opacity(backdropOpacity)
        }
        .onAppear { loadTakenAt(for: currentIndex) }
        .onChange(of: currentIndex) { newValue in loadTakenAt(for: newValue) }
        .statusBarHidden(false)
        .allowLandscapeOrientation()
    }

    /// 当前这张照片的拍摄时间：按相册标记现查，查不到就不显示
    private func loadTakenAt(for index: Int) {
        takenAtTask?.cancel()
        guard let assetID = items[safe: index]?.assetID, !assetID.isEmpty else {
            takenAtText = nil
            return
        }
        takenAtTask = Task { @MainActor in
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
            guard !Task.isCancelled else { return }
            guard let date = assets.firstObject?.creationDate else {
                // 查不到就清空：否则上一张的拍摄时间会留在界面上，被当成这一张的
                takenAtText = nil
                return
            }
            takenAtText = Formatters.string(date, format: "M月d日 HH:mm")
        }
    }
}

private struct ZoomablePhotoPage: View {
    let item: PhotoPreviewItem
    @Binding var dragOffset: CGFloat
    let onDismiss: () -> Void

    @State private var displayImage: UIImage

    init(item: PhotoPreviewItem, dragOffset: Binding<CGFloat>, onDismiss: @escaping () -> Void) {
        self.item = item
        self._dragOffset = dragOffset
        self.onDismiss = onDismiss
        _displayImage = State(initialValue: item.thumbnail)
    }

    var body: some View {
        NativeZoomableImageView(
            image: displayImage,
            onVerticalDragChanged: { dy in dragOffset = dy },
            onVerticalDragEnded: { dy, vy in
                if abs(dy) > 100 || abs(vy) > 650 {
                    onDismiss()
                } else {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        dragOffset = 0
                    }
                }
            },
            onSingleTap: onDismiss
        )
        .ignoresSafeArea()
        .task(id: item.assetID) {
            guard let assetID = item.assetID else { return }
            if let hd = await Self.loadFullResolution(assetID: assetID), !Task.isCancelled {
                displayImage = hd
            }
        }
        .onDisappear {
            // 严禁在灯箱关闭同步销毁 UIHostingController 期间直接改写 @State（iOS 16 会触发 AGGraphInvalidate 闪退）；
            // 仅在翻页离开视野且未在退场时异步降级回缩略图以释放全尺寸位图内存
            let thumb = item.thumbnail
            DispatchQueue.main.async {
                guard !PhotoLightboxPresenter.isDismissingNow else { return }
                displayImage = thumb
            }
        }
    }

    private final class OnceResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<UIImage?, Never>?
        private var resumed = false
        private var cancelled = false
        private var requestID: PHImageRequestID = PHInvalidImageRequestID

        func install(_ cont: CheckedContinuation<UIImage?, Never>) {
            let immediateNil: Bool
            lock.lock()
            if cancelled && !resumed {
                resumed = true
                immediateNil = true
            } else {
                continuation = cont
                immediateNil = false
            }
            lock.unlock()
            if immediateNil {
                cont.resume(returning: nil)
            }
        }

        func finish(with image: UIImage?) {
            let cont: CheckedContinuation<UIImage?, Never>?
            lock.lock()
            if resumed {
                cont = nil
            } else {
                resumed = true
                cont = continuation
                continuation = nil
            }
            lock.unlock()
            cont?.resume(returning: image)
        }

        func setRequestID(_ id: PHImageRequestID) {
            let shouldCancel: Bool
            lock.lock()
            requestID = id
            shouldCancel = cancelled && id != PHInvalidImageRequestID
            lock.unlock()
            if shouldCancel {
                PHImageManager.default().cancelImageRequest(id)
            }
        }

        func cancelRequest() {
            let id: PHImageRequestID
            let cont: CheckedContinuation<UIImage?, Never>?
            lock.lock()
            cancelled = true
            id = requestID
            if resumed {
                cont = nil
            } else {
                resumed = true
                cont = continuation
                continuation = nil
            }
            lock.unlock()
            if id != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(id)
            }
            cont?.resume(returning: nil)
        }
    }

    private static func loadFullResolution(assetID: String) async -> UIImage? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
        guard let asset = fetched.firstObject else { return nil }
        let box = OnceResumeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                box.install(cont)
                let req = PHImageRequestOptions()
                req.deliveryMode = .highQualityFormat
                req.resizeMode = .fast
                req.isNetworkAccessAllowed = true
                let maxSide = min(2400, max(UIScreen.main.bounds.width, UIScreen.main.bounds.height) * UIScreen.main.scale)
                let target = CGSize(width: maxSide, height: maxSide)
                let id = PHImageManager.default().requestImage(for: asset, targetSize: target, contentMode: .aspectFit, options: req) { img, info in
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let hasError = info?[PHImageErrorKey] != nil
                    if !isDegraded || isCancelled || hasError {
                        box.finish(with: isCancelled ? nil : img)
                    }
                }
                box.setRequestID(id)
            }
        } onCancel: {
            box.cancelRequest()
        }
    }
}

/// Native UIScrollView zoomable image container that NEVER blocks horizontal paging in TabView(.page).
/// Vertical swipe-to-dismiss only activates when zoomScale == 1 AND vertical velocity clearly dominates horizontal velocity.
private struct NativeZoomableImageView: UIViewRepresentable {
    let image: UIImage
    let onVerticalDragChanged: (CGFloat) -> Void
    let onVerticalDragEnded: (CGFloat, CGFloat) -> Void
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private final class AutoRelayoutScrollView: UIScrollView {
        weak var contentImageView: UIImageView?
        override func layoutSubviews() {
            super.layoutSubviews()
            guard zoomScale <= 1.01, let iv = contentImageView, bounds.width > 0, bounds.height > 0 else { return }
            if iv.frame.size != bounds.size || iv.frame.origin != .zero {
                iv.frame = bounds
                contentSize = bounds.size
            }
        }
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = AutoRelayoutScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1.0
        scroll.maximumZoomScale = 4.5
        scroll.bouncesZoom = true
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.backgroundColor = .clear
        scroll.contentInsetAdjustmentBehavior = .never

        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.isUserInteractionEnabled = true
        iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        iv.frame = scroll.bounds
        scroll.addSubview(iv)
        scroll.contentImageView = iv
        context.coordinator.imageView = iv
        context.coordinator.scrollView = scroll

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)

        let dismissPan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDismissPan(_:)))
        dismissPan.delegate = context.coordinator
        scroll.addGestureRecognizer(dismissPan)

        context.coordinator.customGestures = [doubleTap, singleTap, dismissPan]

        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
        }
        if scroll.zoomScale <= 1.01, let iv = context.coordinator.imageView, iv.frame.size != scroll.bounds.size {
            iv.frame = scroll.bounds
            scroll.contentSize = scroll.bounds.size
        }
    }

    static func dismantleUIView(_ scroll: UIScrollView, coordinator: Coordinator) {
        scroll.delegate = nil
        // 严禁修改或移除 UIScrollView 内置的 panGestureRecognizer / pinchGestureRecognizer（清空其 delegate 会立刻抛出 NSInvalidArgumentException 闪退）
        for gesture in coordinator.customGestures {
            gesture.delegate = nil
            scroll.removeGestureRecognizer(gesture)
        }
        coordinator.customGestures.removeAll()
        coordinator.imageView?.image = nil
        coordinator.imageView = nil
        coordinator.scrollView = nil
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: NativeZoomableImageView
        weak var scrollView: UIScrollView?
        weak var imageView: UIImageView?
        var customGestures: [UIGestureRecognizer] = []

        init(_ parent: NativeZoomableImageView) {
            self.parent = parent
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let iv = imageView else { return }
            let offsetX = max((scrollView.bounds.width - scrollView.contentSize.width) * 0.5, 0)
            let offsetY = max((scrollView.bounds.height - scrollView.contentSize.height) * 0.5, 0)
            iv.center = CGPoint(
                x: scrollView.contentSize.width * 0.5 + offsetX,
                y: scrollView.contentSize.height * 0.5 + offsetY
            )
        }

        @objc func handleSingleTap() {
            guard let scroll = scrollView, scroll.zoomScale <= 1.05 else { return }
            parent.onSingleTap()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scroll = scrollView else { return }
            if scroll.zoomScale > 1.05 {
                scroll.setZoomScale(1.0, animated: true)
            } else {
                let pt = gesture.location(in: imageView)
                let zoomScale: CGFloat = 2.5
                let w = scroll.bounds.width / zoomScale
                let h = scroll.bounds.height / zoomScale
                let rect = CGRect(x: pt.x - w / 2, y: pt.y - h / 2, width: w, height: h)
                scroll.zoom(to: rect, animated: true)
            }
        }

        /// Only begin vertical dismiss pan when NOT zoomed in and vertical movement clearly dominates horizontal swipe.
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let scroll = scrollView,
                  scroll.zoomScale <= 1.01 else {
                return false
            }
            let v = pan.velocity(in: scroll)
            return abs(v.y) > abs(v.x) * 1.35
        }

        @objc func handleDismissPan(_ pan: UIPanGestureRecognizer) {
            guard let scroll = scrollView else { return }
            let t = pan.translation(in: scroll)
            let v = pan.velocity(in: scroll)
            switch pan.state {
            case .changed:
                parent.onVerticalDragChanged(t.y)
            case .ended, .cancelled, .failed:
                parent.onVerticalDragEnded(t.y, v.y)
            default:
                break
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
