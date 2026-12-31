// MARK: - SwiftUI Environment Support for E2EEService

#if canImport(SwiftUI)
    import CtrlxEncryption
    import SwiftUI

    #if canImport(Security)
        /// Environment key for E2EEService
        private struct E2EEServiceKey: EnvironmentKey {
            static let defaultValue: E2EEService? = nil
        }

        public extension EnvironmentValues {
            /// The E2EE service for encryption operations
            var e2eeService: E2EEService? {
                get { self[E2EEServiceKey.self] }
                set { self[E2EEServiceKey.self] = newValue }
            }
        }

        public extension View {
            /// Sets the E2EE service for this view hierarchy
            func e2eeService(_ service: E2EEService) -> some View {
                environment(\.e2eeService, service)
            }
        }
    #endif
#endif
