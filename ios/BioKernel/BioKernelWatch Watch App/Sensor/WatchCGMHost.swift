//
//  WatchCGMHost.swift
//  BioKernelWatch Watch App
//
//  Reads the phone's G7 directly from the watch, in the sensor's separate
//  watch display slot, while the phone shares its configuration (the CGM's
//  "Read on Apple Watch" switch). See dev/backlog/direct-g7-watch.md.
//
//  A port of Trio's WatchCGMHost (Trio PR #1809, itself modelled on
//  LoopKit/Loop#2545), cut down to the one CGM BioKernel shares and built by
//  constructor like the rest of the watch app instead of as a singleton.
//
//  What this host owes the kit (section 3.3 of the scope doc):
//    - a manager at every launch, background relaunches included, so the
//      Bluetooth restore identifier is claimed;
//    - only ever one manager: a second Bluetooth central would share the
//      restore identifier and never power on;
//    - the manager's state saved whenever it changes;
//    - a wake that is not the sensor's own turned into `recheckAcquisition()`.
//
//  What it deliberately does not do (section 6):
//    - send a reading anywhere but this watch's screen. The phone's loop
//      keeps its own sensor session as its only glucose input.
//    - calibrate. A calibration from the watch slot would change the readings
//      the phone doses on, so nothing here calls or exposes it.
//

import Foundation
import G7SensorKit
import LoopKit
import WatchKit

@MainActor
protocol WatchCGMHostDelegate: AnyObject {
    /// New readings from the watch's own session with the sensor.
    func watchCGMHost(_ host: WatchCGMHost, didRead readings: [StateGlucoseReadings])
    /// The watch let go of the sensor. What it read itself is no longer shown.
    func watchCGMHostDidStopReading(_ host: WatchCGMHost)
    /// What the watch's session is doing changed.
    func watchCGMHost(_ host: WatchCGMHost, didUpdate status: WatchSensorStatus)
}

@MainActor
final class WatchCGMHost {
    /// The only CGM whose export the watch can build a manager from.
    static let supportedManagerIdentifier = "G7CGMManager"
    private static let storageKey = "WatchCGMManager"
    /// A background refresh this long after each reading re-checks
    /// acquisition, in case watchOS froze the app before the kit lodged the
    /// next connect. Past the G7's 35 s tail clearance, so the connect it
    /// lodges never lands in the sensor's advertising tail.
    static let acquisitionBackstopDelay: TimeInterval = 60

    private(set) var status = WatchSensorStatus()

    private weak var delegate: WatchCGMHostDelegate?
    private let defaults: UserDefaults
    // Read from the kit's queues by the device log callback.
    nonisolated private let log: WatchSensorLog

    private var cgmManager: G7CGMManager?
    /// The export's `state` the manager follows. A different one is a new
    /// sensor or pairing code.
    private var builtFrom: [String: Any]?
    /// Letting go of the sensor, until the old manager has.
    private var removal: Task<Void, Never>?
    /// What the phone said while a removal was running, applied once it ends.
    private var shareDuringRemoval: WatchSensorShare?
    /// A pairing's Bluetooth bond never finished because the app was in the
    /// background. The kit raises it as an alert and retracts it on a reading.
    private var pairingUnfinished = false

    init(delegate: WatchCGMHostDelegate, log: WatchSensorLog, defaults: UserDefaults = .standard) {
        self.delegate = delegate
        self.log = log
        self.defaults = defaults
        restore()
    }

    // MARK: - Following the phone

    /// Any wake that is not the sensor's own: the app coming on screen, a
    /// background refresh, a message from the phone. The kit runs the same
    /// check it runs at launch and at Bluetooth power-on.
    func recheckAcquisition() {
        cgmManager?.fetchNewDataIfNeeded { _ in }
    }

    private func apply(_ share: WatchSensorShare) {
        // A second manager must never exist beside one still letting go.
        guard removal == nil else {
            shareDuringRemoval = share
            return
        }
        guard share.watchReadsSensor else {
            if cgmManager != nil {
                log.log("The phone stopped sharing its CGM; letting go of the sensor")
                startRemoval()
            }
            return
        }
        guard let data = share.sensorConfiguration, let configuration = Self.configuration(from: data) else {
            // Nothing to act on. What the watch already follows stands.
            log.log("The phone shares its CGM but sent no readable configuration")
            return
        }
        guard configuration.managerIdentifier == Self.supportedManagerIdentifier else {
            log.log("The phone's CGM (\(configuration.managerIdentifier)) can't be read from the watch")
            if cgmManager != nil { startRemoval() }
            return
        }
        guard let cgmManager else {
            build(from: configuration)
            return
        }
        if let builtFrom, WatchSensorShare.sameSensor(builtFrom, configuration.state) {
            recheckAcquisition()
            return
        }
        // In place, on the same manager and Bluetooth central.
        log.log("The phone's sensor or pairing code changed; following it on the same connection")
        cgmManager.adoptConfiguration(configuration)
        builtFrom = configuration.state
        pairingUnfinished = false
        save(cgmManager)
        updateStatus()
    }

