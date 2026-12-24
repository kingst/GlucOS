//
//  BioKernelWatchApp.swift
//  BioKernelWatch Watch App
//
//  Created by Sam King on 12/10/24.
//

import SwiftUI

@main
struct BioKernelWatch_Watch_AppApp: App {
    @WKApplicationDelegateAdaptor var appDelegate: WatchAppDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject var stateViewModel: StateViewModel
    @StateObject var workoutManager: WorkoutManager
    @StateObject var sensorLogSender: WatchSensorLogSender
    /// The watch's own session with the sensor. Not observed here: what it
    /// reads and how it is doing reach the views through `StateViewModel`.
    private let cgmHost: WatchCGMHost
    private let alertManager: GlucoseAlertManager
    
    init() {
        let workoutManager = WorkoutManager()
        let alertManager = GlucoseAlertManager(workoutManager: workoutManager)
        let sensorLog = WatchSensorLog()
        let viewModel = StateViewModel(
            alertManager: alertManager,
            complication: WatchComplicationPublisher(log: sensorLog)
        )
        // Built at every launch, including the background relaunches watchOS
        // makes when the sensor connects, so the saved manager is restored and
        // claims its Bluetooth restore identifier
        // (dev/backlog/direct-g7-watch.md section 3.3).
        let cgmHost = WatchCGMHost(delegate: viewModel, log: sensorLog)
        _stateViewModel = StateObject(wrappedValue: viewModel)
        _workoutManager = StateObject(wrappedValue: workoutManager)
        _sensorLogSender = StateObject(wrappedValue: WatchSensorLogSender(log: sensorLog))
        self.cgmHost = cgmHost
        self.alertManager = alertManager
        appDelegate.sessionDelegator.delegate = viewModel
        appDelegate.sessionDelegator.sensorShareDelegate = cgmHost
        appDelegate.cgmHost = cgmHost
        sensorLog.log("App launched")
    }
    
    var body: some Scene {
        WindowGroup {
            WatchMainView()
                .environmentObject(stateViewModel)
                .environmentObject(workoutManager)
                .environmentObject(sensorLogSender)
                .onChange(of: stateViewModel.sensorStatus.isReadingDirectly, initial: true) { _, isReadingDirectly in
                    // With the phone away the watch alerts on its own readings,
                    // which outside a workout takes a notification.
                    if isReadingDirectly {
                        alertManager.requestNotificationAuthorizationIfNeeded()
                    }
                }
        }
        .onChange(of: scenePhase) { _, newScenePhase in
            // Coming on screen is a wake that is not the sensor's own.
            if newScenePhase == .active {
                cgmHost.recheckAcquisition()
            }
        }
    }
}
