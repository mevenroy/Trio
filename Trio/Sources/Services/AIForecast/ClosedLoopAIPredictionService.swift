import Combine
import CoreData
import Foundation
import Swinject

enum PredictionConfidenceLevel: String, Sendable, Codable {
    case high
    case medium
    case low
}

struct ClosedLoop30MinSimulation: Sendable, Equatable {
    let isClosedLoopActive: Bool
    let enactedTempRateUhr: Double
    let scheduledBasalRateUhr: Double
    let tempBasalDeltaUhr: Double
    let projectedSMB30mU: Double
    let projectedNetInsulin30mU: Double
    let glycemicEffectByHorizonMgDL: [Double]

    var delta30mMgDL: Double {
        glycemicEffectByHorizonMgDL.count > 1 ? glycemicEffectByHorizonMgDL[1] : 0
    }

    var delta60mMgDL: Double {
        glycemicEffectByHorizonMgDL.count > 3 ? glycemicEffectByHorizonMgDL[3] : 0
    }
}

struct LivePredictionConfidence: Sendable, Equatable {
    let level: PredictionConfidenceLevel
    let margin30mMgDL: Int
    let margin60mMgDL: Int
    let headline: String
    let drivers: [String]
}

struct ClosedLoopAIPrediction: Sendable, Equatable {
    let anchorDate: Date
    let currentBG: Double
    let horizonsMinutes: [Int]
    let baseAIMgDL: [Double]
    let finalPredictedMgDL: [Double]
    let q10MgDL: [Double]
    let q90MgDL: [Double]
    let interpolated5MinDateValues: [(date: Date, mgDL: Double, lowMgDL: Double, highMgDL: Double)]
    let closedLoop30m: ClosedLoop30MinSimulation
    let confidence: LivePredictionConfidence
    let activity: HealthActivitySnapshot
    let activityEffectByHorizonMgDL: [Double]
    let iob: Double
    let cob: Double
    let isf: Double

    static func == (lhs: ClosedLoopAIPrediction, rhs: ClosedLoopAIPrediction) -> Bool {
        lhs.anchorDate == rhs.anchorDate &&
            lhs.currentBG == rhs.currentBG &&
            lhs.finalPredictedMgDL == rhs.finalPredictedMgDL &&
            lhs.confidence == rhs.confidence &&
            lhs.closedLoop30m == rhs.closedLoop30m &&
            lhs.activity == rhs.activity
    }

    func predicted(atMinutes m: Int) -> Double? {
        guard let idx = horizonsMinutes.firstIndex(of: m), idx < finalPredictedMgDL.count else {
            return nil
        }
        return finalPredictedMgDL[idx]
    }
}

protocol ClosedLoopAIPredictionService: AnyObject {
    var latestPredictionPublisher: AnyPublisher<ClosedLoopAIPrediction?, Never> { get }
    var latestPrediction: ClosedLoopAIPrediction? { get }
    @discardableResult
    func refreshPrediction() async -> ClosedLoopAIPrediction?
}

private actor PredictionRefreshCoordinator {
    private var inFlightTask: Task<ClosedLoopAIPrediction?, Never>?

    func coalesce(_ operation: @escaping @Sendable () async -> ClosedLoopAIPrediction?) async -> ClosedLoopAIPrediction? {
        if let current = inFlightTask, !current.isCancelled {
            return await current.value
        }
        let task = Task {
            await operation()
        }
        inFlightTask = task
        let result = await task.value
        inFlightTask = nil
        return result
    }
}

final class BaseClosedLoopAIPredictionService: ClosedLoopAIPredictionService, Injectable, @unchecked Sendable {
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var fileStorage: FileStorage!
    @Injected() private var healthKitManager: HealthKitManager!

    private let subject = CurrentValueSubject<ClosedLoopAIPrediction?, Never>(nil)
    private let coordinator = PredictionRefreshCoordinator()

    var latestPredictionPublisher: AnyPublisher<ClosedLoopAIPrediction?, Never> {
        subject.eraseToAnyPublisher()
    }

    var latestPrediction: ClosedLoopAIPrediction? {
        subject.value
    }

