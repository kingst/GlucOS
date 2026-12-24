//
//  WatchCommsService.swift
//  BioKernel
//
//  Created by Sam King on 12/10/24.
//

import Foundation

public protocol WatchComms {
    func updateAppContext() async
}

class LocalWatchComms: WatchComms, SessionCommands {
    private let glucoseStorage: GlucoseStorage
    private let insulinStorage: InsulinStorage
    private let physiologicalModels: PhysiologicalModels
    private let glucoseAlertsService: @MainActor () -> GlucoseAlertStorage
    /// What the watch needs to read the CGM itself, read off the CGM manager.
    /// A closure because `DeviceDataManager` is built after this.
    private let sensorShare: @MainActor () -> WatchSensorShare

    init(
        glucoseStorage: GlucoseStorage,
        insulinStorage: InsulinStorage,
        physiologicalModels: PhysiologicalModels,
        glucoseAlertsService: @MainActor @escaping () -> GlucoseAlertStorage,
        sensorShare: @MainActor @escaping () -> WatchSensorShare
    ) {
        self.glucoseStorage = glucoseStorage
        self.insulinStorage = insulinStorage
        self.physiologicalModels = physiologicalModels
        self.glucoseAlertsService = glucoseAlertsService
        self.sensorShare = sensorShare
    }

    func updateAppContext() async {
        let now = Date()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970

        // The sensor configuration and the alert levels go out whether or not
        // there is glucose to send: right after a new sensor is paired there
        // may be no reading in the window, and that is exactly when the watch
        // needs the new configuration (dev/backlog/direct-g7-watch.md, Phase 1).
        let (share, alertSettings) = await MainActor.run { (sensorShare(), glucoseAlertsService().settings()) }
        var context: [String: Any] = [PayloadKeys.timestamp: now]
        context.merge(share.payload) { _, new in new }
        let alerts = StateGlucoseAlerts(
            enabled: alertSettings.enabled,
            lowLevelMgDl: alertSettings.lowLevelMgDl,
            highLevelMgDl: alertSettings.highLevelMgDl,
            lowRepeatsSeconds: alertSettings.lowRepeatsSeconds,
            highRepeatsSeconds: alertSettings.highRepeatsSeconds
        )
        if let alertsData = try? encoder.encode(alerts) {
            context[PayloadKeys.glucoseAlertsData] = alertsData
        } else {
            assertionFailure("Could not encode glucose alert settings")
        }

        let glucose = await glucoseStorage.readingsBetween(startDate: now - 3.hoursToSeconds(), endDate: now).map { StateGlucoseReadings(at: $0.date, glucoseReadingInMgDl: $0.quantity.doubleValue(for: .milligramsPerDeciliter), trend: $0.trend?.symbol) }
        if let mostRecentReading = glucose.last {
            let prediction = await (physiologicalModels.predictGlucoseIn15Minutes(from: now) ?? mostRecentReading.glucoseReadingInMgDl).clamp(low: 40.0, high: 400.0)
            let insulinOnBoard = await insulinStorage.insulinOnBoard(at: now)
            guard let glucoseReadingData = try? encoder.encode(glucose) else {
                assertionFailure("Could not encode glucose readings")
                return
            }
            let isPredictedGlucoseInRange = await MainActor.run { glucoseAlertsService().isInRange(glucose: prediction) }

            context[PayloadKeys.glucoseReadingsData] = glucoseReadingData
            context[PayloadKeys.predictedGlucose] = prediction
            context[PayloadKeys.isPredictedGlucoseInRange] = isPredictedGlucoseInRange
            context[PayloadKeys.insulinOnBoard] = insulinOnBoard
        }

        updateAppContext(context)
    }
}