    private static func configuration(from data: Data) -> SharedDeviceConfiguration? {
        guard let raw = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return SharedDeviceConfiguration(rawValue: raw)
    }

    // MARK: - The manager's life

    private func restore() {
        guard let raw = defaults.dictionary(forKey: Self.storageKey),
              raw["managerIdentifier"] as? String == Self.supportedManagerIdentifier,
              let rawState = raw["state"] as? CGMManager.RawStateValue,
              let manager = G7CGMManager(rawState: rawState) else {
            return
        }
        builtFrom = raw["builtFrom"] as? [String: Any]
        log.log("Restored the watch's CGM manager")
        install(manager)
    }

    private func build(from configuration: SharedDeviceConfiguration) {
        guard let manager = G7CGMManager(adopting: configuration, localState: nil) else {
            log.log("Could not build a CGM manager from the phone's configuration")
            return
        }
        log.log("Built the watch's CGM manager from the phone's configuration")
        builtFrom = configuration.state
        install(manager)
        save(manager)
    }

    private func install(_ manager: G7CGMManager) {
        manager.delegateQueue = .main
        manager.cgmManagerDelegate = self
        cgmManager = manager
        manager.addStatusObserver(self, queue: .main)
        updateStatus()
    }

    private func startRemoval() {
        removal = Task {
            await remove()
            removal = nil
            if let share = shareDuringRemoval {
                shareDuringRemoval = nil
                apply(share)
            }
        }
    }

    /// Returns once the manager has let go of the sensor.
    private func remove() async {
        guard let previous = cgmManager else { return }
        previous.cgmManagerDelegate = nil
        previous.removeStatusObserver(self)
        cgmManager = nil
        builtFrom = nil
        pairingUnfinished = false
        defaults.removeObject(forKey: Self.storageKey)
        updateStatus()
        delegate?.watchCGMHostDidStopReading(self)
        await previous.delete()
    }

    /// Saved as the phone saves a manager, plus the export it follows. This
    /// holds the pairing code and the watch's own key for the sensor, in the
    /// same storage class as the phone's manager state.
    private func save(_ manager: G7CGMManager) {
        var raw: [String: Any] = ["managerIdentifier": manager.pluginIdentifier, "state": manager.rawState]
        raw["builtFrom"] = builtFrom
        defaults.set(raw, forKey: Self.storageKey)
    }

    private func updateStatus() {
        var current = WatchSensorStatus()
        if let cgmManager {
            current = WatchSensorStatus(isReadingDirectly: true, message: statusMessage(for: cgmManager))
        }
        guard current != status else { return }
        status = current
        delegate?.watchCGMHost(self, didUpdate: current)
    }

    private func statusMessage(for cgmManager: G7CGMManager) -> WatchSensorStatus.Message? {
        // Known from what the phone handed over, without waiting for the kit
        // to find the sensor and discover it cannot authenticate: a phone that
        // eavesdrops on the Dexcom app has no code until the user types it in,
        // and drops the one it had when a new sensor starts.
        if let builtFrom, builtFrom["pairingCode"] == nil { return .sensorCodeNeeded }
        if pairingUnfinished { return .pairing }
        return cgmManager.watchStatusMessage
    }

    private func scheduleAcquisitionBackstop() {
        let log = self.log
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: Date(timeIntervalSinceNow: Self.acquisitionBackstopDelay),
            userInfo: nil
        ) { error in
            if let error {
                log.log("Could not schedule the acquisition backstop: \(error)")
            }
        }
    }

    /// The watch's own readings in the form the phone sends its own.
    static func readings(from samples: [NewGlucoseSample]) -> [StateGlucoseReadings] {
        return samples.filter { !$0.wasUserEntered }.map { sample in
            StateGlucoseReadings(
                at: sample.date,
                glucoseReadingInMgDl: sample.quantity.doubleValue(for: .milligramsPerDeciliter),
                trend: sample.trend?.symbol
            )
        }
    }

    private func handle(_ readingResult: CGMReadingResult) {
        switch readingResult {
        case .newData(let samples):
            let readings = Self.readings(from: samples)
            guard !readings.isEmpty else { return }
            log.log("Direct reading: \(readings.count) sample(s)")
            updateStatus()
            delegate?.watchCGMHost(self, didRead: readings)
            scheduleAcquisitionBackstop()
        case .unreliableData:
            updateStatus()
        case .error(let error):
            // A reading the sensor withholds arrives as an error.
            log.log("CGM reading failed: \(error)")
            updateStatus()
        case .noData:
            break
        }
    }

    /// The one alert the watch keeps, as a status line: a pairing it has to
    /// finish with the app on screen. The phone issues the sensor's alerts.
    private func setPairingUnfinished(_ identifier: Alert.Identifier, _ unfinished: Bool) {
        guard identifier.alertIdentifier == "pairingUnfinished", cgmManager != nil else { return }
        pairingUnfinished = unfinished
        updateStatus()
    }
}

