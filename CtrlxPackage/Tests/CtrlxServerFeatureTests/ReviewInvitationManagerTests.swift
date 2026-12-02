#if os(macOS)
    import ConcurrencyExtras
    import CtrlxCommon
    import CtrlxEncryption
    import CtrlxNetworking
    import Dependencies
    import Foundation
    import Testing
    @testable import CtrlxServerFeature

    @Suite("Review invitation Host recovery")
    @MainActor
    struct ReviewInvitationManagerTests {
        private func makeManager(
            preferences: PreferencesService = .inMemory(),
            keyPair: StoredKeyPair = .generateNew(),
            client: PairingAPIClient
        ) -> (PairingManager, AppSettings) {
            withDependencies {
                $0[PreferencesService.self] = preferences
                $0[SecretsService.self] = .inMemory()
                $0[DeviceNameClient.self] = DeviceNameClient(current: { "Review Host" })
                $0[PairingAPIClient.self] = client
            } operation: {
                let settings = AppSettings()
                settings.externalServerURL = "wss://review.invalid"
                let manager = PairingManager(settings: settings, e2eeService: E2EEService(keyPair: keyPair))
                return (manager, settings)
            }
        }

        private func client(
            register: @escaping @Sendable (String, PairingRegistration) async throws -> PairingResponse = { _, _ in
                .registered(RegistrationInfo(pairId: "invitation", relayCredential: "host-credential", expiresAt: .now.addingTimeInterval(3_600)))
            },
            status: @escaping @Sendable (String, String) async throws -> PairingStatus = { _, _ in
                PairingStatus(valid: true, hostConnected: false, viewerConnected: false, pairingCompleted: false)
            },
            revoke: @escaping @Sendable (String, String) async throws -> Void = { _, _ in }
        ) -> PairingAPIClient {
            PairingAPIClient(
                register: { _, _ in .error("Unexpected ordinary pairing") },
                registerReviewInvitation: register, revokeReviewInvitation: revoke,
                status: status, delete: { _, _ in }
            )
        }

        @Test("Only metadata survives a restart and redemption registers the Viewer once")
        func restore() async throws {
            let preferences = PreferencesService.inMemory()
            let keyPair = StoredKeyPair.generateNew()
            let input = LockIsolated<String?>(nil)
            let initialClient = client(register: { _, registration in
                input.setValue(registration.pairingCode)
                return .registered(RegistrationInfo(pairId: "invitation", relayCredential: "host-credential", expiresAt: .now.addingTimeInterval(3_600)))
            })
            let (first, firstSettings) = makeManager(preferences: preferences, keyPair: keyPair, client: initialClient)
            await first.createReviewInvitation()
            first.stopReviewInvitationPolling()
            let token = try #require(first.reviewInvitationToken)
            #expect(ReviewInvitation.token(from: token) == token)
            #expect(token == input.value)
            #expect(first.state == .idle)
            let persisted = try #require(preferences.data("pendingReviewPairingInvitation"))
            #expect(!String(decoding: persisted, as: UTF8.self).contains(token))

            let (restored, settings) = makeManager(preferences: preferences, keyPair: keyPair, client: client(status: { _, _ in
                PairingStatus(valid: true, hostConnected: false, viewerConnected: false, viewerDeviceName: "Reviewer", pairingCompleted: true)
            }))
            #expect(restored.reviewInvitationToken == nil)
            let callbacks = LockIsolated(0)
            restored.onViewerPaired = { _ in callbacks.withValue { $0 += 1 } }
            #expect(await restored.refreshReviewInvitation())
            #expect(settings.pairedViewers.first?.id == "invitation")
            #expect(restored.pendingReviewInvitation == nil)
            #expect(preferences.data("pendingReviewPairingInvitation") == nil)
            #expect(await restored.refreshReviewInvitation())
            #expect(callbacks.value == 1)
            withExtendedLifetime(firstSettings) { }
        }

        @Test("A Relay without confirmed expiry cannot create a long-lived invitation")
        func unsupportedRelay() async {
            let (manager, settings) = makeManager(client: client(register: { _, _ in .registered(pairId: "old-relay") }))
            await manager.createReviewInvitation()
            #expect(manager.pendingReviewInvitation == nil)
            #expect(manager.reviewInvitationToken == nil)
            #expect(manager.reviewInvitationError?.contains("Update the Relay") == true)
            withExtendedLifetime(settings) { }
        }

        @Test("A switched Relay cannot adopt the invitation's pairing")
        func relayScope() async {
            let statusCalls = LockIsolated(0)
            let (manager, settings) = makeManager(client: client(status: { _, _ in
                statusCalls.withValue { $0 += 1 }
                return PairingStatus(valid: true, hostConnected: false, viewerConnected: false, pairingCompleted: false)
            }))
            await manager.createReviewInvitation()
            manager.stopReviewInvitationPolling()
            let callsBefore = statusCalls.value
            settings.externalServerURL = "wss://other.invalid"
            #expect(await manager.refreshReviewInvitation())
            #expect(statusCalls.value == callsBefore)
            #expect(manager.pendingReviewInvitation != nil)
            #expect(settings.pairedViewers.isEmpty)
        }

        @Test("Revocation cannot be undone by an in-flight status response")
        func revokeWhileInspecting() async {
            let entered = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let shouldBlock = LockIsolated(false)
            let (manager, settings) = makeManager(client: client(status: { _, _ in
                guard shouldBlock.value, !Task.isCancelled else {
                    return PairingStatus(valid: true, hostConnected: false, viewerConnected: false, pairingCompleted: false)
                }
                entered.continuation.yield(())
                for await _ in release.stream {
                    break
                }
                return PairingStatus(valid: true, hostConnected: false, viewerConnected: false, pairingCompleted: true)
            }))
            await manager.createReviewInvitation()
            manager.stopReviewInvitationPolling()
            shouldBlock.setValue(true)
            let checking = Task { await manager.refreshReviewInvitation() }
            for await _ in entered.stream {
                break
            }
            await manager.revokeReviewInvitation()
            release.continuation.finish()
            _ = await checking.value
            #expect(manager.pendingReviewInvitation == nil)
            #expect(settings.pairedViewers.isEmpty)
        }

        @Test("Failed revocation keeps the record available to retry")
        func failedRevocation() async {
            let (manager, settings) = makeManager(client: client(revoke: { _, _ in throw URLError(.notConnectedToInternet) }))
            await manager.createReviewInvitation()
            manager.stopReviewInvitationPolling()
            await manager.revokeReviewInvitation()
            manager.stopReviewInvitationPolling()
            #expect(manager.pendingReviewInvitation != nil)
            #expect(manager.reviewInvitationError?.contains("Could not revoke") == true)
            withExtendedLifetime(settings) { }
        }
    }
#endif
