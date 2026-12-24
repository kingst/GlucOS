//
//  WatchGlucoseDisplayTests.swift
//  BioKernelTests
//
//  The pieces of the watch reading the G7 itself that are pure: the
//  application-context payload with and without the sensor configuration,
//  which glucose the watch shows, when the phone's numbers are too old to
//  show, and when the watch alerts on its own readings. See
//  dev/backlog/direct-g7-watch.md sections 4.3, 4.4 and 7.
//

import Testing
import Foundation
import LoopKit
@testable import BioKernel

struct WatchGlucoseDisplayTests {

    let now = Date.f("2026-12-23 12:00:00 +0000")

    // MARK: - Fixtures

    private func minutesAgo(_ minutes: Double) -> Date {
        return now - minutes.minutesToSeconds()
    }

    private func reading(_ minutesAgo: Double, _ glucose: Double = 120) -> StateGlucoseReadings {
        return StateGlucoseReadings(at: self.minutesAgo(minutesAgo), glucoseReadingInMgDl: glucose, trend: nil)
    }

    private let alerts = StateGlucoseAlerts(
        enabled: true,
        lowLevelMgDl: 70,
        highLevelMgDl: 250,
        lowRepeatsSeconds: 30.minutesToSeconds(),
        highRepeatsSeconds: 60.minutesToSeconds()
    )

    private func encoded(_ readings: [StateGlucoseReadings]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(readings)
    }

