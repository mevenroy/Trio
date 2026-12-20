import CoreData
import Foundation
import LoopKit
import SwiftUI
import Swinject

extension SettingsExport {
    final class StateModel: BaseStateModel<Provider> {
        @Injected() private var broadcaster: Broadcaster!
        @Injected() private var fileManager: FileManager!
        @Injected() private var storage: FileStorage!
        @Injected() var overrideStorage: OverrideStorage!
        @Injected() var tempTargetsStorage: TempTargetsStorage!
        @Injected() private var therapyProfileManager: TherapyProfileManager!

        // Help Sheet
        var isHelpSheetPresented: Bool = false
        var helpSheetDetent = PresentationDetent.large

        // Version information
        private var versionNumber: String = ""
        private var buildNumber: String = ""
        private var branch: String = ""

        let viewContext = CoreDataStack.shared.persistentContainer.viewContext

        override func subscribe() {
            versionNumber = Bundle.main.appDevVersion ?? "Unknown"
            buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "Unknown"
            branch = BuildDetails.shared.branchAndSha
        }

        // Export categories for selective export
        enum ExportCategory: String, CaseIterable, Identifiable {
            var id: String { rawValue }

            case metadata = "Metadata"
            case devices = "Devices"
            case therapy = "Therapy"
            case therapyProfiles = "Therapy Profiles"
            case algorithm = "Algorithm"
            case features = "Features"
            case notifications = "Notifications"
            case services = "Services"
            case tempTargetPresets = "Temp Target Presets"
            case overridePresets = "Override Presets"
            case mealPresets = "Meal Presets"
        }

        // Published state for UI binding
        @Published var selectedCategories: Set<ExportCategory> = Set(ExportCategory.allCases)
        @Published var isExporting: Bool = false
        @Published var isImporting: Bool = false

        enum ExportError: LocalizedError {
            case documentsDirectoryNotFound
            case fileWriteError(Error)
            case unknown(String)

            var errorDescription: String? {
                switch self {
                case .documentsDirectoryNotFound:
                    return String(localized: "Could not access documents directory")
                case let .fileWriteError(error):
                    return String(localized: "Failed to write export file: \(error.localizedDescription)")
                case let .unknown(message):
                    return String(localized: "Export failed: \(message)")
                }
            }
        }

        // MARK: - Full JSON Backup Import

        func importFullAccountBackup(from url: URL) async -> Result<String, Error> {
            await MainActor.run { isImporting = true }
            defer { Task { @MainActor in isImporting = false } }

            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            do {
                let rawData = try Data(contentsOf: url)
                guard let root = try JSONSerialization.jsonObject(with: rawData, options: [.fragmentsAllowed]) as? [String: Any] else {
                    return .failure(NSError(
                        domain: "TrioBackupImport",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Fichier JSON invalide."]
                    ))
                }

                guard root["trioSettings"] != nil || root["preferences"] != nil || root["therapyProfiles"] != nil else {
                    return .failure(NSError(
                        domain: "TrioBackupImport",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Ce fichier n'est pas une sauvegarde Trio complète."]
                    ))
                }

                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                var restoredParts: [String] = []

                if let trioObj = root["trioSettings"],
                   let trioData = try? JSONSerialization.data(withJSONObject: trioObj),
                   let decodedTrio = try? decoder.decode(TrioSettings.self, from: trioData)
                {
                    await MainActor.run {
                        settingsManager.settings = decodedTrio
                    }
                    restoredParts.append("Réglages Trio")
                }

                if let prefsObj = root["preferences"],
                   let prefsData = try? JSONSerialization.data(withJSONObject: prefsObj),
                   let decodedPrefs = try? decoder.decode(Preferences.self, from: prefsData)
                {
                    await MainActor.run {
                        settingsManager.preferences = decodedPrefs
                    }
                    restoredParts.append("Préférences Algo")
                }

                if let pumpObj = root["pumpSettings"],
                   let pumpData = try? JSONSerialization.data(withJSONObject: pumpObj),
                   let decodedPump = try? decoder.decode(PumpSettings.self, from: pumpData)
                {
                    await storage.saveAsync(decodedPump, as: OpenAPS.Settings.settings)
                    restoredParts.append("Limites Pompe")
                }

                let profiles = root["therapyProfiles"] as? [String: Any] ?? [:]
                let docs = root["documentsFiles"] as? [String: Any] ?? [:]

                let basalRaw = profiles["basalProfile"] ?? docs["private/settings/basal_profile.json"]
                if let basalRaw,
                   let basalData = try? JSONSerialization.data(withJSONObject: Self.normalizeBackupNumbers(basalRaw)),
                   let decodedBasal = try? decoder.decode([BasalProfileEntry].self, from: basalData)
                {
                    await storage.saveAsync(decodedBasal, as: OpenAPS.Settings.basalProfile)
                    restoredParts.append("Basal (\(decodedBasal.count) plages)")
                }

                let isfRaw = profiles["insulinSensitivities"] ?? docs["private/settings/insulin_sensitivities.json"]
                if let isfRaw,
                   let isfData = try? JSONSerialization.data(withJSONObject: Self.normalizeBackupNumbers(isfRaw)),
                   let decodedISF = try? decoder.decode(InsulinSensitivities.self, from: isfData)
                {
                    await storage.saveAsync(decodedISF, as: OpenAPS.Settings.insulinSensitivities)
                    restoredParts.append("ISF")
                }

                let crRaw = profiles["carbRatios"] ?? docs["private/settings/carb_ratios.json"]
                if let crRaw,
                   let crData = try? JSONSerialization.data(withJSONObject: Self.normalizeBackupNumbers(crRaw)),
                   let decodedCR = try? decoder.decode(CarbRatios.self, from: crData)
                {
                    await storage.saveAsync(decodedCR, as: OpenAPS.Settings.carbRatios)
                    restoredParts.append("Ratios CR")
                }

                let targetsRaw = profiles["bgTargets"] ?? docs["private/settings/bg_targets.json"]
                if let targetsRaw,
                   let targetsData = try? JSONSerialization.data(withJSONObject: Self.normalizeBackupNumbers(targetsRaw)),
                   let decodedTargets = try? decoder.decode(BGTargets.self, from: targetsData)
                {
                    await storage.saveAsync(decodedTargets, as: OpenAPS.Settings.bgTargets)
                    restoredParts.append("Cibles")
                }

                // 4. Alert Settings (Glucose + Device Alerts)
                if let alertDict = root["alertSettings"] as? [String: Any] {
                    var alertsRestored = 0
                    if let gaRaw = alertDict["glucoseAlerts"],
                       let gaData = try? JSONSerialization.data(withJSONObject: gaRaw),
                       let decodedGA = try? decoder.decode([GlucoseAlert].self, from: gaData)
                    {
                        await MainActor.run {
                            GlucoseAlertsStore.shared.alerts = decodedGA
                        }
                        alertsRestored += decodedGA.count
                    }
                    if let gacRaw = alertDict["glucoseAlertConfiguration"],
                       let gacData = try? JSONSerialization.data(withJSONObject: gacRaw),
                       let decodedGAC = try? decoder.decode(GlucoseAlertConfiguration.self, from: gacData)
                    {
                        await MainActor.run {
                            GlucoseAlertsStore.shared.configuration = decodedGAC
                        }
                    }
                    if let dacRaw = alertDict["deviceAlertSeverityConfigs"],
                       let dacData = try? JSONSerialization.data(withJSONObject: dacRaw),
                       let decodedDAC = try? decoder.decode([DeviceAlertSeverityConfig].self, from: dacData)
                    {
                        await MainActor.run {
                            DeviceAlertsStore.shared.configs = decodedDAC
                        }
                    }
                    if let snoozeRaw = alertDict["deviceAlertTierSnoozes"],
                       let snoozeData = try? JSONSerialization.data(withJSONObject: snoozeRaw),
                       let decodedSnooze = try? decoder.decode([String: Date].self, from: snoozeData)
                    {
                        await MainActor.run {
                            DeviceAlertsStore.shared.tierSnoozes = decodedSnooze
                        }
                    }
                    if alertsRestored > 0 {
                        restoredParts.append("Alertes (\(alertsRestored))")
                    }
                }

                // 5. OpenAPS / Trio Documents JSON files (monitor, settings, freeaps, etc.)
                if !docs.isEmpty,
                   let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
                {
                    var filesRestored = 0
                    for (relativePath, value) in docs {
                        let lower = relativePath.lowercased()
                        guard lower.hasSuffix(".json") else { continue }
                        if lower.contains("telemetry") || lower.contains("crashlytics") { continue }
                        let destURL = documentsDirectory.appendingPathComponent(relativePath)
                        let parentDir = destURL.deletingLastPathComponent()
                        try? fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
                        let normalized = Self.normalizeBackupNumbers(value)
                        if JSONSerialization.isValidJSONObject(normalized),
                           let data = try? JSONSerialization.data(withJSONObject: normalized, options: [.prettyPrinted])
                        {
                            try? data.write(to: destURL, options: .atomic)
                            filesRestored += 1
                        }
                    }
                    if filesRestored > 0 {
                        restoredParts.append("Fichiers OpenAPS (\(filesRestored))")
                    }
                }

                // 6. Complete CoreData Restore (all entities, attributes & to-one relationships)
                if let coreDataDict = root["coreData"] as? [String: [[String: Any]]] {
                    let restoredRows = try await Self.restoreCoreDataSnapshot(coreDataDict)
                    if restoredRows > 0 {
                        restoredParts.append("Base CoreData (\(restoredRows) lignes)")
                    }
                }

                if restoredParts.isEmpty {
                    return .failure(NSError(
                        domain: "TrioBackupImport",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Aucune section compatible trouvée dans ce fichier."]
                    ))
                }

                let summary = "Restauré avec succès : " + restoredParts.joined(separator: ", ") + ". Redémarre Trio pour tout rafraîchir."
                return .success(summary)
            } catch {
                return .failure(error)
            }
        }

