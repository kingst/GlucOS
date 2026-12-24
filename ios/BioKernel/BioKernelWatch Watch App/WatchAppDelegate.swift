//
//  WatchAppDelegate.swift
//  BioKernelWatch Watch App
//
//  Created by Sam King on 12/10/24.
//

/*
See the LICENSE.txt file for this sample’s licensing information.

Abstract:
The delegate of the watchOS app.
*/

import WatchKit
import WatchConnectivity

class WatchAppDelegate: NSObject, WKApplicationDelegate {

    var sessionDelegator: SessionDelegator = SessionDelegator()

    // Hold the KVO observers to keep observing the change in the extension's lifetime.
    //
    private var activationStateObservation: NSKeyValueObservation?
    private var hasContentPendingObservation: NSKeyValueObservation?

    // An array to keep the background tasks.
    //
    private var wcBackgroundTasks = [WKWatchConnectivityRefreshBackgroundTask]()

    /// The watch's own session with the sensor, set by the app at launch.
    /// Wakes that are not the sensor's own are passed on to it.
    @MainActor var cgmHost: WatchCGMHost?

    // The sensor wakes the app through Bluetooth. Each wake is held long
    // enough for the kit to lodge its next connect, which it only does once
    // the sensor has finished advertising for its other displays
    // (dev/backlog/direct-g7-watch.md section 3.3).
    private static let bluetoothHold: TimeInterval = 25
    /// A held task older than this belongs to an earlier wake.
    private static let wakeLength: TimeInterval = 60
    /// The acquisition backstop asks the kit to check its connect, which the
    /// kit does on its own queue. This is how long it gets.
    private static let backstopHold: TimeInterval = 2
    /// One task is held per wake. WatchKit delivers one for every Bluetooth
    /// message, dozens a second while the sensor pairs; the rest are
    /// completed on arrival.
    private var heldBluetoothTask: WKRefreshBackgroundTask?
    private var heldSince: Date?
    /// Kept, not just their identities: WatchKit can hand a task over again,
    /// and completing one twice crashes.
    private var completedTasks: [WKRefreshBackgroundTask] = []
    
    override init() {
        super.init()
        assert(WCSession.isSupported(), "This sample requires a platform supporting Watch Connectivity!")
                
        // Apps must complete WKWatchConnectivityRefreshBackgroundTask. Otherwise, tasks keep consuming
        // the background executing time and eventually cause a crash.
        // The timing to complete the tasks is when the current WCSession turns to a state other than .activated
        // or hasContentPending flips false (see completeBackgroundTasks), so use KVO to observe
        // the changes of the two properties.
        //
        activationStateObservation = WCSession.default.observe(\.activationState) { _, _ in
            DispatchQueue.main.async {
                self.completeBackgroundTasks()
            }
        }
        hasContentPendingObservation = WCSession.default.observe(\.hasContentPending) { _, _ in
            DispatchQueue.main.async {
                self.completeBackgroundTasks()
            }
        }

        // Activate the session asynchronously as early as possible.
        // When the system needs to launch the app to run a background task, this saves some background runtime budget.
        //
        WCSession.default.delegate = sessionDelegator
        WCSession.default.activate()
    }
    
    // Complete the background tasks, and schedule a snapshot refresh.
    //
    func completeBackgroundTasks() {
        guard !wcBackgroundTasks.isEmpty else { return }

        guard WCSession.default.activationState == .activated,
            WCSession.default.hasContentPending == false else { return }
        
        wcBackgroundTasks.forEach { $0.setTaskCompletedWithSnapshot(false) }
        
        // Use Logger to log tasks for debugging purposes.
        //
        print("WC: \(#function):\(wcBackgroundTasks) was completed!")

        // Schedule a snapshot refresh if the UI is updated by background tasks.
        //
        let date = Date(timeIntervalSinceNow: 1)
        WKApplication.shared().scheduleSnapshotRefresh(withPreferredDate: date, userInfo: nil) { error in
            
            if let error = error {
                print("WC: scheduleSnapshotRefresh error: \(error)!")
            }
        }
        wcBackgroundTasks.removeAll()
    }
    
    // Apps must complete WKWatchConnectivityRefreshBackgroundTask after the pending data is received.
    // This sample retains the tasks first, and complete them in the following cases:
    // 1. hasContentPending flips false, meaning no pending data waiting for processing. Pending data means
    //    the data the device receives prior to when the WCSession gets activated.
    //    More data might arrive, but it isn't pending when the session gets activated.
    // 2. The end of the handle method.
    //    This happens when hasContentPending flips to false before the app retains the tasks.
    //
    
    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        // Not always on main: a Bluetooth task can arrive on CoreBluetooth's
        // queue, and everything below is main-only.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.handle(backgroundTasks) }
            return
        }
        for task in backgroundTasks {
            if let wcTask = task as? WKWatchConnectivityRefreshBackgroundTask {
                wcBackgroundTasks.append(wcTask)
                print("WC: \(#function):\(wcTask.description) was appended!")
            } else if task is WKApplicationRefreshBackgroundTask {
                handleAcquisitionBackstop(task)
            } else if task is WKBluetoothAlertRefreshBackgroundTask {
                holdBluetoothWake(task)
            } else {
                complete(task)
                print("WC: \(#function):\(task.description) was completed!")
            }
        }
        completeBackgroundTasks()
    }

    // MARK: - The watch's own sensor session

    /// The background refresh `WatchCGMHost` schedules a minute after each
    /// reading: if watchOS froze the app before the next connect went in, it
    /// goes in now.
    private func handleAcquisitionBackstop(_ task: WKRefreshBackgroundTask) {
        task.expirationHandler = { [weak self, weak task] in
            let expire = { if let task { self?.complete(task) } }
            if Thread.isMainThread { expire() } else { DispatchQueue.main.sync(execute: expire) }
        }
        MainActor.assumeIsolated { cgmHost?.recheckAcquisition() }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backstopHold) { self.complete(task) }
    }

    /// The sensor's own wake. Its link callbacks drive the kit; all this does
    /// is keep the process alive while they run.
    private func holdBluetoothWake(_ task: WKRefreshBackgroundTask) {
        if task === heldBluetoothTask { return }
        if heldBluetoothTask != nil, let heldSince, Date().timeIntervalSince(heldSince) < Self.wakeLength {
            complete(task)
            return
        }
        heldBluetoothTask = task
        heldSince = Date()
        // The system may grant less than the hold. The task ends then, not
        // later.
        task.expirationHandler = { [weak self, weak task] in
            let expire = { if let task { self?.release(task) } }
            if Thread.isMainThread { expire() } else { DispatchQueue.main.sync(execute: expire) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.bluetoothHold) { self.release(task) }
    }

    /// Ends a held wake, by the hold or by the system's expiry, whichever
    /// comes first.
    private func release(_ task: WKRefreshBackgroundTask) {
        if heldBluetoothTask === task {
            heldBluetoothTask = nil
            heldSince = nil
        }
        complete(task)
    }

    private func complete(_ task: WKRefreshBackgroundTask) {
        guard !completedTasks.contains(where: { $0 === task }) else { return }
        completedTasks.append(task)
        if completedTasks.count > 128 { completedTasks.removeFirst(32) }
        task.setTaskCompletedWithSnapshot(false)
    }
}
