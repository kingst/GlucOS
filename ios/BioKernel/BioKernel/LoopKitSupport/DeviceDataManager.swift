//
//  DeviceDataManager.swift
//  BioKernel
//
//  Created by Sam King on 11/3/23.
//

@preconcurrency import LoopKit
import LoopKitUI
import MockKit
import MockKitUI
import OmnipodKit

import Combine
import SwiftUI
import G7SensorKit

public struct CgmPumpMetadata: Codable {
    public let cgmStartedAt: Date?
    public let cgmExpiresAt: Date?
    public let pumpStartedAt: Date?
    public let pumpExpiresAt: Date?
    public let pumpResevoirPercentRemaining: Double?
    public let supportedBasalRates: [Double]
    public let supportedBolusVolumes: [Double]

    public init(cgmStartedAt: Date?, cgmExpiresAt: Date?, pumpStartedAt: Date?, pumpExpiresAt: Date?, pumpResevoirPercentRemaining: Double?, supportedBasalRates: [Double], supportedBolusVolumes: [Double]) {
        self.cgmStartedAt = cgmStartedAt
        self.cgmExpiresAt = cgmExpiresAt
        self.pumpStartedAt = pumpStartedAt
        self.pumpExpiresAt = pumpExpiresAt
        self.pumpResevoirPercentRemaining = pumpResevoirPercentRemaining
        self.supportedBasalRates = supportedBasalRates
        self.supportedBolusVolumes = supportedBolusVolumes
    }
}

@MainActor
public protocol DeviceDataManager: AnyObject {
    var pumpManager: PumpManagerUI? { get }
    func pumpSettingsUI() -> PumpManagerViewController?
    func pumpSettingsUI(for pumpManager: PumpManagerUI) -> PumpManagerViewController
    func setupPumpManagerUI(withIdentifier identifier: String) -> Swift.Result<SetupUIResult<PumpManagerViewController, PumpManagerUI>, Error>
    func pumpManagerDescriptors() -> [PumpManagerDescriptor]

    var cgmManager: CGMManager? { get }
    func cgmSettingsUI(for cgmManager: CGMManagerUI) -> CGMManagerViewController
    func cgmSettingsUI() -> CGMManagerViewController?
    func setupCGMManagerUI(withIdentifier identifier: String) -> Swift.Result<SetupUIResult<CGMManagerViewController, CGMManagerUI>, Error>
    func cgmManagerDescriptors() -> [CGMManagerDescriptor]

    func refreshCgmAndPumpDataFromUI() async
    func checkCgmData() async
    func checkCgmDataAndLoop() async

    // for the delegate classes to use
    func setLastError(error: Error)

    func updateCgmManager(to manager: CGMManager?)
    func newCgmDataAvailable(readingResult: CGMReadingResult) async
    func updateRawCgmManager(to rawValue: [String: Any]?)
    func updateCgm(hasValidSensorSession: Bool)

    func updatePumpManager(to manager: PumpManagerUI?)
    func updateRawPumpManager(to rawValue: [String: Any]?)
    func updatePumpIsAllowingAutomation(status: PumpManagerStatus)

    func cgmPumpMetadata() async -> CgmPumpMetadata
}

/// "Omni". OmnipodKit registers one manager covering every pod type, so there is a single entry in
/// the picker; which pod you have is settled during pairing rather than by choosing here.
/// LoopKit now exposes `pluginIdentifier` per instance only, so the value OmnipodKit uses is
/// spelled out here (Trio's DeviceCatalog does the same).
let omnipodManagerIdentifier: String = "Omni"
let omnipodLocalizedTitle = "All Omnipod Types"
let staticPumpManagersByIdentifier: [String: PumpManagerUI.Type] = [
    MockPumpManager.managerIdentifier : MockPumpManager.self,
    omnipodManagerIdentifier: OmniPumpManager.self
]

