//
//  PhysiologicalModels.swift
//  BioKernel
//
//  Created by Sam King on 1/18/24.
//

import Foundation
import LoopKit

public struct PIDTempBasalResult: Codable {
    public let at: Date
    public let Kp: Double
    public let Ki: Double
    public let Kd: Double
    public let filteredGlucose: Double
    public let error: Double
    public let tempBasal: Double
    public let accumulatedError: Double
    public let derivative: Double?
    public let lastGlucose: Double?
    public let lastGlucoseAt: Date?
    public let deltaGlucoseError: Double?
    public let basalRateInsulinOnBoard: Double?
    
    public init(at: Date, Kp: Double, Ki: Double, Kd: Double, filteredGlucose: Double, error: Double, tempBasal: Double, accumulatedError: Double, derivative: Double?, lastGlucose: Double?, lastGlucoseAt: Date?, deltaGlucoseError: Double?, basalRateInsulinOnBoard: Double?) {
        self.at = at
        self.Kp = Kp
        self.Ki = Ki
        self.Kd = Kd
        self.filteredGlucose = filteredGlucose
        self.error = error
        self.tempBasal = tempBasal
        self.accumulatedError = accumulatedError
        self.derivative = derivative
        self.lastGlucose = lastGlucose
        self.lastGlucoseAt = lastGlucoseAt
        self.deltaGlucoseError = deltaGlucoseError
        self.basalRateInsulinOnBoard = basalRateInsulinOnBoard
    }
}

/// The basal rate and insulin sensitivity the PID sizes its dose with: the
/// settings values, or those values scaled by a dosing override
/// (dev/backlog/more-settings-automation.md).
///
/// Its own type so the pair that may be scaled cannot be mistaken for the
/// settings pair, which is also two `Double`s with the same names. This one
/// is built in one place, here, and only `PhysiologicalModels.tempBasal`
/// takes it. The integrator input and the biological invariant are
/// `deltaGlucoseError`, which takes the settings and cannot be handed this.
public struct DosingParameters: Equatable, Sendable {
    let basalRate: Double
    let insulinSensitivity: Double
    /// Whether a dosing override scaled the pair. False means they are the
    /// settings values.
    let isOverridden: Bool

    init(settingsBasalRate: Double, settingsInsulinSensitivity: Double, dosingOverride: DosingOverride?) {
        if let dosingOverride {
            self.basalRate = settingsBasalRate * dosingOverride.basalRateMultiplier
            self.insulinSensitivity = settingsInsulinSensitivity * dosingOverride.insulinSensitivityMultiplier
            self.isOverridden = true
        } else {
            self.basalRate = settingsBasalRate
            self.insulinSensitivity = settingsInsulinSensitivity
            self.isOverridden = false
        }
    }
}

public protocol PhysiologicalModels {
    /// `dosing` is the pair to dose with. It sizes the dose and nothing else:
    /// the PID's basal baseline, the conversion of its output into insulin,
    /// and the basal rate added back in. The integrator input is
    /// `deltaGlucoseError`, which is on the settings values whatever this
    /// pair is.
    func tempBasal(settings: CodableSettings, dosing: DosingParameters, glucoseInMgDl: Double, targetGlucoseInMgDl: Double, insulinOnBoard: Double, dataFrame: [AddedGlucoseDataRow]?, at: Date) async -> PIDTempBasalResult
    func predictGlucoseIn15Minutes(from: Date) async -> Double?
    /// How far glucose moved from what the settings basal rate and insulin
    /// sensitivity explain, in mg/dl per hour. This is the integrator input
    /// and the biological invariant, and a dosing override does not reach it.
    func deltaGlucoseError(settings: CodableSettings, dataFrame: [AddedGlucoseDataRow]?, at: Date) async -> Double?
}

/// Live PID controller state that survives app restart. The same numbers are
/// also captured per-loop inside `PIDTempBasalResult`, and from there into the
/// loop record store's `pid_*` columns, but that is for diagnostics — this file
/// is the source of truth the controller resumes from, which is why
/// `lastGlucose` and `lastGlucoseAt` are not among the columns the store keeps.
/// `savedAt` drives the staleness check in `LocalPhysiologicalModels`: if
/// the next `tempBasal` runs `staleStateThreshold` or more after `savedAt`, the
/// integrator and filter are reset to defaults rather than resumed from a stale
/// snapshot.
struct PIDState: Codable {
    let savedAt: Date
    let lastGlucose: Double?
    let lastGlucoseAt: Date?
    let accumulatedError: Double
    /// The controller's glucose input on the last tick, filtered or raw
    /// depending on the low-pass filter setting. The name is kept so an
    /// existing `pid_state.json` keeps restoring across that setting's
    /// introduction.
    let lastFilteredGlucose: Double?
}

