#if os(iOS)
    import SwiftUI
    import UIKit

    /// Minimal UIKit bridge for taking one photo. The system owns permission
    /// presentation and capture UI; CtrlX only receives the confirmed image.
    public struct CameraImagePicker: UIViewControllerRepresentable {
        let onCapture: (Data) -> Void
        let onCancel: () -> Void

        public init(
            onCapture: @escaping (Data) -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.onCapture = onCapture
            self.onCancel = onCancel
        }

        public func makeCoordinator() -> Coordinator {
            Coordinator(onCapture: onCapture, onCancel: onCancel)
        }

        public func makeUIViewController(context: Context) -> UIImagePickerController {
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.delegate = context.coordinator
            return picker
        }

        public func updateUIViewController(_: UIImagePickerController, context _: Context) { }

        public final class Coordinator: NSObject, UIImagePickerControllerDelegate,
            UINavigationControllerDelegate
        {
            private let onCapture: (Data) -> Void
            private let onCancel: () -> Void

            init(onCapture: @escaping (Data) -> Void, onCancel: @escaping () -> Void) {
                self.onCapture = onCapture
                self.onCancel = onCancel
            }

            public func imagePickerController(
                _: UIImagePickerController,
                didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
            ) {
                guard
                    let image = info[.originalImage] as? UIImage,
                    let data = image.jpegData(compressionQuality: 0.95)
                else {
                    onCancel()
                    return
                }
                onCapture(data)
            }

            public func imagePickerControllerDidCancel(_: UIImagePickerController) {
                onCancel()
            }
        }
    }
#endif
