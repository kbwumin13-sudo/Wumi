// Syrtis 2.13.2, UsagePace.swift (MIT). Retain linear estimator only.
import Foundation

// Usage pace — port of the Tauri app's src/lib/usagePace.ts (itself ported
// from codexbar's UsagePace).
//
// Linear mode derives expected usage and run-out time from elapsed duration.
// Historical mode consumes one coherent Rust projection instead. Both compare
// expected with actual usage to classify the gap: positive delta = ahead of
// pace ("in deficit", burning fast); negative = behind ("in reserve").

/// How the pace marker is derived (`PaceMode` in settings.ts).
public enum PaceMode: String, CaseIterable, Sendable {
    case historical, linear, off
}

public enum PaceStage: Sendable, Equatable {
    case onTrack
    case slightlyAhead, ahead, farAhead
    case slightlyBehind, behind, farBehind

    public var isDeficit: Bool {
        switch self {
        case .slightlyAhead, .ahead, .farAhead: return true
        default: return false
        }
    }
}

/// The source of the expected-usage projection.
public enum UsagePaceBasis: Sendable, Equatable {
    case linear
    case historical
}

public struct UsagePace: Sendable {
    public let stage: PaceStage
    public let basis: UsagePaceBasis
    /// actual − expected, in percentage points (>0 = ahead/deficit).
    public let deltaPercent: Double
    public let expectedUsedPercent: Double
    public let actualUsedPercent: Double
    /// Seconds until the window empties, if before reset. Historical mode uses
    /// the backend evaluator's value; linear mode derives it locally.
    public let etaSeconds: Double?
    /// True if the current rate lasts past the reset (won't run out).
    public let willLastToReset: Bool
}
private func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
    min(hi, max(lo, v))
}

private func stageFor(_ delta: Double) -> PaceStage {
    let a = abs(delta)
    if a <= 2 { return .onTrack }
    if a <= 6 { return delta >= 0 ? .slightlyAhead : .slightlyBehind }
    if a <= 12 { return delta >= 0 ? .ahead : .behind }
    return delta >= 0 ? .farAhead : .farBehind
}
extension UsagePace {
    public static func compute(usedPercent:Double, duration:Double, untilReset:Double)->UsagePace? {
        guard duration>0,untilReset>0,untilReset<=duration,usedPercent.isFinite else {return nil}
        let timing=(elapsed:duration-untilReset,duration:duration,timeUntilReset:untilReset)
        let elapsed = timing.elapsed
        let expected = clamp(elapsed / timing.duration * 100, 0, 100)
        let actual = clamp(usedPercent, 0, 100)
        if elapsed == 0 && actual > 0 { return nil }

        let delta = actual - expected

        var etaSeconds: Double?
        var willLastToReset = false
        if elapsed > 0 && actual > 0 {
            let rate = actual / elapsed // %% per second
            if rate > 0 {
                let remaining = max(0, 100 - actual)
                let candidate = remaining / rate
                if candidate >= timing.timeUntilReset {
                    willLastToReset = true
                } else {
                    etaSeconds = candidate
                }
            }
        } else if elapsed > 0 && actual == 0 {
            willLastToReset = true
        }

        return UsagePace(
            stage: stageFor(delta), basis: .linear, deltaPercent: delta,
            expectedUsedPercent: expected, actualUsedPercent: actual,
            etaSeconds: etaSeconds, willLastToReset: willLastToReset)
}
}