var availableStaticPumpManagers: [PumpManagerDescriptor] {
    return [PumpManagerDescriptor(identifier: MockPumpManager.managerIdentifier,
                                  localizedTitle: MockPumpManager.localizedTitle,
                                  manufacturer: nil,
                                  image: nil),
            PumpManagerDescriptor(identifier: omnipodManagerIdentifier,
                                  localizedTitle: omnipodLocalizedTitle,
                                  manufacturer: nil,
                                  image: nil)]
}

@MainActor
class LocalDeviceDataManager: DeviceDataManager {
    /*private*/ let log = DiagnosticLog(category: "DeviceDataManager")
    /*private*/ let delegateQueue = DispatchQueue(label: "com.getgrowthmetrics.DeviceManagerQueue", qos: .userInitiated)
    var pumpIsAllowingAutomation: Bool = true

    /*private*/ let bluetoothProvider: BluetoothProvider
    /*private*/ let allowDebugFeatures = true
    /*private*/ let allowedInsulinTypes: [InsulinType] = [.apidra, .fiasp, .humalog, .lyumjev, .novolog]
    var cgmHasValidSensorSession: Bool = false
    var lastLoopCompleted: Date = .distantPast

    // These are non isolated because we use a dispatch queue to synchronize
    // access to them outside of the actor abstraction
    nonisolated let cgmManagerDelegate: MosCgmManagerDelegate
    nonisolated let pumpManagerDelegate: MosPumpManagerDelegate

    private let glucoseStorage: GlucoseStorage
    private let insulinStorage: InsulinStorage
    private let settingsStorage: SettingsStorage
    private let alertStorage: AlertStorage
    private let watchComms: WatchComms
    private let closedLoopServiceProvider: @MainActor () -> ClosedLoopService

    /// What the watch was last told about reading the sensor itself, so it is
    /// told again only when that changes: the switch, a new sensor, a pairing
    /// code. nil until the first check after launch, which always sends.
    private var lastWatchSensorShare: WatchSensorShare?

    /// The last error recorded by a device manager
    /// Should be accessed only on the main queue
    private(set) var lastError: (date: Date, error: Error)?

    var observableState: AppObservableState