    init(resolver: Resolver) {
        injectServices(resolver)
    }

    @discardableResult
    func refreshPrediction() async -> ClosedLoopAIPrediction? {
        let result = await coordinator.coalesce { [weak self] in
            guard let self else { return nil }
            return await self.computePrediction()
        }
        if let result {
            subject.send(result)
        }
        return result
    }

    // MARK: - Core Computation

    private func computePrediction() async -> ClosedLoopAIPrediction? {
        let now = Date()
        let dosingMode = settingsManager?.settings.dosingMode ?? .closed
        let preferences = settingsManager?.preferences ?? Preferences()
        let maxSMBMinutes = (preferences.maxSMBBasalMinutes as NSDecimalNumber).doubleValue
        let smbDeliveryRatio = min(max((preferences.smbDeliveryRatio as NSDecimalNumber).doubleValue, 0.1), 1.0)
        let maxBolus = ((settingsManager?.pumpSettings.maxBolus ?? 10) as NSDecimalNumber).doubleValue

        let basalProfile: [BasalProfileEntry] = await fileStorage.retrieveAsync(
            OpenAPS.Settings.basalProfile,
            as: [BasalProfileEntry].self
        ) ?? [BasalProfileEntry](from: OpenAPS.defaults(for: OpenAPS.Settings.basalProfile)) ?? []

        async let activityFuture = healthKitManager.fetchActivitySnapshot()
        async let coreDataInputFuture = fetchCoreDataInputs(now: now, basalProfile: basalProfile)

        let activity = await activityFuture
        guard let inputs = await coreDataInputFuture else {
            return nil
        }

        let ts = inputs.anchorDate.timeIntervalSince1970
        let gridTimes = (0 ..< 25).map { idx -> TimeInterval in
            let offsetMin = Double((idx - 24) * 5)
            return ts + offsetMin * 60.0
        }

        var seq = [Double](repeating: inputs.latestGlucose, count: 25)
        for (i, t) in gridTimes.enumerated() {
            if let v = interpolateGlucose(at: t, sortedReadings: inputs.glucoseReadings, maxGap: 1800) {
                seq[i] = v
            }
        }
        let bg0 = seq[24]

        // Exact causal EMA (alpha = 0.55) from -120m to 0m matching training pipeline
        var ema = [Double](repeating: 0, count: 25)
        ema[0] = seq[0]
        for i in 1 ..< 25 {
            ema[i] = 0.55 * seq[i] + 0.45 * ema[i - 1]
        }
        let bgSmoothed = ema[24]
        let noise0 = bg0 - bgSmoothed

        // 24h contextual stats
        let t24Start = ts - 86400.0
        let readings24 = inputs.glucoseReadings.filter { $0.ts >= t24Start && $0.ts <= ts + 1.0 }
        let mean24h = readings24.isEmpty ? bg0 : (readings24.reduce(0.0) { $0 + $1.value } / Double(readings24.count))
        let std24h: Double = if readings24.count > 5 {
            populationStd(readings24.map(\.value))
        } else {
            25.0
        }
        let bg24hAgo = interpolateGlucose(at: t24Start, sortedReadings: inputs.glucoseReadings, maxGap: 3600) ?? bg0

        // Lags: -5, -10, -15, -30, -45, -60, -90, -120 -> indices 23, 22, 21, 18, 15, 12, 6, 0
        let lagsRel: [Double] = [23, 22, 21, 18, 15, 12, 6, 0].map { bg0 - seq[$0] }
        let v5Sm = ema[24] - ema[23]
        let v15Sm = (ema[24] - ema[21]) / 3.0
        let v30Sm = (ema[24] - ema[18]) / 6.0
        let v60Sm = (ema[24] - ema[12]) / 12.0
        let acc15Sm = (ema[24] - ema[21]) - (ema[21] - ema[18])
        let acc30Sm = (ema[24] - ema[18]) - (ema[18] - ema[12])
        let std60m = populationStd(Array(seq[12 ... 24]))

        let schedBasal: Double = inputs.scheduledBasalUhr
        let bol120: Double = inputs.boluses
            .filter { $0.ts > ts - 7200.0 && $0.ts <= ts }
            .reduce(0.0) { $0 + $1.amount }
        let bas120: Double = integrateBasal(
            from: ts - 7200.0,
            to: ts,
            tempBasals: inputs.tempBasals,
            defaultRate: schedBasal
        )
        let (abs30, abs60, abs120) = futureBolusAbsorption(boluses: inputs.boluses, at: ts)

        let calendar = Calendar.current
        let comps = calendar.dateComponents([.hour, .minute], from: inputs.anchorDate)
        let minuteOfDay = Double((comps.hour ?? 0) * 60 + (comps.minute ?? 0))
        let r1: Double = 2.0 * Double.pi * minuteOfDay / 1440.0
        let r2: Double = 4.0 * Double.pi * minuteOfDay / 1440.0

        var features = [Double]()
        features.reserveCapacity(37)
        let block1: [Double] = [bg0, bgSmoothed, noise0, bg0 - mean24h, std24h, bg0 - bg24hAgo]
        let block2: [Double] = [v5Sm, v15Sm, v30Sm, v60Sm, acc15Sm, acc30Sm, std60m]
        let block3: [Double] = [
            inputs.iob,
            inputs.cob,
            inputs.isf,
            inputs.bgi,
            inputs.dev,
            inputs.enactedRateUhr,
            schedBasal,
            bol120,
            bas120
        ]
        let block4: [Double] = [abs30, abs60, abs120]
        let block5: [Double] = [sin(r1), cos(r1), sin(r2), cos(r2)]
        features.append(contentsOf: block1)
        features.append(contentsOf: lagsRel)
        features.append(contentsOf: block2)
        features.append(contentsOf: block3)
        features.append(contentsOf: block4)
        features.append(contentsOf: block5)

        let rawModel = ClosedLoopAIWeights.predict(features: features)
        let horizons = ClosedLoopAIWeights.horizonsMinutes // [15, 30, 45, 60, 90, 120]

        var baseAIMgDL = [Double](repeating: bg0, count: horizons.count)
        var rawQ10MgDL = [Double](repeating: bg0, count: horizons.count)
        var rawQ90MgDL = [Double](repeating: bg0, count: horizons.count)
        for h in 0 ..< horizons.count {
            baseAIMgDL[h] = clampBG(bg0 + rawModel.deltas[h])
            rawQ10MgDL[h] = clampBG(bg0 + rawModel.q10[h])
            rawQ90MgDL[h] = clampBG(bg0 + rawModel.q90[h])
        }

        // 1) Explicit Closed-Loop 30-Min Simulation
        let closedLoopSim = simulateClosedLoop30Min(
            isClosedLoop: dosingMode == .closed,
            inputs: inputs,
            schedBasal: schedBasal,
            maxSMBMinutes: maxSMBMinutes,
            smbDeliveryRatio: smbDeliveryRatio,
            maxBolus: maxBolus,
            horizons: horizons
        )

        // 2) Apple Health / Apple Watch physical activity effect
        let activityIntensity = computeActivityIntensity(activity: activity)
        let activityEffects = horizons.map { h -> Double in
            guard activityIntensity > 0 else { return 0 }
            // Progressive glucose drop during exercise, peaking over 60-90m
            let timeScale = min(1.15, Double(h) / 55.0)
            return -activityIntensity * 16.0 * timeScale
        }

        // Fuse Base AI + damped marginal Closed-Loop 30m response + Activity
        // Note: Base AI was trained on typical closed-loop runs, so we blend 0.35 of the active
        // loop deviation (stronger when loop suspends or stacks SMBs differently from average).
        var finalMgDL = [Double](repeating: bg0, count: horizons.count)
        var q10FinalMgDL = [Double](repeating: bg0, count: horizons.count)
        var q90FinalMgDL = [Double](repeating: bg0, count: horizons.count)

        let baselineLoopSlopePerU = 0.35
        for h in 0 ..< horizons.count {
            let loopAdjustment = closedLoopSim.isClosedLoopActive
                ? baselineLoopSlopePerU * closedLoopSim.glycemicEffectByHorizonMgDL[h]
                : 0.0
            let shifted = clampBG(baseAIMgDL[h] + loopAdjustment + activityEffects[h])
            finalMgDL[h] = shifted

            // Recenter quantile band around shifted prediction and apply live context widening
            let spreadDown = max(6.0, baseAIMgDL[h] - rawQ10MgDL[h])
            let spreadUp = max(6.0, rawQ90MgDL[h] - baseAIMgDL[h])
            q10FinalMgDL[h] = clampBG(shifted - spreadDown)
            q90FinalMgDL[h] = clampBG(shifted + spreadUp)
        }

        let confidence = buildLiveConfidence(
            now: now,
            anchorDate: inputs.anchorDate,
            noise0: noise0,
            std60m: std60m,
            inputs: inputs,
            activity: activity,
            activityIntensity: activityIntensity,
            closedLoopSim: closedLoopSim,
            q10: q10FinalMgDL,
            q90: q90FinalMgDL
        )

        let series5Min = interpolate5MinSeries(
            anchorDate: inputs.anchorDate,
            bg0: bg0,
            horizons: horizons,
            predicted: finalMgDL,
            lows: q10FinalMgDL,
            highs: q90FinalMgDL
        )

        return ClosedLoopAIPrediction(
            anchorDate: inputs.anchorDate,
            currentBG: bg0,
            horizonsMinutes: horizons,
            baseAIMgDL: baseAIMgDL,
            finalPredictedMgDL: finalMgDL,
            q10MgDL: q10FinalMgDL,
            q90MgDL: q90FinalMgDL,
            interpolated5MinDateValues: series5Min,
            closedLoop30m: closedLoopSim,
            confidence: confidence,
            activity: activity,
            activityEffectByHorizonMgDL: activityEffects,
            iob: inputs.iob,
            cob: inputs.cob,
            isf: inputs.isf
        )
    }

