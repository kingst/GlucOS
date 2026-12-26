//
//  ClosedLoopDataTypes.swift
//  BioKernel
//
//  Created by Sam King on 12/30/24.
//

import Foundation

public enum DosingDecision: Codable, Equatable {
    case tempBasal(unitsPerHour: Double)
    case microBolus(units: Double)
    case suspendForBiologicalInvariant(mgDlPerHour: Double)
    
    var tempBasalUnitsPerHour: Double? {
        if case .tempBasal(let unitsPerHour) = self { return unitsPerHour }
        return nil
    }
    
    var microBolusUnits: Double? {
        if case .microBolus(let units) = self { return units }
        return nil
    }
}

public enum SkipReason: String, Codable {
    case openLoop
    case glucoseReadingStale
    case pumpReadingStale
    case noPumpManager
}

public enum LoopOutcome: Codable {
    case skipped(SkipReason)
    case dosed(LoopSnapshot)
    case pumpError(attempted: LoopSnapshot)

    private enum CodingKeys: String, CodingKey {
        case skipped, dosed, pumpError
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let reason = try container.decodeIfPresent(SkipReason.self, forKey: .skipped) {
            self = .skipped(reason)
        } else if let snapshot = try container.decodeIfPresent(LoopSnapshot.self, forKey: .dosed) {
            self = .dosed(snapshot)
        } else if let snapshot = try container.decodeIfPresent(LoopSnapshot.self, forKey: .pumpError) {
            self = .pumpError(attempted: snapshot)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "LoopOutcome must contain one of: skipped, dosed, pumpError"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .skipped(let reason):
            try container.encode(reason, forKey: .skipped)
        case .dosed(let snapshot):
            try container.encode(snapshot, forKey: .dosed)
        case .pumpError(let snapshot):
            try container.encode(snapshot, forKey: .pumpError)
        }
    }
}

public extension LoopOutcome {
    var skipReason: SkipReason? {
        if case .skipped(let reason) = self { return reason }
        return nil
    }

    var snapshot: LoopSnapshot? {
        switch self {
        case .dosed(let snapshot): return snapshot
        case .pumpError(let snapshot): return snapshot
        case .skipped: return nil
        }
    }
}

/// Per-tick candidates the dose selector chose between. Both forms (temp basal,
/// microBolus) are computed every tick; only one fires based on settings.
/// `mlTempBasal` is the model's recommendation post-guardrail-clamp but pre-safety-budget,
/// i.e. what ML wanted to dose. `mlMicroBolus` is derived from `mlTempBasal` via the bolus
/// policy. Both fields are display-only — they never feed the dose selector or pump.
public struct DoseCandidates: Codable {
    let physiologicalTempBasal: Double      // U/hr
    let mlTempBasal: Double                 // U/hr — what ML wanted, pre-safety-budget
    let physiologicalMicroBolus: Double     // U
    let mlMicroBolus: Double                // U - what ML wanted, pre-safety-budget
}

public extension DoseCandidates {
    /// Insulin (U over one loop interval) projected onto the branch that actually
    /// fired. Lets diagnostics compare actual vs phys vs ML on a single axis.
    func insulinPerLoopInterval(for decision: DosingDecision) -> (programmed: Double, physiological: Double, ml: Double) {
        switch decision {
        case .tempBasal(let unitsPerHour):
            return (unitsPerHour / 12, physiologicalTempBasal / 12, mlTempBasal / 12)
        case .microBolus(let units):
            return (units, physiologicalMicroBolus, mlMicroBolus)
        case .suspendForBiologicalInvariant:
            return (0, 0, 0)
        }
    }
}

/// Pre conditions:
///  - settings.maxBasalRateUnitsPerHour > 0
/// Post conditions:
///  - clamp() returns a value in [0, settings.maxBasalRateUnitsPerHour]
///  - returns 0 when glucose <= shutOff or predictedGlucose <= shutOff
///  - returns 0 when raw < 0
public struct Guardrails {
    let settings: CodableSettings
    let glucoseInMgDl: Double
    let predictedGlucoseInMgDl: Double
    let roundToSupportedBasalRate: (Double) -> Double

