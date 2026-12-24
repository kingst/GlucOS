//
//  SensorPageView.swift
//  BioKernelWatch Watch App
//
//  The page for the watch's own session with the sensor: what it is doing,
//  when it last read, and a way to get its log to the phone. Only shown while
//  the watch reads the sensor itself (dev/backlog/direct-g7-watch.md).
//

import SwiftUI

struct SensorPageView: View {
    @EnvironmentObject var stateViewModel: StateViewModel
    @EnvironmentObject var logSender: WatchSensorLogSender

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            VStack(spacing: 6) {
                Label("Sensor", systemImage: "applewatch")
                    .font(.headline)

                if let message = stateViewModel.sensorStatus.message {
                    Text(message.text(now: context.date))
                        .font(.footnote)
                        .foregroundColor(.yellow)
                        .multilineTextAlignment(.center)
                } else if let newest = stateViewModel.ownReadings.last {
                    Text("Read \(newest.minutesOld(now: context.date))m ago")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    Text("Waiting for the first reading")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }

                Button("Send log to iPhone") {
                    logSender.sendToPhone()
                }
                .disabled(logSender.state == .preparing)

                switch logSender.state {
                case .idle, .preparing:
                    EmptyView()
                case .queued:
                    Text("Queued. It shows up under Data export on the iPhone.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                case .failed(let reason):
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal)
        }
    }
}
