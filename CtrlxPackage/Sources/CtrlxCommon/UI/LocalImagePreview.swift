#if os(iOS)
    import SwiftUI
    import UIKit

    /// Local viewing only; this surface never sends input to a Host.
    package struct LocalImagePreview: UIViewRepresentable {
        let image: UIImage
        let identity: String
        var onZoomChange: ((Bool) -> Void)?

        package init(image: CGImage, identity: String = "file", onZoomChange: ((Bool) -> Void)? = nil) {
            self.image = UIImage(cgImage: image)
            self.identity = identity
            self.onZoomChange = onZoomChange
        }

        package init(photo: UIImage, identity: String = "file", onZoomChange: ((Bool) -> Void)? = nil) {
            self.image = photo
            self.identity = identity
            self.onZoomChange = onZoomChange
        }

        package func makeUIView(context: Context) -> LocalImageScrollView {
            let view = LocalImageScrollView()
            view.onZoomChange = onZoomChange
            return view
        }

        package func updateUIView(_ view: LocalImageScrollView, context: Context) {
            view.onZoomChange = onZoomChange
            view.update(photo: image, identity: identity)
        }
    }

    final package class LocalImageScrollView: UIScrollView, UIScrollViewDelegate {
        package let picture = UIImageView()
        var onZoomChange: ((Bool) -> Void)?
        private var identity = ""
        private var aspectRatio: CGFloat = 0
        private var layoutAspectRatio: CGFloat = 0
        private var layoutSize = CGSize.zero
        private lazy var doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        var zoomEnabled = true {
            didSet {
                guard zoomEnabled != oldValue else { return }
                resetZoom()
                isUserInteractionEnabled = zoomEnabled
                isAccessibilityElement = zoomEnabled
                pinchGestureRecognizer?.isEnabled = zoomEnabled
                panGestureRecognizer.isEnabled = zoomEnabled
                doubleTap.isEnabled = zoomEnabled
            }
        }

        package override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            minimumZoomScale = 1
            maximumZoomScale = 4
            contentInsetAdjustmentBehavior = .never
            showsHorizontalScrollIndicator = false
            showsVerticalScrollIndicator = false
            bounces = false
            picture.contentMode = .scaleAspectFit
            addSubview(picture)
            doubleTap.numberOfTapsRequired = 2
            addGestureRecognizer(doubleTap)
            isAccessibilityElement = true
            accessibilityLabel = "Image preview"
            accessibilityHint = "Pinch to zoom. Drag to move the enlarged preview. Double-tap to zoom or fit."
            accessibilityTraits = [.image, .adjustable]
            accessibilityIdentifier = "local-image-preview"
        }

        package required init?(coder: NSCoder) {
            nil
        }

        func update(image: CGImage?, identity: String) {
            update(photo: image.map { UIImage(cgImage: $0) }, identity: identity)
        }

        package func update(photo: UIImage?, identity: String) {
            let ratio = photo.map { $0.size.width / $0.size.height } ?? 0
            // Tolerate thumbnail rounding against the actual layout, never the previous frame.
            // Controlled input must track every ratio change to preserve its coordinate mapping.
            let tolerance = zoomEnabled ? max(ratio, layoutAspectRatio) * 0.01 : 0
            let changed = self.identity != identity || abs(ratio - layoutAspectRatio) > tolerance
            self.identity = identity
            aspectRatio = ratio
            picture.image = photo
            // New frames (including higher-resolution ones) keep the viewing position.
            if changed {
                resetZoom()
            }
        }

        package override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != layoutSize {
                layoutSize = bounds.size
                resetZoom()
            }
        }

        package func resetZoom() {
            setZoomScale(1, animated: false)
            layoutAspectRatio = aspectRatio
            let width = aspectRatio > 0 ? min(bounds.width, bounds.height * aspectRatio) : bounds.width
            let size = CGSize(width: width, height: aspectRatio > 0 ? width / aspectRatio : bounds.height)
            picture.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            centerPicture()
            setContentOffset(CGPoint(x: -contentInset.left, y: -contentInset.top), animated: false)
            onZoomChange?(false)
        }

        private func centerPicture() {
            contentInset = UIEdgeInsets(
                top: max(0, (bounds.height - picture.frame.height) / 2), left: max(0, (bounds.width - picture.frame.width) / 2),
                bottom: 0, right: 0
            )
            accessibilityValue = "\(Int(zoomScale * 100))%"
        }

        package func viewForZooming(in _: UIScrollView) -> UIView? {
            zoomEnabled ? picture : nil
        }

        package func scrollViewDidZoom(_: UIScrollView) {
            centerPicture()
            onZoomChange?(zoomScale > 1.01)
        }

        @objc
        private func toggleZoom(_ gesture: UITapGestureRecognizer) {
            guard zoomEnabled else { return }
            if zoomScale > 1.01 {
                resetZoom()
            } else {
                let point = gesture.location(in: picture)
                let size = CGSize(width: bounds.width / 3, height: bounds.height / 3)
                zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }

        package override func accessibilityIncrement() {
            guard zoomEnabled else { return }
            setZoomScale(min(maximumZoomScale, zoomScale + 1), animated: true)
        }

        package override func accessibilityDecrement() {
            guard zoomEnabled else { return }
            setZoomScale(max(minimumZoomScale, zoomScale - 1), animated: true)
        }
    }
#endif
