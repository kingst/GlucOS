//
//  GlucoseAlertStorage.swift
//  BioKernel
//
//  Created by Sam King on 7/16/24.
//

import Foundation
import UserNotifications


public enum NotificationPermissions: String, Codable {
    case notDetermined = "notDetermined"
    case denied = "denied"
    case authorized = "authorized"
}

public enum GlucoseAlertState: String, Codable {
    case predictedHigh = "predictedHigh"
    case predictedLow = "predictedLow"
    case inRange = "inRange"
}

public struct GlucoseAlertSettings: Codable {
    let updatedAt: Date
    let enabled: Bool
    let highLevelMgDl: Double
    let highRepeatsSeconds: Double
    let lowLevelMgDl: Double
    let lowRepeatsSeconds: Double
    let alertState: GlucoseAlertState
    let alertString: String?
    let notificationsPermissions: NotificationPermissions
    
    static func defaults() -> GlucoseAlertSettings {
        let now = Date()
        return GlucoseAlertSettings(updatedAt: now, enabled: false, highLevelMgDl: 250, highRepeatsSeconds: 30.minutesToSeconds(), lowLevelMgDl: 70, lowRepeatsSeconds: 30.minutesToSeconds(), alertState: .inRange, alertString: nil, notificationsPermissions: .notDetermined)
    }
    
    func updated(enabled: Bool) -> GlucoseAlertSettings {
        return GlucoseAlertSettings(updatedAt: Date(), enabled: enabled, highLevelMgDl: self.highLevelMgDl, highRepeatsSeconds: self.highRepeatsSeconds, lowLevelMgDl: self.lowLevelMgDl, lowRepeatsSeconds: self.lowRepeatsSeconds, alertState: self.alertState, alertString: self.alertString, notificationsPermissions: self.notificationsPermissions)
    }
    func updated(highLevelMgDl: Double) -> GlucoseAlertSettings {
        return GlucoseAlertSettings(updatedAt: Date(), enabled: self.enabled, highLevelMgDl: highLevelMgDl, highRepeatsSeconds: self.highRepeatsSeconds, lowLevelMgDl: self.lowLevelMgDl, lowRepeatsSeconds: self.lowRepeatsSeconds, alertState: self.alertState, alertString: self.alertString, notificationsPermissions: self.notificationsPermissions)
    }
    func updated(highRepeatsSeconds: Double) -> GlucoseAlertSettings {
        return GlucoseAlertSettings(updatedAt: Date(), enabled: self.enabled, highLevelMgDl: self.highLevelMgDl, highRepeatsSeconds: highRepeatsSeconds, lowLevelMgDl: self.lowLevelMgDl, lowRepeatsSeconds: self.lowRepeatsSeconds, alertState: self.alertState, alertString: self.alertString, notificationsPermissions: self.notificationsPermissions)
    }
    func updated(lowLevelMgDl: Double) -> GlucoseAlertSettings {
        return GlucoseAlertSettings(updatedAt: Date(), enabled: self.enabled, highLevelMgDl: self.highLevelMgDl, highRepeatsSeconds: self.highRepeatsSeconds, lowLevelMgDl: lowLevelMgDl, lowRepeatsSeconds: self.lowRepeatsSeconds, alertState: self.alertState, alertString: self.alertString, notificationsPermissions: self.notificationsPermissions)
    }
    func updated(lowRepeatsSeconds: Double) -> GlucoseAlertSettings {
        return GlucoseAlertSettings(updatedAt: Date(), enabled: self.enabled, highLevelMgDl: self.highLevelMgDl, highRepeatsSeconds: self.highRepeatsSeconds, lowLevelMgDl: self.lowLevelMgDl, lowRepeatsSeconds: lowRepeatsSeconds, alertState: self.alertState, alertString: self.alertString, notificationsPermissions: self.notificationsPermissions)
    }
    func updated(alertState: GlucoseAlertState, alertString: String?) -> GlucoseAlertSettings {
        return GlucoseAlertSettings(updatedAt: Date(), enabled: self.enabled, highLevelMgDl: self.highLevelMgDl, highRepeatsSeconds: self.highRepeatsSeconds, lowLevelMgDl: self.lowLevelMgDl, lowRepeatsSeconds: self.lowRepeatsSeconds, alertState: alertState, alertString: alertString, notificationsPermissions: self.notificationsPermissions)
    }
    func updated(notificationsPermissions: NotificationPermissions) -> GlucoseAlertSettings {
        return GlucoseAlertSettings(updatedAt: Date(), enabled: self.enabled, highLevelMgDl: self.highLevelMgDl, highRepeatsSeconds: self.highRepeatsSeconds, lowLevelMgDl: self.lowLevelMgDl, lowRepeatsSeconds: self.lowRepeatsSeconds, alertState: self.alertState, alertString: self.alertString, notificationsPermissions: notificationsPermissions)
    }
    
