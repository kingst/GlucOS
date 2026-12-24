//
//  WatchGlucoseDisplay.swift
//  BioKernel
//
//  The rules the watch follows once it can read the sensor itself
//  (dev/backlog/direct-g7-watch.md sections 4.3 and 4.4): which glucose it
//  shows, what goes in the chart, when the phone's numbers are too old to
//  show, and when its own reading is worth an alert.
//
//  Pure functions over the shared payload types, with no WatchKit and no
//  LoopKit, so the phone's unit tests cover them without a watch test target.
//

import Foundation

/// Where the glucose value on the watch came from.
enum WatchGlucoseSource: String, Codable, Equatable {
    /// The watch's own session with the sensor.
    case watch
    /// The phone's last application context.
    case phone
}

/// A reading compared against the phone's two alert levels.
enum WatchGlucoseRange: String, Codable, Equatable {
    case low
    case inRange
    case high
}

extension StateGlucoseAlerts {
    /// The same comparison the phone makes in `GlucoseAlertSettings.nextState`,
    /// so a value alerts on the watch exactly when it would on the phone.
    func range(forGlucoseInMgDl glucose: Double) -> WatchGlucoseRange {
        if glucose >= highLevelMgDl { return .high }
        if glucose <= lowLevelMgDl { return .low }
        return .inRange
    }
}

/// What the watch's own session with the sensor is doing, for the glucose
/// view.
struct WatchSensorStatus: Equatable {
    /// The watch holds a session of its own with the sensor.
    var isReadingDirectly = false
    /// Why the watch has no reading of its own, when that is something to act
    /// on or to wait for. nil while readings are coming.
    var message: Message?

    enum Message: Equatable {
        /// The phone eavesdrops on the Dexcom app and has not been given this
        /// sensor's 4-digit code.
        case sensorCodeNeeded
        /// The Bluetooth pairing request only appears with the app on screen.
        case pairing
        case warmup(endsAt: Date?)
        /// The sensor is withholding its reading (the G7 app's "Sensor
        /// issue"); its next good one clears it.
        case sensorIssue
        case sensorFailed
        case sensorExpired

        func text(now: Date) -> String {
            switch self {
            case .sensorCodeNeeded: return "Sensor code needed"
            case .pairing: return "Pairing: keep BioKernel open"
            case .warmup(let endsAt):
                guard let endsAt, endsAt > now else { return "Warmup" }
                return "Warmup \(Int((endsAt.timeIntervalSince(now) / 60).rounded(.up)))m"
            case .sensorIssue: return "Sensor issue"
            case .sensorFailed: return "Sensor failed"
            case .sensorExpired: return "Sensor expired"
            }
        }
    }
}

/// What the watch last decided about alerting on its own readings. Persisted,
/// because the watch app is routinely relaunched between two readings.
struct OwnReadingAlertState: Codable, Equatable {
    /// Where the last own reading the watch alerted on sat.
    var range: WatchGlucoseRange
    /// When the watch last alerted during this out-of-range stretch.
    var alertedAt: Date?

    static let quiet = OwnReadingAlertState(range: .inRange, alertedAt: nil)
}

enum OwnReadingAlertAction: Equatable {
    case none
    /// The reading is back in range, or the phone took over: withdraw what was
    /// shown.
    case clear
    /// `isRepeat` is false when the reading just moved out of range or from
    /// one side to the other, true when it is still out on the same side and
    /// the phone's repeat interval has passed.
    case alert(WatchGlucoseRange, isRepeat: Bool)
}

enum WatchGlucoseDisplay {
    /// The watch's own newest reading is shown while it is this fresh: one
    /// 5-minute cycle and 30 s of slack.
    static let ownReadingFreshFor: TimeInterval = 5 * 60 + 30
    /// ...and after that for as long as it is newer than the phone's newest by
    /// more than this.
    static let ownNewerThanPhoneBy: TimeInterval = 60
    /// The phone's copy of a reading is stamped a few seconds apart from the
    /// watch's. Two readings this close together are the same reading.
    static let sameReadingWindow: TimeInterval = 150
    /// Insulin on board and the prediction are computed on the phone. Past
    /// this age they are not shown, which is also the signal that nothing is
    /// dosing: the watch reading glucose does not mean the loop is running.
    static let phoneContextFreshFor: TimeInterval = 10 * 60
    /// How much of its own history the watch keeps: the widest span the chart
    /// shows.
    static let ownReadingsKeptFor: TimeInterval = 12 * 60 * 60
    /// A reading older than this is history (a backfill), not news, and never
    /// alerts.
    static let alertableReadingAge: TimeInterval = 12 * 60

    // MARK: - Which reading is shown