        private static func restoreCoreDataSnapshot(_ snapshot: [String: [[String: Any]]]) async throws -> Int {
            let container = CoreDataStack.shared.persistentContainer
            let modelEntities = container.managedObjectModel.entitiesByName
            let bgContext = CoreDataStack.shared.newTaskContext()
            bgContext.name = "SettingsExport.restoreCoreData"
            bgContext.undoManager = nil
            bgContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy

            return try await bgContext.perform {
                let isoWithFrac = makeISOFormatter()
                let isoBasic = ISO8601DateFormatter()
                isoBasic.formatOptions = [.withInternetDateTime]

                let entitiesToRestore = snapshot.keys.filter { entityName in
                    guard let rows = snapshot[entityName], !rows.isEmpty else { return false }
                    return modelEntities[entityName] != nil
                }.sorted()

                guard !entitiesToRestore.isEmpty else { return 0 }

                // Delete existing objects for entities present in the backup so there are no duplicates
                for entityName in entitiesToRestore {
                    let fetchReq = NSFetchRequest<NSFetchRequestResult>(entityName: entityName)
                    let batchDelete = NSBatchDeleteRequest(fetchRequest: fetchReq)
                    _ = try? bgContext.execute(batchDelete)
                }

                var objectIDMap: [String: NSManagedObject] = [:]
                var pendingLinks: [(object: NSManagedObject, relName: String, targetOldID: String)] = []
                var totalInserted = 0

                // Pass 1: create managed objects & assign typed attributes
                for entityName in entitiesToRestore {
                    guard let entity = modelEntities[entityName],
                          let rows = snapshot[entityName]
                    else { continue }

                    let attrs = entity.attributesByName
                    let toOneRels = entity.relationshipsByName.filter { !$0.value.isToMany }

                    autoreleasepool {
                        for row in rows {
                            let obj = NSEntityDescription.insertNewObject(forEntityName: entityName, into: bgContext)
                            if let oldID = row["_objectID"] as? String {
                                objectIDMap[oldID] = obj
                            }

                            for (attrName, attrDesc) in attrs {
                                guard let rawVal = row[attrName], !(rawVal is NSNull) else { continue }
                                if let converted = coerceCoreDataValue(
                                    rawVal,
                                    type: attrDesc.attributeType,
                                    isoWithFrac: isoWithFrac,
                                    isoBasic: isoBasic
                                ) {
                                    obj.setValue(converted, forKey: attrName)
                                }
                            }

                            for (relName, _) in toOneRels {
                                if let targetID = row[relName + "_objectID"] as? String {
                                    pendingLinks.append((object: obj, relName: relName, targetOldID: targetID))
                                }
                            }

                            totalInserted += 1
                        }
                    }
                }

                // Pass 2: reconnect all to-one relationships (inverse to-many populate automatically)
                for link in pendingLinks {
                    if let targetObj = objectIDMap[link.targetOldID] {
                        link.object.setValue(targetObj, forKey: link.relName)
                    }
                }

                if bgContext.hasChanges {
                    try bgContext.save()
                }
                bgContext.reset()
                return totalInserted
            }
        }

        private static func coerceCoreDataValue(
            _ raw: Any,
            type: NSAttributeType,
            isoWithFrac: ISO8601DateFormatter,
            isoBasic: ISO8601DateFormatter
        ) -> Any? {
            switch type {
            case .stringAttributeType:
                return raw as? String ?? String(describing: raw)
            case .booleanAttributeType:
                if let b = raw as? Bool { return b }
                if let n = raw as? NSNumber { return n.boolValue }
                return nil
            case .integer16AttributeType:
                if let b = raw as? Bool { return Int16(b ? 1 : 0) }
                if let n = raw as? NSNumber { return n.int16Value }
                if let s = raw as? String, let v = Int16(s) { return v }
                return nil
            case .integer32AttributeType:
                if let b = raw as? Bool { return Int32(b ? 1 : 0) }
                if let n = raw as? NSNumber { return n.int32Value }
                if let s = raw as? String, let v = Int32(s) { return v }
                return nil
            case .integer64AttributeType:
                if let b = raw as? Bool { return Int64(b ? 1 : 0) }
                if let n = raw as? NSNumber { return n.int64Value }
                if let s = raw as? String, let v = Int64(s) { return v }
                return nil
            case .doubleAttributeType:
                if let b = raw as? Bool { return b ? 1.0 : 0.0 }
                if let n = raw as? NSNumber { return n.doubleValue }
                if let s = raw as? String, let v = Double(s) { return v }
                return nil
            case .floatAttributeType:
                if let b = raw as? Bool { return Float(b ? 1.0 : 0.0) }
                if let n = raw as? NSNumber { return n.floatValue }
                if let s = raw as? String, let v = Float(s) { return v }
                return nil
            case .decimalAttributeType:
                if let b = raw as? Bool { return NSDecimalNumber(value: b ? 1 : 0) }
                if let n = raw as? NSNumber { return NSDecimalNumber(decimal: n.decimalValue) }
                if let s = raw as? String { return NSDecimalNumber(string: s) }
                return nil
            case .dateAttributeType:
                if let s = raw as? String {
                    return isoWithFrac.date(from: s) ?? isoBasic.date(from: s)
                }
                if let n = raw as? NSNumber {
                    return Date(timeIntervalSince1970: n.doubleValue)
                }
                return nil
            case .UUIDAttributeType:
                if let s = raw as? String { return UUID(uuidString: s) }
                return nil
            case .URIAttributeType:
                if let s = raw as? String { return URL(string: s) }
                return nil
            case .binaryDataAttributeType:
                if let s = raw as? String { return Data(base64Encoded: s) }
                return nil
            default:
                return nil
            }
        }

        /// Fixes legacy exports where integer 0 in `minutes` / `offset` was serialized as `false`.
        private static func normalizeBackupNumbers(_ value: Any) -> Any {
            if let array = value as? [Any] {
                return array.map { normalizeBackupNumbers($0) }
            }
            if let dict = value as? [String: Any] {
                var out: [String: Any] = [:]
                for (k, v) in dict {
                    if (k == "minutes" || k == "offset"), let b = v as? Bool, b == false {
                        out[k] = 0
                    } else {
                        out[k] = normalizeBackupNumbers(v)
                    }
                }
                return out
            }
            return value
        }

