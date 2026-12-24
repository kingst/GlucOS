//
//  GlucoseView.swift
//  BioKernelWatch Watch App
//
//  Created by Sam King on 12/10/24.
//

import SwiftUI

struct GlucoseView: View {
    @EnvironmentObject var stateViewModel: StateViewModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            // Insulin on board and the prediction are computed on the phone.
            // Once its last word is older than ten minutes they are not
            // shown, which is also the signal that nothing is dosing: the
            // watch reading glucose does not mean the loop is running.
            let phoneIsFresh = stateViewModel.isPhoneContextFresh(now: context.date)
            // The watch's own reading while it is fresh or the newer one,
            // otherwise the phone's.
            let shown = stateViewModel.shownReading(now: context.date)
            VStack(spacing: 2) {
                HStack {
                    VStack {
                        Text("IoB").font(.caption)
                        if phoneIsFresh, let iob = stateViewModel.appState?.insulinOnBoard, iob > 0.05 {
                            Text(String(format: "%0.1f", iob))
                                .font(.title3)
                                .foregroundColor(.blue)
                        } else {
                            Text("-")
                                .font(.title3)
                                .foregroundColor(.blue)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    VStack {
                        if let shown {
                            Text(shown.reading.glucoseString)
                                .font(.title2)
                                .minimumScaleFactor(0.3)
                                .lineLimit(1)
                            HStack(spacing: 3) {
                                // Whose reading it is, once there are two
                                // places it can come from.
                                if stateViewModel.sensorStatus.isReadingDirectly {
                                    Image(systemName: shown.source == .watch ? "applewatch" : "iphone")
                                        .font(.system(size: 10))
                                        .foregroundColor(.gray)
                                }
                                Text("\(shown.reading.minutesOld(now: context.date))m")
                                    .font(.system(size: 10))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(shown.reading.ageColor(now: context.date))
                                    .cornerRadius(3)
                            }
                        } else {
                            Text("-").font(.title2)
                            Text("mg/dl").font(.system(size: 10))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    VStack {
                        Text("Pred").font(.caption)
                        if phoneIsFresh, let prediction = stateViewModel.appState?.predictedGlucose, let isPredictedGlucoseInRange = stateViewModel.appState?.isPredictedGlucoseInRange {
                            let color: Color = isPredictedGlucoseInRange ? .blue : .yellow
                            Text("\(String(format: "%0.0f", prediction))")
                                .font(.title3)
                                .foregroundColor(color)
                        } else {
                            Text("-")
                                .font(.title3)
                                .foregroundColor(.blue)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity)
                // Why the watch has no reading of its own, when that needs
                // doing something about or waiting for.
                if let message = stateViewModel.sensorStatus.message {
                    Text(message.text(now: context.date))
                        .font(.system(size: 11))
                        .foregroundColor(.yellow)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
            }
        }
    }
}

#Preview {
    let workoutManager = WorkoutManager.preview()
    let alertManager = GlucoseAlertManager(workoutManager: workoutManager)
    let viewModel = StateViewModel.preview(alertManager: alertManager)
        
    GlucoseView()
        .environmentObject(viewModel)
        .environmentObject(workoutManager)
}
