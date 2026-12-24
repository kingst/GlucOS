//
//  WatchComms.swift
//  BioKernel
//
//  Created by Sam King on 12/10/24.
//
import WatchConnectivity

struct PayloadKeys {
    static let timestamp = "timestamp"
    static let glucoseReadingsData = "glucoseReadingsData"
    static let predictedGlucose = "predictedGlucose"
    static let isPredictedGlucoseInRange = "isPredictedGlucoseInRange"
    static let insulinOnBoard = "insulinOnBoard"
    static let glucoseAlertsData = "glucoseAlertsData"
    static let watchReadsSensor = "watchReadsSensor"
    static let sensorConfiguration = "sensorConfiguration"
}

struct StateGlucoseReadings: Codable, Equatable {
    let at: Date
    let glucoseReadingInMgDl: Double
    let trend: String?
}

/// The phone's glucose alert settings, so the watch can alert on its own
/// readings with the user's thresholds when the phone is away
/// (dev/backlog/direct-g7-watch.md section 4.4). The phone alerts on its
/// 15-minute prediction; the watch has no prediction of its own and compares
/// the reading itself against the same two levels.
struct StateGlucoseAlerts: Codable, Equatable {
    let enabled: Bool
    let lowLevelMgDl: Double
    let highLevelMgDl: Double
    let lowRepeatsSeconds: Double
    let highRepeatsSeconds: Double
}

public struct BioKernelState: Codable {
    let timestamp: Date
    let glucoseReadings: [StateGlucoseReadings]
    /// nil when the phone has no reading in the window it sends. The context
    /// still goes out then, because it also carries the sensor configuration
    /// the watch needs right after a new sensor is paired.
    let predictedGlucose: Double?
    let isPredictedGlucoseInRange: Bool?
    let insulinOnBoard: Double?
    /// nil from a phone build that predates watch alerts.
    let glucoseAlerts: StateGlucoseAlerts?

    enum ParsingError: Error {
        case missingTimestamp
        case invalidGlucoseReadings
    }

    init(_ context: [String: Any]) throws {
        guard let timestamp = context[PayloadKeys.timestamp] as? Date else {
            throw ParsingError.missingTimestamp
        }
        self.timestamp = timestamp

        self.predictedGlucose = context[PayloadKeys.predictedGlucose] as? Double
        self.isPredictedGlucoseInRange = context[PayloadKeys.isPredictedGlucoseInRange] as? Bool
        self.insulinOnBoard = context[PayloadKeys.insulinOnBoard] as? Double

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970

        if let readingsData = context[PayloadKeys.glucoseReadingsData] as? Data {
            guard let readings = try? decoder.decode([StateGlucoseReadings].self, from: readingsData) else {
                throw ParsingError.invalidGlucoseReadings
            }
            self.glucoseReadings = readings
        } else {
            self.glucoseReadings = []
        }

        self.glucoseAlerts = (context[PayloadKeys.glucoseAlertsData] as? Data)
            .flatMap { try? decoder.decode(StateGlucoseAlerts.self, from: $0) }
    }
}

/// What the phone tells the watch about reading the CGM itself
/// (dev/backlog/direct-g7-watch.md section 3.2).
///
/// Parsed apart from `BioKernelState` on purpose: the watch persists that
/// struct to appState.json, and the configuration carries the sensor's
/// pairing code.
struct WatchSensorShare: Equatable, Sendable {
    /// The CGM's "Read on Apple Watch" switch on the phone.
    let watchReadsSensor: Bool
    /// A property-list-encoded LoopKit `SharedDeviceConfiguration`. Opaque
    /// here so this file does not need LoopKit; only sent while the switch is
    /// on.
    let sensorConfiguration: Data?

    static let off = WatchSensorShare(watchReadsSensor: false, sensorConfiguration: nil)

    init(watchReadsSensor: Bool, sensorConfiguration: Data?) {
        self.watchReadsSensor = watchReadsSensor
        self.sensorConfiguration = watchReadsSensor ? sensorConfiguration : nil
    }

    /// A context without the keys (a phone build that predates this) reads as
    /// off, which makes the watch let go of the sensor.
    init(_ context: [String: Any]) {
        self.init(
            watchReadsSensor: context[PayloadKeys.watchReadsSensor] as? Bool ?? false,
            sensorConfiguration: context[PayloadKeys.sensorConfiguration] as? Data
        )
    }

    /// The keys this adds to an application context.
    var payload: [String: Any] {
        var payload: [String: Any] = [PayloadKeys.watchReadsSensor: watchReadsSensor]
        if let sensorConfiguration {
            payload[PayloadKeys.sensorConfiguration] = sensorConfiguration
        }
        return payload
    }

