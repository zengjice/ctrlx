#if os(iOS)
    import CtrlxCommon
    import CtrlxEncryption
    import Dependencies
    import SwiftUI

    /// View for entering a pairing code to connect with a host.
    struct PairingView: View {
        @Environment(IOSSettings.self) private var settings
        @Environment(\.e2eeService) private var e2eeService

        @State private var pairingCode = ""
        @State private var useReviewInvitation = false
        @State private var reviewInvitation = ""
        @State private var isLoading = false
        @State private var errorMessage: String?
        @State private var showsPrivacyPolicy = false
        @State private var pairedSuccessFeedback = 0
        @State private var pairingErrorFeedback = 0
        @FocusState private var isInputFocused: Bool

        /// Called when pairing is successful with the new PairedHost
        var onPaired: ((PairedHost) -> Void)?

        private static let sourceURL = AppBuildInfo.current.correspondingSourceURL

        private let codeLength = 6

        var body: some View {
            ScrollView {
                VStack(spacing: 12) {
                    compactHeaderSection

                    serverURLSection
                        .disabled(isLoading)

                    Toggle("Use Review Invitation", isOn: $useReviewInvitation)
                        .disabled(isLoading)

                    codeInputSection

                    if isLoading {
                        ProgressView("Pairing...")
                    }

                    if let error = errorMessage {
                        errorSection(error)
                    }

                    instructionsSection

                    downloadSection

                    Spacer()
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .sensoryFeedback(.success, trigger: pairedSuccessFeedback)
            .sensoryFeedback(.error, trigger: pairingErrorFeedback)
            .navigationTitle("Pair with Host")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Privacy") { showsPrivacyPolicy = true }
                        .accessibilityLabel("Privacy Policy")
                }
            }
            .sheet(isPresented: $showsPrivacyPolicy) {
                PrivacyPolicyView()
                    .preferredColorScheme(settings.appearanceMode.colorScheme)
            }
        }

        private var compactHeaderSection: some View {
            Text("Enter the 6-character pairing code shown on your Host, or paste a review invitation.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }

        // MARK: - Sections

        private var serverURLSection: some View {
            @Bindable var settings = settings
            let isValid = RelayServerURL.normalized(settings.externalServerURL) != nil

            return VStack(alignment: .leading, spacing: 8) {
                Text("Relay Server")
                    .font(.headline)

                TextField("wss://relay.example.com", text: $settings.externalServerURL)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textContentType(.URL)
                    .submitLabel(.done)
                    .onSubmit {
                        normalizeServerURLIfValid()
                    }

                if isValid {
                    Text("Use the same WSS address configured in the CtrlX host app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Label("Enter a valid ws:// or wss:// address.", symbol: .exclamationmarkTriangle)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(12)
            .ctrlxSurface(.card, cornerRadius: CtrlxCornerRadius.md)
        }

        private var codeInputSection: some View {
            VStack(spacing: 16) {
                if useReviewInvitation {
                    TextField("Review invitation", text: $reviewInvitation, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                        .keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .disabled(isLoading)
                        .accessibilityLabel("Review invitation token")
                    Button("Pair with Host") {
                        Task { await performPairing() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(ReviewInvitation.token(from: reviewInvitation) == nil || isLoading)
                } else {
                    // The digit cells + hidden text field share a tap target so
                    // tapping anywhere on the row focuses the field. The
                    // PasteButton sits outside this group so its taps aren't
                    // swallowed by the focus gesture.
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            ForEach(0..<codeLength, id: \.self) { index in
                                codeDigitView(at: index)
                            }
                        }

                        // Hidden text field for input
                        TextField("", text: $pairingCode)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .focused($isInputFocused)
                            .frame(width: 1, height: 1)
                            .opacity(0.01)
                            .onChange(of: pairingCode) { _, newValue in
                                if let token = ReviewInvitation.token(from: newValue) {
                                    reviewInvitation = token
                                    useReviewInvitation = true
                                    pairingCode = ""
                                    isInputFocused = false
                                    return
                                }
                                // Filter to letters only and limit length
                                let filtered = newValue
                                    .uppercased()
                                    .filter { $0.isLetter }
                                    .prefix(codeLength)
                                pairingCode = String(filtered)

                                // Clear error when typing
                                if errorMessage != nil {
                                    errorMessage = nil
                                }

                                // Auto-pair when code is complete
                                if pairingCode.count == codeLength, !isLoading {
                                    Task {
                                        await performPairing()
                                    }
                                }
                            }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isInputFocused = true
                    }
                }

                PasteButton(payloadType: String.self) { strings in
                    Task { @MainActor in
                        applyPastedString(strings.first)
                    }
                }
                .buttonBorderShape(.capsule)
                .labelStyle(.titleAndIcon)
                .disabled(isLoading)
            }
            .task {
                await Task.yield()
                isInputFocused = !useReviewInvitation
            }
        }

        private func codeDigitView(at index: Int) -> some View {
            let character = pairingCode.count > index
                ? String(pairingCode[pairingCode.index(pairingCode.startIndex, offsetBy: index)])
                : ""

            return Text(character)
                .font(.system(size: 28, weight: .bold, design: .monospaced))
                .frame(width: 40, height: 50)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.gray.opacity(0.15))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(
                            pairingCode.count == index ? Color.blue : Color.clear,
                            lineWidth: 2
                        )
                )
        }

        private func errorSection(_ error: String) -> some View {
            HStack {
                Symbols.exclamationmarkTriangle.image
                    .foregroundStyle(.red)
                Text(error)
                    .foregroundStyle(.red)
            }
            .font(.subheadline)
        }

        private var instructionsSection: some View {
            VStack(spacing: 12) {
                Text("How to pair")
                    .font(.headline)

                VStack(alignment: .leading, spacing: 8) {
                    instructionRow(number: 1, text: "Open CtrlX on your Mac")
                    instructionRow(number: 2, text: "Go to Settings > Remote Access")
                    instructionRow(number: 3, text: "Click \"Generate Pairing Code\"")
                    instructionRow(number: 4, text: "Enter the code above")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .padding(12)
            .ctrlxSurface(.card, cornerRadius: CtrlxCornerRadius.md)
        }

        private var downloadSection: some View {
            VStack(spacing: 12) {
                Text("Need the Mac app?")
                    .font(.headline)

                VStack(alignment: .leading, spacing: 8) {
                    instructionRow(number: 1, text: "Send yourself the download link below")
                    instructionRow(number: 2, text: "Open the DMG and drag to Applications")
                    instructionRow(number: 3, text: "Build or install CtrlX and complete setup")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)

                ShareLink(item: Self.sourceURL) {
                    Label("Open Source Repository", symbol: .squareAndArrowUp)
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
            .ctrlxSurface(.card, cornerRadius: CtrlxCornerRadius.md)
        }

        private func instructionRow(number: Int, text: String) -> some View {
            HStack(alignment: .top, spacing: 12) {
                Text("\(number)")
                    .font(.caption)
                    .fontWeight(.bold)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.blue.opacity(0.2)))

                Text(text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        // MARK: - Clipboard Detection

        /// Validates a pasted string against `PairingCodeValidator`. If it
        /// looks like a pairing code, drops it into the input — the existing
        /// `onChange` handler filters and auto-submits.
        private func applyPastedString(_ raw: String?) {
            if !isLoading, let token = ReviewInvitation.token(from: raw) {
                reviewInvitation = token
                useReviewInvitation = true
                isInputFocused = false
                errorMessage = nil
                return
            }
            guard
                !isLoading,
                let normalized = PairingCodeValidator.pairingCode(from: raw)
            else { return }

            // Drop focus so the keyboard doesn't pop up over the in-flight
            // pairing progress.
            isInputFocused = false
            useReviewInvitation = false
            pairingCode = normalized
        }

        // MARK: - Actions

        private func normalizeServerURLIfValid() {
            guard let normalized = RelayServerURL.normalized(settings.externalServerURL) else { return }
            settings.externalServerURL = normalized
        }

        private func performPairing() async {
            guard
                !isLoading, let code = useReviewInvitation
                ? ReviewInvitation.token(from: reviewInvitation)
                : PairingCodeValidator.pairingCode(from: pairingCode)
            else { return }

            guard let serverURL = RelayServerURL.normalized(settings.externalServerURL) else {
                errorMessage = "Enter a valid ws:// or wss:// relay server address"
                pairingErrorFeedback &+= 1
                pairingCode = ""
                return
            }

            isLoading = true
            errorMessage = nil
            settings.externalServerURL = serverURL

            do {
                let response = try await completePairing(code: code, serverURL: serverURL)

                switch response {
                case let .paired(info):
                    // Create the PairedHost struct
                    let pairedHost = PairedHost(
                        id: info.pairId,
                        hostName: info.partnerDeviceName,
                        username: info.partnerUsername,
                        partnerPublicKey: info.partnerPublicKey,
                        partnerPublicKeyId: info.partnerPublicKeyId,
                        pairedAt: Date()
                    )

                    pairedSuccessFeedback &+= 1
                    onPaired?(pairedHost)
                case .registered:
                    // Unexpected - completion should return paired status
                    errorMessage = "Unexpected response from server"
                    pairingErrorFeedback &+= 1
                    pairingCode = ""
                case let .error(errorInfo):
                    errorMessage = errorInfo.message
                    pairingErrorFeedback &+= 1
                    pairingCode = ""
                }
            } catch {
                errorMessage = "Network error: \(error.localizedDescription)"
                pairingErrorFeedback &+= 1
                pairingCode = ""
            }

            isLoading = false
        }

        private func completePairing(code: String, serverURL: String) async throws -> PairingResponse {
            let serverURL = serverURL.httpURL
            if ReviewInvitation.token(from: code) != nil {
                try RelayCredentials.requireSecureTransport(serverURL)
            }

            guard let url = URL(string: "\(serverURL)/api/pairing/complete") else {
                throw PairingError.invalidURL
            }

            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            guard let e2eeService else {
                throw PairingError.encryptionNotAvailable
            }

            let completion = PairingCompletion(
                pairingCode: code,
                deviceId: settings.deviceId,
                deviceName: settings.deviceName,
                publicKey: e2eeService.publicKey.base64EncodedString(),
                publicKeyId: e2eeService.keyId
            )

            let encoder = JSONEncoder()
            request.httpBody = try encoder.encode(completion)

            let (data, response) = try await URLSession.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw PairingError.invalidResponse
            }

            guard httpResponse.statusCode == 200 else {
                throw PairingError.serverError(statusCode: httpResponse.statusCode)
            }

            let decoder = JSONDecoder()
            let result = try decoder.decode(PairingResponse.self, from: data)
            if case let .paired(info) = result, let token = info.relayCredential {
                @Dependency(RelayCredentials.self) var credentials
                try await credentials.save(token, serverURL, info.pairId, "viewer")
            }
            return result
        }
    }

    // MARK: - Errors

    enum PairingError: LocalizedError {
        case invalidURL
        case invalidResponse
        case serverError(statusCode: Int)
        case encryptionNotAvailable

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                "Invalid server URL"
            case .invalidResponse:
                "Invalid server response"
            case let .serverError(statusCode):
                "Server error (status \(statusCode))"
            case .encryptionNotAvailable:
                "Encryption service not available"
            }
        }
    }

    #Preview {
        NavigationStack {
            PairingView()
        }
        .environment(IOSSettings())
    }
#endif