// MARK: - The phone's side of the hand-off

extension WatchCGMHost: SensorShareUpdateDelegate {
    func sensorShareDidUpdate(_ share: WatchSensorShare) {
        apply(share)
    }
}

// MARK: - The kit's side

// The manager's delegate queue is main, so its callbacks arrive there. The
// device log is the exception: the kit calls it from whichever queue it is on.
extension WatchCGMHost: CGMManagerDelegate {
    nonisolated func startDateToFilterNewData(for manager: CGMManager) -> Date? { nil }

    nonisolated func cgmManager(_ manager: CGMManager, hasNew readingResult: CGMReadingResult) {
        MainActor.assumeIsolated {
            guard manager === cgmManager else { return }
            handle(readingResult)
        }
    }

    nonisolated func cgmManager(_ manager: CGMManager, hasNew events: [PersistedCgmEvent]) {}

    /// The phone owns the sensor. A manager built from its configuration lets
    /// go when the phone stops sharing, not when the kit asks.
    nonisolated func cgmManagerWantsDeletion(_ manager: CGMManager) async {}

    nonisolated func cgmManagerDidUpdateState(_ manager: CGMManager) {
        MainActor.assumeIsolated {
            guard let cgmManager, manager === cgmManager else { return }
            save(cgmManager)
            updateStatus()
        }
    }

    nonisolated func credentialStoragePrefix(for manager: CGMManager) -> String {
        "com.getgrowthmetrics.BioKernel.watchkitapp.WatchCGMHost"
    }

    nonisolated func deviceManager(
        _ manager: DeviceManager,
        logEventForDeviceIdentifier deviceIdentifier: String?,
        type: DeviceLogEntryType,
        message: String,
        completion: ((Error?) -> Void)?
    ) {
        log.log("CGM \(type): \(message)")
        completion?(nil)
    }

    nonisolated func deviceManager(_ manager: DeviceManager, recordAnalyticsEvent name: String, properties: [AnyHashable: Any]?) {}

    nonisolated func issueAlert(_ alert: Alert) async {
        log.log("Alert from the watch's CGM, not shown: \(alert.identifier.value)")
        await setPairingUnfinished(alert.identifier, true)
    }

    nonisolated func retractAlert(identifier: Alert.Identifier) async {
        await setPairingUnfinished(identifier, false)
    }

    nonisolated func doesIssuedAlertExist(identifier: Alert.Identifier) async throws -> Bool { false }

    nonisolated func lookupAllUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }

    nonisolated func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }

    nonisolated func recordRetractedAlert(_ alert: Alert, at date: Date) async throws {}

    /// Both as the manager's delegate and as a status observer: the kit tells
    /// observers of scans, which is how "pairing" comes and goes.
    nonisolated func cgmManager(_ manager: CGMManager, didUpdate status: CGMManagerStatus) {
        MainActor.assumeIsolated {
            guard manager === cgmManager else { return }
            updateStatus()
        }
    }
}

// MARK: - What the sensor is doing, for the glucose view

extension G7CGMManager {
    /// Why the watch has no reading of its own, when that is something to act
    /// on or to wait for.
    var watchStatusMessage: WatchSensorStatus.Message? {
        if needsCodeForSensor != nil { return .sensorCodeNeeded }
        // Searching is for a sensor the watch has never connected to, and the
        // pairing request that follows only appears with the app on screen.
        if isSearchingForSensor { return .pairing }
        switch lifecycleState {
        case .warmup: return .warmup(endsAt: sensorFinishesWarmupAt)
        case .failed: return .sensorFailed
        case .expired: return .sensorExpired
        default: return latestReading?.algorithmState.hasTemporaryError == true ? .sensorIssue : nil
        }
    }
}