    func nextState(predictedGlucose: Double) -> GlucoseAlertState {
        switch (predictedGlucose) {
        case _ where predictedGlucose >= self.highLevelMgDl:
            return .predictedHigh
        case _ where predictedGlucose <= self.lowLevelMgDl:
            return .predictedLow
        default:
            return .inRange
        }
    }
}

struct NotificationState: Codable {
    var id: String?
    var sentAt: Date?

    static let none = NotificationState(id: nil, sentAt: nil)
}

@MainActor
public protocol GlucoseAlertStorage {
    func viewModel() -> GlucoseAlertsViewModel
    func update(enabled: Bool)
    func update(highLevelMgDl: Double)
    func update(highRepeatsSeconds: Double)
    func update(lowLevelMgDl: Double)
    func update(lowRepeatsSeconds: Double)
    func update(notificationsPermissions: NotificationPermissions)
    func onNewGlucoseValue() async
    func isInRange(glucose: Double) -> Bool
    /// The user's own low alert level.
    ///
    /// Exposed because meal dosing reads back the same threshold rather than
    /// picking one of its own: run-to-run adaptation asks "was a low predicted
    /// after this meal", and the only defensible answer to that is the
    /// prediction that would have notified the user at the time. A second
    /// constant here would mean the algorithm learning from lows the user never
    /// saw, or ignoring ones they did.
    func lowAlertLevelMgDl() -> Double
    /// The settings as they stand, for the watch: when the phone is away it
    /// alerts on its own readings with the same levels and repeat intervals
    /// (dev/backlog/direct-g7-watch.md section 4.4).
    func settings() -> GlucoseAlertSettings
}

@MainActor
class PredictiveGlucoseAlertStorage: GlucoseAlertStorage {
    lazy var alertViewModel: GlucoseAlertsViewModel = GlucoseAlertsViewModel(glucoseAlertsService: self)
    var glucoseAlertSettings: GlucoseAlertSettings
    var storage: StoredObject
    var notificationStateStorage: StoredObject
    var notificationState: NotificationState

    private let glucoseStorage: GlucoseStorage
    private let physiologicalModels: PhysiologicalModels

    init(
        storedObjectFactory: StoredObject.Type,
        glucoseStorage: GlucoseStorage,
        physiologicalModels: PhysiologicalModels
    ) {
        let storage = storedObjectFactory.create(fileName: "glucose_alerts.json")
        let notificationStateStorage = storedObjectFactory.create(fileName: "glucose_alert_notification_state.json")
        self.storage = storage
        self.notificationStateStorage = notificationStateStorage
        self.glucoseStorage = glucoseStorage
        self.physiologicalModels = physiologicalModels
        let settings = (try? storage.read()) ?? GlucoseAlertSettings.defaults()
        glucoseAlertSettings = settings
        notificationState = (try? notificationStateStorage.read()) ?? .none
        DispatchQueue.main.async { [weak self] in
            self?.alertViewModel.update(settings: settings, predictedGlucose: nil)
        }
    }
    func viewModel() -> GlucoseAlertsViewModel {
        return alertViewModel
    }
    
    func isInRange(glucose: Double) -> Bool {
        return glucoseAlertSettings.highLevelMgDl >= glucose && glucose >= glucoseAlertSettings.lowLevelMgDl
    }

    func lowAlertLevelMgDl() -> Double {
        return glucoseAlertSettings.lowLevelMgDl
    }

    func settings() -> GlucoseAlertSettings {
        return glucoseAlertSettings
    }
    
    func clearCurrentNotification() {
        guard let notificationId = notificationState.id else { return }
        NotificationManager.shared.removeDeliveredNotification(withIdentifier: notificationId)
        setNotificationState(.none)
    }

    func scheduleNotification(at: Date, alertString: String) {
        clearCurrentNotification()
        print("NOTIF: schedule notification")
        let notificationId = NotificationManager.shared.scheduleNotification(title: "BeaGL Alert", body: alertString, timeInterval: 10)
        setNotificationState(NotificationState(id: notificationId, sentAt: at))
    }

    func updateNotification(alertString: String) {
        guard let notificationId = notificationState.id else { return }
        NotificationManager.shared.updateDeliveredNotification(withIdentifier: notificationId, newBody: alertString)
    }