    init(
        bluetoothProvider: BluetoothProvider,
        glucoseStorage: GlucoseStorage,
        insulinStorage: InsulinStorage,
        settingsStorage: SettingsStorage,
        alertStorage: AlertStorage,
        watchComms: WatchComms,
        observableState: AppObservableState,
        closedLoopService: @MainActor @escaping () -> ClosedLoopService
    ) {
        self.bluetoothProvider = bluetoothProvider
        self.glucoseStorage = glucoseStorage
        self.insulinStorage = insulinStorage
        self.settingsStorage = settingsStorage
        self.alertStorage = alertStorage
        self.watchComms = watchComms
        self.observableState = observableState
        self.closedLoopServiceProvider = closedLoopService
        let cgmDelegate = MosCgmManagerDelegate()
        let pumpDelegate = MosPumpManagerDelegate(
            insulinStorage: insulinStorage,
            alertStorage: alertStorage,
            observableState: observableState,
            settingsStorage: { settingsStorage }
        )
        self.cgmManagerDelegate = cgmDelegate
        self.pumpManagerDelegate = pumpDelegate
        cgmDelegate.deviceDataManager = self
        pumpDelegate.deviceDataManager = self
        setupPumpManager()
        setupCgmManager()
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    func pumpManagerDescriptors() -> [PumpManagerDescriptor] {
        return availableStaticPumpManagers
    }
    
    func cgmManagerDescriptors() -> [CGMManagerDescriptor] {
        return availableStaticCGMManagers
    }
    
    func setupPumpManager() {
        guard let pumpManagerRawValue = rawPumpManager else {
            return
        }
        pumpManager = pumpManagerFromRawValue(pumpManagerRawValue)
    }
    
    func updateCgmManager(to manager: CGMManager?) {
        self.cgmManager = manager
    }
    
    func updateRawCgmManager(to rawValue: [String: Any]?) {
        self.rawCGMManager = rawValue
        notifyWatchIfSensorShareChanged()
    }

    /// The application context otherwise goes out only after glucose and
    /// insulin writes. The watch also has to hear when the user flips "Read
    /// on Apple Watch", saves a pairing code or starts a new sensor, and all
    /// three arrive here as a CGM manager state change.
    private func notifyWatchIfSensorShareChanged() {
        let share = WatchSensorShare.current(for: cgmManager)
        guard share != lastWatchSensorShare else { return }
        lastWatchSensorShare = share
        let watchComms = self.watchComms
        Task { await watchComms.updateAppContext() }
    }
    
    func updateCgm(hasValidSensorSession: Bool) {
        self.cgmHasValidSensorSession = hasValidSensorSession
    }
    
    func setupCgmManager() {
        guard let cgmManagerRawValue = rawCGMManager else {
            return
        }
        cgmManager = CGMManagerFromRawValue(cgmManagerRawValue)
    }
    
    func cgmPumpMetadata() async -> CgmPumpMetadata {
        let cgmStartedAt = (cgmManager as? G7CGMManager)?.sensorActivatedAt
        let cgmExpiresAt = (cgmManager as? G7CGMManager)?.sensorExpiresAt
        // OmnipodKit's podActivatedAt/podExpiresAt/reservoirLevel conveniences are internal to that
        // framework, so read the pod state directly the way Trio does.
        let podState = (pumpManager as? OmniPumpManager)?.state.podState
        let pumpStartedAt = podState?.activatedAt
        let pumpExpiresAt = podState?.expiresAt
        let pumpPercentRemaining = podState?.lastInsulinMeasurements?.reservoirLevel
            .map(Self.reservoirPercentRemaining(unitsRemaining:))
        let supportedBasalRates = pumpManager?.supportedBasalRates ?? []
        let supportedBolusVolumes = pumpManager?.supportedBolusVolumes ?? []
        return CgmPumpMetadata(cgmStartedAt: cgmStartedAt, cgmExpiresAt: cgmExpiresAt, pumpStartedAt: pumpStartedAt, pumpExpiresAt: pumpExpiresAt, pumpResevoirPercentRemaining: pumpPercentRemaining, supportedBasalRates: supportedBasalRates, supportedBolusVolumes: supportedBolusVolumes)
    }

    /// Pods only report an exact reservoir reading once they drop below 50U; above that they just
    /// report "more than 50". This mirrors `ReservoirLevel.percentage` in OmnipodKit (and OmniBLE
    /// before it), which is internal to the framework, so that the fraction we publish here keeps
    /// the meaning it has always had. Note the jump from 0.5 to 1.0 at the threshold: that
    /// discontinuity is inherited, not introduced here.
    static func reservoirPercentRemaining(unitsRemaining: Double) -> Double {
        let maximumReservoirReading = 50.0 // Pod.maximumReservoirReading, also internal
        guard unitsRemaining <= maximumReservoirReading else { return 1 }
        return min(1, max(0, unitsRemaining / 100))
    }

    // MARK: - CGM

    var cgmManager: CGMManager? {
        didSet {
            dispatchPrecondition(condition: .onQueue(.main))
            setupCGM()
            rawCGMManager = cgmManager?.rawValue
            notifyWatchIfSensorShareChanged()

            let pumpMustProvideBLEHeartbeat = pumpManagerMustProvideBLEHeartbeat
            
            DispatchQueue.main.async {
                Task { @MainActor in
                    self.observableState.cgmManager = self.cgmManager
                    let lastGlucoseReading = await self.glucoseStorage.lastReading()
                    self.observableState.lastGlucoseReading = lastGlucoseReading
                    self.delegateQueue.async {
                        self.cgmManagerDelegate.lastGlucoseReading = lastGlucoseReading
                        self.pumpManagerDelegate.pumpManagerMustProvideBLEHeartbeat = pumpMustProvideBLEHeartbeat
                    }
                }
            }
        }
    }

    @PersistedProperty(key: "CGMManagerState")
    var rawCGMManager: CGMManager.RawValue?
    
    // MARK: - Pump
    @PersistedProperty(key: "PumpManagerState")
    var rawPumpManager: PumpManager.RawValue?
    
    var pumpManager: PumpManagerUI? {
        didSet {
            dispatchPrecondition(condition: .onQueue(.main))
            setupPump()
            print("Setting pump manager: \(pumpManager?.pluginIdentifier ?? "nil"), old value: \(oldValue?.pluginIdentifier ?? "nil")")
            rawPumpManager = pumpManager?.rawValue
            
            // we'll set the pump manager later because this propery can be set directly from a SwiftUI
            // view, which causes issues. Be aware of race conditions and make sure to return this
            // directly if you need it rather than relying on the observable object value
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.observableState.pumpManager = self.pumpManager
            }
        }
    }