    /// Equal when they say the same thing, which is not when their bytes
    /// match: a binary property list writes a dictionary's keys in whatever
    /// order the dictionary yields them, so encoding one configuration twice
    /// can give two different `Data`. Comparing bytes would have the phone
    /// see a changed sensor where nothing changed.
    static func == (first: WatchSensorShare, second: WatchSensorShare) -> Bool {
        guard first.watchReadsSensor == second.watchReadsSensor else { return false }
        switch (first.sensorConfiguration, second.sensorConfiguration) {
        case (nil, nil):
            return true
        case let (first?, second?):
            if first == second { return true }
            guard let first = try? PropertyListSerialization.propertyList(from: first, format: nil) as? NSDictionary,
                  let second = try? PropertyListSerialization.propertyList(from: second, format: nil) as? NSDictionary else {
                return false
            }
            return first.isEqual(second)
        default:
            return false
        }
    }

    /// Whether two of the phone's exports name the same G7 sensor and pairing
    /// code. Only then may the watch keep the session it has, and with it the
    /// sensor it has found and bonded with; anything else is a new pairing.
    /// The three fields are the ones G7SensorKit exports
    /// (`G7CGMManagerState.sharedState`). A key a later kit adds to the export
    /// is not a new sensor.
    static func sameSensor(_ first: [String: Any], _ second: [String: Any]) -> Bool {
        return ["sensorID", "activatedAt", "pairingCode"].allSatisfy { key in
            switch (first[key] as? NSObject, second[key] as? NSObject) {
            case (nil, nil): return true
            case let (first?, second?): return first.isEqual(second)
            default: return false
            }
        }
    }
}

/// The watch's sensor log, sent to the phone as a file when asked for from
/// the watch (dev/backlog/direct-g7-watch.md, Phase 3). The one thing that
/// travels from the watch to the phone, and it is a text file for a person to
/// read: nothing on the phone parses it, and no reading comes back this way.
enum WatchSensorLogTransfer {
    /// Marks a transferred file as the watch's sensor log.
    static let metadataKey = "watchSensorLog"
    /// Under the phone's documents directory.
    static let inboxDirectoryName = "WatchSensorLogs"
    /// The phone keeps this many, newest first.
    static let keptFiles = 5
    /// What the watch names a snapshot of its log: this, the UTC time it was
    /// taken, and `fileExtension`. The inbox takes nothing named otherwise.
    static let fileNamePrefix = "g7-watch-"
    static let fileExtension = "log"

    static func fileName(takenAt date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "\(fileNamePrefix)\(formatter.string(from: date)).\(fileExtension)"
    }

    static func inboxDirectory() -> URL? {
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent(inboxDirectoryName, isDirectory: true)
    }

    /// What the phone has received, newest first. The names carry the time
    /// the watch took the snapshot, so name order is time order.
    static func receivedFiles(in inbox: URL? = inboxDirectory()) -> [URL] {
        guard let inbox,
              let files = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil) else {
            return []
        }
        return files.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Moves a received file into the inbox. Has to finish before the session
    /// delegate returns, which is when the system deletes the original.
    static func receive(fileAt url: URL, metadata: [String: Any]?, inbox: URL? = inboxDirectory()) {
        let name = url.lastPathComponent
        guard metadata?[metadataKey] as? Bool == true,
              name.hasPrefix(fileNamePrefix), url.pathExtension == fileExtension,
              let inbox else { return }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: inbox, withIntermediateDirectories: true)
            let destination = inbox.appendingPathComponent(name)
            try? fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            print("WC: could not keep the watch's sensor log: \(error)")
            return
        }
        for old in receivedFiles(in: inbox).dropFirst(keptFiles) {
            try? fileManager.removeItem(at: old)
        }
    }
}

extension BioKernelState {
    static func preview() -> BioKernelState {
        // Create last 15 minutes of glucose readings
        let now = Date()
        var readings: [StateGlucoseReadings] = []
        
        // Generate readings every 5 minutes for the last hour
        for i in 0..<12 {
            let timestamp = now.addingTimeInterval(TimeInterval(-300 * i)) // 5 minutes * i
            // Create a somewhat realistic glucose curve
            let baseGlucose = 118.0
            let variation = sin(Double(i) * 0.5) * 15 // Add some wave-like variation
            let reading = StateGlucoseReadings(
                at: timestamp,
                glucoseReadingInMgDl: baseGlucose + variation,
                trend: ""
            )
            readings.append(reading)
        }
        readings.reverse()
        
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        
        // Create preview context
        let context: [String: Any] = [
            PayloadKeys.timestamp: now,
            PayloadKeys.predictedGlucose: 125.0,
            PayloadKeys.isPredictedGlucoseInRange: true,
            PayloadKeys.insulinOnBoard: 2.3,
            PayloadKeys.glucoseReadingsData: try! encoder.encode(readings)
        ]
        
        // Create preview state
        return try! BioKernelState(context)
    }
}
