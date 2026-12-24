//
//  WatchSensorLog.swift
//  BioKernelWatch Watch App
//
//  A small rolling log of the watch's own session with the sensor: the kit's
//  device log (its `[g7-watch]` lines above all) and what the host did about
//  it. The watch reads the sensor from background wakes nobody is looking at,
//  and a stalled session leaves no other trace
//  (dev/backlog/direct-g7-watch.md, Phase 3; g7_sensor_kit_fix.md is what a
//  missing device log costs).
//
//  Two files, the current one and the one before it, about a day between
//  them. `WatchLogTransfer` sends them to the phone.
//

import Foundation
import os

final class WatchSensorLog: @unchecked Sendable {
    static let currentFileName = "g7-watch.log"
    static let previousFileName = "g7-watch.1.log"

    // All file state below is touched only on this queue. The kit logs from
    // its own queues, the host from the main actor.
    private let queue = DispatchQueue(label: "com.getgrowthmetrics.BioKernel.watchSensorLog", qos: .utility)
    private let directory: URL?
    private let maxBytesPerFile: Int
    private let logger = Logger(subsystem: "com.getgrowthmetrics.BioKernel.watchkitapp", category: "WatchSensor")
    private let timestampFormatter: ISO8601DateFormatter
    private var handle: FileHandle?
    private var bytesInCurrentFile = 0

    init(
        directory: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
        maxBytesPerFile: Int = 512 * 1024
    ) {
        self.directory = directory
        self.maxBytesPerFile = maxBytesPerFile
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.timestampFormatter = formatter
    }

    func log(_ message: String, at date: Date = Date()) {
        logger.log("\(message, privacy: .public)")
        queue.async { [self] in
            append("\(timestampFormatter.string(from: date)) \(message)\n")
        }
    }

    /// The log files that exist, oldest first, once everything logged so far
    /// is on disk.
    func files() async -> [URL] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                try? handle?.synchronize()
                let existing = [Self.previousFileName, Self.currentFileName]
                    .compactMap { directory?.appendingPathComponent($0) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                continuation.resume(returning: existing)
            }
        }
    }

    // MARK: - On the queue

    private func append(_ line: String) {
        guard let directory else { return }
        let current = directory.appendingPathComponent(Self.currentFileName)
        if bytesInCurrentFile >= maxBytesPerFile {
            rotate(current: current, previous: directory.appendingPathComponent(Self.previousFileName))
        }
        guard let handle = openedHandle(for: current) else { return }
        let data = Data(line.utf8)
        do {
            try handle.write(contentsOf: data)
            bytesInCurrentFile += data.count
        } catch {
            logger.error("Could not write the sensor log: \(String(describing: error), privacy: .public)")
            closeHandle()
        }
    }

    private func openedHandle(for url: URL) -> FileHandle? {
        if let handle { return handle }
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: url.path) {
            // A Bluetooth wake can come with the watch locked on the charger.
            fileManager.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
        }
        guard let opened = try? FileHandle(forWritingTo: url), let end = try? opened.seekToEnd() else {
            logger.error("Could not open the sensor log")
            return nil
        }
        handle = opened
        bytesInCurrentFile = Int(end)
        return opened
    }

    private func rotate(current: URL, previous: URL) {
        closeHandle()
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: previous)
        do {
            try fileManager.moveItem(at: current, to: previous)
        } catch {
            // Nothing to keep the old lines in: start over rather than grow.
            try? fileManager.removeItem(at: current)
        }
    }

    private func closeHandle() {
        try? handle?.close()
        handle = nil
        bytesInCurrentFile = 0
    }
}
