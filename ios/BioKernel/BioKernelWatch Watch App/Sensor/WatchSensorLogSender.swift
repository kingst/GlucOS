//
//  WatchSensorLogSender.swift
//  BioKernelWatch Watch App
//
//  Sends the watch's sensor log to the phone as one file, when asked from the
//  sensor page. The phone keeps it under Data export
//  (dev/backlog/direct-g7-watch.md, Phase 3).
//

import Foundation
import WatchConnectivity

@MainActor
final class WatchSensorLogSender: ObservableObject {
    enum State: Equatable {
        case idle
        case preparing
        /// Handed to WatchConnectivity, which delivers it when the phone is
        /// next in reach.
        case queued(at: Date)
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    private let log: WatchSensorLog

    init(log: WatchSensorLog) {
        self.log = log
    }

    func sendToPhone() {
        guard state != .preparing else { return }
        // A transfer handed to a session that never activated goes nowhere,
        // and says so only later, through the session delegate.
        guard WCSession.default.activationState == .activated else {
            state = .failed("No connection to the iPhone app")
            return
        }
        state = .preparing
        Task {
            let files = await log.files()
            guard !files.isEmpty else {
                state = .failed("No log yet")
                return
            }
            do {
                // A copy, because the log keeps being written and rotated
                // while the transfer waits for the phone.
                let snapshot = try Self.snapshot(of: files, at: Date())
                WCSession.default.transferFile(snapshot, metadata: [WatchSensorLogTransfer.metadataKey: true])
                state = .queued(at: Date())
            } catch {
                state = .failed("Could not copy the log")
            }
        }
    }

    /// The log files joined oldest first into one file named for the moment
    /// it was taken.
    private static func snapshot(of files: [URL], at date: Date) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(WatchSensorLogTransfer.fileName(takenAt: date))
        var contents = Data()
        for file in files {
            contents.append(try Data(contentsOf: file))
        }
        try contents.write(to: url, options: .atomic)
        return url
    }
}
