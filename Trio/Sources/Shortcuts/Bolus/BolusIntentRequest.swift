import Combine
import CoreData
import Foundation
import UserNotifications

final class BolusIntentRequest: BaseIntentsRequest {
    func mealAndAutoBolus(
        carbs: Int,
        fat: Int,
        protein: Int,
        note: String?,
        minimumBG: Int,
        maxAutoBolus: Double
    ) async throws -> String {
        guard settingsManager.settings.bolusShortcut != .notAllowed else {
            return String(
                localized: "Bolusing via Shortcuts is disabled in Trio settings."
            )
        }

        let maxCarbs = Int(truncating: settingsManager.settings.maxCarbs as NSDecimalNumber)
        let maxFat = Int(truncating: settingsManager.settings.maxFat as NSDecimalNumber)
        let maxProtein = Int(truncating: settingsManager.settings.maxProtein as NSDecimalNumber)

        guard carbs >= 0, fat >= 0, protein >= 0 else {
            return String(localized: "Meal values must be positive.")
        }
        guard carbs <= maxCarbs else {
            return String(localized: "Aborted: Carbs \(carbs) g exceeds Max Carbs (\(maxCarbs) g).")
        }
        guard fat <= maxFat else {
            return String(localized: "Aborted: Fat \(fat) g exceeds Max Fat (\(maxFat) g).")
        }
        guard protein <= maxProtein else {
            return String(localized: "Aborted: Protein \(protein) g exceeds Max Protein (\(maxProtein) g).")
        }

        // Prevent duplicate execution if an automation fires twice (e.g. snooze/retry) within 6 minutes
        let recentCutoff = Date().addingTimeInterval(-Double(BolusSafetyEvaluator.recentBolusWindowMinutes * 60))
        let recentBolus = try await bolusSafetyValidator.fetchTotalRecentBolusAmount(since: recentCutoff)
        if recentBolus >= Decimal(0.5) {
            return String(
                localized:
                "Meal & auto-bolus skipped: a bolus of \(recentBolus.formatted()) U was already delivered in the last \(BolusSafetyEvaluator.recentBolusWindowMinutes) minutes."
            )
        }

        // Fetch latest glucose reading and check freshness + minimum threshold
        let latestReading = try await fetchLatestGlucoseReading()
        guard let latest = latestReading, glucoseStorage.isGlucoseDataFresh(latest.date) else {
            let msg = String(localized: "Auto-bolus cancelled: glucose reading is unavailable or older than 15 minutes.")
            postShortcutNotification(title: String(localized: "Auto-Bolus Cancelled"), body: msg)
            return msg
        }

        guard latest.glucoseMgDL >= Decimal(minimumBG) else {
            let msg = String(
                localized:
                "Auto-bolus cancelled: current BG (\(latest.glucoseMgDL.formatted()) mg/dL) is below minimum safety threshold (\(minimumBG) mg/dL). Carbs were not logged."
            )
            postShortcutNotification(title: String(localized: "Auto-Bolus Blocked (Low BG)"), body: msg)
            return msg
        }

        // Compute recommended bolus via Trio's official BolusCalculationManager (uses live BG, delta, IOB, COB, ISF, CR, target)
        let calculation = await bolusCalculationManager.handleBolusCalculation(
            carbs: Decimal(carbs),
            useFattyMealCorrection: false,
            useSuperBolus: false,
            lastLoopDate: apsManager.lastLoopDate,
            minPredBG: nil,
            simulatedCOB: nil,
            isBackdated: false
        )

        let rawCalculated = calculation.insulinCalculated
        let capped = min(rawCalculated, Decimal(maxAutoBolus))
        let bolusQuantity = apsManager.roundBolus(amount: max(capped, 0))

        if bolusQuantity > 0 {
            let validation = try await bolusSafetyValidator.validate(bolusAmount: bolusQuantity)
            if case let .rejected(reason) = validation {
                let msg = reason.shortcutMessage(
                    requestedAmount: bolusQuantity,
                    pumpMaxBolus: settingsManager.pumpSettings.maxBolus
                )
                postShortcutNotification(title: String(localized: "Auto-Bolus Blocked"), body: msg)
                return msg
            }
        }

        let now = Date()
        if carbs > 0 || fat > 0 || protein > 0 {
            try await carbsStorage.storeCarbs(
                [CarbsEntry(
                    id: UUID().uuidString,
                    createdAt: now,
                    actualDate: now,
                    carbs: Decimal(carbs),
                    fat: Decimal(fat),
                    protein: Decimal(protein),
                    note: (note?.isEmpty ?? true) ? "Via Shortcut Auto" : note!,
                    enteredBy: CarbsEntry.local,
                    isFPU: false,
                    fpuID: nil
                )],
                areFetchedFromRemote: false
            )
        }

        let msg: String
        if bolusQuantity > 0 {
            await apsManager.enactBolus(amount: Double(bolusQuantity), isSMB: false, callback: nil)
            msg = String(
                localized:
                "Logged \(carbs) g carbs and delivered \(bolusQuantity.formatted()) U (BG: \(latest.glucoseMgDL.formatted()) mg/dL)."
            )
            postShortcutNotification(title: String(localized: "Meal & Auto-Bolus Sent"), body: msg)
        } else {
            try? await apsManager.determineBasalSync()
            let loopStale = Date().timeIntervalSince(apsManager.lastLoopDate) > 15 * 60
            msg = loopStale
                ? String(
                    localized:
                    "Logged \(carbs) g carbs, 0 U bolus (loop inactive >15 min; BG: \(latest.glucoseMgDL.formatted()) mg/dL)."
                )
                : String(
                    localized:
                    "Logged \(carbs) g carbs, 0 U bolus recommended (IOB/low predicted BG; BG: \(latest.glucoseMgDL.formatted()) mg/dL)."
                )
            postShortcutNotification(title: String(localized: "Meal Logged (0 U Bolus)"), body: msg)
        }
        return msg
    }

