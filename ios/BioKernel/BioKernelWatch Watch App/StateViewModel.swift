//
//  StateViewModel.swift
//  BioKernelWatch Watch App
//
//  Created by Sam King on 12/10/24.
//

import Foundation
import SwiftUI

@MainActor
class StateViewModel: ObservableObject, SessionUpdateDelegate {
    let alertManager: GlucoseAlertManager
    /// nil in previews, which have no watch face to feed.
    private let complication: WatchComplicationPublisher?
    
    let storage = StoredJsonObject.create(fileName: "appState.json")
    /// The watch's own readings, kept across the relaunches watchOS makes
    /// between two readings. Glucose only: the sensor's configuration and key
    /// stay out of these files (dev/backlog/direct-g7-watch.md, Phase 3).
    private let ownReadingsStorage = StoredJsonObject.create(fileName: "ownReadings.json")

    func contextDidUpdate(_ context: BioKernelState) {
        print("WC: StateViewModel: contextDidUpdate")
        do {
            try storage.write(context)
        } catch {
            print("unable to store app context: \(error)")
        }
        alertManager.handleStateUpdate(oldState: appState, newState: context)
        appState = context
        publishComplication()
    }
    
    init(alertManager: GlucoseAlertManager, complication: WatchComplicationPublisher?) {
        self.alertManager = alertManager
        self.complication = complication
        appState = try? storage.read()
        let stored: [StateGlucoseReadings] = (try? ownReadingsStorage.read()) ?? []
        ownReadings = WatchGlucoseDisplay.merging(stored, with: [], now: Date())
        publishComplication()
    }
    
    @Published var appState: BioKernelState? = nil
    /// Readings from the watch's own session with the sensor, oldest first.
    /// For this screen only: they are never sent to the phone, and the loop
    /// never sees them.
    @Published private(set) var ownReadings: [StateGlucoseReadings] = []
    @Published private(set) var sensorStatus = WatchSensorStatus()

    private func setOwnReadings(_ readings: [StateGlucoseReadings]) {
        ownReadings = readings
        do {
            try ownReadingsStorage.write(readings)
        } catch {
            print("unable to store the watch's own readings: \(error)")
        }
        publishComplication()
    }

    /// The watch face shows what this page shows: the same reading, picked by
    /// the same rule, whichever of the watch and the phone it came from.
    private func publishComplication() {
        let snapshot = shownReading().map { WatchComplicationSnapshot(reading: $0.reading, source: $0.source) }
        complication?.publish(snapshot)
    }
}

// MARK: - What the views show

extension StateViewModel {
    /// The reading for the big number and whose it is: the watch's own while
    /// it is fresh or the newer one, otherwise the phone's.
    func shownReading(now: Date = Date()) -> (reading: StateGlucoseReadings, source: WatchGlucoseSource)? {
        return WatchGlucoseDisplay.shownReading(own: ownReadings, phone: appState?.glucoseReadings ?? [], now: now)
    }

    /// The watch's own readings, plus the phone's where the watch has none.
    func chartReadings() -> [StateGlucoseReadings] {
        return WatchGlucoseDisplay.chartReadings(own: ownReadings, phone: appState?.glucoseReadings ?? [])
    }

    /// Whether the phone's insulin on board and prediction are recent enough
    /// to show.
    func isPhoneContextFresh(now: Date = Date()) -> Bool {
        return WatchGlucoseDisplay.isPhoneContextFresh(phoneTimestamp: appState?.timestamp, now: now)
    }
}

// MARK: - The watch's own session with the sensor

extension StateViewModel: WatchCGMHostDelegate {
    func watchCGMHost(_ host: WatchCGMHost, didRead readings: [StateGlucoseReadings]) {
        let now = Date()
        setOwnReadings(WatchGlucoseDisplay.merging(ownReadings, with: readings, now: now))
        if let newest = WatchGlucoseDisplay.newest(readings) {
            alertManager.handleOwnReading(
                newest,
                alerts: appState?.glucoseAlerts,
                phoneTimestamp: appState?.timestamp,
                now: now
            )
        }
    }

    func watchCGMHostDidStopReading(_ host: WatchCGMHost) {
        setOwnReadings([])
        alertManager.ownReadingsStopped()
    }

    func watchCGMHost(_ host: WatchCGMHost, didUpdate status: WatchSensorStatus) {
        sensorStatus = status
    }
}

extension StateGlucoseReadings {
    func minutesOld(now: Date = Date()) -> Int {
        return Int(now.timeIntervalSince(at).secondsToMinutes())
    }

    func ageColor(now: Date = Date()) -> Color {
        let minutes = minutesOld(now: now)
        if minutes < 6 {
            return .green
        } else if minutes < 12 {
            return .yellow
        } else {
            return .red
        }
    }

    var glucoseString: String {
        return "\(String(format: "%0.0f", glucoseReadingInMgDl))\(trend ?? "")"
    }
}

// Create a preview state with realistic glucose values
extension StateViewModel {
    static func preview(alertManager: GlucoseAlertManager) -> StateViewModel {
        let model = StateViewModel(alertManager: alertManager, complication: nil)
        model.appState = BioKernelState.preview()
        return model
    }
}
