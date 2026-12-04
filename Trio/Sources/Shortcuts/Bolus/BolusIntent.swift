import AppIntents
import Foundation
import Intents
import Swinject

struct BolusIntent: AppIntent {
    // Title of the action in the Shortcuts app
    static var title = LocalizedStringResource("Enact Bolus")

    // Description of the action in the Shortcuts app
    static var description = IntentDescription(.init("Allow to send a bolus to the app"))

    @Parameter(
        title: LocalizedStringResource("Amount"),
        description: LocalizedStringResource("Bolus amount in U"),
        controlStyle: .field,
        /// The 200 upperBound does nothing here, the true max is set based on pump max
        /// An upperBound is specificed so that we can usethe lowerBound of 0, which ensures no negatives are allowed
        /// A preferred approach would be to just block negatives and not specify an upperBound here, since it is implemented elsewhere
        inclusiveRange: (lowerBound: 0, upperBound: 200),
        requestValueDialog: IntentDialog(
            stringLiteral: String(
                localized:
                "Bolus amount (units of insulin)?"
            )
        )
    ) var bolusQuantity: Double

    @Parameter(
        title: LocalizedStringResource("External Insulin"),
        description: LocalizedStringResource("If toggled, Insulin will be added to IOB but it will not be delivered"),
        default: false,
        requestValueDialog: IntentDialog(stringLiteral: String(localized: "External Insulin?"))
    ) var externalInsulin: Bool

    @Parameter(
        title: LocalizedStringResource("Confirm Before applying"),
        description: LocalizedStringResource("If toggled, you will need to confirm before applying."),
        default: true
    ) var confirmBeforeApplying: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$externalInsulin, .equalTo, true, {
            Summary("Log external insulin bolus \(\.$bolusQuantity) U") {
                \.$externalInsulin
                \.$confirmBeforeApplying
            }
        }, otherwise: {
            When(\.$confirmBeforeApplying, .equalTo, true, {
                Summary("Applying \(\.$bolusQuantity) U") {
                    \.$externalInsulin
                    \.$confirmBeforeApplying
                }
            }, otherwise: {
                Summary("Immediately applying \(\.$bolusQuantity) U") {
                    \.$externalInsulin
                    \.$confirmBeforeApplying
                }
            })
        })
    }

    @MainActor func perform() async throws -> some ProvidesDialog {
        do {
            let amount: Double = bolusQuantity

            let bolusFormatted = amount.formatted()
            if confirmBeforeApplying {
                try await requestConfirmation(
                    result: .result(
                        dialog: IntentDialog(
                            stringLiteral: String(
                                localized:
                                externalInsulin ? "Are you sure to log \(bolusFormatted) U of external insulin?" :
                                    "Are you sure to bolus \(bolusFormatted) U of insulin?"
                            )
                        )
                    )
                )
            }
            if externalInsulin {
                let finalExternalBolusDisplay = try await BolusIntentRequest().bolusExternal(amount)
                return .result(
                    dialog: IntentDialog(stringLiteral: finalExternalBolusDisplay)
                )
            } else {
                let finalBolusDisplay = try await BolusIntentRequest().bolus(amount)
                return .result(
                    dialog: IntentDialog(stringLiteral: finalBolusDisplay)
                )
            }
        } catch {
            throw error
        }
    }
}

struct MealAndAutoBolusIntent: AppIntent {
    static var title = LocalizedStringResource("Meal & Auto Bolus")

    static var description = IntentDescription(
        .init("Logs a meal (default 48 g carbs) and automatically delivers Trio's calculated bolus with glucose safety checks.")
    )

    @Parameter(
        title: LocalizedStringResource("Carbs (g)"),
        description: LocalizedStringResource("Carbohydrate amount in grams"),
        default: 48,
        controlStyle: .field,
        inclusiveRange: (lowerBound: 0, upperBound: 300)
    ) var carbQuantity: Int

    @Parameter(
        title: LocalizedStringResource("Fat (g)"),
        default: 0,
        inclusiveRange: (lowerBound: 0, upperBound: 300)
    ) var fatQuantity: Int

    @Parameter(
        title: LocalizedStringResource("Protein (g)"),
        default: 0,
        inclusiveRange: (lowerBound: 0, upperBound: 300)
    ) var proteinQuantity: Int

    @Parameter(
        title: LocalizedStringResource("Minimum BG for Auto-Bolus (mg/dL)"),
        description: LocalizedStringResource("Auto-bolus is cancelled if current glucose is below this threshold"),
        default: 90,
        inclusiveRange: (lowerBound: 70, upperBound: 200)
    ) var minimumBG: Int

    @Parameter(
        title: LocalizedStringResource("Max Auto Bolus (U)"),
        description: LocalizedStringResource("Safety cap for the automatic bolus"),
        default: 6.5,
        inclusiveRange: (lowerBound: 0.5, upperBound: 20)
    ) var maxAutoBolus: Double

    @Parameter(
        title: LocalizedStringResource("Notes"),
        description: LocalizedStringResource("Optional note")
    ) var note: String?

    @Parameter(
        title: LocalizedStringResource("Confirm Before Applying"),
        description: LocalizedStringResource("If toggled, asks for confirmation before logging carbs and bolusing."),
        default: false
    ) var confirmBeforeApplying: Bool

    static var parameterSummary: some ParameterSummary {
        When(\.$confirmBeforeApplying, .equalTo, true, {
            Summary("Log \(\.$carbQuantity) g & confirm auto-bolus") {
                \.$fatQuantity
                \.$proteinQuantity
                \.$minimumBG
                \.$maxAutoBolus
                \.$note
                \.$confirmBeforeApplying
            }
        }, otherwise: {
            Summary("Log \(\.$carbQuantity) g & deliver auto-bolus") {
                \.$fatQuantity
                \.$proteinQuantity
                \.$minimumBG
                \.$maxAutoBolus
                \.$note
                \.$confirmBeforeApplying
            }
        })
    }

    @MainActor func perform() async throws -> some ProvidesDialog {
        if confirmBeforeApplying {
            try await requestConfirmation(
                result: .result(
                    dialog: IntentDialog(
                        stringLiteral: String(
                            localized:
                            "Log \(carbQuantity) g carbs and send calculated auto-bolus (min BG \(minimumBG) mg/dL, max \(maxAutoBolus.formatted()) U)?"
                        )
                    )
                )
            )
        }

        let resultMessage = try await BolusIntentRequest().mealAndAutoBolus(
            carbs: carbQuantity,
            fat: fatQuantity,
            protein: proteinQuantity,
            note: note,
            minimumBG: minimumBG,
            maxAutoBolus: maxAutoBolus
        )
        return .result(dialog: IntentDialog(stringLiteral: resultMessage))
    }
}