    func clamp(_ raw: Double) -> Double {
        var newBasalRate = roundToSupportedBasalRate(raw)
        if newBasalRate > settings.maxBasalRateUnitsPerHour {
            newBasalRate = settings.maxBasalRateUnitsPerHour
        }
        if newBasalRate < 0.0 {
            newBasalRate = 0.0
        }
        if shouldShutOff() {
            newBasalRate = 0.0
        }
        return newBasalRate
    }

    func shouldShutOff() -> Bool {
        let shutOffGlucose = settings.shutOffGlucoseInMgDl
        return glucoseInMgDl <= shutOffGlucose || predictedGlucoseInMgDl <= shutOffGlucose
    }
}

public struct MicroBolusPolicy {
    let throttleInSeconds: TimeInterval
    let glucoseMarginMgDl: Double

    init(throttleInSeconds: TimeInterval = 252, glucoseMarginMgDl: Double = 20) {
        self.throttleInSeconds = throttleInSeconds
        self.glucoseMarginMgDl = glucoseMarginMgDl
    }

    func amount(
        tempBasal: Double,
        settings: CodableSettings,
        glucoseInMgDl: Double,
        targetGlucoseInMgDl: Double,
        at: Date,
        lastMicroBolus: Date?,
        roundToSupportedBolusVolume: (Double) -> Double
    ) -> Double? {
        guard pastThrottleWindow(at: at, lastMicroBolus: lastMicroBolus) else { return nil }
        guard glucoseAboveGate(glucoseInMgDl: glucoseInMgDl, targetGlucoseInMgDl: targetGlucoseInMgDl) else { return nil }
        guard let insulin = correctionInsulin(tempBasal: tempBasal, settings: settings) else { return nil }

        // Deliver part for now so that if nothing changes we deliver the full amount over 15-30 minutes
        let correctionDurationHours = settings.correctionDurationInSeconds / 60.minutesToSeconds()
        let maxBolus = settings.maxBasalRateUnitsPerHour * correctionDurationHours
        let amount = (settings.getMicroBolusDoseFactor() * insulin).clamp(low: 0, high: min(insulin, maxBolus))

        return roundToSupportedBolusVolume(amount)
    }

    func pastThrottleWindow(at: Date, lastMicroBolus: Date?) -> Bool {
        guard let lastMicroBolus = lastMicroBolus else { return true }
        return at.timeIntervalSince(lastMicroBolus) > throttleInSeconds
    }

    func glucoseAboveGate(glucoseInMgDl: Double, targetGlucoseInMgDl: Double) -> Bool {
        return glucoseInMgDl >= targetGlucoseInMgDl + glucoseMarginMgDl
    }

    /// Converts a temp basal rate to an insulin amount over the correction window.
    /// Returns nil if the duration is non-positive or the resulting insulin is non-positive.
    func correctionInsulin(tempBasal: Double, settings: CodableSettings) -> Double? {
        let correctionDurationHours = settings.correctionDurationInSeconds / 60.minutesToSeconds()
        guard correctionDurationHours > 0 else { return nil }
        let insulin = tempBasal * correctionDurationHours
        guard insulin > 0 else { return nil }
        return insulin
    }
}

public enum DoseSelector {
    static let biologicalInvariantThresholdMgDlPerHour: Double = -35
    static let minimumMicroBolusUnits: Double = 0.025

    /// post condition: exactly one dosing branch is selected per tick
    static func decide(
        settings: CodableSettings,
        physiologicalTempBasal: Double,
        safetyTempBasal: Double,
        microBolusPhysiological: Double,
        microBolusSafety: Double,
        biologicalInvariant: Double?
    ) -> DosingDecision {
        let tempBasalCandidate: Double
        let microBolusCandidate: Double

        if settings.useMachineLearningClosedLoop {
            tempBasalCandidate = safetyTempBasal
            microBolusCandidate = microBolusSafety
        } else {
            tempBasalCandidate = physiologicalTempBasal
            microBolusCandidate = microBolusPhysiological
        }

        if settings.isBiologicalInvariantEnabled(), let biologicalInvariant = biologicalInvariant, biologicalInvariant < biologicalInvariantThresholdMgDlPerHour {
            return .suspendForBiologicalInvariant(mgDlPerHour: biologicalInvariant)
        }

        if settings.isMicroBolusEnabled(), microBolusCandidate > minimumMicroBolusUnits {
            return .microBolus(units: microBolusCandidate)
        }

        return .tempBasal(unitsPerHour: tempBasalCandidate)
    }
}

