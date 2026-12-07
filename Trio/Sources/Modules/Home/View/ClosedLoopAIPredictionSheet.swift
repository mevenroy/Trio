import Charts
import SwiftUI

struct ClosedLoopAIPredictionSheet: View {
    @Bindable var state: Home.StateModel
    @Environment(\.dismiss) private var dismiss

    private var units: GlucoseUnits { state.units }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let pred = state.aiPrediction {
                        confidenceHeroCard(pred)
                        predictionChartCard(pred)
                        horizonsGridCard(pred)
                        closedLoopSimulationCard(pred)
                        appleHealthActivityCard(pred)
                    } else {
                        ContentUnavailableView(
                            "Calcul IA en cours…",
                            systemImage: "waveform.path.ecg",
                            description: Text("Appuyez sur Actualiser pour lancer une prédiction boucle fermée.")
                        )
                        .padding(.top, 40)
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("IA Boucle Fermée")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Fermer") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        state.scheduleAIPredictionRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
    }

    // MARK: - Confidence Hero

    @ViewBuilder
    private func confidenceHeroCard(_ pred: ClosedLoopAIPrediction) -> some View {
        let color = confidenceColor(pred.confidence.level)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(color)
                    .frame(width: 12, height: 12)
                Text(pred.confidence.headline)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Text(pred.anchorDate, style: .time)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !pred.confidence.drivers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(pred.confidence.drivers, id: \.self) { driver in
                            Text(driver)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(color.opacity(0.14), in: Capsule())
                                .foregroundStyle(color)
                        }
                    }
                }
            }

            HStack {
                Label("Marge +30 min : ±\(formatMag(Double(pred.confidence.margin30mMgDL))) \(units.rawValue)", systemImage: "scope")
                Spacer()
                Label("+60 min : ±\(formatMag(Double(pred.confidence.margin60mMgDL)))", systemImage: "clock")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Chart Comparison

    @ViewBuilder
    private func predictionChartCard(_ pred: ClosedLoopAIPrediction) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Trajectoire IA + Boucle Fermée (+2h)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(units.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Chart {
                ForEach(Array(pred.interpolated5MinDateValues.enumerated()), id: \.offset) { _, point in
                    AreaMark(
                        x: .value("Heure", point.date),
                        yStart: .value("Min", chartY(point.lowMgDL)),
                        yEnd: .value("Max", chartY(point.highMgDL))
                    )
                    .foregroundStyle(Color.cyan.opacity(0.18))
                    .interpolationMethod(.catmullRom)

                    LineMark(
                        x: .value("Heure", point.date),
                        y: .value("IA Boucle Fermée", chartY(point.mgDL))
                    )
                    .foregroundStyle(Color.cyan)
                    .lineStyle(StrokeStyle(lineWidth: 2.5))
                    .interpolationMethod(.catmullRom)
                }

                ForEach(Array(pred.horizonsMinutes.enumerated()), id: \.offset) { idx, mins in
                    if idx < pred.baseAIMgDL.count {
                        let date = pred.anchorDate.addingTimeInterval(Double(mins) * 60.0)
                        PointMark(
                            x: .value("Heure", date),
                            y: .value("IA pure", chartY(pred.baseAIMgDL[idx]))
                        )
                        .foregroundStyle(Color.indigo.opacity(0.65))
                        .symbolSize(24)
                    }
                }
            }
            .frame(height: 185)
            .chartYScale(domain: chartYDomain(for: pred))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute())
                }
            }

            HStack(spacing: 14) {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.cyan).frame(width: 14, height: 3)
                    Text("IA Boucle Fermée")
                }
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.cyan.opacity(0.3)).frame(width: 12, height: 10)
                    Text("Zone de confiance")
                }
                HStack(spacing: 5) {
                    Circle().fill(Color.indigo.opacity(0.75)).frame(width: 7, height: 7)
                    Text("IA sans simulation")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Horizons Grid

    @ViewBuilder
    private func horizonsGridCard(_ pred: ClosedLoopAIPrediction) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Prédictions par horizon")
                .font(.subheadline.weight(.semibold))

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(Array(pred.horizonsMinutes.enumerated()), id: \.offset) { idx, hm in
                    if idx < pred.finalPredictedMgDL.count {
                        let val = pred.finalPredictedMgDL[idx]
                        let delta = val - pred.currentBG
                        VStack(spacing: 4) {
                            Text("+\(hm) min")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(formatBG(val))
                                .font(.title3.bold().monospacedDigit())
                                .foregroundStyle(.primary)
                            Text(formatSignedDelta(delta))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(delta >= 0 ? .orange : .cyan)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Closed-Loop 30m Simulation

    @ViewBuilder
    private func closedLoopSimulationCard(_ pred: ClosedLoopAIPrediction) -> some View {
        let sim = pred.closedLoop30m
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Simulation Boucle Fermée (30 min)", systemImage: "arrow.triangle.2.circlepath")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(sim.isClosedLoopActive ? "Boucle active" : "Boucle ouverte")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background((sim.isClosedLoopActive ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                    .foregroundStyle(sim.isClosedLoopActive ? .green : .secondary)
            }

            VStack(spacing: 8) {
                HStack {
                    Text("Débit basal actuel vs programmé").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.2f vs %.2f U/h", sim.enactedTempRateUhr, sim.scheduledBasalRateUhr))
                        .font(.caption.monospacedDigit().weight(.medium))
                }
                HStack {
                    Text("SMBs estimés (30 prochaines min)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "+%.2f U", sim.projectedSMB30mU))
                        .font(.caption.monospacedDigit().weight(.medium))
                }
                HStack {
                    Text("Bilan insuline net vs basal (30 min)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    let sign = sim.projectedNetInsulin30mU >= 0 ? "+" : ""
                    Text(String(format: "%@%.2f U", sign, sim.projectedNetInsulin30mU))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(sim.projectedNetInsulin30mU >= 0 ? .blue : .orange)
                }
                HStack {
                    Text("Effet glycémique boucle (+30m / +60m)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(formatSignedDelta(sim.delta30mMgDL)) / \(formatSignedDelta(sim.delta60mMgDL))")
                        .font(.caption.monospacedDigit().weight(.semibold))
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Apple Health & Apple Watch Activity

    @ViewBuilder
    private func appleHealthActivityCard(_ pred: ClosedLoopAIPrediction) -> some View {
        let act = pred.activity
        let effect30 = pred.activityEffectByHorizonMgDL.count > 1 ? pred.activityEffectByHorizonMgDL[1] : 0
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Apple Watch & Apple Santé", systemImage: "applewatch")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if act.isWorkoutActiveOrRecent {
                    Text("Sport actif")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 10) {
                activityMetricTile(title: "Pas (30m / 2h)", value: "\(Int(act.stepsLast30Min)) / \(Int(act.stepsLast120Min))")
                activityMetricTile(title: "Énergie (1h)", value: "\(Int(act.activeKcalLast60Min)) kcal")
                activityMetricTile(
                    title: "Pouls Watch",
                    value: act.latestHeartRateBPM.map { "\(Int($0.rounded())) bpm" } ?? "--"
                )
            }

            HStack {
                Text("Impact activité sur prédiction (+30m) : \(formatSignedDelta(effect30)) \(units.rawValue)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            Button {
                state.requestAppleHealthAndRefreshAI()
            } label: {
                Label("Autoriser / Actualiser Apple Santé", systemImage: "heart.text.square")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    @ViewBuilder
    private func activityMetricTile(title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.caption.bold().monospacedDigit())
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Formatting

    private func confidenceColor(_ level: PredictionConfidenceLevel) -> Color {
        switch level {
        case .high: return .green
        case .medium: return .orange
        case .low: return .red
        }
    }

    private func chartY(_ mgDL: Double) -> Double {
        if units == .mmolL {
            return NSDecimalNumber(decimal: Decimal(mgDL).asMmolL).doubleValue
        }
        return mgDL
    }

    private func chartYDomain(for pred: ClosedLoopAIPrediction) -> ClosedRange<Double> {
        let allY = (pred.q10MgDL + pred.q90MgDL + [pred.currentBG]).map(chartY)
        let lo = max(units == .mmolL ? 2.2 : 40.0, (allY.min() ?? 70.0) - (units == .mmolL ? 0.6 : 12.0))
        let hi = min(units == .mmolL ? 22.0 : 400.0, (allY.max() ?? 200.0) + (units == .mmolL ? 0.6 : 12.0))
        return lo ... max(lo + (units == .mmolL ? 1.5 : 25.0), hi)
    }

    private func formatBG(_ mgDL: Double) -> String {
        if units == .mmolL {
            return String(format: "%.1f", NSDecimalNumber(decimal: Decimal(mgDL).asMmolL).doubleValue)
        }
        return "\(Int(mgDL.rounded()))"
    }

    private func formatMag(_ mgDL: Double) -> String {
        if units == .mmolL {
            return String(format: "%.1f", NSDecimalNumber(decimal: Decimal(mgDL).asMmolL).doubleValue)
        }
        return "\(Int(mgDL.rounded()))"
    }

    private func formatSignedDelta(_ mgDL: Double) -> String {
        if units == .mmolL {
            let v = NSDecimalNumber(decimal: Decimal(mgDL).asMmolL).doubleValue
            return String(format: "%@%.1f", v >= 0 ? "+" : "", v)
        }
        let iv = Int(mgDL.rounded())
        return "\(iv >= 0 ? "+" : "")\(iv)"
    }
}
