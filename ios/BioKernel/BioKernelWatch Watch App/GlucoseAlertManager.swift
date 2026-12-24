//
//  GlucoseAlertManager.swift
//  BioKernelWatch Watch App
//
//  Created by Sam King on 1/2/25.
//

import Foundation
import UserNotifications
import WatchKit

@MainActor
class GlucoseAlertManager {
    // Weak reference to avoid retain cycles
    private weak var workoutManager: WorkoutManager?

    /// One identifier for every alert on the watch's own readings, so a newer
    /// one replaces the one already on the wrist.
    private static let ownReadingNotificationIdentifier = "com.getgrowthmetrics.BioKernel.watchkitapp.ownReadingAlert"
    /// Persisted because watchOS routinely relaunches the app between two
    /// readings, and a relaunch must neither repeat an alert nor forget one.
    private let ownAlertStorage = StoredJsonObject.create(fileName: "ownReadingAlertState.json")
    private var ownAlertState: OwnReadingAlertState
    
    init(workoutManager: WorkoutManager) {
        self.workoutManager = workoutManager
        let stored: OwnReadingAlertState? = try? ownAlertStorage.read()
        self.ownAlertState = stored ?? .quiet
    }
    
    // Called by StateViewModel when context updates
    //
    // Note: this haptic alert fires on any in-range -> out-of-range transition
    // during a workout, regardless of the phone's glucose alerts enabled
    // setting (isPredictedGlucoseInRange only reflects the thresholds).
    func handleStateUpdate(oldState: BioKernelState?, newState: BioKernelState) {
        // The phone is back in touch and alerts on its own predictions, so
        // whatever the watch raised from its own readings is withdrawn.
        if WatchGlucoseDisplay.isPhoneContextFresh(phoneTimestamp: newState.timestamp, now: Date()) {
            standDownOwnReadingAlert()
        }

        guard let oldState = oldState,
              oldState.isPredictedGlucoseInRange == true && newState.isPredictedGlucoseInRange == false,
              workoutManager?.running == true else {
            return
        }
        
        triggerAlert()
    }

    // MARK: - Alerts on the watch's own readings

    /// Called by StateViewModel for each new reading the watch took itself.
    ///
    /// With the phone away there is no prediction, so the watch compares the
    /// reading itself against the phone's two alert levels
    /// (dev/backlog/direct-g7-watch.md section 4.4). During a workout that is
    /// the same wrist tap the phone's prediction gets, on the crossing only.
    /// Otherwise it is a notification, repeated on the phone's intervals.
    func handleOwnReading(
        _ reading: StateGlucoseReadings,
        alerts: StateGlucoseAlerts?,
        phoneTimestamp: Date?,
        now: Date = Date()
    ) {
        let isWorkoutRunning = workoutManager?.running == true
        let decision = WatchGlucoseDisplay.ownReadingAlert(
            reading: reading,
            previous: ownAlertState,
            alerts: alerts,
            phoneTimestamp: phoneTimestamp,
            isWorkoutRunning: isWorkoutRunning,
            now: now
        )
        setOwnAlertState(decision.next)

        switch decision.action {
        case .none:
            break
        case .clear:
            removeOwnReadingNotification()
        case .alert(let range, let isRepeat):
            if isWorkoutRunning {
                if !isRepeat { triggerAlert() }
            } else {
                notify(range: range, reading: reading, phoneTimestamp: phoneTimestamp, now: now)
                // Felt at once while the app is running; the notification may
                // wait for the screen.
                triggerAlert()
            }
        }
    }

    /// The watch let go of the sensor: it has no readings of its own to alert
    /// on any more.
    func ownReadingsStopped() {
        standDownOwnReadingAlert()
    }

    /// Asks once, with the app on screen. Without it the watch can only tap
    /// the wrist during a workout.
    func requestNotificationAuthorizationIfNeeded() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
                print("Watch notifications authorized: \(granted) error: \(String(describing: error))")
            }
        }
    }

    private func standDownOwnReadingAlert() {
        if ownAlertState.alertedAt != nil {
            removeOwnReadingNotification()
        }
        setOwnAlertState(.quiet)
    }

    private func setOwnAlertState(_ state: OwnReadingAlertState) {
        guard state != ownAlertState else { return }
        ownAlertState = state
        do {
            try ownAlertStorage.write(state)
        } catch {
            print("unable to store the own-reading alert state: \(error)")
        }
    }

    private func notify(range: WatchGlucoseRange, reading: StateGlucoseReadings, phoneTimestamp: Date?, now: Date) {
        let content = UNMutableNotificationContent()
        // The phone's own alert title.
        content.title = "BeaGL Alert"
        let glucose = Int(reading.glucoseReadingInMgDl.rounded())
        let level = range == .low ? "low" : "high"
        // Says why this came from the watch: nothing is predicting, and
        // possibly nothing is dosing either.
        let phone: String
        if let phoneTimestamp {
            phone = "No update from your phone in \(Int(now.timeIntervalSince(phoneTimestamp).secondsToMinutes())) min."
        } else {
            phone = "No update from your phone."
        }
        content.body = "Your glucose is \(level): \(glucose) mg/dl. \(phone)"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: Self.ownReadingNotificationIdentifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                print("Could not post the own-reading alert: \(error)")
            }
        }
    }

    private func removeOwnReadingNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.ownReadingNotificationIdentifier])
        center.removeDeliveredNotifications(withIdentifiers: [Self.ownReadingNotificationIdentifier])
    }
    
    private func triggerAlert() {
        // Play haptic sequence
        DispatchQueue.main.async {
            // First play success haptic
            WKInterfaceDevice.current().play(.success)
            
            // Then play notification haptic after a short delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                WKInterfaceDevice.current().play(.notification)
            }
        }
    }
}