public struct LoopSnapshotInputs: Codable {
    let glucoseInMgDl: Double
    let insulinOnBoard: Double
}

/// Inputs needed to deterministically replay the dosing pipeline against a
/// persisted result. Held separately from `LoopSnapshotInputs` so that UI code
/// reading the lean snapshot doesn't pay for the heavier replay payload.
public struct LoopReplayInputs: Codable {
    let dataFrame: [AddedGlucoseDataRow]?
    let lastMicroBolus: Date?
}

public struct StageTimings: Codable {
    let pidDurationInSeconds: TimeInterval
    let mlDurationInSeconds: TimeInterval
    let safetyDurationInSeconds: TimeInterval
}

/// What one run of the pipeline produced.
///
/// `targetGlucoseInMgDl`, `insulinSensitivity` and `basalRate` always hold the
/// values from the settings. What an override put in their place is recorded
/// beside them, only while that override is on
/// (dev/backlog/more-settings-automation.md, "What each tick records").
///
/// Whether a target override or a dosing override was on is not a field of
/// its own: one was on exactly when its value below is present.
public struct PipelineOutputs: Codable {
    let predictedGlucoseInMgDl: Double
    /// The settings target: what this tick would have dosed toward with no
    /// override, so it is the value after the service's [70, 140] clamp.
    let targetGlucoseInMgDl: Double
    /// The policy identifier of the override in effect on this tick, whether
    /// it moved the target, scaled dosing or both. nil with no override
    /// (dev/backlog/override-mechanism.md, "What each tick records").
    let overridePolicy: String?
    /// The target this tick dosed toward, only while an override moves the
    /// target.
    let overrideTargetGlucoseInMgDl: Double?
    let insulinSensitivity: Double
    let basalRate: Double
    /// The scaled values the PID dosed with, only while an override scales
    /// dosing. The integrator input and the biological invariant stay on the
    /// settings values above.
    let overrideBasalRate: Double?
    let overrideInsulinSensitivity: Double?
    /// The dosing multiplier the scaled pair above came from, after the
    /// override guardrails' clamp, only while an override scales dosing.
    ///
    /// The loop record store has no column for it. Its reader is the AI
    /// interface's settings row, which publishes the settings pair and this
    /// multiplier (dev/backlog/ai-interface-ext.md).
    let overrideDosingMultiplier: Double?
    let pidTempBasalResult: PIDTempBasalResult
    let candidates: DoseCandidates
    let machineLearningInsulinLastThreeHours: Double
    let decision: DosingDecision
    let timings: StageTimings
    let predictedAddedGlucoseInMgDlPerHour: Double

    enum CodingKeys: String, CodingKey {
        case predictedGlucoseInMgDl
        case targetGlucoseInMgDl
        case overridePolicy
        case overrideTargetGlucoseInMgDl
        case insulinSensitivity
        case basalRate
        case overrideBasalRate
        case overrideInsulinSensitivity
        case overrideDosingMultiplier
        case pidTempBasalResult
        case candidates
        case machineLearningInsulinLastThreeHours
        case decision
        case timings
        case predictedAddedGlucoseInMgDlPerHour
    }
}