    // MARK: - Closed-Loop 30m Simulation

    private func simulateClosedLoop30Min(
        isClosedLoop: Bool,
        inputs: CoreDataModelInputs,
        schedBasal: Double,
        maxSMBMinutes: Double,
        smbDeliveryRatio: Double,
        maxBolus: Double,
        horizons: [Int]
    ) -> ClosedLoop30MinSimulation {
        guard isClosedLoop else {
            return ClosedLoop30MinSimulation(
                isClosedLoopActive: false,
                enactedTempRateUhr: schedBasal,
                scheduledBasalRateUhr: schedBasal,
                tempBasalDeltaUhr: 0,
                projectedSMB30mU: 0,
                projectedNetInsulin30mU: 0,
                glycemicEffectByHorizonMgDL: Array(repeating: 0, count: horizons.count)
            )
        }

        let enactedRate = inputs.enactedRateUhr
        let basalDeltaUhr = enactedRate - schedBasal
        let activeTempWindowHours = min(30.0, max(5.0, inputs.enactedDurationMin)) / 60.0
        let basalDelta30mU = basalDeltaUhr * activeTempWindowHours

        // Expected SMBs over next 30m: immediate smbToDeliver + conservative follow-through from remaining insulinReq
        let immediateSMB = max(0.0, inputs.smbToDeliver)
        let positiveReq = max(0.0, inputs.insulinReq)
        let maxSMBWindowCap = min(maxBolus, schedBasal * (maxSMBMinutes / 60.0))
        let remainingAfterNow = max(0.0, positiveReq - immediateSMB - max(0.0, basalDelta30mU))
        let followUpSMB = min(maxSMBWindowCap, remainingAfterNow * smbDeliveryRatio)
        let projectedSMB30m = immediateSMB + followUpSMB
        let netInsulin30m = basalDelta30mU + projectedSMB30m

        let effect = horizons.map { hm -> Double in
            let h = Double(hm)
            let smbAbsFraction = max(0.0, 1.0 - Self.iobFraction(tMin: h))
            let basalMidAge = max(0.0, h - 15.0)
            let basalAbsFraction = max(0.0, 1.0 - Self.iobFraction(tMin: basalMidAge))
            let effectiveInsulin = projectedSMB30m * smbAbsFraction + basalDelta30mU * basalAbsFraction
            return -effectiveInsulin * inputs.isf
        }

        return ClosedLoop30MinSimulation(
            isClosedLoopActive: true,
            enactedTempRateUhr: enactedRate,
            scheduledBasalRateUhr: schedBasal,
            tempBasalDeltaUhr: basalDeltaUhr,
            projectedSMB30mU: projectedSMB30m,
            projectedNetInsulin30mU: netInsulin30m,
            glycemicEffectByHorizonMgDL: effect
        )
    }

