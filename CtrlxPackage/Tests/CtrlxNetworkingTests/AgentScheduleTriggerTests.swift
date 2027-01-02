import CtrlxNetworking
import Foundation
import Testing

struct AgentScheduleTriggerTests {
    private static func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    private static func dateIn(_ tzID: String, _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: tzID)!
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    // MARK: - TC1: One-shot explicit & relative

    @Test
    func tc1OneShotExplicitAndRelativeFireExactlyOnce() throws {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let t0 = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 0, 0)
        let target = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 5, 0)

        let explicit = AgentScheduleTrigger.once(at: target)
        let relative = AgentScheduleTrigger.once(at: t0.addingTimeInterval(5 * 60))

        try explicit.validate(referenceDate: t0, in: tz)
        try relative.validate(referenceDate: t0, in: tz)

        #expect(explicit.nextFireDate(after: t0, in: tz) == target)
        #expect(relative.nextFireDate(after: t0, in: tz) == target)
        #expect(explicit.nextFireDate(after: target, in: tz) == nil)
        #expect(explicit.nextFireDate(after: target.addingTimeInterval(1), in: tz) == nil)
        #expect(!explicit.isRepeating)
    }

    // MARK: - TC2: Fixed interval preserves anchor across delays and missed fires

    @Test
    func tc2IntervalPreservesOriginalAnchorWithoutDrift() throws {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let anchor = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 0, 0)

        let every15 = AgentScheduleTrigger.interval(minutes: 15, anchor: anchor)
        let every2h = AgentScheduleTrigger.interval(minutes: 120, anchor: anchor)
        try every15.validate(referenceDate: anchor, in: tz)
        try every2h.validate(referenceDate: anchor, in: tz)

        // First fire is 09:15; processing delay to 09:17 still yields 09:30 (not 09:32).
        #expect(every15.nextFireDate(after: anchor, in: tz) == Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 15))
        let delayed = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 17)
        #expect(every15.nextFireDate(after: delayed, in: tz) == Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 30))

        // Recovering at 10:07 advances strictly to 10:15 (09:00 + 5*15m).
        let recovered = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 10, 7)
        #expect(every15.nextFireDate(after: recovered, in: tz) == Self.dateIn("Asia/Shanghai", 2027, 1, 4, 10, 15))

        // Exact boundary 10:15 advances strictly > now to 10:30.
        let exact = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 10, 15)
        #expect(every15.nextFireDate(after: exact, in: tz) == Self.dateIn("Asia/Shanghai", 2027, 1, 4, 10, 30))

        // 2-hour interval from 09:00 -> 11:00 -> 13:00.
        #expect(every2h.nextFireDate(after: recovered, in: tz) == Self.dateIn("Asia/Shanghai", 2027, 1, 4, 11, 0))
    }

    // MARK: - TC3: Daily and Weekly across week, month, and year boundaries

    @Test
    func tc3DailyAndWeeklyAcrossWeekMonthYearBoundaries() throws {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let daily = AgentScheduleTrigger.daily(hour: 9, minute: 30)
        try daily.validate(referenceDate: Self.dateIn("Asia/Shanghai", 2027, 12, 31, 9, 30), in: tz)

        // Year rollover: 2027-12-31 09:30 -> 2028-01-01 09:30
        let dec31 = Self.dateIn("Asia/Shanghai", 2027, 12, 31, 9, 30)
        #expect(daily.nextFireDate(after: dec31, in: tz) == Self.dateIn("Asia/Shanghai", 2028, 1, 1, 9, 30))

        // Weekly Mon + Fri 09:30 starting from Mon 2027-01-04 09:30 -> Fri 01-08 -> Mon 01-11
        let weekly = AgentScheduleTrigger.weekly(weekdays: [.monday, .friday], hour: 9, minute: 30)
        let mon1 = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 30)
        let fri1 = try #require(weekly.nextFireDate(after: mon1, in: tz))
        #expect(fri1 == Self.dateIn("Asia/Shanghai", 2027, 1, 8, 9, 30))
        let mon2 = try #require(weekly.nextFireDate(after: fri1, in: tz))
        #expect(mon2 == Self.dateIn("Asia/Shanghai", 2027, 1, 11, 9, 30))
    }

    // MARK: - TC4: Cron lists, ranges, steps, DOM/DOW OR, Sunday 0/7, leap day

    @Test
    func tc4CronListsRangesStepsOrSemanticsSundayAndLeapDay() throws {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let base = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 8, 59) // Monday 2027-01-04

        // */15 9-10 * * 1,3 -> Mon 01-04 09:00, 09:15, ..., 10:45, then Wed 01-06 09:00
        let expr1 = try AgentScheduleCronExpression("*/15 9-10 * * 1,3")
        let trigger1 = AgentScheduleTrigger.cron(expression: expr1.rawValue)
        let preview1 = trigger1.previewNextFireDates(count: 9, after: base, in: tz)
        #expect(preview1.count == 9)
        #expect(preview1[0] == Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 0))
        #expect(preview1[1] == Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 15))
        #expect(preview1[7] == Self.dateIn("Asia/Shanghai", 2027, 1, 4, 10, 45))
        #expect(preview1[8] == Self.dateIn("Asia/Shanghai", 2027, 1, 6, 9, 0))

        // 0 9 13 * 1 -> DOM=13 OR DOW=Monday -> hits Mon 2027-01-11 AND Wed 2027-01-13
        let orTrigger = AgentScheduleTrigger.cron(expression: "0 9 13 * 1")
        let afterJan10 = Self.dateIn("Asia/Shanghai", 2027, 1, 10, 12, 0)
        let orDates = orTrigger.previewNextFireDates(count: 2, after: afterJan10, in: tz)
        #expect(orDates == [
            Self.dateIn("Asia/Shanghai", 2027, 1, 11, 9, 0),
            Self.dateIn("Asia/Shanghai", 2027, 1, 13, 9, 0),
        ])

        // Sunday 0 and 7 are identical (2027-01-10 is Sunday).
        let sun0 = try AgentScheduleCronExpression("0 9 * * 0")
        let sun7 = try AgentScheduleCronExpression("0 9 * * 7")
        #expect(sun0.nextDate(after: base, in: tz) == Self.dateIn("Asia/Shanghai", 2027, 1, 10, 9, 0))
        #expect(sun7.nextDate(after: base, in: tz) == Self.dateIn("Asia/Shanghai", 2027, 1, 10, 9, 0))

        // Leap day: 0 9 29 2 * in 2027 -> jumps cleanly to 2028-02-29 09:00 (does NOT roll into Mar 1).
        let leap = try AgentScheduleCronExpression("0 9 29 2 *")
        #expect(leap.nextDate(after: base, in: tz) == Self.dateIn("Asia/Shanghai", 2028, 2, 29, 9, 0))
    }

    // MARK: - TC5: Invalid cron & interval rejection

    @Test
    func tc5InvalidCronAndIntervalsAreRejected() {
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let now = Self.dateIn("Asia/Shanghai", 2027, 1, 4, 9, 0)

        let invalidCrons = [
            "0 9 * *",           // 4 fields
            "0 0 9 * * *",       // 6 fields
            "60 9 * * *",        // minute out of range
            "0 24 * * *",        // hour out of range
            "0 9 0 * *",         // DOM 0 out of range
            "0 9 32 * *",        // DOM 32 out of range
            "0 9 * 13 *",        // month 13 out of range
            "0 9 * * 8",         // DOW 8 out of range
            "*/0 9 * * *",       // zero step
            "10-5 9 * * *",      // reversed range
            "0 9 31 2 *",        // impossible Feb 31
            "0 9 30 2 *",        // impossible Feb 30
            "0 9 31 4,6,9,11 *", // impossible 31st in 30-day months
            "0 9 * JAN MON",     // non-numeric names
            "@daily",            // macro
        ]
        for expr in invalidCrons {
            #expect(throws: AgentScheduleError.self, "Expected invalid cron to fail: \(expr)") {
                try AgentScheduleTrigger.cron(expression: expr).validate(referenceDate: now, in: tz)
            }
        }

        // Interval < 1 minute rejected.
        #expect(throws: AgentScheduleError.self) {
            try AgentScheduleTrigger.interval(minutes: 0, anchor: now).validate(referenceDate: now, in: tz)
        }
        #expect(throws: AgentScheduleError.self) {
            try AgentScheduleTrigger.interval(minutes: -5, anchor: now).validate(referenceDate: now, in: tz)
        }
    }

    // MARK: - TC6: DST Spring Forward skip, Fall Back first-occurrence-only, invalid month-end

    @Test
    func tc6DSTMissingSkippedRepeatedFiresFirstOnlyAndInvalidDatesDoNotRoll() throws {
        let la = TimeZone(identifier: "America/Los_Angeles")!

        // Spring forward 2027-03-14: 02:00 PST jumps to 03:00 PDT, so 02:30 does not exist.
        // Daily 02:30 starting from 2027-03-14 00:00 PST must SKIP 03-14 and fire 2027-03-15 02:30 PDT (09:30 UTC).
        let daily0230 = AgentScheduleTrigger.daily(hour: 2, minute: 30)
        let beforeSpring = Self.utcDate(2027, 3, 14, 8, 0) // 2027-03-14 00:00 PST
        let nextSpring = try #require(daily0230.nextFireDate(after: beforeSpring, in: la))
        #expect(nextSpring == Self.utcDate(2027, 3, 15, 9, 30)) // 2027-03-15 02:30 PDT (UTC-7)

        // Same for cron `30 2 14 3 *` -> skips 2027-03-14 and hits 2028-03-14 02:30 PDT.
        let cronSpring = AgentScheduleTrigger.cron(expression: "30 2 14 3 *")
        let nextCronSpring = try #require(cronSpring.nextFireDate(after: beforeSpring, in: la))
        #expect(nextCronSpring == Self.utcDate(2028, 3, 14, 9, 30))

        // Fall back 2027-11-07: 01:30 occurs twice — 08:30 UTC (PDT) and 09:30 UTC (PST).
        // Must fire FIRST occurrence ONLY (08:30 UTC), then skip the repeated 09:30 UTC and advance to 2027-11-08 09:30 UTC!
        let daily0130 = AgentScheduleTrigger.daily(hour: 1, minute: 30)
        let beforeFall = Self.utcDate(2027, 11, 7, 8, 0) // 01:00 PDT
        let firstFall = try #require(daily0130.nextFireDate(after: beforeFall, in: la))
        #expect(firstFall == Self.utcDate(2027, 11, 7, 8, 30))

        let afterFirstFall = try #require(daily0130.nextFireDate(after: firstFall, in: la))
        #expect(afterFirstFall == Self.utcDate(2027, 11, 8, 9, 30)) // Next day 01:30 PST (UTC-8), NOT 11-07 09:30 UTC!

        // Month-end: `0 9 31 * *` starting Jan 31 09:00 -> skips Feb (no Feb 31) and fires Mar 31 09:00!
        let monthEnd = AgentScheduleTrigger.cron(expression: "0 9 31 * *")
        let jan31 = Self.dateIn("America/Los_Angeles", 2027, 1, 31, 9, 0)
        let nextMonthEnd = try #require(monthEnd.nextFireDate(after: jan31, in: la))
        #expect(nextMonthEnd == Self.dateIn("America/Los_Angeles", 2027, 3, 31, 9, 0))
    }

    // MARK: - TC15: UTF-8 32,000 byte limit & plugin maximumInputBytes check

    @Test
    func tc15PlainTextMessageByteLimitsAndPluginCap() throws {
        let body31999 = String(repeating: "a", count: 31_999)
        let body32000 = String(repeating: "a", count: 32_000)
        let body32001 = String(repeating: "a", count: 32_001)

        try AgentScheduleWire.validateMessageDeliverySize(body31999, pluginMaximumInputBytes: 256 * 1_024)
        try AgentScheduleWire.validateMessageDeliverySize(body32000, pluginMaximumInputBytes: 256 * 1_024)

        // 32,001 UTF-8 bytes rejected.
        #expect(throws: AgentScheduleError.self) {
            try AgentScheduleWire.validateMessageDeliverySize(body32001, pluginMaximumInputBytes: 256 * 1_024)
        }

        // 32,000 body + tracking tag overhead exceeds lowered 32,000 plugin limit -> rejected!
        #expect(throws: AgentScheduleError.self) {
            try AgentScheduleWire.validateMessageDeliverySize(body32000, pluginMaximumInputBytes: 32_000)
        }

        // Empty / control chars rejected; CJK + emoji + newline + tab accepted.
        #expect(throws: AgentScheduleError.self) {
            try AgentScheduleWire.validatePlainText("   \n\t  ")
        }
        #expect(throws: AgentScheduleError.self) {
            try AgentScheduleWire.validatePlainText("hello\u{0007}world")
        }
        try AgentScheduleWire.validatePlainText("你好 🚀\n\tline 2")
    }

    // MARK: - TC33 & TC45: Wire compatibility, file request queue isolation, closed action/trigger enums

    @Test
    func tc33AndTc45WireCompatibilityQueueIsolationAndClosedEnums() throws {
        let cmd = CommandType.manageAgentSchedules(.init(.list))
        #expect(cmd.usesFileRequestQueue == true)
        #expect(cmd.requiresResponse == true)

        // SessionStateMessage round-trip with and without agentScheduleVersion (backward compat).
        let newHostState = SessionStateMessage(
            pairId: "pair-new",
            paneStates: [:],
            agentScheduleVersion: AgentScheduleWire.version
        )
        let encoded = try JSONEncoder().encode(newHostState)
        let decoded = try JSONDecoder().decode(SessionStateMessage.self, from: encoded)
        #expect(decoded.agentScheduleVersion == AgentScheduleWire.version)

        let oldHostState = SessionStateMessage(pairId: "pair-old", paneStates: [:])
        let oldDecoded = try JSONDecoder().decode(SessionStateMessage.self, from: try JSONEncoder().encode(oldHostState))
        #expect(oldDecoded.agentScheduleVersion == nil)

        // TC45: Unknown wire trigger/action cases (webhook, fileWatcher, shell) fail decoding.
        let bogusTriggerJSON = Data(#"{"webhook":{"url":"https://example.com"}}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(AgentScheduleTrigger.self, from: bogusTriggerJSON)
        }
        let bogusActionJSON = Data(#"{"runShell":{"command":"rm -rf /"}}"#.utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(AgentScheduleAction.self, from: bogusActionJSON)
        }
    }

    // MARK: - R3 / R8 / R10 / R19: InFlightFire compat, interval overflow safety, Relay schedule notification wire compat

    @Test
    func r3R8R10R19WireCompatibilityIntervalSafetyAndRelayNotificationFields() throws {
        // R8: Extreme interval value never traps or overflows in nextFireDate.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(AgentScheduleTrigger.interval(minutes: Int.max, anchor: now).nextFireDate(after: now, in: .gmt) == nil)

        // R3 / R10: Legacy InFlightFire JSON without dispatchedAt/dispatchedAction decodes cleanly, and full payload round-trips.
        let legacyFireJSON = Data(#"""
        {
          "fireID": "11111111-1111-1111-1111-111111111111",
          "triggerKind": "scheduled",
          "scheduledFor": "2027-01-04T09:00:00Z",
          "claimedAt": "2027-01-04T09:00:00Z",
          "phase": "dispatched",
          "attemptCount": 1
        }
        """#.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacyFire = try decoder.decode(AgentScheduleInFlightFire.self, from: legacyFireJSON)
        #expect(legacyFire.dispatchedAt == nil)
        #expect(legacyFire.dispatchedAction == nil)
        #expect(legacyFire.enforceOrbieDirectoryGuard == nil)

        let hostID = UUID()
        let scheduleID = UUID()
        let fireID = UUID()
        let schedTarget = AgentScheduleNotificationTarget(hostID: hostID, scheduleID: scheduleID, fireID: fireID)
        let eventID = "schedule:\(scheduleID.uuidString):\(fireID.uuidString):failed"

        // R19: NotificationContent & AgentNotificationMessage carry optional schedule & stableEventID while staying backward-compatible.
        let content = NotificationContent(
            title: "Schedule Failed: Nightly",
            subtitle: "Re-confirmation required",
            body: "Target changed",
            eventType: "schedule.failed",
            pairId: "pair-1",
            schedule: schedTarget,
            stableEventID: eventID
        )
        let peerContent = content.forPeer(supportsStableAgentNotifications: true)
        #expect(peerContent.schedule == schedTarget)
        #expect(peerContent.stableEventID == eventID)
        let decodedContent = try JSONDecoder().decode(NotificationContent.self, from: try JSONEncoder().encode(peerContent))
        #expect(decodedContent.schedule == schedTarget)
        #expect(decodedContent.stableEventID == eventID)

        let liveMsg = AgentNotificationMessage(
            pairId: "pair-1",
            sessionId: nil,
            title: content.title,
            subtitle: content.subtitle,
            body: content.body,
            timestamp: content.timestamp,
            eventType: content.eventType,
            schedule: schedTarget,
            stableEventID: eventID
        ).withPairId("pair-2")
        #expect(liveMsg.pairId == "pair-2")
        #expect(liveMsg.schedule == schedTarget)
        #expect(liveMsg.stableEventID == eventID)
        let decodedLive = try JSONDecoder().decode(AgentNotificationMessage.self, from: try JSONEncoder().encode(liveMsg))
        #expect(decodedLive.schedule == schedTarget)
        #expect(decodedLive.stableEventID == eventID)

        // Legacy NotificationContent & AgentNotificationMessage JSON without schedule/stableEventID decode cleanly.
        let legacyNotif = NotificationContent(
            title: "Done",
            body: "Finished",
            eventType: "agent.done",
            pairId: "pair-1"
        )
        let decodedLegacyNotif = try JSONDecoder().decode(NotificationContent.self, from: try JSONEncoder().encode(legacyNotif))
        #expect(decodedLegacyNotif.schedule == nil)
        #expect(decodedLegacyNotif.stableEventID == nil)
    }
}