extension PipelineOutputs {
    /// Hand-written only so the override fields can default: a replay
    /// fixture in `BioKernelTests/Resources` that predates them still has to
    /// load, and reads as a tick with no override. A payload from a build
    /// that wrote `targetSource` and `dosingOverrideEnabled` loads too: those
    /// keys are no longer read. `encode(to:)` stays synthesized, and
    /// declaring this in an extension keeps the memberwise initializer.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.predictedGlucoseInMgDl = try container.decode(Double.self, forKey: .predictedGlucoseInMgDl)
        self.targetGlucoseInMgDl = try container.decode(Double.self, forKey: .targetGlucoseInMgDl)
        self.overridePolicy = try container.decodeIfPresent(String.self, forKey: .overridePolicy)
        self.overrideTargetGlucoseInMgDl = try container.decodeIfPresent(Double.self, forKey: .overrideTargetGlucoseInMgDl)
        self.insulinSensitivity = try container.decode(Double.self, forKey: .insulinSensitivity)
        self.basalRate = try container.decode(Double.self, forKey: .basalRate)
        self.overrideBasalRate = try container.decodeIfPresent(Double.self, forKey: .overrideBasalRate)
        self.overrideInsulinSensitivity = try container.decodeIfPresent(Double.self, forKey: .overrideInsulinSensitivity)
        self.overrideDosingMultiplier = try container.decodeIfPresent(Double.self, forKey: .overrideDosingMultiplier)
        self.pidTempBasalResult = try container.decode(PIDTempBasalResult.self, forKey: .pidTempBasalResult)
        self.candidates = try container.decode(DoseCandidates.self, forKey: .candidates)
        self.machineLearningInsulinLastThreeHours = try container.decode(Double.self, forKey: .machineLearningInsulinLastThreeHours)
        self.decision = try container.decode(DosingDecision.self, forKey: .decision)
        self.timings = try container.decode(StageTimings.self, forKey: .timings)
        self.predictedAddedGlucoseInMgDlPerHour = try container.decode(Double.self, forKey: .predictedAddedGlucoseInMgDlPerHour)
    }
}

public struct LoopSnapshot: Codable {
    let inputs: LoopSnapshotInputs
    let outputs: PipelineOutputs
    let replay: LoopReplayInputs
}

/// Runtime inputs to the dosing pipeline. Not Codable: holds rounding closures that
/// can't be persisted. The persisted subset is `LoopSnapshotInputs`.
public struct LoopInputs {
    let at: Date
    let settings: CodableSettings
    let glucoseInMgDl: Double
    let insulinOnBoard: Double
    let dataFrame: [AddedGlucoseDataRow]?
    let lastMicroBolus: Date?
    let roundToSupportedBasalRate: (Double) -> Double
    let roundToSupportedBolusVolume: (Double) -> Double
}

/// Pure dosing pipeline. Holds no mutable state; depends only on the model services
/// (which are themselves actors). Takes `LoopInputs` and returns `PipelineOutputs`.
struct DosingPipeline {
    let physiological: PhysiologicalModels
    let machineLearning: MachineLearning
    let safety: SafetyService
    let target: TargetGlucoseService
    let microBolusPolicy: MicroBolusPolicy

    init(
        physiological: PhysiologicalModels,
        machineLearning: MachineLearning,
        safety: SafetyService,
        target: TargetGlucoseService,
        microBolusPolicy: MicroBolusPolicy = MicroBolusPolicy()
    ) {
        self.physiological = physiological
        self.machineLearning = machineLearning
        self.safety = safety
        self.target = target
        self.microBolusPolicy = microBolusPolicy
    }