    func updateRawPumpManager(to rawValue: [String: Any]?) {
        rawPumpManager = rawValue
    }
    
    func updatePumpManager(to manager: PumpManagerUI?) {
        self.pumpManager = manager
    }
    
    func updatePumpIsAllowingAutomation(status: PumpManagerStatus) {
        if case .tempBasal(let dose) = status.basalDeliveryState, !(dose.automatic ?? true), dose.endDate > Date() {
            pumpIsAllowingAutomation = false
        } else {
            pumpIsAllowingAutomation = true
        }
    }
    
    func setupCGM() {
        dispatchPrecondition(condition: .onQueue(.main))

        cgmManager?.cgmManagerDelegate = cgmManagerDelegate
        cgmManager?.delegateQueue = delegateQueue

        updatePumpManagerBLEHeartbeatPreference()
    }
    
    func setupPump() {
        dispatchPrecondition(condition: .onQueue(.main))

        pumpManager?.pumpManagerDelegate = pumpManagerDelegate
        pumpManager?.delegateQueue = delegateQueue
        
        if let pumpRecordsBasalProfileStartEvents = pumpManager?.pumpRecordsBasalProfileStartEvents {
            Task { [insulinStorage] in
                await insulinStorage.setPumpRecordsBasalProfileStartEvents(pumpRecordsBasalProfileStartEvents)
            }
        }
    }
    
    func setLastError(error: Error) {
        DispatchQueue.main.async {
            self.lastError = (date: Date(), error: error)
        }
    }
    
    struct UnknownPumpManagerIdentifierError: Error {}
    struct UnknownCGMManagerIdentifierError: Error {}

    public func pumpManagerTypeByIdentifier(_ identifier: String) -> PumpManagerUI.Type? {
        if let pumpManagerType = staticPumpManagersByIdentifier[identifier] {
            return pumpManagerType
        }

        /// Installs from before the OmniBLE -> OmnipodKit migration persisted a `managerIdentifier`
        /// of "Omnipod-Dash" (OmniBLE) or "Omnipod" (OmniKit), neither of which is registered any
        /// more. OmnipodKit's single "Omni" manager knows how to read those older raw states, so
        /// hand any unrecognized "Omni"-prefixed identifier to it. Without this the pump silently
        /// fails to restore on launch and the loop stops dosing with no error surfaced. Mirrors the
        /// same fallback in Trio's DeviceDataManager.
        if identifier.hasPrefix(omnipodManagerIdentifier) {
            return staticPumpManagersByIdentifier[omnipodManagerIdentifier]
        }

        return nil
    }

    public func cgmManagerTypeByIdentifier(_ identifier: String) -> CGMManagerUI.Type? {
        return staticCGMManagersByIdentifier[identifier] as? CGMManagerUI.Type
    }
    
    private func pumpManagerTypeFromRawValue(_ rawValue: [String: Any]) -> PumpManager.Type? {
        guard let managerIdentifier = rawValue["managerIdentifier"] as? String else {
            return nil
        }

        return pumpManagerTypeByIdentifier(managerIdentifier)
    }

    func pumpManagerFromRawValue(_ rawValue: [String: Any]) -> PumpManagerUI? {
        guard let rawState = rawValue["state"] as? PumpManager.RawStateValue,
            let Manager = pumpManagerTypeFromRawValue(rawValue)
            else {
                return nil
        }

        return Manager.init(rawState: rawState) as? PumpManagerUI
    }
    