    private func fetchLatestGlucoseReading() async throws -> (glucoseMgDL: Decimal, date: Date)? {
        let context = CoreDataStack.shared.newTaskContext()
        context.name = "BolusIntentRequest.fetchLatestGlucose"
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: GlucoseStored.self,
            onContext: context,
            predicate: NSPredicate.glucose,
            key: "date",
            ascending: false,
            fetchLimit: 1
        )
        return await context.perform {
            guard let first = (results as? [GlucoseStored])?.first, let date = first.date else { return nil }
            return (Decimal(first.glucose), date)
        }
    }

    private func postShortcutNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "Trio.shortcut.mealBolus.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                debug(.service, "Shortcut notification failed: \(error.localizedDescription)")
            }
        }
    }

    func bolus(_ bolusAmount: Double) async throws -> String {
        switch settingsManager.settings.bolusShortcut {
        case .notAllowed:
            return String(
                localized:
                "Bolusing via Shortcuts is disabled in Trio settings."
            )

        case .limitWithSafetyChecks:
            let requestedAmount = Decimal(bolusAmount)
            let validation = try await bolusSafetyValidator.validate(bolusAmount: requestedAmount)

            if case let .rejected(reason) = validation {
                return reason.shortcutMessage(
                    requestedAmount: requestedAmount,
                    pumpMaxBolus: settingsManager.pumpSettings.maxBolus
                )
            }

            let bolusQuantity = apsManager.roundBolus(amount: requestedAmount)
            await apsManager.enactBolus(amount: Double(bolusQuantity), isSMB: false, callback: nil)
            return String(
                localized:
                "A bolus command of \(bolusQuantity.formatted()) U of insulin was sent."
            )
        }
    }

    func bolusExternal(_ bolusAmount: Double) async throws -> String {
        var bolusQuantity: Decimal = 0
        var maxExternal: Decimal { settingsManager.pumpSettings.maxBolus * 3 }
        if Decimal(bolusAmount) > maxExternal {
            return String(
                localized:
                "The external bolus cannot be larger than 3 x the pump setting max bolus (\(settingsManager.pumpSettings.maxBolus.description))."
            )
        } else {
            bolusQuantity = apsManager.roundBolus(amount: Decimal(bolusAmount))
            await pumpHistoryStorage.storeExternalInsulinEvent(amount: bolusQuantity, timestamp: Date())
            // perform determine basal sync
            try await apsManager.determineBasalSync()

            return String(
                localized:
                "An external bolus of \(bolusQuantity.formatted()) U of insulin was recorded."
            )
        }
    }
}

private extension BolusSafetyRejection {
    func shortcutMessage(requestedAmount: Decimal, pumpMaxBolus: Decimal) -> String {
        switch self {
        case .exceedsMaxBolus:
            return String(
                localized:
                "The bolus cannot be larger than the pump setting max bolus (\(pumpMaxBolus.description))."
            )
        case .iobUnavailable:
            return String(
                localized:
                "Bolus blocked: current IOB is not available."
            )
        case let .exceedsMaxIOB(currentIOB, maxIOB):
            return String(
                localized:
                "Bolus blocked: a \(requestedAmount.formatted()) U bolus would exceed max IOB (\(maxIOB.formatted()) U). Current IOB: \(currentIOB.formatted()) U."
            )
        case .recentBolusWithinWindow:
            return String(
                localized:
                "Bolus blocked: a significant bolus was delivered within the last \(BolusSafetyEvaluator.recentBolusWindowMinutes) minutes."
            )
        }
    }
}