    func run(_ inputs: LoopInputs) async -> PipelineOutputs {
        let settings = inputs.settings
        let at = inputs.at
        let glucoseInMgDl = inputs.glucoseInMgDl
        let insulinOnBoard = inputs.insulinOnBoard
        let dataFrame = inputs.dataFrame

        // The settings values. These are what is recorded on every tick, and
        // what the added-glucose estimate below uses.
        let basalRate = settings.learnedBasalRate(at: at)
        let insulinSensitivity = settings.learnedInsulinSensitivity(at: at)
        let predictedGlucoseInMgDl = await physiological.predictGlucoseIn15Minutes(from: at) ?? glucoseInMgDl
        // The one read of the target per tick. The PID error, the ML dynamic-ISF
        // scaling and the micro-bolus gate all take this one number, so a
        // target override reaches all three by changing what this returns.
        let targetGlucose = await target.targetGlucose(at: at, settings: settings)
        let targetGlucoseInMgDl = targetGlucose.mgDl

        // A dosing override scales the basal rate and insulin sensitivity the
        // PID doses with, and nothing else. It cannot be applied by handing
        // the pipeline a scaled copy of the settings, because the safety
        // bound, the integrator input and the biological invariant are
        // computed from the same settings and have to stay where they are. So
        // the scaled pair is built here, once, as its own type, and travels
        // beside the settings to the PID, which sizes its dose with it. The
        // integrator input, the biological invariant, the guardrail clamp,
        // the micro-bolus cap, the safety service and the added-glucose
        // estimate all stay on the unscaled settings.
        let dosing = DosingParameters(
            settingsBasalRate: basalRate,
            settingsInsulinSensitivity: insulinSensitivity,
            dosingOverride: targetGlucose.dosingOverride
        )

        let guardrails = Guardrails(
            settings: settings,
            glucoseInMgDl: glucoseInMgDl,
            predictedGlucoseInMgDl: predictedGlucoseInMgDl,
            roundToSupportedBasalRate: inputs.roundToSupportedBasalRate
        )

        let pidStart = Date()
        let pidTempBasal = await physiological.tempBasal(settings: settings, dosing: dosing, glucoseInMgDl: glucoseInMgDl, targetGlucoseInMgDl: targetGlucoseInMgDl, insulinOnBoard: insulinOnBoard, dataFrame: dataFrame, at: at)
        let physiologicalTempBasal = guardrails.clamp(pidTempBasal.tempBasal)
        let pidDuration = Date().timeIntervalSince(pidStart)

        let mlStart = Date()
        let mlTempBasalRaw = await machineLearning.tempBasal(settings: settings, glucoseInMgDl: glucoseInMgDl, targetGlucoseInMgDl: targetGlucoseInMgDl, insulinOnBoard: insulinOnBoard, dataFrame: dataFrame, at: at, pidTempBasal: pidTempBasal) ?? physiologicalTempBasal
        let mlTempBasal = guardrails.clamp(mlTempBasalRaw)
        let mlDuration = Date().timeIntervalSince(mlStart)

        let safetyStart = Date()
        let safetyTempBasalResult = await safety.tempBasal(at: at, settings: settings, reactiveSafeTempBasalUnitsPerHour: physiologicalTempBasal, machineLearningTempBasalUnitsPerHour: mlTempBasal, duration: settings.correctionDurationInSeconds)
        let safetyTempBasal = guardrails.clamp(safetyTempBasalResult.tempBasal)
        let safetyDuration = Date().timeIntervalSince(safetyStart)

        // IMPORTANT: you must run the mlTempBasal through the safety logic and use only
        // that temp basal for micro bolus calculations, or you can use the physiological temp basal
        let microBolusSafety = microBolusPolicy.amount(tempBasal: safetyTempBasal, settings: settings, glucoseInMgDl: glucoseInMgDl, targetGlucoseInMgDl: targetGlucoseInMgDl, at: at, lastMicroBolus: inputs.lastMicroBolus, roundToSupportedBolusVolume: inputs.roundToSupportedBolusVolume) ?? 0.0
        let microBolusPhysiological = microBolusPolicy.amount(tempBasal: physiologicalTempBasal, settings: settings, glucoseInMgDl: glucoseInMgDl, targetGlucoseInMgDl: targetGlucoseInMgDl, at: at, lastMicroBolus: inputs.lastMicroBolus, roundToSupportedBolusVolume: inputs.roundToSupportedBolusVolume) ?? 0.0
        // Display-only: what the bolus policy would produce from the raw ML temp basal.
        // Not fed to the dose selector or pump — the IMPORTANT rule above still holds.
        let microBolusMl = microBolusPolicy.amount(tempBasal: mlTempBasal, settings: settings, glucoseInMgDl: glucoseInMgDl, targetGlucoseInMgDl: targetGlucoseInMgDl, at: at, lastMicroBolus: inputs.lastMicroBolus, roundToSupportedBolusVolume: inputs.roundToSupportedBolusVolume) ?? 0.0
        // On the settings values, not the dosing pair: a dosing override
        // changes how much we dose, not what glucose is checked against.
        let biologicalInvariant = await physiological.deltaGlucoseError(settings: settings, dataFrame: dataFrame, at: at)

        let decision = DoseSelector.decide(
            settings: settings,
            physiologicalTempBasal: physiologicalTempBasal,
            safetyTempBasal: safetyTempBasal,
            microBolusPhysiological: microBolusPhysiological,
            microBolusSafety: microBolusSafety,
            biologicalInvariant: biologicalInvariant
        )

        let candidates = DoseCandidates(
            physiologicalTempBasal: physiologicalTempBasal,
            mlTempBasal: mlTempBasal,
            physiologicalMicroBolus: microBolusPhysiological,
            mlMicroBolus: microBolusMl
        )

        let addedGlucose = dataFrame?.addedGlucosePerHour30m(insulinSensitivity: insulinSensitivity) ?? 0

        return PipelineOutputs(
            predictedGlucoseInMgDl: predictedGlucoseInMgDl,
            targetGlucoseInMgDl: targetGlucose.settingsMgDl,
            overridePolicy: targetGlucose.overridePolicy,
            overrideTargetGlucoseInMgDl: targetGlucose.overrideMovesTarget ? targetGlucoseInMgDl : nil,
            insulinSensitivity: insulinSensitivity,
            basalRate: basalRate,
            overrideBasalRate: dosing.isOverridden ? dosing.basalRate : nil,
            overrideInsulinSensitivity: dosing.isOverridden ? dosing.insulinSensitivity : nil,
            // The same dosing override `dosing` was built from, so it is
            // present on exactly the ticks the scaled pair is.
            overrideDosingMultiplier: targetGlucose.dosingOverride?.dosingMultiplier,
            pidTempBasalResult: pidTempBasal,
            candidates: candidates,
            machineLearningInsulinLastThreeHours: safetyTempBasalResult.machineLearningInsulinLastThreeHours,
            decision: decision,
            timings: StageTimings(
                pidDurationInSeconds: pidDuration,
                mlDurationInSeconds: mlDuration,
                safetyDurationInSeconds: safetyDuration
            ),
            predictedAddedGlucoseInMgDlPerHour: addedGlucose
        )
    }
}