    /*private*/ var pumpManagerMustProvideBLEHeartbeat: Bool {
        /// Controls the management of the RileyLink timer tick, which is a reliably-changing BLE
        /// characteristic which can cause the app to wake. For most users, the G5 Transmitter and
        /// G4 Receiver are reliable as hearbeats, but users who find their resources extremely constrained
        /// due to greedy apps or older devices may choose to always enable the timer by always setting `true`
        return !(cgmManager?.providesBLEHeartbeat == true)
    }
    
    func updatePumpManagerBLEHeartbeatPreference() {
        pumpManager?.setMustProvideBLEHeartbeat(pumpManagerMustProvideBLEHeartbeat)
    }
    
    // MARK: - core looping functions
    func newCgmDataAvailable(readingResult: CGMReadingResult) async {
        let now = currentTime()
        await processCGMReadingResult(readingResult: readingResult)
        await self.checkPumpDataAndLoop(now: now)
    }
    
    func refreshCgmAndPumpDataFromUI() async {
        print("checkCgmData call")
        await checkCgmData()
        
        print("refreshCgmAndPumpDataFromUI")
        guard let pumpManager = self.pumpManager, pumpManager.isOnboarded else {
            return
        }
        
        print("ensureCurrentPumpData call")
        let _ = await pumpManager.ensureCurrentPumpData()
        print("return")
    }
    
    func checkCgmData() async {
        guard let cgmManager = cgmManager else {
            return
        }
        
        let result = await cgmManager.fetchNewDataIfNeeded()
        await self.processCGMReadingResult(readingResult: result)
    }
    
// This method is invoked from a pump BLE heartbeat or new CGM data
// so we need to make sure that we wait at least 4.2 minutes between runs
    func checkCgmDataAndLoop() async {
        let now = currentTime()
        await checkCgmData()
        await self.checkPumpDataAndLoop(now: now)
    }
    
    private func currentTime() -> Date {
        // FIXME: move to dependency injection once we figure out our time story
        return Date()
    }
    
    private func checkPumpDataAndLoop(now: Date) async {
        guard let pumpManager = pumpManager else {
            return
        }

        // 4.2 minutes comes from Loop, for consistency (they changed it from 6 recently)
        guard now.timeIntervalSince(lastLoopCompleted) > 4.2.minutesToSeconds() else {
            print("wait for enough time to elapse before running again")
            return
        }
        let lastPumpSync = await pumpManager.ensureCurrentPumpData()
        print("Last pump sync: \(String(describing: lastPumpSync))")
        let metadata = await cgmPumpMetadata()
        let closedLoopService = closedLoopServiceProvider()
        let success = await closedLoopService.loop(at: now, pumpManager: pumpManager, cgmPumpMetadata: metadata)
        if success {
            lastLoopCompleted = now
        }

        Task {
            let lastRun = await closedLoopService.latestLoopRecord()
            DispatchQueue.main.async { [weak self] in
                self?.observableState.lastClosedLoopRun = lastRun
            }
        }
    }
    
    func processCGMReadingResult(readingResult: CGMReadingResult) async {
        switch readingResult {
        case .newData(let values):
            log.default("CGMManager: did update with %d values", values.count)
            
            await glucoseStorage.addCgmEvents(glucoseReadings: values)
            let lastReading = await glucoseStorage.lastReading()
            await MainActor.run {
                self.observableState.lastGlucoseReading = lastReading
                self.delegateQueue.async {
                    self.cgmManagerDelegate.lastGlucoseReading = lastReading
                }
            }
        case .unreliableData:
            //loopManager.receivedUnreliableCGMReading()
            log.error("CGMManager: unreliable data, do something")
        case .noData:
            log.default("CGMManager: did update with no data")
        case .error(let error):
            log.default("CGMManager: did update with error: %{public}@", String(describing: error))
            self.setLastError(error: error)
        }
        updatePumpManagerBLEHeartbeatPreference()
    }
    