    private func encoded(_ alerts: StateGlucoseAlerts) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(alerts)
    }

    // MARK: - Payload

    @Test func fullContextParses() throws {
        let context: [String: Any] = [
            PayloadKeys.timestamp: now,
            PayloadKeys.predictedGlucose: 131.0,
            PayloadKeys.isPredictedGlucoseInRange: true,
            PayloadKeys.insulinOnBoard: 1.2,
            PayloadKeys.glucoseReadingsData: try encoded([reading(5, 118), reading(0, 124)]),
            PayloadKeys.glucoseAlertsData: try encoded(alerts),
        ]
        let state = try BioKernelState(context)
        #expect(state.timestamp == now)
        #expect(state.predictedGlucose == 131.0)
        #expect(state.isPredictedGlucoseInRange == true)
        #expect(state.insulinOnBoard == 1.2)
        #expect(state.glucoseReadings.map(\.glucoseReadingInMgDl) == [118, 124])
        #expect(state.glucoseAlerts == alerts)
    }

    /// Right after a new sensor is paired the phone may have no reading to
    /// send. The context still has to parse, because it is what carries the
    /// new sensor's configuration.
    @Test func contextWithoutGlucoseStillParses() throws {
        let state = try BioKernelState([PayloadKeys.timestamp: now])
        #expect(state.glucoseReadings.isEmpty)
        #expect(state.predictedGlucose == nil)
        #expect(state.isPredictedGlucoseInRange == nil)
        #expect(state.insulinOnBoard == nil)
        #expect(state.glucoseAlerts == nil)
    }

    @Test func contextWithoutTimestampIsRejected() {
        #expect(throws: BioKernelState.ParsingError.self) {
            try BioKernelState([PayloadKeys.predictedGlucose: 131.0])
        }
    }

    @Test func undecodableReadingsAreRejected() {
        #expect(throws: BioKernelState.ParsingError.self) {
            try BioKernelState([PayloadKeys.timestamp: now, PayloadKeys.glucoseReadingsData: Data([0x01, 0x02])])
        }
    }

    /// The state the watch writes to appState.json has to round-trip, and a
    /// file written by a build that predates the optional fields has to read.
    @Test func stateRoundTripsThroughCodable() throws {
        let context: [String: Any] = [
            PayloadKeys.timestamp: now,
            PayloadKeys.predictedGlucose: 131.0,
            PayloadKeys.isPredictedGlucoseInRange: false,
            PayloadKeys.glucoseReadingsData: try encoded([reading(0, 124)]),
            PayloadKeys.glucoseAlertsData: try encoded(alerts),
        ]
        let state = try BioKernelState(context)
        let decoded = try JSONDecoder().decode(BioKernelState.self, from: try JSONEncoder().encode(state))
        #expect(decoded.predictedGlucose == 131.0)
        #expect(decoded.isPredictedGlucoseInRange == false)
        #expect(decoded.glucoseAlerts == alerts)

        let legacy = """
        {"timestamp": 0, "glucoseReadings": [], "predictedGlucose": 110, "isPredictedGlucoseInRange": true}
        """
        let old = try JSONDecoder().decode(BioKernelState.self, from: Data(legacy.utf8))
        #expect(old.predictedGlucose == 110)
        #expect(old.glucoseAlerts == nil)
    }

    // MARK: - Sensor share

    @Test func contextWithoutShareKeysReadsAsOff() {
        #expect(WatchSensorShare([PayloadKeys.timestamp: now]) == .off)
    }

    @Test func shareRoundTripsThroughContext() {
        let share = WatchSensorShare(watchReadsSensor: true, sensorConfiguration: Data([1, 2, 3]))
        #expect(WatchSensorShare(share.payload) == share)
        #expect(WatchSensorShare(WatchSensorShare.off.payload) == .off)
    }

    /// Switched off, the configuration (and with it the pairing code) is not
    /// sent at all.
    @Test func switchedOffShareCarriesNoConfiguration() {
        let share = WatchSensorShare(watchReadsSensor: false, sensorConfiguration: Data([1, 2, 3]))
        #expect(share.sensorConfiguration == nil)
        #expect(share.payload[PayloadKeys.sensorConfiguration] == nil)
        #expect(share.payload[PayloadKeys.watchReadsSensor] as? Bool == false)
    }

    /// What the phone wraps is what the watch unwraps, and the export's own
    /// time does not make an unchanged sensor look changed.
    @Test func exportEncodesWithoutItsTime() throws {
        let state: [String: Any] = ["sensorID": "DXCM12", "pairingCode": "1234", "activatedAt": minutesAgo(600)]
        let early = WatchSensorShare(export: SharedDeviceConfiguration(managerIdentifier: "G7CGMManager", asOf: minutesAgo(10), state: state))
        let late = WatchSensorShare(export: SharedDeviceConfiguration(managerIdentifier: "G7CGMManager", asOf: now, state: state))
        #expect(early.watchReadsSensor)
        #expect(early == late)

        let data = try #require(early.sensorConfiguration)
        let raw = try #require(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let configuration = try #require(SharedDeviceConfiguration(rawValue: raw))
        #expect(configuration.managerIdentifier == "G7CGMManager")
        #expect(configuration.state["sensorID"] as? String == "DXCM12")
        #expect(configuration.state["pairingCode"] as? String == "1234")
        #expect(configuration.state["activatedAt"] as? Date == minutesAgo(600))
    }

    /// Encoding one configuration twice can give different bytes, because a
    /// binary property list keeps whatever key order the dictionary had. The
    /// phone sends the share only when it changes, so "changed" has to mean
    /// the contents.
    @Test func sharesWithTheSameContentsAreEqualWhateverTheirBytes() throws {
        let state: [String: Any] = ["sensorID": "DXCM12", "pairingCode": "1234", "activatedAt": minutesAgo(600)]
        let raw = SharedDeviceConfiguration(managerIdentifier: "G7CGMManager", asOf: .distantPast, state: state).rawValue
        let binary = try PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0)
        let xml = try PropertyListSerialization.data(fromPropertyList: raw, format: .xml, options: 0)
        #expect(binary != xml)
        #expect(WatchSensorShare(watchReadsSensor: true, sensorConfiguration: binary)
                == WatchSensorShare(watchReadsSensor: true, sensorConfiguration: xml))

        for _ in 0..<50 {
            let again = WatchSensorShare(export: SharedDeviceConfiguration(managerIdentifier: "G7CGMManager", asOf: now, state: state))
            #expect(again == WatchSensorShare(watchReadsSensor: true, sensorConfiguration: binary))
        }
    }

    @Test func sharesWithDifferentContentsAreNotEqual() {
        func share(code: String?) -> WatchSensorShare {
            var state: [String: Any] = ["sensorID": "DXCM12", "activatedAt": minutesAgo(600)]
            state["pairingCode"] = code
            return WatchSensorShare(export: SharedDeviceConfiguration(managerIdentifier: "G7CGMManager", asOf: now, state: state))
        }
        #expect(share(code: "1234") != share(code: "4321"))
        #expect(share(code: nil) != share(code: "1234"))
        #expect(share(code: "1234") != .off)
        #expect(WatchSensorShare(watchReadsSensor: true, sensorConfiguration: nil) != share(code: "1234"))
        #expect(WatchSensorShare(watchReadsSensor: true, sensorConfiguration: Data([1, 2, 3])) != share(code: "1234"))
    }

    // MARK: - Which reading is shown

    @Test func noReadingsShowsNothing() {
        #expect(WatchGlucoseDisplay.source(ownNewest: nil, phoneNewest: nil, now: now) == nil)
        #expect(WatchGlucoseDisplay.shownReading(own: [], phone: [], now: now) == nil)
    }

    @Test func onlyOneSourceIsShown() {
        #expect(WatchGlucoseDisplay.source(ownNewest: nil, phoneNewest: minutesAgo(2), now: now) == .phone)
        #expect(WatchGlucoseDisplay.source(ownNewest: minutesAgo(40), phoneNewest: nil, now: now) == .watch)
    }

    /// A fresh own reading wins even when the phone's is a little newer.
    @Test func freshOwnReadingIsShown() {
        #expect(WatchGlucoseDisplay.source(ownNewest: minutesAgo(5), phoneNewest: minutesAgo(1), now: now) == .watch)
        let shown = WatchGlucoseDisplay.shownReading(own: [reading(5, 101)], phone: [reading(1, 99)], now: now)
        #expect(shown?.reading.glucoseReadingInMgDl == 101)
        #expect(shown?.source == .watch)
    }

    /// Past one cycle and 30 seconds the phone's reading takes over, unless
    /// the watch's is still the newer one by more than a minute.
    @Test func staleOwnReadingGivesWayToThePhone() {
        #expect(WatchGlucoseDisplay.source(ownNewest: minutesAgo(5.6), phoneNewest: minutesAgo(5.5), now: now) == .phone)
        #expect(WatchGlucoseDisplay.source(ownNewest: minutesAgo(6), phoneNewest: minutesAgo(1), now: now) == .phone)
        let shown = WatchGlucoseDisplay.shownReading(own: [reading(6, 101)], phone: [reading(1, 99)], now: now)
        #expect(shown?.reading.glucoseReadingInMgDl == 99)
        #expect(shown?.source == .phone)
    }

    @Test func staleOwnReadingStaysWhileThePhoneIsFurtherBehind() {
        #expect(WatchGlucoseDisplay.source(ownNewest: minutesAgo(20), phoneNewest: minutesAgo(45), now: now) == .watch)
        // Within a minute of each other it is the same reading: the phone's.
        #expect(WatchGlucoseDisplay.source(ownNewest: minutesAgo(20), phoneNewest: minutesAgo(20.5), now: now) == .phone)
    }

    @Test func newestIsNotAssumedToBeLast() {
        let shown = WatchGlucoseDisplay.shownReading(own: [reading(1, 111), reading(11, 95)], phone: [], now: now)
        #expect(shown?.reading.glucoseReadingInMgDl == 111)
    }

    // MARK: - The chart

    @Test func chartIsOwnReadingsPlusThePhoneWhereTheWatchHasNone() {
        let own = [reading(10, 110), reading(5, 115), reading(0, 120)]
        // The phone's copies of the same readings are a few seconds off; its
        // older history is its own.
        let phone = [reading(20, 100), reading(15, 105), reading(10.05, 110), reading(5.05, 115)]
        let chart = WatchGlucoseDisplay.chartReadings(own: own, phone: phone)
        #expect(chart.map(\.glucoseReadingInMgDl) == [100, 105, 110, 115, 120])
        #expect(chart.map(\.at) == chart.map(\.at).sorted())
    }

    @Test func chartWithoutOwnReadingsIsThePhones() {
        let phone = [reading(10, 100), reading(5, 105)]
        #expect(WatchGlucoseDisplay.chartReadings(own: [], phone: phone) == phone)
    }

    @Test func mergingDropsDuplicatesSortsAndTrims() {
        let existing = [reading(10, 110), reading(5, 115)]
        let new = [reading(5, 115), reading(0, 120), reading(15, 105), reading(13 * 60, 80)]
        let merged = WatchGlucoseDisplay.merging(existing, with: new, now: now)
        #expect(merged.map(\.glucoseReadingInMgDl) == [105, 110, 115, 120])
    }

    // MARK: - The phone's numbers

    @Test func phoneContextGoesStaleAtTenMinutes() {
        #expect(WatchGlucoseDisplay.isPhoneContextFresh(phoneTimestamp: minutesAgo(9.9), now: now))
        #expect(!WatchGlucoseDisplay.isPhoneContextFresh(phoneTimestamp: minutesAgo(10), now: now))
        #expect(!WatchGlucoseDisplay.isPhoneContextFresh(phoneTimestamp: nil, now: now))
    }

    // MARK: - Alerts on the watch's own readings

    @Test func rangeMatchesThePhonesComparison() {
        #expect(alerts.range(forGlucoseInMgDl: 70) == .low)
        #expect(alerts.range(forGlucoseInMgDl: 70.1) == .inRange)
        #expect(alerts.range(forGlucoseInMgDl: 249.9) == .inRange)
        #expect(alerts.range(forGlucoseInMgDl: 250) == .high)
    }

    private func decide(
        _ glucose: Double,
        readingMinutesAgo: Double = 0,
        previous: OwnReadingAlertState = .quiet,
        alerts: StateGlucoseAlerts?,
        phoneMinutesAgo: Double? = 30,
        isWorkoutRunning: Bool = false
    ) -> (action: OwnReadingAlertAction, next: OwnReadingAlertState) {
        return WatchGlucoseDisplay.ownReadingAlert(
            reading: reading(readingMinutesAgo, glucose),
            previous: previous,
            alerts: alerts,
            phoneTimestamp: phoneMinutesAgo.map(minutesAgo),
            isWorkoutRunning: isWorkoutRunning,
            now: now
        )
    }

    @Test func firstOutOfRangeReadingAlertsWhileThePhoneIsAway() {
        let low = decide(62, alerts: alerts)
        #expect(low.action == .alert(.low, isRepeat: false))
        #expect(low.next == OwnReadingAlertState(range: .low, alertedAt: now))

        let high = decide(260, alerts: alerts, phoneMinutesAgo: nil)
        #expect(high.action == .alert(.high, isRepeat: false))
    }

    @Test func inRangeReadingStaysQuiet() {
        let result = decide(120, alerts: alerts)
        #expect(result.action == .none)
        #expect(result.next == .quiet)
    }

    /// The phone is predicting and alerting on every reading it has.
    @Test func watchStaysQuietWhileThePhoneIsFresh() {
        let result = decide(62, alerts: alerts, phoneMinutesAgo: 4)
        #expect(result.action == .none)
        #expect(result.next == .quiet)
    }

    @Test func noThresholdsNoAlert() {
        #expect(decide(62, alerts: nil).action == .none)
    }

    /// The phone's switch gates notifications, not the workout haptic.
    @Test func disabledAlertsStillReachARunningWorkout() {
        let disabled = StateGlucoseAlerts(enabled: false, lowLevelMgDl: 70, highLevelMgDl: 250, lowRepeatsSeconds: 1800, highRepeatsSeconds: 3600)
        #expect(decide(62, alerts: disabled).action == .none)
        #expect(decide(62, alerts: disabled, isWorkoutRunning: true).action == .alert(.low, isRepeat: false))
    }

    @Test func stillLowRepeatsOnThePhonesInterval() {
        let alertedRecently = OwnReadingAlertState(range: .low, alertedAt: minutesAgo(10))
        let waiting = decide(60, previous: alertedRecently, alerts: alerts)
        #expect(waiting.action == .none)
        #expect(waiting.next == alertedRecently)

        let alertedLongAgo = OwnReadingAlertState(range: .low, alertedAt: minutesAgo(30))
        let repeated = decide(60, previous: alertedLongAgo, alerts: alerts)
        #expect(repeated.action == .alert(.low, isRepeat: true))
        #expect(repeated.next == OwnReadingAlertState(range: .low, alertedAt: now))
    }

    @Test func lowToHighAlertsAtOnce() {
        let alertedLow = OwnReadingAlertState(range: .low, alertedAt: minutesAgo(5))
        #expect(decide(260, previous: alertedLow, alerts: alerts).action == .alert(.high, isRepeat: false))
    }

    @Test func backInRangeClearsWhatWasShown() {
        let alertedLow = OwnReadingAlertState(range: .low, alertedAt: minutesAgo(5))
        let result = decide(95, previous: alertedLow, alerts: alerts)
        #expect(result.action == .clear)
        #expect(result.next == .quiet)
    }

    @Test func phoneComingBackClearsWhatWasShown() {
        let alertedLow = OwnReadingAlertState(range: .low, alertedAt: minutesAgo(5))
        let result = decide(62, previous: alertedLow, alerts: alerts, phoneMinutesAgo: 1)
        #expect(result.action == .clear)
        #expect(result.next == .quiet)
    }

    /// A backfilled reading is history: no alert, and no all-clear either.
    @Test func oldReadingChangesNothing() {
        #expect(decide(62, readingMinutesAgo: 12, alerts: alerts).action == .none)

        let alertedLow = OwnReadingAlertState(range: .low, alertedAt: minutesAgo(5))
        let result = decide(120, readingMinutesAgo: 40, previous: alertedLow, alerts: alerts)
        #expect(result.action == .none)
        #expect(result.next == alertedLow)
    }

    // MARK: - Whether the phone's export names the sensor the watch has

    private func export(code: String? = "1234", sensorID: String = "DXCM12", activatedMinutesAgo: Double = 600) -> [String: Any] {
        var state: [String: Any] = ["sensorID": sensorID, "activatedAt": minutesAgo(activatedMinutesAgo)]
        state["pairingCode"] = code
        return state
    }

    @Test func sameExportIsTheSameSensor() {
        #expect(WatchSensorShare.sameSensor(export(), export()))
        #expect(WatchSensorShare.sameSensor(export(code: nil), export(code: nil)))
    }

    /// The kit may export more later; that alone must not make the watch pair again.
    @Test func keysTheWatchDoesNotKnowDoNotMakeANewSensor() {
        var newer = export()
        newer["somethingALaterKitAdds"] = 7
        #expect(WatchSensorShare.sameSensor(export(), newer))
    }

    @Test func aTypedInCodeIsAChange() {
        #expect(!WatchSensorShare.sameSensor(export(code: nil), export()))
        #expect(!WatchSensorShare.sameSensor(export(), export(code: nil)))
        #expect(!WatchSensorShare.sameSensor(export(code: "1234"), export(code: "4321")))
    }

    @Test func aNewSensorIsAChange() {
        #expect(!WatchSensorShare.sameSensor(export(), export(sensorID: "DXCM34")))
        #expect(!WatchSensorShare.sameSensor(export(), export(activatedMinutesAgo: 5)))
    }

    // MARK: - The status line

    @Test func warmupCountsDownInWholeMinutesRoundedUp() {
        #expect(WatchSensorStatus.Message.warmup(endsAt: now + 12.minutesToSeconds()).text(now: now) == "Warmup 12m")
        #expect(WatchSensorStatus.Message.warmup(endsAt: now + 30).text(now: now) == "Warmup 1m")
        #expect(WatchSensorStatus.Message.warmup(endsAt: now - 30).text(now: now) == "Warmup")
        #expect(WatchSensorStatus.Message.warmup(endsAt: nil).text(now: now) == "Warmup")
    }

    @Test func statusLineSaysWhatToDoAboutAMissingCode() {
        #expect(WatchSensorStatus.Message.sensorCodeNeeded.text(now: now) == "Sensor code needed")
    }

    // MARK: - The complication

    private func complication(_ minutesAgo: Double, source: WatchGlucoseSource = .watch) -> WatchComplicationSnapshot {
        return WatchComplicationSnapshot(reading: reading(minutesAgo, 112), source: source)
    }

    @Test func complicationShowsARecentReadingAndDropsAnOldOne() {
        #expect(!complication(2).isStale(at: now))
        #expect(!complication(14.9).isStale(at: now))
        #expect(complication(15).isStale(at: now))
        #expect(complication(90).isStale(at: now))
    }

    /// The second entry is the one left on the face if the app never reloads
    /// it again, and it must be the one without a number.
    @Test func complicationTimelineEndsWhenTheReadingGoesStale() {
        let fresh = complication(2)
        let dates = WatchComplicationSnapshot.timelineDates(for: fresh, now: now)
        #expect(dates == [now, fresh.reading.at + WatchComplicationSnapshot.staleAfter])
        #expect(dates.last.map { fresh.isStale(at: $0) } == true)
    }

    @Test func complicationTimelineIsOneEntryWithNothingFreshToShow() {
        #expect(WatchComplicationSnapshot.timelineDates(for: nil, now: now) == [now])
        #expect(WatchComplicationSnapshot.timelineDates(for: complication(40), now: now) == [now])
    }

    @Test func complicationSnapshotSurvivesTheFileItCrossesIn() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = WatchComplicationSnapshot(
            reading: StateGlucoseReadings(at: minutesAgo(3), glucoseReadingInMgDl: 87, trend: "↘"),
            source: .phone
        )
        #expect(try decoder.decode(WatchComplicationSnapshot.self, from: encoder.encode(snapshot)) == snapshot)
    }

    // MARK: - The watch's sensor log arriving on the phone

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func incomingFile(named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("log".utf8).write(to: url)
        return url
    }

    private let logMetadata: [String: Any] = [WatchSensorLogTransfer.metadataKey: true]

    @Test func sensorLogIsKeptNewestFirst() throws {
        let incoming = try temporaryDirectory()
        let inbox = try temporaryDirectory().appendingPathComponent("inbox", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: incoming) }
        defer { try? FileManager.default.removeItem(at: inbox.deletingLastPathComponent()) }

        let older = WatchSensorLogTransfer.fileName(takenAt: minutesAgo(60))
        let newer = WatchSensorLogTransfer.fileName(takenAt: minutesAgo(5))
        for name in [older, newer] {
            WatchSensorLogTransfer.receive(fileAt: try incomingFile(named: name, in: incoming), metadata: logMetadata, inbox: inbox)
        }

        #expect(WatchSensorLogTransfer.receivedFiles(in: inbox).map { $0.lastPathComponent } == [newer, older])
    }

    @Test func sensorLogInboxKeepsOnlyTheNewestFew() throws {
        let incoming = try temporaryDirectory()
        let inbox = try temporaryDirectory().appendingPathComponent("inbox", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: incoming) }
        defer { try? FileManager.default.removeItem(at: inbox.deletingLastPathComponent()) }

        let names = (0..<(WatchSensorLogTransfer.keptFiles + 3)).map {
            WatchSensorLogTransfer.fileName(takenAt: minutesAgo(Double(100 - $0)))
        }
        for name in names {
            WatchSensorLogTransfer.receive(fileAt: try incomingFile(named: name, in: incoming), metadata: logMetadata, inbox: inbox)
        }

        let kept = WatchSensorLogTransfer.receivedFiles(in: inbox).map { $0.lastPathComponent }
        #expect(kept == Array(names.reversed().prefix(WatchSensorLogTransfer.keptFiles)))
    }

    /// The inbox ends up behind a share sheet, so it takes only what the
    /// watch says is its log and names like one.
    @Test func sensorLogInboxTakesNothingElse() throws {
        let incoming = try temporaryDirectory()
        let inbox = try temporaryDirectory().appendingPathComponent("inbox", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: incoming) }
        defer { try? FileManager.default.removeItem(at: inbox.deletingLastPathComponent()) }

        let goodName = WatchSensorLogTransfer.fileName(takenAt: now)
        WatchSensorLogTransfer.receive(fileAt: try incomingFile(named: goodName, in: incoming), metadata: nil, inbox: inbox)
        WatchSensorLogTransfer.receive(fileAt: try incomingFile(named: goodName, in: incoming), metadata: ["somethingElse": true], inbox: inbox)
        WatchSensorLogTransfer.receive(fileAt: try incomingFile(named: "appState.json", in: incoming), metadata: logMetadata, inbox: inbox)

        #expect(WatchSensorLogTransfer.receivedFiles(in: inbox).isEmpty)
    }
}