public struct ClosedLoopResult: Codable {
    public let at: Date
    public let durationInSeconds: TimeInterval
    public let settings: CodableSettings
    public let cgmPumpMetadata: CgmPumpMetadata
    public let outcome: LoopOutcome

    private init(at: Date, settings: CodableSettings, cgmPumpMetadata: CgmPumpMetadata, outcome: LoopOutcome) {
        self.at = at
        self.durationInSeconds = Date().timeIntervalSince(at)
        self.settings = settings
        self.cgmPumpMetadata = cgmPumpMetadata
        self.outcome = outcome
    }

    public static func skipped(at: Date, reason: SkipReason, settings: CodableSettings, cgmPumpMetadata: CgmPumpMetadata) -> ClosedLoopResult {
        ClosedLoopResult(at: at, settings: settings, cgmPumpMetadata: cgmPumpMetadata, outcome: .skipped(reason))
    }

    public static func dosed(at: Date, settings: CodableSettings, cgmPumpMetadata: CgmPumpMetadata, snapshot: LoopSnapshot) -> ClosedLoopResult {
        ClosedLoopResult(at: at, settings: settings, cgmPumpMetadata: cgmPumpMetadata, outcome: .dosed(snapshot))
    }

    public static func pumpError(at: Date, settings: CodableSettings, cgmPumpMetadata: CgmPumpMetadata, snapshot: LoopSnapshot) -> ClosedLoopResult {
        ClosedLoopResult(at: at, settings: settings, cgmPumpMetadata: cgmPumpMetadata, outcome: .pumpError(attempted: snapshot))
    }
}