    func pumpSettingsUI(for pumpManager: PumpManagerUI) -> PumpManagerViewController {
        var settingsViewController = pumpManager.settingsViewController(bluetoothProvider: self.bluetoothProvider, colorPalette: .default, allowDebugFeatures: true, allowedInsulinTypes: allowedInsulinTypes)
        settingsViewController.pumpManagerOnboardingDelegate = pumpManagerDelegate
        
        return settingsViewController
    }
    func pumpSettingsUI() -> PumpManagerViewController? {
        guard let pumpManager = pumpManager else { return nil }
        return pumpSettingsUI(for: pumpManager)
    }
    
    func setupPumpManagerUI(withIdentifier identifier: String) -> Swift.Result<SetupUIResult<PumpManagerViewController, PumpManagerUI>, Error> {
        guard let pumpManagerUIType = pumpManagerTypeByIdentifier(identifier) else {
            return .failure(UnknownPumpManagerIdentifierError())
        }

        let settings = settingsStorage.snapshot()
        let unitsPerHour = settings.pumpBasalRateUnitsPerHour
        let maxBasal = settings.maxBasalRateUnitsPerHour
        let maxBolus = settings.maxBolusUnits
        let schedule = RepeatingScheduleValue(startTime: 0.0, value: unitsPerHour)
        let rateSchedule = BasalRateSchedule(dailyItems: [schedule])!
        let initialSettings = PumpManagerSetupSettings(maxBasalRateUnitsPerHour: maxBasal, maxBolusUnits: maxBolus, basalSchedule: rateSchedule)
        
        let result = pumpManagerUIType.setupViewController(initialSettings: initialSettings, bluetoothProvider: bluetoothProvider, colorPalette: .default, allowDebugFeatures: allowDebugFeatures, prefersToSkipUserInteraction: false, allowedInsulinTypes: allowedInsulinTypes)
        switch result {
        case .userInteractionRequired(var setupViewController):
            setupViewController.pumpManagerOnboardingDelegate = pumpManagerDelegate
        case .createdAndOnboarded(let pumpManagerUI):
            pumpManagerDelegate.pumpManagerOnboarding(didCreatePumpManager: pumpManagerUI)
            pumpManagerDelegate.pumpManagerOnboarding(didOnboardPumpManager: pumpManagerUI)
        }

        return .success(result)
    }
    
    func cgmSettingsUI(for cgmManager: CGMManagerUI) -> CGMManagerViewController {
        let displayGlucoseUnit = observableState.displayGlucosePreference
        var settingsViewController = cgmManager.settingsViewController(bluetoothProvider: bluetoothProvider, displayGlucosePreference: displayGlucoseUnit, colorPalette: .default, allowDebugFeatures: allowDebugFeatures)
        settingsViewController.cgmManagerOnboardingDelegate = cgmManagerDelegate
        return settingsViewController
    }
    
    func cgmSettingsUI() -> CGMManagerViewController? {
        guard let cgmManager = cgmManager, let cgmManagerUI = cgmManager as? CGMManagerUI else { return nil }
        return cgmSettingsUI(for: cgmManagerUI)
    }
    
    func setupCGMManagerUI(withIdentifier identifier: String) -> Swift.Result<SetupUIResult<CGMManagerViewController, CGMManagerUI>, Error> {
        guard let cgmManagerUIType = cgmManagerTypeByIdentifier(identifier) else {
            return .failure(UnknownCGMManagerIdentifierError())
        }
        
        let displayGlucoseUnit = observableState.displayGlucosePreference
        let result = cgmManagerUIType.setupViewController(bluetoothProvider: bluetoothProvider, displayGlucosePreference: displayGlucoseUnit, colorPalette: .default, allowDebugFeatures: allowDebugFeatures, prefersToSkipUserInteraction: false)
        switch result {
        case .userInteractionRequired(var setupViewController):
            setupViewController.cgmManagerOnboardingDelegate = cgmManagerDelegate
        case .createdAndOnboarded(let cgmManagerUI):
            cgmManagerDelegate.cgmManagerOnboarding(didCreateCGMManager: cgmManagerUI)
            cgmManagerDelegate.cgmManagerOnboarding(didOnboardCGMManager: cgmManagerUI)
        }
        
        return .success(result)
    }
}