    // MARK: - Activity & Confidence

    private func computeActivityIntensity(activity: HealthActivitySnapshot) -> Double {
        var score = 0.0
        if activity.isWorkoutActiveOrRecent {
            score = max(score, 0.75)
        }
        if activity.stepsLast30Min >= 500 {
            score = max(score, min(1.0, (activity.stepsLast30Min - 300.0) / 2200.0))
        }
        if activity.activeKcalLast60Min >= 25 {
            score = max(score, min(1.0, (activity.activeKcalLast60Min - 15.0) / 140.0))
        }
        if let hr = activity.latestHeartRateBPM, hr >= 115 {
            score = max(score, min(0.95, (hr - 105.0) / 55.0))
        }
        return min(max(score, 0.0), 1.0)
    }

    private func buildLiveConfidence(
        now: Date,
        anchorDate: Date,
        noise0: Double,
        std60m: Double,
        inputs: CoreDataModelInputs,
        activity: HealthActivitySnapshot,
        activityIntensity: Double,
        closedLoopSim: ClosedLoop30MinSimulation,
        q10: [Double],
        q90: [Double]
    ) -> LivePredictionConfidence {
        // Quantile q10..q90 is 80% CI (~1.28 sigma). Scale by 0.62 to represent calibrated +-1 sigma / ~68% expected error radius.
        let halfWidth30 = q90.count > 1 ? 0.5 * (q90[1] - q10[1]) : 22.0
        let halfWidth60 = q90.count > 3 ? 0.5 * (q90[3] - q10[3]) : 36.0

        var sigma30 = max(8.0, halfWidth30 * 0.62)
        var sigma60 = max(13.0, halfWidth60 * 0.62)

        let stalenessMin = max(0.0, now.timeIntervalSince(anchorDate) / 60.0)
        var reasons = [String]()

        if stalenessMin > 12 {
            sigma30 += min(12.0, (stalenessMin - 12.0) * 0.6)
            sigma60 += min(18.0, (stalenessMin - 12.0) * 0.9)
            reasons.append("CGM ancien (\(Int(stalenessMin.rounded())) min)")
        }
        if abs(noise0) >= 8 || std60m >= 16 {
            sigma30 += 4.5
            sigma60 += 6.5
            reasons.append("Signal CGM agité")
        }
        if inputs.cob >= 10 {
            sigma30 += 3.5
            sigma60 += 6.0
            reasons.append("Repas / COB actif (\(Int(inputs.cob)) g)")
        }
        if activityIntensity >= 0.35 || activity.isExerciseActive {
            sigma30 += 5.5
            sigma60 += 9.0
            let stepsInt = Int(activity.stepsLast30Min.rounded())
            reasons.append("Activité Watch (\(stepsInt) pas/30m)")
        }
        if abs(closedLoopSim.projectedNetInsulin30mU) >= 0.08 {
            let sign = closedLoopSim.projectedNetInsulin30mU >= 0 ? "+" : ""
            reasons.append(String(format: "Boucle fermée %@%.2f U/30m", sign, closedLoopSim.projectedNetInsulin30mU))
        }

        let m30 = Int(sigma30.rounded())
        let m60 = Int(sigma60.rounded())

        let level: PredictionConfidenceLevel
        let headline: String
        if m30 <= 15 && inputs.cob < 8 && activityIntensity < 0.35 && stalenessMin <= 12 {
            level = .high
            headline = "Fiable ±\(m30) mg/dL"
            if reasons.isEmpty {
                reasons.append("Tendance régulière · contexte calme")
            }
        } else if m30 <= 23 && activityIntensity < 0.65 && inputs.cob < 25 {
            level = .medium
            headline = "Modérée ±\(m30) mg/dL"
        } else {
            level = .low
            let contextTag = activityIntensity >= 0.35 ? "Mouvement imprévu" : "Repas / variabilité"
            headline = "\(contextTag) ±\(m30) mg/dL"
        }

        return LivePredictionConfidence(
            level: level,
            margin30mMgDL: m30,
            margin60mMgDL: m60,
            headline: headline,
            drivers: reasons
        )
    }