    /// Show the watch's own reading while it is fresh, or while it is newer
    /// than the phone's newest by more than a minute; otherwise the phone's.
    /// nil when there is no reading at all.
    static func source(ownNewest: Date?, phoneNewest: Date?, now: Date) -> WatchGlucoseSource? {
        guard let ownNewest else { return phoneNewest == nil ? nil : .phone }
        guard let phoneNewest else { return .watch }
        if now.timeIntervalSince(ownNewest) < ownReadingFreshFor { return .watch }
        if ownNewest > phoneNewest.addingTimeInterval(ownNewerThanPhoneBy) { return .watch }
        return .phone
    }

    static func newest(_ readings: [StateGlucoseReadings]) -> StateGlucoseReadings? {
        readings.max(by: { $0.at < $1.at })
    }

    /// The reading for the big number, and whose it is.
    static func shownReading(
        own: [StateGlucoseReadings],
        phone: [StateGlucoseReadings],
        now: Date
    ) -> (reading: StateGlucoseReadings, source: WatchGlucoseSource)? {
        let ownNewest = newest(own)
        let phoneNewest = newest(phone)
        switch source(ownNewest: ownNewest?.at, phoneNewest: phoneNewest?.at, now: now) {
        case .watch: return ownNewest.map { ($0, .watch) }
        case .phone: return phoneNewest.map { ($0, .phone) }
        case nil: return nil
        }
    }

    // MARK: - The chart

    /// The watch's own readings, plus the phone's where the watch has none,
    /// oldest first.
    static func chartReadings(own: [StateGlucoseReadings], phone: [StateGlucoseReadings]) -> [StateGlucoseReadings] {
        let phoneOnly = phone.filter { phoneReading in
            !own.contains { abs($0.at.timeIntervalSince(phoneReading.at)) < sameReadingWindow }
        }
        return (phoneOnly + own).sorted { $0.at < $1.at }
    }

    /// Adds new readings from the sensor to the watch's own history: drops
    /// ones it already has, keeps the list oldest first and trims it to
    /// `ownReadingsKeptFor`.
    static func merging(
        _ existing: [StateGlucoseReadings],
        with new: [StateGlucoseReadings],
        now: Date
    ) -> [StateGlucoseReadings] {
        var merged = existing
        for reading in new where !merged.contains(where: { abs($0.at.timeIntervalSince(reading.at)) < 60 }) {
            merged.append(reading)
        }
        let cutoff = now.addingTimeInterval(-ownReadingsKeptFor)
        return merged.filter { $0.at >= cutoff }.sorted { $0.at < $1.at }
    }

    // MARK: - The phone's numbers

    /// Whether insulin on board and the prediction are recent enough to show.
    static func isPhoneContextFresh(phoneTimestamp: Date?, now: Date) -> Bool {
        guard let phoneTimestamp else { return false }
        return now.timeIntervalSince(phoneTimestamp) < phoneContextFreshFor
    }

    // MARK: - Alerts on the watch's own readings

    /// Decides whether a reading the watch took itself is worth an alert.
    ///
    /// The watch speaks up only while the phone is away. A phone whose context
    /// is fresh is predicting and alerting on every reading it has, so the
    /// watch stays quiet and forgets its own state; the first out-of-range
    /// reading after the phone goes stale then counts as news.
    ///
    /// `alerts.enabled` gates notifications but not a running workout, where
    /// the watch has always tapped the wrist regardless of that switch (see
    /// `GlucoseAlertManager.handleStateUpdate`).
    static func ownReadingAlert(
        reading: StateGlucoseReadings,
        previous: OwnReadingAlertState,
        alerts: StateGlucoseAlerts?,
        phoneTimestamp: Date?,
        isWorkoutRunning: Bool,
        now: Date
    ) -> (action: OwnReadingAlertAction, next: OwnReadingAlertState) {
        let wasShowing = previous.alertedAt != nil
        let standDown: (action: OwnReadingAlertAction, next: OwnReadingAlertState) =
            (wasShowing ? .clear : .none, .quiet)

        guard let alerts, alerts.enabled || isWorkoutRunning else { return standDown }
        guard !isPhoneContextFresh(phoneTimestamp: phoneTimestamp, now: now) else { return standDown }
        // Old news changes nothing: neither an alert nor an all-clear.
        guard now.timeIntervalSince(reading.at) < alertableReadingAge else { return (.none, previous) }

        let range = alerts.range(forGlucoseInMgDl: reading.glucoseReadingInMgDl)
        guard range != .inRange else { return standDown }

        let alertNow = OwnReadingAlertState(range: range, alertedAt: now)
        guard range == previous.range, let alertedAt = previous.alertedAt else {
            return (.alert(range, isRepeat: false), alertNow)
        }
        let repeatsEvery = range == .low ? alerts.lowRepeatsSeconds : alerts.highRepeatsSeconds
        // The phone adds the same minute, for sensor timing noise.
        if now.timeIntervalSince(alertedAt) + 60 > repeatsEvery {
            return (.alert(range, isRepeat: true), alertNow)
        }
        return (.none, previous)
    }
}