struct PhysiologicalUtilities {
    static func calculateBasalBaselineInsulinOnBoard(basalRate: Double, insulinType: InsulinType) -> Double {
        // we use basalBaselineInsulinOnBoard to figure out how much iob we should have in steady state
        // when we're operating at our basal rate. The insulin model is time-translation invariant
        // (depends only on elapsed time since each dose), so we use a fixed anchor to keep this pure.
        let endDate = Date(timeIntervalSinceReferenceDate: 0)
        let startDate = endDate - 6.hoursToSeconds()
        return DoseEntry(type: .basal, startDate: startDate, endDate: endDate, value: basalRate, unit: .unitsPerHour, decisionId: nil, insulinType: insulinType, isMutable: false).insulinOnBoard(at: endDate)
    }
}

actor LocalPhysiologicalModels: PhysiologicalModels {
    static let staleStateThreshold: TimeInterval = 23 * 60

    private let glucoseStorage: GlucoseStorage
    private let insulinStorage: InsulinStorage
    private let stateStorage: StoredObject
    private var lastSavedAt: Date?

    init(storedObjectFactory: StoredObject.Type, glucoseStorage: GlucoseStorage, insulinStorage: InsulinStorage) {
        self.glucoseStorage = glucoseStorage
        self.insulinStorage = insulinStorage
        let stateStorage = storedObjectFactory.create(fileName: "pid_state.json")
        self.stateStorage = stateStorage
        if let restored: PIDState = try? stateStorage.read() {
            self.lastGlucose = restored.lastGlucose
            self.lastGlucoseAt = restored.lastGlucoseAt
            self.accumulatedError = restored.accumulatedError
            self.lastFilteredGlucose = restored.lastFilteredGlucose
            self.lastSavedAt = restored.savedAt
        }
    }

    func predictGlucoseIn15Minutes(from now: Date) async -> Double? {
        let readings = await glucoseStorage.readingsBetween(startDate: now - Self.predictionLookback, endDate: now)
        return Self.predictGlucoseIn15Minutes(from: now, readings: readings)
    }

    /// How far back the fit looks.
    static let predictionLookback = 30.0.minutesToSeconds()

    /// The prediction itself, over readings the caller has already fetched.
    ///
    /// Split out from the storage read so the same arithmetic can be replayed
    /// at a past instant — `MealDosing`'s run-to-run analysis asks "was a low
    /// predicted during this window", and answering it per CGM tick through the
    /// storage-reading overload would be one 30-minute query per tick. Readings
    /// outside the lookback are filtered here rather than assumed away, so a
    /// caller can hand over a whole window's worth once and ask about every
    /// instant in it.
    ///
    /// Pure, and the only implementation: the live alert path above runs
    /// through here too, so a replayed prediction cannot drift from the one
    /// that fires the alert.
    static func predictGlucoseIn15Minutes(from now: Date, readings: [NewGlucoseSample]) -> Double? {
        // Both ends inclusive, matching `readingsBetween` — the window this
        // replaces was a storage query, and a boundary reading has to land in
        // the fit on the replay path exactly as it does on the live one.
        let glucoseFull = readings
            .filter { $0.date >= now - predictionLookback && $0.date <= now }
            .sorted { $0.date < $1.date }

        // we need at least 2 data points to make a prediction
        guard glucoseFull.count >= 2 else { return nil }

        // grab up to 5 of the most recent readings
        let glucose = {
            if glucoseFull.count > 5 {
                return Array(glucoseFull.dropFirst(glucoseFull.count - 5))
            } else {
                return glucoseFull
            }
        }()

        let x = glucose.map { $0.date.timeIntervalSince(now) }
        let y = glucose.map { $0.quantity.doubleValue(for: .milligramsPerDeciliter) }

        guard let (slope, intercept) = MLUtilities.leastSquaresFit(x: x, y: y) else { return nil }
        let prediction = 15.minutesToSeconds() * slope + intercept
        return prediction
    }
    
    var lastGlucose: Double?
    var lastGlucoseAt: Date?
    var accumulatedError = 0.0
    /// The controller's glucose input on the last tick: the filter's output
    /// when the low-pass filter is on, the raw reading when it is off.
    var lastFilteredGlucose: Double?
    
    /// deltaGlucoseError should get raw CGM values as it does its own filtering, don't pass
    /// lowpass filter values here
    ///
    /// This reads the settings basal rate and insulin sensitivity itself, and
    /// is never handed the pair a dosing override scales
    /// (dev/backlog/more-settings-automation.md). A dosing override changes
    /// how much we dose. It is not evidence that the person's response to
    /// insulin has changed, so what glucose is checked against stays the
    /// settings model, and the integrator input and the biological invariant
    /// are the same with an override on as with it off.
    ///
    /// Scaling the pair would leave the basal term alone, because basal rate
    /// times insulin sensitivity is the same either way, and divide the weight
    /// of `insulinActive` by the dosing multiplier. Under Exercise that
    /// credits each unit of active insulin with more of a glucose drop, which
    /// trips the invariant later and winds the integrator toward more insulin.
    func deltaGlucoseError(settings: CodableSettings, dataFrame: [AddedGlucoseDataRow]?, at: Date) -> Double? {
        let numSteps = 4
        let digestionThreshold = 40.0
        
        guard let dataFrame = dataFrame else { return nil }
        let frame = dataFrame.dropFirst(dataFrame.count - numSteps - 1)
        assert(frame.count == (numSteps+1))
        guard let first = frame.first, let last = frame.last else { return nil }
        
        let deltaGlucose = (last.glucose - first.glucose) * 12 / Double(numSteps)
        let insulinDelivered = frame.dropFirst().map({ $0.insulinDelivered }).reduce(0, +)
        let insulinActive = first.insulinOnBoard - last.insulinOnBoard + insulinDelivered
        
        let basalRate = settings.learnedBasalRate(at: at)
        let insulinSensitivity  = settings.learnedInsulinSensitivity(at: at)
        let basalInsulin =  basalRate * Double(numSteps) / 12
        let theoreticalDeltaGlucose = ((basalInsulin - insulinActive) * insulinSensitivity) * 12 / Double(numSteps)
        
        print("PID> bi: \(basalInsulin) ia: \(insulinActive)")
        print("PID> dg: \(deltaGlucose) tdg: \(theoreticalDeltaGlucose)")
        
        let error = deltaGlucose - theoreticalDeltaGlucose
        guard error < digestionThreshold else { return nil }
        
        return error
    }
    
    func lowPassFilter(glucose: Double, at: Date) -> Double {
        guard let lastGlucoseAt = lastGlucoseAt, let lastFilteredGlucose = lastFilteredGlucose else {
            return glucose
        }
        let deltaTime = at.timeIntervalSince(lastGlucoseAt)
        let timeConstant = TimeInterval(11.3 * 60)
        let alpha = 1 - exp(-deltaTime / timeConstant)
        return alpha * glucose + (1 - alpha) * lastFilteredGlucose
    }
    
    func tempBasal(settings: CodableSettings, dosing: DosingParameters, glucoseInMgDl: Double, targetGlucoseInMgDl: Double, insulinOnBoard: Double, dataFrame: [AddedGlucoseDataRow]?, at: Date) async -> PIDTempBasalResult {
        let basalRate = dosing.basalRate
        let insulinSensitivity = dosing.insulinSensitivity
        if let lastSavedAt, at.timeIntervalSince(lastSavedAt) >= Self.staleStateThreshold || at < lastSavedAt {
            resetPidState()
        }
        let correctionDuration = settings.correctionDurationInSeconds
        let insulinType = await insulinStorage.currentInsulinType()
        // The baseline follows the dosing basal rate, so it moves the
        // moment a dosing override starts or ends while the insulin actually
        // on board still reflects the old rate. `netInsulin` below is what
        // absorbs that: a lower baseline counts the difference as net insulin
        // and dosing drops until it decays, and a higher one clamps at zero,
        // so there is no catch-up dose for the gap.
        let basalBaselineInsulinOnBoard = PhysiologicalUtilities .calculateBasalBaselineInsulinOnBoard(basalRate: basalRate, insulinType: insulinType)
        // The integrator input is on the settings values, not on the dosing
        // pair: see `deltaGlucoseError`.
        let deltaGlucoseError = deltaGlucoseError(settings: settings, dataFrame: dataFrame, at: at)
        
        // PID controller. With the low-pass filter off the controller sees
        // the raw reading, and the derivative is taken over the raw pair
        // (`lastGlucose`) rather than against `lastFilteredGlucose`: on the
        // tick that turns the filter off, the filtered value still lags the
        // raw one by roughly slope x time constant, and pairing raw with
        // filtered would charge that whole lag to one derivative. While off,
        // `lastFilteredGlucose` is written with the raw reading, so turning
        // the filter back on blends from the previous raw value rather than
        // from a filtered value that may be hours stale. The integrator does
        // not depend on the filter either way.
        let filterEnabled = settings.isPidLowPassFilterEnabled()
        let filteredGlucose = filterEnabled ? lowPassFilter(glucose: glucoseInMgDl, at: at) : glucoseInMgDl
        let previousGlucose = filterEnabled ? lastFilteredGlucose : lastGlucose
        let error = filteredGlucose - targetGlucoseInMgDl
        var derivative = 0.0
        if let dt = lastGlucoseAt.map({ at.timeIntervalSince($0) }), dt < 11.minutesToSeconds(), let previousGlucose {
            // these are slighly non-standard for PID but we do it this
            // way to keep our derivative and integral in glucose units
            // to make it easier to set Ki and Kd
            derivative = (filteredGlucose - previousGlucose)
            
            // with this check we're trying to only accumulate errors
            // when we're outside of digestion and accumulate deltaGlucose
            // errors rather than target glucose errors
            if let deltaGlucoseError = deltaGlucoseError {
                accumulatedError += deltaGlucoseError
                accumulatedError = accumulatedError.clamp(low: -240, high: 240)
            }
        }
        
        let Kp = 1.0
        let Ki = settings.getPidIntegratorGain()
        let Kd = settings.getPidDerivativeGain()
        
        let pidOutput = Kp * error + Ki * accumulatedError + Kd * derivative
        print("PID> error: \(error) accumulatedError: \(accumulatedError) derivative: \(derivative) pidOutput: \(pidOutput)")
        print("PID> IoB: \(insulinOnBoard) basalIoB: \(basalBaselineInsulinOnBoard)")
        
        let insulinNeeded = pidOutput / insulinSensitivity
        // this is a form of clamping to deal with integrator anti-windup
        // What happens is if someone goes below the safety threshold and
        // their IoB drops below the basalBaselineInsulinOnBoard then when
        // they come back above the safety threshold the system will try
        // to deliver a bunch of insulin at exactly the wrong time. This
        // check fixes that problem.
        let netInsulin = max(insulinOnBoard - basalBaselineInsulinOnBoard, 0)
        let correctionAmount = insulinNeeded - netInsulin
        // add the basalRate back in so that our default when the correctionAmount is 0 is basalRate
        let tempBasal = correctionAmount * 1.hoursToSeconds() / correctionDuration + basalRate
        
        let result = PIDTempBasalResult(at: at, Kp: Kp, Ki: Ki, Kd: Kd, filteredGlucose: filteredGlucose, error: error, tempBasal: tempBasal, accumulatedError: accumulatedError, derivative: derivative, lastGlucose: lastGlucose, lastGlucoseAt: lastGlucoseAt, deltaGlucoseError: deltaGlucoseError, basalRateInsulinOnBoard: basalBaselineInsulinOnBoard)
        lastGlucose = glucoseInMgDl
        lastGlucoseAt = at
        lastFilteredGlucose = filteredGlucose
        persistState(at: at)

        return result
    }

    private func resetPidState() {
        lastGlucose = nil
        lastGlucoseAt = nil
        accumulatedError = 0.0
        lastFilteredGlucose = nil
    }

    private func persistState(at: Date) {
        lastSavedAt = at
        let state = PIDState(
            savedAt: at,
            lastGlucose: lastGlucose,
            lastGlucoseAt: lastGlucoseAt,
            accumulatedError: accumulatedError,
            lastFilteredGlucose: lastFilteredGlucose
        )
        do {
            try stateStorage.write(state)
        } catch {
            print("Failed to write PID state: \(error)")
        }
    }
}