        /// Exports selected Trio settings to a CSV file
        ///
        /// This function creates an export of the user's selected Trio configuration categories including:
        /// - Export metadata (date, app version, build) [optional]
        /// - Device settings (CGM, pump information) [optional]
        /// - Therapy profiles (basal rates, ISF, carb ratios, targets) [optional]
        /// - Algorithm settings (SMB, autosens, dynamic settings, etc.) [optional]
        /// - Features and UI preferences [optional]
        /// - Notification settings [optional]
        /// - Service configurations [optional]
        /// - Preset data [optional]
        ///
        /// - Parameter categories: Set of categories to include in export. If nil, exports all categories.
        /// - Parameter format: Export format to use. If nil, uses currently selected format.
        /// - Returns: A Result containing either the file URL on success or an ExportError on failure
        func exportSettings(
            categories: Set<ExportCategory>? = nil
        ) async -> Result<URL, ExportError> {
            await MainActor.run { isExporting = true }

            defer { Task { @MainActor in isExporting = false } }

            let categoriesToExport = categories ?? selectedCategories
            debug(.settings, "Exporting settings categories: \(categoriesToExport.map(\.rawValue).joined(separator: ", "))")

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let timestamp = formatter.string(from: Date())
            let fileName = "TrioSettings_\(timestamp).csv"

            // Use the Documents directory for better sharing compatibility
            guard let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
                return .failure(.documentsDirectoryNotFound)
            }
            let fileURL = documentsDirectory.appendingPathComponent(fileName)

            var exportSettings: [ExportSetting] = []

            let trioSettings = settingsManager.settings
            let preferences = settingsManager.preferences

            // Helper function to add a setting
            /// Marks a stored value the active dosing mode overrides, so an export reads true.
            func overrideNote(stored: String, isOverridden: Bool, effective: String) -> String {
                guard isOverridden else { return stored }
                return String(localized: "\(stored) (mode is using \(effective))")
            }

            func addSetting(category: String, subcategory: String = "", name: String, value: String, unit: String = "") {
                exportSettings.append(ExportSetting(
                    category: category,
                    subcategory: subcategory,
                    name: name,
                    value: value,
                    unit: unit
                ))
            }

            // Export metadata - always include basic export info
            if categoriesToExport.contains(.metadata) {
                let exportCategory = String(localized: "Metadata")
                addSetting(
                    category: exportCategory,
                    name: String(localized: "Export Date"),
                    value: DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium)
                )
                addSetting(
                    category: exportCategory,
                    name: String(localized: "Dosing Mode"),
                    value: trioSettings.dosingMode.displayName
                )
                addSetting(category: exportCategory, name: String(localized: "App Version"), value: versionNumber)
                addSetting(category: exportCategory, name: String(localized: "Build Number"), value: buildNumber)
                addSetting(category: exportCategory, name: String(localized: "Branch"), value: branch)
            }