    func updateNotification(at: Date, currentState: GlucoseAlertState, nextState: GlucoseAlertState, alertString: String?) -> Bool {
        let alertString = alertString ?? "Your glucose is in range"

        // add a minute to deal with sensor timing noise, etc
        let duration = (notificationState.sentAt.map({ at.timeIntervalSince($0) }) ?? 24.hoursToSeconds()) + 1.minutesToSeconds()
        print("NOTIF: duration \(duration.secondsToMinutes())m")
        switch(currentState, nextState) {
        case (_, .inRange):
            print("NOTIF: in range, clear notifications")
            clearCurrentNotification()
            return false
        case (.predictedHigh, .predictedHigh):
            if duration > glucoseAlertSettings.highRepeatsSeconds {
                print("NOTIF: repeat notification for high")
                scheduleNotification(at: at, alertString: alertString)
                return true
            } else {
                print("NOTIF: update prediction for high")
                updateNotification(alertString: alertString)
                return false
            }
        case (.predictedLow, .predictedHigh), (.inRange, .predictedHigh):
            scheduleNotification(at: at, alertString: alertString)
            print("NOTIF: high state transition, send notification")
            return true
        case (.predictedLow, .predictedLow):
            if duration > glucoseAlertSettings.lowRepeatsSeconds {
                print("NOTIF: repeat notification for low")
                scheduleNotification(at: at, alertString: alertString)
                return true
            } else {
                print("NOTIF: update prediction for low")
                updateNotification(alertString: alertString)
                return false
            }
        case (.predictedHigh, .predictedLow), (.inRange, .predictedLow):
            print("NOTIF: low state transition, send notification")
            scheduleNotification(at: at, alertString: alertString)
            return true
        }
    }
    
    func createAlertString(predictedGlucose: Double) -> String {
        let glucose = Int(predictedGlucose.rounded())
        switch (glucose) {
        case 400...:
            return "Your glucose is predicted to be above 400 mg/dl"
        case ...39:
            return "Your glucose is predicted to be below 40 mg/dl"
        default:
            return "Your glucose is predicted to be \(glucose) mg/dl in 15 min."
        }
    }
    
    func onNewGlucoseValue() async {
        let now = Date()
        guard let mostRecentGlucose = await glucoseStorage.lastReading()?.quantity.doubleValue(for: .milligramsPerDeciliter) else { return }
        let predictedGlucose = await physiologicalModels.predictGlucoseIn15Minutes(from: now) ?? mostRecentGlucose
        let currentState = glucoseAlertSettings.alertState
        let nextState = glucoseAlertSettings.nextState(predictedGlucose: predictedGlucose)
        
        let alertString = nextState == .inRange ? nil : createAlertString(predictedGlucose: predictedGlucose)
        if glucoseAlertSettings.enabled {
            let _ = updateNotification(at: now, currentState: currentState, nextState: nextState, alertString: alertString)
        } else {
            // alerts are disabled: don't deliver notifications, but keep tracking
            // alertState so the state machine is current if the user re-enables
            clearCurrentNotification()
        }

        let newSettings = glucoseAlertSettings.updated(alertState: nextState, alertString: alertString)
        update(alertSettings: newSettings)
        
        print("Predicted: \(predictedGlucose)")
        
        DispatchQueue.main.async {
            self.alertViewModel.update(settings: newSettings, predictedGlucose: predictedGlucose)
        }
    }
    
    func update(enabled: Bool) {
        if !enabled {
            clearCurrentNotification()
        }
        update(alertSettings: glucoseAlertSettings.updated(enabled: enabled))
    }
    func update(highLevelMgDl: Double) {
        update(alertSettings: glucoseAlertSettings.updated(highLevelMgDl: highLevelMgDl))
    }
    func update(highRepeatsSeconds: Double) {
        update(alertSettings: glucoseAlertSettings.updated(highRepeatsSeconds: highRepeatsSeconds))
    }
    func update(lowLevelMgDl: Double) {
        update(alertSettings: glucoseAlertSettings.updated(lowLevelMgDl: lowLevelMgDl))
    }
    func update(lowRepeatsSeconds: Double) {
        update(alertSettings: glucoseAlertSettings.updated(lowRepeatsSeconds: lowRepeatsSeconds))
    }
    func update(notificationsPermissions: NotificationPermissions) {
        update(alertSettings: glucoseAlertSettings.updated(notificationsPermissions: notificationsPermissions))
    }
    private func update(alertSettings: GlucoseAlertSettings) {
        self.glucoseAlertSettings = alertSettings
        do {
            try storage.write(alertSettings)
        } catch {
            print("Could not write glucose alert settings to disk")
        }
    }

    private func setNotificationState(_ state: NotificationState) {
        self.notificationState = state
        do {
            try notificationStateStorage.write(state)
        } catch {
            print("Could not write notification state to disk")
        }
    }
}