    private func interpolate5MinSeries(
        anchorDate: Date,
        bg0: Double,
        horizons: [Int],
        predicted: [Double],
        lows: [Double],
        highs: [Double]
    ) -> [(date: Date, mgDL: Double, lowMgDL: Double, highMgDL: Double)] {
        let knotsT: [Double] = [0.0] + horizons.map { Double($0) }
        let knotsY: [Double] = [bg0] + predicted
        let knotsL: [Double] = [bg0] + lows
        let knotsH: [Double] = [bg0] + highs

        func interp(_ values: [Double], at t: Double) -> Double {
            for i in 1 ..< knotsT.count {
                if t <= knotsT[i] {
                    let t0 = knotsT[i - 1], t1 = knotsT[i]
                    let alpha = (t - t0) / max(1e-6, t1 - t0)
                    return values[i - 1] + alpha * (values[i] - values[i - 1])
                }
            }
            return values.last ?? bg0
        }

        var result = [(date: Date, mgDL: Double, lowMgDL: Double, highMgDL: Double)]()
        result.reserveCapacity(25)
        for step in 0 ... 24 {
            let minVal = Double(step * 5)
            result.append((
                date: anchorDate.addingTimeInterval(minVal * 60.0),
                mgDL: clampBG(interp(knotsY, at: minVal)),
                lowMgDL: clampBG(interp(knotsL, at: minVal)),
                highMgDL: clampBG(interp(knotsH, at: minVal))
            ))
        }
        return result
    }