            // Devices
            if categoriesToExport.contains(.devices) {
                let devicesCategory = String(localized: "Devices", comment: "Devices menu item in the Settings main view.")
                addSetting(category: devicesCategory, name: String(localized: "CGM"), value: trioSettings.cgm.rawValue)
                addSetting(
                    category: devicesCategory,
                    name: String(localized: "Smooth Glucose Value"),
                    value: trioSettings.smoothGlucose ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                // Pump Information
                if let pumpManager = provider.deviceManager.pumpManager {
                    addSetting(category: devicesCategory, name: String(localized: "Pump Type"), value: pumpManager.localizedTitle)

                    // Get insulin type from pump manager if available, otherwise from preferences
                    let insulinTypeValue: String
                    if let pumpManager = provider.deviceManager.pumpManager,
                       let insulinType = pumpManager.status.insulinType
                    {
                        insulinTypeValue = insulinType.title
                    } else {
                        insulinTypeValue = preferences.curve.rawValue
                        // technically, this gets set only when a pump is onboared
                        // leaving this here as a backup, because you theoretically could
                        // have removed your PM instance, but are just within pumps and
                        // insulin type stays the same.
                        // however, this theoretically could be a stale type.
                    }
                    addSetting(
                        category: devicesCategory,
                        name: String(localized: "Insulin Type"),
                        value: insulinTypeValue
                    )
                } else {
                    addSetting(
                        category: devicesCategory,
                        name: String(localized: "Pump Type"),
                        value: String(localized: "Not Connected")
                    )
                }
            }

            // Therapy Settings
            if categoriesToExport.contains(.therapy) {
                let therapyCategory = String(localized: "Therapy", comment: "Therapy menu item in the Settings main view.")

                // Units and Limits subcategory
                let unitsLimitsSubcategory = String(localized: "Units and Limits")
                addSetting(
                    category: therapyCategory,
                    subcategory: unitsLimitsSubcategory,
                    name: String(localized: "Glucose Units"),
                    value: trioSettings.units.rawValue
                )
                addSetting(
                    category: therapyCategory,
                    subcategory: unitsLimitsSubcategory,
                    name: String(localized: "Maximum Insulin on Board (IOB)"),
                    value: overrideNote(
                        stored: String(describing: preferences.maxIOB),
                        isOverridden: trioSettings.dosingMode.automation == .reductionsOnly ||
                            trioSettings.dosingMode.automation == .hypoSuspendOnly,
                        effective: "0"
                    ),
                    unit: "U"
                )

                // Add missing pump settings from PumpSettings
                let pumpSettings = settingsManager.pumpSettings
                addSetting(
                    category: therapyCategory,
                    subcategory: unitsLimitsSubcategory,
                    name: String(localized: "Maximum Bolus"),
                    value: String(describing: pumpSettings.maxBolus),
                    unit: "U"
                )
                addSetting(
                    category: therapyCategory,
                    subcategory: unitsLimitsSubcategory,
                    name: String(localized: "Maximum Basal Rate"),
                    value: String(describing: pumpSettings.maxBasal),
                    unit: String(localized: "U/hr", comment: "Insulin unit per hour abbreviation")
                )
                addSetting(
                    category: therapyCategory,
                    subcategory: unitsLimitsSubcategory,
                    name: String(localized: "Maximum Carbs on Board (COB)"),
                    value: String(describing: preferences.maxCOB),
                    unit: String(localized: "g", comment: "Units for carbs")
                )
                addSetting(
                    category: therapyCategory,
                    subcategory: unitsLimitsSubcategory,
                    name: String(localized: "Minimum Safety Threshold"),
                    value: trioSettings
                        .units == .mgdL ? String(describing: preferences.threshold_setting) :
                        String(describing: preferences.threshold_setting.asMmolL),
                    unit: trioSettings.units.rawValue
                )

                // Get therapy profiles from storage
                let basalProfile = storage.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? []
                let isfProfileContainer = storage.retrieve(OpenAPS.Settings.insulinSensitivities, as: InsulinSensitivities.self)
                let crProfileContainer = storage.retrieve(OpenAPS.Settings.carbRatios, as: CarbRatios.self)
                let targetProfileContainer = storage.retrieve(OpenAPS.Settings.bgTargets, as: BGTargets.self)

                // Glucose Targets subcategory
                let glucoseTargetsSubcategory = String(localized: "Glucose Targets")
                if let targetContainer = targetProfileContainer {
                    for entry in targetContainer.targets {
                        // Export single target value since high==low in Trio
                        let targetValue = trioSettings.units == .mgdL ? entry.low : entry.low.asMmolL
                        addSetting(
                            category: therapyCategory,
                            subcategory: glucoseTargetsSubcategory,
                            name: String(localized: "Target (\(Date(minuteOfDay: entry.offset).formatted(.timeOfDay)))"),
                            value: String(describing: targetValue),
                            unit: trioSettings.units.rawValue
                        )
                    }
                }

                // Basal Rates subcategory
                let basalRatesSubcategory = String(localized: "Basal Rates")
                for entry in basalProfile {
                    addSetting(
                        category: therapyCategory,
                        subcategory: basalRatesSubcategory,
                        name: String(localized: "Basal Rate (\(Date(minuteOfDay: entry.minutes).formatted(.timeOfDay)))"),
                        value: String(describing: entry.rate),
                        unit: String(localized: "U/hr", comment: "Insulin unit per hour abbreviation")
                    )
                }

                // Carb Ratios subcategory
                let carbRatiosSubcategory = String(localized: "Carb Ratios")
                if let crContainer = crProfileContainer {
                    for entry in crContainer.schedule {
                        addSetting(
                            category: therapyCategory,
                            subcategory: carbRatiosSubcategory,
                            name: String(localized: "Carb Ratio (\(Date(minuteOfDay: entry.offset).formatted(.timeOfDay)))"),
                            value: String(describing: entry.ratio),
                            unit: String(localized: "g/U")
                        )
                    }
                }

                // Insulin Sensitivities subcategory
                let insulinSensitivitiesSubcategory = String(localized: "Insulin Sensitivities")
                if let isfContainer = isfProfileContainer {
                    for entry in isfContainer.sensitivities {
                        let isfValue = trioSettings.units == .mgdL ? entry.sensitivity : entry.sensitivity.asMmolL
                        addSetting(
                            category: therapyCategory,
                            subcategory: insulinSensitivitiesSubcategory,
                            name: String(localized: "ISF (\(Date(minuteOfDay: entry.offset).formatted(.timeOfDay)))"),
                            value: String(describing: isfValue),
                            unit: trioSettings.units.rawValue
                        )
                    }
                }
            }

            if categoriesToExport.contains(.therapyProfiles) {
                let category = String(localized: "Therapy Profiles")
                let units = trioSettings.units
                let activeProfileName = therapyProfileManager.activeProfileName

                func time(_ seconds: Int) -> String {
                    Date(minuteOfDay: seconds / 60).formatted(.timeOfDay)
                }

                for profile in therapyProfileManager.profiles() {
                    addSetting(
                        category: category,
                        subcategory: profile.name,
                        name: String(localized: "Status"),
                        value: profile.name == activeProfileName ? String(localized: "Active") : String(localized: "Not active")
                    )
                    for entry in profile.target {
                        addSetting(
                            category: category,
                            subcategory: profile.name,
                            name: String(localized: "Target (\(time(entry.seconds)))"),
                            value: String(describing: entry.low.asUnit(units)),
                            unit: units.rawValue
                        )
                    }
                    for entry in profile.basal {
                        addSetting(
                            category: category,
                            subcategory: profile.name,
                            name: String(localized: "Basal Rate (\(time(entry.seconds)))"),
                            value: String(describing: entry.value),
                            unit: String(localized: "U/hr", comment: "Insulin unit per hour abbreviation")
                        )
                    }
                    for entry in profile.carbRatio {
                        addSetting(
                            category: category,
                            subcategory: profile.name,
                            name: String(localized: "Carb Ratio (\(time(entry.seconds)))"),
                            value: String(describing: entry.value),
                            unit: String(localized: "g/U")
                        )
                    }
                    for entry in profile.sensitivity {
                        addSetting(
                            category: category,
                            subcategory: profile.name,
                            name: String(localized: "ISF (\(time(entry.seconds)))"),
                            value: String(describing: entry.value.asUnit(units)),
                            unit: units.rawValue
                        )
                    }
                }

                for entry in therapyProfileManager.scheduledSwitches() {
                    addSetting(
                        category: category,
                        subcategory: String(localized: "Scheduled Switches"),
                        name: "\(TherapyProfileValidator.weekdayName(entry.weekday)) \(time(entry.time))",
                        value: entry.paused ? String(localized: "\(entry.profileName) (paused)") : entry.profileName
                    )
                }
            }

            // Algorithm Settings
            if categoriesToExport.contains(.algorithm) {
                let algorithmCategory = String(localized: "Algorithm", comment: "Algorithm menu item in the Settings main view.")
                let pumpSettings = settingsManager.pumpSettings

                // Autosens Settings
                let autosensSubcategory = String(localized: "Autosens")
                addSetting(
                    category: algorithmCategory,
                    subcategory: autosensSubcategory,
                    name: String(localized: "Autosens Max"),
                    value: overrideNote(
                        stored: String(format: "%.0f", (preferences.autosensMax as NSDecimalNumber).doubleValue * 100),
                        isOverridden: trioSettings.dosingMode == .basalTesting,
                        effective: "100"
                    ),
                    unit: "%"
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: autosensSubcategory,
                    name: String(localized: "Autosens Min"),
                    value: overrideNote(
                        stored: String(format: "%.0f", (preferences.autosensMin as NSDecimalNumber).doubleValue * 100),
                        isOverridden: trioSettings.dosingMode == .basalTesting,
                        effective: "100"
                    ),
                    unit: "%"
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: autosensSubcategory,
                    name: String(localized: "Rewind Resets Autosens"),
                    value: preferences.rewindResetsAutosens ? String(localized: "Enabled") : String(localized: "Disabled")
                )

                // SMB Settings
                let smbSubcategory = String(localized: "SMB")
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Enable SMB Always"),
                    value: preferences.enableSMBAlways ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Enable SMB With COB"),
                    value: preferences.enableSMBWithCOB ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Enable SMB With Temptarget"),
                    value: preferences.enableSMBWithTemptarget ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Enable SMB After Carbs"),
                    value: preferences.enableSMBAfterCarbs ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Enable SMB With High Glucose"),
                    value: preferences.enableSMB_high_bg ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                if preferences.enableSMB_high_bg {
                    addSetting(
                        category: algorithmCategory,
                        subcategory: smbSubcategory,
                        name: String(localized: "High Glucose Target"),
                        value: trioSettings
                            .units == .mgdL ? String(describing: preferences.enableSMB_high_bg_target) :
                            String(describing: preferences.enableSMB_high_bg_target.asMmolL),
                        unit: trioSettings.units.rawValue
                    )
                }
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Allow SMB With High Temptarget"),
                    value: preferences.allowSMBWithHighTemptarget ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Enable UAM"),
                    value: preferences.enableUAM ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Max SMB Basal Minutes"),
                    value: String(describing: preferences.maxSMBBasalMinutes),
                    unit: String(localized: "minutes")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Max UAM Basal Minutes"),
                    value: String(describing: preferences.maxUAMSMBBasalMinutes),
                    unit: String(localized: "minutes")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: smbSubcategory,
                    name: String(localized: "Max Allowed Glucose Rise for SMB"),
                    value: String(format: "%.0f", (preferences.maxDeltaBGthreshold as NSDecimalNumber).doubleValue * 100),
                    unit: "%"
                )

                // Dynamic Settings
                let dynamicSubcategory = String(localized: "Dynamic Settings")

                // Proper Dynamic ISF handling using the current enum logic
                let dynamicISFValue: String
                if !preferences.useNewFormula {
                    dynamicISFValue = String(localized: "Disabled")
                } else if preferences.sigmoid {
                    dynamicISFValue = String(localized: "Sigmoid")
                } else {
                    dynamicISFValue = String(localized: "Logarithmic")
                }
                addSetting(
                    category: algorithmCategory,
                    subcategory: dynamicSubcategory,
                    name: String(localized: "Dynamic ISF"),
                    value: overrideNote(
                        stored: dynamicISFValue,
                        isOverridden: trioSettings.dosingMode == .basalTesting,
                        effective: String(localized: "Disabled")
                    )
                )

                // Show adjustment factors as percentages with proper labels
                if preferences.useNewFormula {
                    if !preferences.sigmoid {
                        addSetting(
                            category: algorithmCategory,
                            subcategory: dynamicSubcategory,
                            name: String(localized: "Adjustment Factor (AF)"),
                            value: String(format: "%.0f", (preferences.adjustmentFactor as NSDecimalNumber).doubleValue * 100),
                            unit: "%"
                        )
                    } else {
                        addSetting(
                            category: algorithmCategory,
                            subcategory: dynamicSubcategory,
                            name: String(localized: "Sigmoid Adjustment Factor"),
                            value: String(
                                format: "%.0f",
                                (preferences.adjustmentFactorSigmoid as NSDecimalNumber).doubleValue * 100
                            ),
                            unit: "%"
                        )
                    }
                }

                // Weighted Average of TDD is shown for both logarithmic and sigmoid when Dynamic ISF is enabled
                addSetting(
                    category: algorithmCategory,
                    subcategory: dynamicSubcategory,
                    name: String(localized: "Weighted Average of TDD"),
                    value: String(format: "%.0f", (preferences.weightPercentage as NSDecimalNumber).doubleValue * 100),
                    unit: "%"
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: dynamicSubcategory,
                    name: String(localized: "Adjust Basal"),
                    value: preferences.tddAdjBasal ? String(localized: "Enabled") : String(localized: "Disabled")
                )

                // Target Behavior
                let targetBehaviorSubcategory = String(localized: "Target Behavior")
                addSetting(
                    category: algorithmCategory,
                    subcategory: targetBehaviorSubcategory,
                    name: String(localized: "High Temptarget Raises Sensitivity"),
                    value: preferences
                        .highTemptargetRaisesSensitivity ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: targetBehaviorSubcategory,
                    name: String(localized: "Low Temptarget Lowers Sensitivity"),
                    value: preferences
                        .lowTemptargetLowersSensitivity ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: targetBehaviorSubcategory,
                    name: String(localized: "Sensitivity Raises Target"),
                    value: preferences.sensitivityRaisesTarget ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: targetBehaviorSubcategory,
                    name: String(localized: "Resistance Lowers Target"),
                    value: preferences.resistanceLowersTarget ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: targetBehaviorSubcategory,
                    name: String(localized: "Half Basal Exercise Target"),
                    value: trioSettings
                        .units == .mgdL ? String(describing: preferences.halfBasalExerciseTarget) :
                        String(describing: preferences.halfBasalExerciseTarget.asMmolL),
                    unit: trioSettings.units.rawValue
                )

                // Additional Algorithm Settings
                let additionalsSubcategory = String(localized: "Additionals")

                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Max Daily Safety Multiplier"),
                    value: String(format: "%.0f", (preferences.maxDailySafetyMultiplier as NSDecimalNumber).doubleValue * 100),
                    unit: "%"
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Current Basal Safety Multiplier"),
                    value: String(
                        format: "%.0f",
                        (preferences.currentBasalSafetyMultiplier as NSDecimalNumber).doubleValue * 100
                    ),
                    unit: "%"
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Use Custom Peak Time"),
                    value: preferences.useCustomPeakTime ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Duration of Insulin Action"),
                    value: String(describing: pumpSettings.insulinActionCurve),
                    unit: String(localized: "hours")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Insulin Peak Time"),
                    value: String(describing: preferences.insulinPeakTime),
                    unit: String(localized: "minutes")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Skip Neutral Temps"),
                    value: preferences.skipNeutralTemps ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Unsuspend If No Temp"),
                    value: preferences.unsuspendIfNoTemp ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Suspend Zeros IOB"),
                    value: preferences.suspendZerosIOB ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                // SMB settings that belong in Additionals (correct order based on UI)
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "SMB Delivery Ratio"),
                    value: String(format: "%.0f", (preferences.smbDeliveryRatio as NSDecimalNumber).doubleValue * 100),
                    unit: "%"
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "SMB Interval"),
                    value: String(describing: preferences.smbInterval),
                    unit: String(localized: "minutes")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Min 5m Carb Impact"),
                    value: trioSettings
                        .units == .mgdL ? String(describing: preferences.min5mCarbimpact) :
                        String(describing: preferences.min5mCarbimpact.asMmolL),
                    unit: trioSettings.units.rawValue
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Remaining Carbs Percentage"),
                    value: String(format: "%.0f", (preferences.remainingCarbsFraction as NSDecimalNumber).doubleValue * 100),
                    unit: "%"
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Remaining Carbs Cap"),
                    value: String(describing: preferences.remainingCarbsCap),
                    unit: String(localized: "g", comment: "Units for carbs")
                )
                addSetting(
                    category: algorithmCategory,
                    subcategory: additionalsSubcategory,
                    name: String(localized: "Noisy CGM Target Increase"),
                    value: String(format: "%.0f", (preferences.noisyCGMTargetMultiplier as NSDecimalNumber).doubleValue * 100),
                    unit: "%"
                )
            }

            // Features
            if categoriesToExport.contains(.features) {
                let featuresCategory = String(localized: "Features", comment: "Features menu item in the Settings main view.")

                // Trio Features subcategory - Treatments (Bolus Calculator, Quick-Pick Boluses, Meal Settings)
                let treatmentsSubcategory = String(localized: "Treatments")
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Display Meal Presets"),
                    value: trioSettings.displayPresets ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Recommended Bolus Percentage"),
                    value: String(format: "%.0f", (trioSettings.overrideFactor as NSDecimalNumber).doubleValue * 100),
                    unit: "%"
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Enable Reduced Bolus Option"),
                    value: trioSettings.fattyMeals ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                if trioSettings.fattyMeals {
                    addSetting(
                        category: featuresCategory,
                        subcategory: treatmentsSubcategory,
                        name: String(localized: "Reduced Bolus Percentage"),
                        value: String(format: "%.0f", (trioSettings.fattyMealFactor as NSDecimalNumber).doubleValue * 100),
                        unit: "%"
                    )
                }
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Enable Super Bolus Option"),
                    value: trioSettings.sweetMeals ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                if trioSettings.sweetMeals {
                    addSetting(
                        category: featuresCategory,
                        subcategory: treatmentsSubcategory,
                        name: String(localized: "Super Bolus Percentage"),
                        value: String(format: "%.0f", (trioSettings.sweetMealFactor as NSDecimalNumber).doubleValue * 100),
                        unit: "%"
                    )
                }
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Enable Meal-Time Reminder Option"),
                    value: trioSettings.mealTimeReminderEnabled ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                if trioSettings.mealTimeReminderEnabled {
                    addSetting(
                        category: featuresCategory,
                        subcategory: treatmentsSubcategory,
                        name: String(localized: "Meal-Time Reminder Presets"),
                        value: trioSettings.mealTimeReminderPresets.map(\.description).joined(separator: ", "),
                        unit: String(localized: "min", comment: "Units for meal-time reminder lead time")
                    )
                }
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Very Low Glucose Warning"),
                    value: trioSettings.confirmBolus ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Enable Quick-Pick Treatments"),
                    value: trioSettings.enableQuickPickTreatments ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Max Carbs"),
                    value: String(describing: trioSettings.maxCarbs),
                    unit: String(localized: "g", comment: "Units for carbs")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Max Fat"),
                    value: String(describing: trioSettings.maxFat),
                    unit: String(localized: "g", comment: "Units for carbs")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Max Protein"),
                    value: String(describing: trioSettings.maxProtein),
                    unit: String(localized: "g", comment: "Units for carbs")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Max Meal Absorption Time"),
                    value: String(describing: preferences.maxMealAbsorptionTime),
                    unit: String(localized: "hours")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Enable Fat and Protein Entries"),
                    value: trioSettings.useFPUconversion ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Fat and Protein Delay"),
                    value: String(describing: trioSettings.delay),
                    unit: String(localized: "minutes")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Spread Interval"),
                    value: String(describing: trioSettings.minuteInterval),
                    unit: String(localized: "minutes")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: treatmentsSubcategory,
                    name: String(localized: "Fat and Protein Percentage"),
                    value: String(format: "%.0f", (trioSettings.individualAdjustmentFactor as NSDecimalNumber).doubleValue * 100),
                    unit: "%"
                )

                // Trio Features subcategory - Shortcuts
                let shortcutsSubcategory = String(localized: "Shortcuts")
                addSetting(
                    category: featuresCategory,
                    subcategory: shortcutsSubcategory,
                    name: String(localized: "Allow Bolusing with Shortcuts"),
                    value: trioSettings
                        .bolusShortcut != .notAllowed ? String(localized: "Enabled") : String(localized: "Disabled")
                )

                // Trio Features subcategory - Remote Control
                let remoteControlSubcategory = String(localized: "Remote Control")
                let isRemoteControlEnabled = UserDefaults.standard.bool(forKey: "isTrioRemoteControlEnabled")
                addSetting(
                    category: featuresCategory,
                    subcategory: remoteControlSubcategory,
                    name: String(localized: "Enable Remote Control"),
                    value: isRemoteControlEnabled ? String(localized: "Enabled") : String(localized: "Disabled")
                )

                // Trio Personalization subcategory - User Interface
                let userInterfaceSubcategory = String(localized: "User Interface")
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Show X-Axis Grid Lines"),
                    value: trioSettings.xGridLines ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Show Y-Axis Grid Lines"),
                    value: trioSettings.yGridLines ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Show Low and High Thresholds"),
                    value: trioSettings.rulerMarks ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Low Threshold"),
                    value: trioSettings
                        .units == .mgdL ? String(describing: trioSettings.low) : String(describing: trioSettings.low.asMmolL),
                    unit: trioSettings.units.rawValue
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "High Threshold"),
                    value: trioSettings
                        .units == .mgdL ? String(describing: trioSettings.high) : String(describing: trioSettings.high.asMmolL),
                    unit: trioSettings.units.rawValue
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "eA1c/GMI Display Unit"),
                    value: trioSettings.eA1cDisplayUnit.rawValue
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Show Carbs Required Badge"),
                    value: trioSettings.showCarbsRequiredBadge ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Carbs Required Threshold"),
                    value: String(describing: trioSettings.carbsRequiredThreshold),
                    unit: String(localized: "g", comment: "Units for carbs")
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Forecast Display Type"),
                    value: trioSettings.forecastDisplayType.rawValue
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Glucose Color Scheme"),
                    value: trioSettings.glucoseColorScheme.rawValue
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "TIR Lower Threshold"),
                    value: trioSettings.timeInRangeType.displayName(for: trioSettings.units)
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Home Statistics Panel"),
                    value: trioSettings.homeStatsPanelFace.displayName
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Home Statistics Range"),
                    value: trioSettings.homeStatsPanelRange.displayName
                )
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Require Adjustments Confirmation"),
                    value: trioSettings
                        .requireAdjustmentsConfirmation ? String(localized: "Enabled") : String(localized: "Disabled")
                )

                // Appearance setting from UserDefaults
                let colorSchemePreference = UserDefaults.standard.string(forKey: "colorSchemePreference") ?? "systemDefault"
                let appearanceValue: String
                switch colorSchemePreference {
                case "systemDefault":
                    appearanceValue = String(localized: "System Default")
                case "light":
                    appearanceValue = String(localized: "Light")
                case "dark":
                    appearanceValue = String(localized: "Dark")
                default:
                    appearanceValue = String(localized: "System Default")
                }
                addSetting(
                    category: featuresCategory,
                    subcategory: userInterfaceSubcategory,
                    name: String(localized: "Appearance"),
                    value: appearanceValue
                )
            }

            // Notifications
            if categoriesToExport.contains(.notifications) {
                let notificationsCategory = String(
                    localized: "Notifications",
                    comment: "Notifications menu item in the Settings main view."
                )

                // Trio Notifications subcategory
                let trioNotificationsSubcategory = String(localized: "Trio Notifications")
                addSetting(
                    category: notificationsCategory,
                    subcategory: trioNotificationsSubcategory,
                    name: String(localized: "Show Glucose App Badge"),
                    value: trioSettings.glucoseBadge ? String(localized: "Enabled") : String(localized: "Disabled")
                )

                // Live Activity subcategory
                let liveActivitySubcategory = String(localized: "Live Activity")
                addSetting(
                    category: notificationsCategory,
                    subcategory: liveActivitySubcategory,
                    name: String(localized: "Enable Live Activity"),
                    value: trioSettings.useLiveActivity ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: notificationsCategory,
                    subcategory: liveActivitySubcategory,
                    name: String(localized: "Lock Screen Widget Style"),
                    value: trioSettings.lockScreenView.rawValue
                )
                if trioSettings.lockScreenView == .simple {
                    addSetting(
                        category: notificationsCategory,
                        subcategory: liveActivitySubcategory,
                        name: String(localized: "Font Size"),
                        value: trioSettings.liveActivitySimpleFontSize.displayName
                    )
                }
                addSetting(
                    category: notificationsCategory,
                    subcategory: liveActivitySubcategory,
                    name: String(localized: "Display Glucose Forecasts"),
                    value: trioSettings.displayGlucoseForecasts ? String(localized: "Enabled") : String(localized: "Disabled")
                )
            }

            // Services
            if categoriesToExport.contains(.services) {
                let servicesCategory = String(localized: "Services", comment: "Services menu item in the Settings main view.")

                // Nightscout subcategory
                let nightscoutSubcategory = String(localized: "Nightscout")
                addSetting(
                    category: servicesCategory,
                    subcategory: nightscoutSubcategory,
                    name: String(localized: "Allow Uploading to Nightscout"),
                    value: trioSettings.isUploadEnabled ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: servicesCategory,
                    subcategory: nightscoutSubcategory,
                    name: String(localized: "Upload Glucose"),
                    value: trioSettings.uploadGlucose ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: servicesCategory,
                    subcategory: nightscoutSubcategory,
                    name: String(localized: "Upload CGM Sensor States"),
                    value: trioSettings.uploadCGMSensorStates ? String(localized: "Enabled") : String(localized: "Disabled")
                )
                addSetting(
                    category: servicesCategory,
                    subcategory: nightscoutSubcategory,
                    name: String(localized: "Allow Fetching From Nightscout"),
                    value: trioSettings.isDownloadEnabled ? String(localized: "Enabled") : String(localized: "Disabled")
                )

                // Apple Health subcategory
                let appleHealthSubcategory = String(localized: "Apple Health")
                addSetting(
                    category: servicesCategory,
                    subcategory: appleHealthSubcategory,
                    name: String(localized: "Apple Health"),
                    value: trioSettings.useAppleHealth ? String(localized: "Enabled") : String(localized: "Disabled")
                )
            }

            // Temp Target Presets
            if categoriesToExport.contains(.tempTargetPresets) {
                let category = String(localized: "Temp Target Presets")

                let tempTargetPresetIDs = (try? await tempTargetsStorage.fetchForTempTargetPresets()) ?? []

                if !tempTargetPresetIDs.isEmpty {
                    do {
                        let tempTargetPresets: [ExportSetting] = try await viewContext.perform {
                            let fetchedTempTargetPresets: [TempTargetStored] = try tempTargetPresetIDs.map {
                                guard let obj = try self.viewContext.existingObject(with: $0) as? TempTargetStored else {
                                    throw ExportError.unknown("TempTargetStored type mismatch for objectID \($0)")
                                }
                                return obj
                            }

                            var processedTempTargetPresets: [ExportSetting] = []
                            processedTempTargetPresets.reserveCapacity(fetchedTempTargetPresets.count * 10)

                            for preset in fetchedTempTargetPresets {
                                let presetName = preset.name ?? "Unknown Temp Target"

                                if let target = preset.target {
                                    processedTempTargetPresets.append(.init(
                                        category: category,
                                        subcategory: presetName,
                                        name: "Target",
                                        value: String(describing: target.decimalValue.asUnit(trioSettings.units)),
                                        unit: trioSettings.units.rawValue
                                    ))
                                }

                                if let duration = preset.duration {
                                    processedTempTargetPresets.append(.init(
                                        category: category,
                                        subcategory: presetName,
                                        name: "Duration",
                                        value: String(describing: duration),
                                        unit: String(localized: "minutes")
                                    ))
                                }

                                if let halfBasalTarget = preset.halfBasalTarget {
                                    let halfBasalValue = String(
                                        describing: halfBasalTarget.decimalValue
                                            .asUnit(trioSettings.units)
                                    )
                                    processedTempTargetPresets.append(.init(
                                        category: category,
                                        subcategory: presetName,
                                        name: "Half Basal Target",
                                        value: halfBasalValue,
                                        unit: trioSettings.units.rawValue
                                    ))
                                }
                            }

                            return processedTempTargetPresets
                        }

                        exportSettings.append(contentsOf: tempTargetPresets)
                        debug(.settings, "Exported \(tempTargetPresets.count) temp target preset rows")
                    } catch {
                        // STRICT: surface the real issue
                        return .failure(.unknown("Failed to extract Temp Targets: \(error.localizedDescription)"))
                    }
                }
            }

            // Override Presets
            if categoriesToExport.contains(.overridePresets) {
                let category = String(localized: "Override Presets")

                do {
                    let overridePresetIDs = try await overrideStorage.fetchForOverridePresets()

                    if !overridePresetIDs.isEmpty {
                        let overridePresets: [ExportSetting] = try await viewContext.perform {
                            let fetchedOverridePresets: [OverrideStored] = try overridePresetIDs.map {
                                guard let obj = try self.viewContext.existingObject(with: $0) as? OverrideStored else {
                                    throw ExportError.unknown("OverrideStored type mismatch for objectID \($0)")
                                }
                                return obj
                            }

                            var processedOverridePresets: [ExportSetting] = []
                            processedOverridePresets.reserveCapacity(fetchedOverridePresets.count * 10)

                            for preset in fetchedOverridePresets {
                                let presetName = preset.name ?? "Unknown Override"

                                processedOverridePresets.append(.init(
                                    category: category,
                                    subcategory: presetName,
                                    name: String(localized: "Basal Rate Adjustment"),
                                    value: String(format: "%.0f", preset.percentage),
                                    unit: "%"
                                ))

                                processedOverridePresets.append(.init(
                                    category: category,
                                    subcategory: presetName,
                                    name: "Duration",
                                    value: preset.indefinite
                                        ? String(localized: "Indefinite")
                                        : String(describing: preset.duration ?? 0),
                                    unit: preset.indefinite ? "" : String(localized: "minutes")
                                ))

                                if let target = preset.target, target != 0 {
                                    processedOverridePresets.append(.init(
                                        category: category,
                                        subcategory: presetName,
                                        name: "Target",
                                        value: String(describing: target.decimalValue.asUnit(trioSettings.units)),
                                        unit: trioSettings.units.rawValue
                                    ))
                                }

                                if preset.advancedSettings {
                                    processedOverridePresets.append(.init(
                                        category: category,
                                        subcategory: presetName,
                                        name: "Advanced Settings",
                                        value: String(localized: "Enabled"),
                                        unit: ""
                                    ))
                                    if let smbMinutes = preset.smbMinutes {
                                        processedOverridePresets.append(.init(
                                            category: category,
                                            subcategory: presetName,
                                            name: "SMB Minutes",
                                            value: String(describing: smbMinutes),
                                            unit: String(localized: "minutes")
                                        ))
                                    }
                                    if let uamMinutes = preset.uamMinutes {
                                        processedOverridePresets.append(.init(
                                            category: category,
                                            subcategory: presetName,
                                            name: "UAM Minutes",
                                            value: String(describing: uamMinutes),
                                            unit: String(localized: "minutes")
                                        ))
                                    }
                                }

                                if preset.smbIsOff {
                                    processedOverridePresets.append(.init(
                                        category: category,
                                        subcategory: presetName,
                                        name: "SMB",
                                        value: String(localized: "Disabled"),
                                        unit: ""
                                    ))
                                }

                                if preset.smbIsScheduledOff {
                                    processedOverridePresets.append(.init(
                                        category: category,
                                        subcategory: presetName,
                                        name: "SMB Scheduled",
                                        value: String(localized: "Disabled"),
                                        unit: ""
                                    ))
                                    if let start = preset.start {
                                        processedOverridePresets.append(.init(
                                            category: category,
                                            subcategory: presetName,
                                            name: "SMB Schedule Start",
                                            value: String(describing: start),
                                            unit: String(localized: "hours")
                                        ))
                                    }
                                    if let end = preset.end {
                                        processedOverridePresets.append(.init(
                                            category: category,
                                            subcategory: presetName,
                                            name: "SMB Schedule End",
                                            value: String(describing: end),
                                            unit: String(localized: "hours")
                                        ))
                                    }
                                }

                                // affects logic...
                                let affects: String? = {
                                    if preset.isfAndCr { return String(localized: "ISF and CR") }
                                    if preset.isf, preset.cr { return String(localized: "ISF and CR") }
                                    if preset.isf { return String(localized: "ISF") }
                                    if preset.cr { return String(localized: "CR") }
                                    return nil
                                }()
                                if let affects {
                                    processedOverridePresets.append(.init(
                                        category: category,
                                        subcategory: presetName,
                                        name: "Affects",
                                        value: affects,
                                        unit: ""
                                    ))
                                }
                            }

                            return processedOverridePresets
                        }

                        exportSettings.append(contentsOf: overridePresets)
                        debug(.settings, "Exported \(overridePresets.count) override preset rows")
                    }
                } catch {
                    return .failure(.unknown("Failed to fetch override presets: \(error.localizedDescription)"))
                }
            }

            // Meal Presets
            if categoriesToExport.contains(.mealPresets) {
                let presetsCategory = String(localized: "Meal Presets")

                // Meal Presets (from Core Data)
                do {
                    let mealPresetData = try await viewContext.perform {
                        let request: NSFetchRequest<MealPresetStored> = MealPresetStored.fetchRequest()
                        let mealPresets = try self.viewContext.fetch(request)

                        return mealPresets.map { preset -> (dish: String, carbs: Decimal?, fat: Decimal?, protein: Decimal?) in
                            (
                                dish: preset.dish ?? "Unknown Meal",
                                carbs: preset.carbs?.decimalValue,
                                fat: preset.fat?.decimalValue,
                                protein: preset.protein?.decimalValue
                            )
                        }
                    }

                    debug(.settings, "Exporting \(mealPresetData.count) meal presets")

                    if !mealPresetData.isEmpty {
                        for mealPreset in mealPresetData {
                            if let carbs = mealPreset.carbs, carbs > 0 {
                                addSetting(
                                    category: presetsCategory,
                                    subcategory: mealPreset.dish,
                                    name: "Carbs",
                                    value: String(describing: carbs),
                                    unit: String(localized: "g", comment: "Units for carbs")
                                )
                            }

                            if let fat = mealPreset.fat, fat > 0 {
                                addSetting(
                                    category: presetsCategory,
                                    subcategory: mealPreset.dish,
                                    name: "Fat",
                                    value: String(describing: fat),
                                    unit: String(localized: "g", comment: "Units for carbs")
                                )
                            }

                            if let protein = mealPreset.protein, protein > 0 {
                                addSetting(
                                    category: presetsCategory,
                                    subcategory: mealPreset.dish,
                                    name: "Protein",
                                    value: String(describing: protein),
                                    unit: String(localized: "g", comment: "Units for carbs")
                                )
                            }
                        }
                    }
                } catch {
                    warning(.settings, "Fetching meal presets for export failed", error: error)
                }
            }

            // Convert data to the selected format and write to file
            do {
                let content: String
                // Helper function to escape CSV values
                func csvEscape(_ value: String) -> String {
                    if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                        return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
                    }
                    return value
                }

                var csvContent = "\u{FEFF}Setting Category,Subcategory,Setting Name,Value,Unit\n"

                for setting in exportSettings {
                    csvContent +=
                        "\(csvEscape(setting.category)),\(csvEscape(setting.subcategory)),\(csvEscape(setting.name)),\(csvEscape(setting.value)),\(csvEscape(setting.unit))\n"
                }
                content = csvContent

                debug(.settings, "Writing settings export (\(content.count) characters)")

                try content.write(to: fileURL, atomically: true, encoding: .utf8)

                // Set file attributes for better sharing compatibility
                try fileManager.setAttributes([
                    .posixPermissions: 0o644,
                    .extensionHidden: false
                ], ofItemAtPath: fileURL.path)

                // Verify file was written successfully
                let fileExists = fileManager.fileExists(atPath: fileURL.path)
                let fileAttributes = try? fileManager.attributesOfItem(atPath: fileURL.path)
                let fileSize = (fileAttributes?[.size] as? NSNumber)?.intValue ?? 0

                if !fileExists {
                    error(.settings, "Settings export file missing after write")
                    return .failure(.unknown("File was not created successfully"))
                }

                if fileSize == 0 {
                    error(.settings, "Settings export file is empty after write")
                    return .failure(.unknown("File was created but is empty"))
                }

                info(.settings, "Exported settings (\(fileSize) bytes)")
                return .success(fileURL)
            } catch {
                warning(.settings, "Writing settings export file failed", error: error)
                return .failure(.fileWriteError(error))
            }
        }

        /// Exports settings using the currently selected categories and format
        func exportSelectedSettings() async -> Result<URL, ExportError> {
            await exportSettings(categories: selectedCategories)
        }

        /// Exports EVERY account setting, OpenAPS/Trio JSON document, alert config, UserDefaults, and CoreData entity into a single JSON file.
        func exportFullAccountBackup() async -> Result<URL, ExportError> {
            debug(.settings, "Starting complete account data & settings JSON export...")
            await MainActor.run { isExporting = true }
            defer { Task { @MainActor in isExporting = false } }

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let timestamp = formatter.string(from: Date())
            let fileName = "TrioFullBackup_\(timestamp).json"

            guard let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
                return .failure(.documentsDirectoryNotFound)
            }
            let fileURL = documentsDirectory.appendingPathComponent(fileName)
            let isoFormatter = Self.makeISOFormatter()

            var rootPayload: [String: Any] = [:]

            // 1. Metadata
            rootPayload["exportMetadata"] = [
                "exportDate": isoFormatter.string(from: Date()),
                "format": "TrioFullAccountBackup_v1",
                "appVersion": versionNumber,
                "buildNumber": buildNumber,
                "branch": branch,
                "bundleIdentifier": Bundle.main.bundleIdentifier ?? "unknown",
                "osVersion": ProcessInfo.processInfo.operatingSystemVersionString
            ]

            // 2. Settings, Preferences & PumpSettings
            rootPayload["trioSettings"] = Self.encodeToJSONObject(settingsManager.settings)
            rootPayload["preferences"] = Self.encodeToJSONObject(settingsManager.preferences)
            rootPayload["pumpSettings"] = Self.encodeToJSONObject(settingsManager.pumpSettings)

            // 3. Therapy profiles from OpenAPS FileStorage
            var therapyProfiles: [String: Any] = [:]
            if let basal = storage.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) {
                therapyProfiles["basalProfile"] = Self.encodeToJSONObject(basal)
            }
            if let isf = storage.retrieve(OpenAPS.Settings.insulinSensitivities, as: InsulinSensitivities.self) {
                therapyProfiles["insulinSensitivities"] = Self.encodeToJSONObject(isf)
            }
            if let cr = storage.retrieve(OpenAPS.Settings.carbRatios, as: CarbRatios.self) {
                therapyProfiles["carbRatios"] = Self.encodeToJSONObject(cr)
            }
            if let targets = storage.retrieve(OpenAPS.Settings.bgTargets, as: BGTargets.self) {
                therapyProfiles["bgTargets"] = Self.encodeToJSONObject(targets)
            }
            rootPayload["therapyProfiles"] = therapyProfiles

            // 4. Alert Configurations (Glucose + Device Alerts)
            let glucoseAlerts = await MainActor.run { GlucoseAlertsStore.shared.alerts }
            let glucoseAlertConfig = await MainActor.run { GlucoseAlertsStore.shared.configuration }
            let deviceAlertConfigs = await MainActor.run { DeviceAlertsStore.shared.configs }
            let deviceAlertSnoozes = await MainActor.run { DeviceAlertsStore.shared.tierSnoozes }
            rootPayload["alertSettings"] = [
                "glucoseAlerts": Self.encodeToJSONObject(glucoseAlerts),
                "glucoseAlertConfiguration": Self.encodeToJSONObject(glucoseAlertConfig),
                "deviceAlertSeverityConfigs": Self.encodeToJSONObject(deviceAlertConfigs),
                "deviceAlertTierSnoozes": Self.encodeToJSONObject(deviceAlertSnoozes)
            ]

            // 5. All JSON / config files under Documents/ (monitor, enact, settings, upload, etc.)
            var documentsFiles: [String: Any] = [:]
            if let enumerator = fileManager.enumerator(
                at: documentsDirectory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) {
                let allURLs = (enumerator.allObjects as? [URL]) ?? []
                for itemURL in allURLs {
                    guard (try? itemURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                    let name = itemURL.lastPathComponent
                    if name.hasPrefix("TrioFullBackup_") || name.hasPrefix("TrioSettings_") { continue }
                    let ext = itemURL.pathExtension.lowercased()
                    if ext == "sqlite" || ext == "sqlite-wal" || ext == "sqlite-shm" { continue }

                    let relativePath = itemURL.path
                        .replacingOccurrences(of: documentsDirectory.path, with: "")
                        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

                    if let data = try? Data(contentsOf: itemURL) {
                        if let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                            documentsFiles[relativePath] = Self.sanitizeJSONValue(parsed)
                        } else if ext == "plist",
                                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                        {
                            documentsFiles[relativePath] = Self.sanitizeJSONValue(plist)
                        } else if let text = String(data: data, encoding: .utf8), data.count <= 2_000_000 {
                            documentsFiles[relativePath] = text
                        }
                    }
                }
            }
            rootPayload["documentsFiles"] = documentsFiles

            // 6. UserDefaults (Standard + AppGroup)
            var userDefaultsDump: [String: Any] = [:]
            userDefaultsDump["standard"] = Self.sanitizeJSONValue(UserDefaults.standard.dictionaryRepresentation())
            if let suiteName = Bundle.main.appGroupSuiteName,
               let sharedDefaults = UserDefaults(suiteName: suiteName)
            {
                userDefaultsDump["appGroup_\(suiteName)"] = Self.sanitizeJSONValue(sharedDefaults.dictionaryRepresentation())
            }
            rootPayload["userDefaults"] = userDefaultsDump

            // 7. Complete CoreData Snapshot (every entity & attribute in the persistent container)
            let bgContext = CoreDataStack.shared.newTaskContext()
            bgContext.name = "SettingsExport.fullAccountBackup"
            let entityDescriptors: [(name: String, attributes: [String], toOneRels: [String])] =
                CoreDataStack.shared.persistentContainer.managedObjectModel.entities.compactMap { entity in
                    guard let name = entity.name else { return nil }
                    let attributes = Array(entity.attributesByName.keys)
                    let toOneRels = entity.relationshipsByName.compactMap { key, rel in
                        rel.isToMany ? nil : key
                    }
                    return (name: name, attributes: attributes, toOneRels: toOneRels)
                }

            do {
                let coreDataBytes: Data = try await bgContext.perform {
                    var result: [String: [[String: Any]]] = [:]
                    for descriptor in entityDescriptors {
                        do {
                            let request = NSFetchRequest<NSManagedObject>(entityName: descriptor.name)
                            let objects = try bgContext.fetch(request)

                            var serialized: [[String: Any]] = []
                            serialized.reserveCapacity(objects.count)
                            for obj in objects {
                                var row: [String: Any] = [
                                    "_objectID": obj.objectID.uriRepresentation().absoluteString
                                ]
                                for attr in descriptor.attributes {
                                    row[attr] = Self.sanitizeJSONValue(obj.value(forKey: attr))
                                }
                                for rel in descriptor.toOneRels {
                                    if let target = obj.value(forKey: rel) as? NSManagedObject {
                                        row[rel + "_objectID"] = target.objectID.uriRepresentation().absoluteString
                                    }
                                }
                                serialized.append(row)
                            }
                            result[descriptor.name] = serialized
                        } catch {
                            result[descriptor.name] = [["_error": error.localizedDescription]]
                        }
                    }
                    return try JSONSerialization.data(withJSONObject: result, options: [])
                }
                if let coreDataObj = try? JSONSerialization.jsonObject(with: coreDataBytes, options: []) {
                    rootPayload["coreData"] = coreDataObj
                }
            } catch {
                return .failure(.unknown("Failed to export CoreData: \(error.localizedDescription)"))
            }

            // Write final JSON file
            do {
                let jsonData = try JSONSerialization.data(
                    withJSONObject: rootPayload,
                    options: [.prettyPrinted, .sortedKeys]
                )
                try jsonData.write(to: fileURL, options: [.atomic])
                try? fileManager.setAttributes([
                    .posixPermissions: 0o644,
                    .extensionHidden: false
                ], ofItemAtPath: fileURL.path)

                info(.settings, "Full JSON account backup written (\(jsonData.count) bytes)")
                return .success(fileURL)
            } catch {
                return .failure(.fileWriteError(error))
            }
        }

        private static func makeISOFormatter() -> ISO8601DateFormatter {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }

        private static func encodeToJSONObject<T: Encodable>(_ value: T) -> Any {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(value),
                  let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            else {
                return String(describing: value)
            }
            return sanitizeJSONValue(obj)
        }

        private static func sanitizeJSONValue(_ value: Any?) -> Any {
            guard let value else { return NSNull() }
            switch value {
            case is NSNull:
                return NSNull()
            case let str as String:
                return str
            case let decimal as Decimal:
                return NSDecimalNumber(decimal: decimal).doubleValue.isFinite ? NSDecimalNumber(decimal: decimal) : NSNull()
            case let num as NSNumber:
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    return num.boolValue
                }
                return num.doubleValue.isFinite ? num : num.stringValue
            case let bool as Bool:
                return bool
            case let date as Date:
                return makeISOFormatter().string(from: date)
            case let data as Data:
                return data.count <= 2_000_000 ? data.base64EncodedString() : "<Data \(data.count) bytes>"
            case let uuid as UUID:
                return uuid.uuidString
            case let url as URL:
                return url.absoluteString
            case let array as [Any]:
                return array.map { sanitizeJSONValue($0) }
            case let dict as [AnyHashable: Any]:
                var clean: [String: Any] = [:]
                for (k, v) in dict {
                    clean[String(describing: k)] = sanitizeJSONValue(v)
                }
                return clean
            default:
                return String(describing: value)
            }
        }

        /// Toggle all categories on or off
        func toggleAllCategories(_ enabled: Bool) {
            if enabled {
                selectedCategories = Set(ExportCategory.allCases)
            } else {
                selectedCategories = []
            }
        }

        /// Check if all categories are selected
        var allCategoriesSelected: Bool {
            selectedCategories.count == ExportCategory.allCases.count
        }
    }
}
