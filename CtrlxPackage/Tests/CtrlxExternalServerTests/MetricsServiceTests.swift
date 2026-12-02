import CtrlxNetworking
import Testing
@testable import CtrlxExternalServerLib

@Suite("MetricsService")
struct MetricsServiceTests {
    @Test("Transport counters and cumulative histograms keep fixed labels")
    func transportObservations() async {
        let service = MetricsService()
        await service.recordTransportBytes(100, chunk: true)
        await service.recordTransportBytes(200)
        await service.observe(.pacing, since: .now - .milliseconds(60))
        let body = await service.render(snapshot: .init(activePairs: 0, hostsConnected: 0, viewersConnected: 0, uptimeSeconds: 0), buildVersion: "test")
        #expect(body.contains("ctrlx_transport_forwarded_bytes_total 300"))
        #expect(body.contains("ctrlx_transport_chunks_forwarded_total 1"))
        #expect(body.contains("ctrlx_transport_stage_seconds_count{stage=\"pacing\"} 1"))
        #expect(body.contains("ctrlx_transport_stage_seconds_bucket{stage=\"pacing\",le=\"+Inf\"} 1"))
    }

    @Test("New service has zero counters")
    func zeroOnInit() async {
        let service = MetricsService()
        #expect(await service.messagesRelayedTotal == 0)
        #expect(await service.pushNotificationsTotal == 0)
    }

    @Test("incrementMessagesRelayed increments by one")
    func incrementMessagesRelayed() async {
        let service = MetricsService()
        await service.incrementMessagesRelayed()
        await service.incrementMessagesRelayed()
        #expect(await service.messagesRelayedTotal == 2)
    }

    @Test("incrementPushNotifications increments by one")
    func incrementPushNotifications() async {
        let service = MetricsService()
        await service.incrementPushNotifications()
        #expect(await service.pushNotificationsTotal == 1)
    }

    @Test("licensing counters increment by one and render")
    func licensingCounters() async {
        let service = MetricsService()
        await service.incrementTrialStarts()
        await service.incrementLicenseActivations()
        await service.incrementLicenseDeactivations()
        await service.incrementLicenseValidationFailures()
        await service.incrementBlockedHostAttempts()
        #expect(await service.trialStartsTotal == 1)
        #expect(await service.licenseActivationsTotal == 1)
        #expect(await service.licenseDeactivationsTotal == 1)
        #expect(await service.licenseValidationFailuresTotal == 1)
        #expect(await service.blockedHostAttemptsTotal == 1)

        let snapshot = MetricsSnapshot(
            activePairs: 0,
            hostsConnected: 0,
            viewersConnected: 0,
            uptimeSeconds: 0
        )
        let body = await service.render(snapshot: snapshot, buildVersion: "test-v1")
        #expect(body.contains("ctrlx_trial_starts_total 1"))
        #expect(body.contains("ctrlx_license_activations_total 1"))
        #expect(body.contains("ctrlx_license_deactivations_total 1"))
        #expect(body.contains("ctrlx_license_validation_failures_total 1"))
        #expect(body.contains("ctrlx_blocked_host_attempts_total 1"))
    }

    @Test("incrementPausedPairingAttempts increments by one and renders")
    func pausedPairingAttempts() async {
        let service = MetricsService()
        await service.incrementPausedPairingAttempts()
        await service.incrementPausedPairingAttempts()
        #expect(await service.pausedPairingAttemptsTotal == 2)

        let snapshot = MetricsSnapshot(
            activePairs: 0,
            hostsConnected: 0,
            viewersConnected: 0,
            uptimeSeconds: 0
        )
        let output = await service.render(snapshot: snapshot, buildVersion: "1.0-test")
        #expect(output.contains("ctrlx_paused_pairing_attempts_total 2"))
        #expect(output.contains("# TYPE ctrlx_paused_pairing_attempts_total counter"))
    }

    @Test("render escapes \\, \", and newline in buildVersion label value")
    func renderEscapesBuildVersion() async {
        let service = MetricsService()
        let snapshot = MetricsSnapshot(
            activePairs: 0,
            hostsConnected: 0,
            viewersConnected: 0,
            uptimeSeconds: 0
        )
        // Hostile input: every char that would break the Prometheus label syntax.
        let body = await service.render(snapshot: snapshot, buildVersion: #"a"b\c\#nd"#)
        #expect(body.contains(#"ctrlx_build_info{version="a\"b\\c\nd"} 1"#))
    }

    @Test("render returns Prometheus text format with all metrics")
    func renderFormat() async {
        let service = MetricsService()
        await service.incrementMessagesRelayed()
        await service.incrementPushNotifications()
        let snapshot = MetricsSnapshot(
            activePairs: 3,
            hostsConnected: 2,
            viewersConnected: 1,
            uptimeSeconds: 42
        )
        let body = await service.render(snapshot: snapshot, buildVersion: "test-v1")

        #expect(body.contains("# HELP ctrlx_messages_relayed_total"))
        #expect(body.contains("# TYPE ctrlx_messages_relayed_total counter"))
        #expect(body.contains("ctrlx_messages_relayed_total 1"))
        #expect(body.contains("ctrlx_push_notifications_total 1"))
        #expect(body.contains("ctrlx_active_pairs 3"))
        #expect(body.contains("ctrlx_ws_connections{device_type=\"host\"} 2"))
        #expect(body.contains("ctrlx_ws_connections{device_type=\"viewer\"} 1"))
        #expect(body.contains("ctrlx_uptime_seconds 42"))
        #expect(body.contains("ctrlx_build_info{version=\"test-v1\"} 1"))
    }
}

@Suite("ConnectionHub aggregate counts")
struct ConnectionHubCountsTests {
    @Test("connectionCounts returns zero for empty hub")
    func emptyHub() async {
        let hub = ConnectionHub()
        let counts = await hub.connectionCounts()
        #expect(counts.host == 0)
        #expect(counts.viewer == 0)
    }
}