    // MARK: - CoreData Fetch

    private struct TimedGlucose {
        let ts: TimeInterval
        let value: Double
    }

    private struct TimedBolus {
        let ts: TimeInterval
        let amount: Double
    }

    private struct TimedTempBasal {
        let start: TimeInterval
        let end: TimeInterval
        let rate: Double
    }

    private struct CoreDataModelInputs {
        let anchorDate: Date
        let latestGlucose: Double
        let glucoseReadings: [TimedGlucose]
        let boluses: [TimedBolus]
        let tempBasals: [TimedTempBasal]
        let scheduledBasalUhr: Double
        let iob: Double
        let cob: Double
        let isf: Double
        let bgi: Double
        let dev: Double
        let enactedRateUhr: Double
        let enactedDurationMin: Double
        let smbToDeliver: Double
        let insulinReq: Double
    }

    private func fetchCoreDataInputs(
        now: Date,
        basalProfile: [BasalProfileEntry]
    ) async -> CoreDataModelInputs? {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "ClosedLoopAIPredictionFetch"

        return await context.perform {
            let bgRequest: NSFetchRequest<GlucoseStored> = GlucoseStored.fetchRequest()
            bgRequest.predicate = NSPredicate(format: "date >= %@", now.addingTimeInterval(-26 * 3600) as NSDate)
            bgRequest.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]

            let bgObjects = (try? context.fetch(bgRequest)) ?? []
            let readings: [TimedGlucose] = bgObjects.compactMap { row in
                guard let d = row.date else { return nil }
                return TimedGlucose(ts: d.timeIntervalSince1970, value: Double(row.glucose))
            }
            guard let latest = readings.last else {
                return nil
            }
            let anchorDate = Date(timeIntervalSince1970: latest.ts)

            let detRequest: NSFetchRequest<OrefDetermination> = OrefDetermination.fetchRequest()
            detRequest.sortDescriptors = [NSSortDescriptor(key: "timestamp", ascending: false)]
            detRequest.fetchLimit = 1
            let latestDet = (try? context.fetch(detRequest))?.first

            let bolusRequest: NSFetchRequest<BolusStored> = BolusStored.fetchRequest()
            bolusRequest.predicate = NSPredicate(
                format: "pumpEvent.timestamp >= %@",
                anchorDate.addingTimeInterval(-5.5 * 3600) as NSDate
            )
            let bolusObjects = (try? context.fetch(bolusRequest)) ?? []
            let boluses: [TimedBolus] = bolusObjects.compactMap { row in
                guard let ts = row.pumpEvent?.timestamp else { return nil }
                let amt = row.amount?.doubleValue ?? 0
                guard amt > 0 else { return nil }
                return TimedBolus(ts: ts.timeIntervalSince1970, amount: amt)
            }

            let tempRequest: NSFetchRequest<TempBasalStored> = TempBasalStored.fetchRequest()
            tempRequest.predicate = NSPredicate(
                format: "startDate >= %@",
                anchorDate.addingTimeInterval(-6.0 * 3600) as NSDate
            )
            tempRequest.sortDescriptors = [NSSortDescriptor(key: "startDate", ascending: true)]
            let tempObjects = (try? context.fetch(tempRequest)) ?? []
            let tempBasals: [TimedTempBasal] = tempObjects.compactMap { row in
                guard let st = row.startDate else { return nil }
                let durSec = Double(row.duration) * 60.0
                guard durSec > 0 else { return nil }
                let nominalEnd = st.addingTimeInterval(durSec)
                let endDate = min(nominalEnd, row.endDate ?? nominalEnd)
                guard endDate > st else { return nil }
                return TimedTempBasal(
                    start: st.timeIntervalSince1970,
                    end: endDate.timeIntervalSince1970,
                    rate: row.rate?.doubleValue ?? 0
                )
            }

            let scheduledBasal = latestDet?.scheduledBasal?.doubleValue
                ?? Self.lookupBasal(basalProfile, at: anchorDate)
            let reason = latestDet?.reason ?? ""
            let bgi = Self.extractMetric("BGI:", from: reason) ?? 0.0
            let dev = Self.extractMetric("Dev:", from: reason) ?? 0.0

            let enactedRate: Double = if let det = latestDet,
                                         det.enacted,
                                         let deliverAt = det.timestampEnacted ?? det.deliverAt ?? det.timestamp,
                                         anchorDate.timeIntervalSince(deliverAt) <= 1800,
                                         let rateVal = det.rate?.doubleValue
            {
                rateVal
            } else {
                scheduledBasal
            }

            return CoreDataModelInputs(
                anchorDate: anchorDate,
                latestGlucose: latest.value,
                glucoseReadings: readings,
                boluses: boluses,
                tempBasals: tempBasals,
                scheduledBasalUhr: scheduledBasal,
                iob: latestDet?.iob?.doubleValue ?? 0.0,
                cob: Double(latestDet?.cob ?? 0),
                isf: latestDet?.insulinSensitivity?.doubleValue ?? 45.0,
                bgi: bgi,
                dev: dev,
                enactedRateUhr: enactedRate,
                enactedDurationMin: latestDet?.duration?.doubleValue ?? 30.0,
                smbToDeliver: latestDet?.smbToDeliver?.doubleValue ?? 0.0,
                insulinReq: latestDet?.insulinReq?.doubleValue ?? 0.0
            )
        }
    }

    // MARK: - Math Helpers (Exact parity with export_swift_ai_model.py)

    private static let diaMinutes = 300.0
    private static let peakMinutes = 75.0
    private static let tauMinutes: Double = {
        peakMinutes * (1.0 - peakMinutes / diaMinutes) / (1.0 - 2.0 * peakMinutes / diaMinutes)
    }()
    private static let aCoef: Double = 2.0 * tauMinutes / diaMinutes
    private static let sCoef: Double = 1.0 / (1.0 - aCoef + (1.0 + aCoef) * exp(-diaMinutes / tauMinutes))

    private static func iobFraction(tMin: Double) -> Double {
        if tMin <= 0 { return 1.0 }
        if tMin >= diaMinutes { return 0.0 }
        let e = exp(-tMin / tauMinutes)
        let poly = ((tMin * tMin) / (tauMinutes * diaMinutes * (1.0 - aCoef))) - (tMin / tauMinutes) - 1.0
        return 1.0 - sCoef * (1.0 - aCoef) * (poly * e + 1.0)
    }

    private func futureBolusAbsorption(boluses: [TimedBolus], at ts: TimeInterval) -> (Double, Double, Double) {
        var a30 = 0.0, a60 = 0.0, a120 = 0.0
        for b in boluses {
            guard b.ts <= ts, b.ts >= ts - Self.diaMinutes * 60.0 else { continue }
            let dtMin = (ts - b.ts) / 60.0
            let f0 = Self.iobFraction(tMin: dtMin)
            a30 += b.amount * max(0.0, f0 - Self.iobFraction(tMin: dtMin + 30.0))
            a60 += b.amount * max(0.0, f0 - Self.iobFraction(tMin: dtMin + 60.0))
            a120 += b.amount * max(0.0, f0 - Self.iobFraction(tMin: dtMin + 120.0))
        }
        return (a30, a60, a120)
    }

    private func integrateBasal(
        from tA: TimeInterval,
        to tB: TimeInterval,
        tempBasals: [TimedTempBasal],
        defaultRate: Double
    ) -> Double {
        guard tB > tA else { return 0 }
        var total = 0.0
        var covered = 0.0
        for tb in tempBasals {
            if tb.start >= tB { break }
            let ovS = max(tb.start, tA)
            let ovE = min(tb.end, tB)
            if ovE > ovS {
                total += tb.rate * ((ovE - ovS) / 3600.0)
                covered += (ovE - ovS)
            }
        }
        let uncoveredSec = max(0.0, (tB - tA) - covered)
        return total + (uncoveredSec / 3600.0) * defaultRate
    }

    private func interpolateGlucose(
        at target: TimeInterval,
        sortedReadings: [TimedGlucose],
        maxGap: TimeInterval
    ) -> Double? {
        guard !sortedReadings.isEmpty else { return nil }
        // Binary search
        var lo = 0
        var hi = sortedReadings.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sortedReadings[mid].ts < target {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        if lo == 0 {
            return abs(sortedReadings[0].ts - target) <= 180 ? sortedReadings[0].value : nil
        }
        if lo == sortedReadings.count {
            let last = sortedReadings[sortedReadings.count - 1]
            return abs(last.ts - target) <= 180 ? last.value : nil
        }
        let left = sortedReadings[lo - 1]
        let right = sortedReadings[lo]
        if abs(left.ts - target) <= 120 { return left.value }
        if abs(right.ts - target) <= 120 { return right.value }
        let span = right.ts - left.ts
        if span > 0 && span <= maxGap {
            return left.value + ((target - left.ts) / span) * (right.value - left.value)
        }
        return nil
    }

    private func populationStd(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let mean = values.reduce(0.0, +) / Double(values.count)
        let variance = values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return sqrt(max(0.0, variance))
    }

    private func clampBG(_ value: Double) -> Double {
        min(max(value, 38.0), 420.0)
    }

    private static func lookupBasal(_ entries: [BasalProfileEntry], at date: Date) -> Double {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        let mins = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        var current = entries.first?.rate ?? 0.2
        for entry in entries.sorted(by: { $0.minutes < $1.minutes }) {
            if entry.minutes <= mins {
                current = entry.rate
            }
        }
        return (current as NSDecimalNumber).doubleValue
    }

    private static func extractMetric(_ prefix: String, from reason: String) -> Double? {
        guard let range = reason.range(of: prefix) else { return nil }
        let after = reason[range.upperBound...].drop(while: { $0 == " " })
        let numChars = after.prefix(while: { $0 == "-" || $0 == "+" || $0 == "." || ($0 >= "0" && $0 <= "9") })
        return Double(numChars)
    }
}
