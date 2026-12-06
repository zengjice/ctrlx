#if os(iOS)
    import SwiftUI
    import UIKit

    struct RoomNotesSheetDismissal: UIViewControllerRepresentable {
        let saveBeforeDismiss: Bool
        let onDismiss: () -> Void

        func makeUIViewController(context: Context) -> Controller {
            let controller = Controller()
            updateUIViewController(controller, context: context)
            return controller
        }

        func updateUIViewController(_ controller: Controller, context: Context) {
            controller.saveBeforeDismiss = saveBeforeDismiss
            controller.onDismiss = onDismiss
            controller.updateDelegate()
        }

        static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
            controller.restoreDelegate()
        }

        final class Controller: UIViewController, UIAdaptivePresentationControllerDelegate {
            var saveBeforeDismiss = false
            var onDismiss: (() -> Void)?
            private weak var sheet: UIPresentationController?
            private weak var previousDelegate: (any UIAdaptivePresentationControllerDelegate)?

            override func loadView() {
                view = UIView()
                view.isUserInteractionEnabled = false
            }

            override func didMove(toParent parent: UIViewController?) {
                super.didMove(toParent: parent)
                updateDelegate()
            }

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                updateDelegate()
            }

            func updateDelegate() {
                guard saveBeforeDismiss else { restoreDelegate()
                    return
                }
                var host: UIViewController = self
                while let parent = host.parent {
                    host = parent
                }
                guard host.presentingViewController != nil, let presentation = host.presentationController else { return }
                guard presentation.delegate !== self else { return }
                restoreDelegate()
                sheet = presentation
                previousDelegate = presentation.delegate
                presentation.delegate = self
            }

            func restoreDelegate() {
                if let sheet, sheet.delegate === self {
                    sheet.delegate = previousDelegate
                }
                sheet = nil
                previousDelegate = nil
            }

            func presentationControllerShouldDismiss(_: UIPresentationController) -> Bool {
                // Keep the draft mounted until the asynchronous Host save succeeds.
                false
            }

            func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
                presentationController.presentedViewController.view.endEditing(true)
                onDismiss?()
            }
        }
    }
#endif
