import Combine
import SwiftUI

extension AppleHealthKit {
    final class StateModel: BaseStateModel<Provider> {
        @Injected() var healthKitManager: HealthKitManager!

        @Published var units: GlucoseUnits = .mgdL
        @Published var useAppleHealth = false
        @Published var needShowInformationTextForSetPermissions = false
        @Published var activitySnapshot: HealthActivitySnapshot = .empty

        override func subscribe() {
            units = settingsManager.settings.units

            useAppleHealth = settingsManager.settings.useAppleHealth

            needShowInformationTextForSetPermissions = healthKitManager.hasGrantedFullWritePermissions

            refreshActivitySnapshot()

            subscribeSetting(\.useAppleHealth, on: $useAppleHealth) {
                useAppleHealth = $0
            } didSet: { [weak self] value in
                guard let self = self else { return }

                guard value else {
                    self.needShowInformationTextForSetPermissions = false
                    return
                }

                Task {
                    do {
                        let permissionGranted = try await self.healthKitManager.requestPermission()

                        await MainActor.run {
                            self.needShowInformationTextForSetPermissions = !self.healthKitManager.hasGlucoseWritePermission()
                        }

                        if permissionGranted {
                            info(.healthKit, "Apple Health permission granted")
                        } else {
                            info(.healthKit, "Apple Health permission not granted")
                        }
                    } catch {
                        warning(.healthKit, "Requesting Apple Health permission failed", error: error)
                    }
                }
            }
        }

        func refreshActivitySnapshot() {
            Task { [weak self] in
                guard let self else { return }
                let snap = await self.healthKitManager.fetchActivitySnapshot()
                await MainActor.run {
                    self.activitySnapshot = snap
                }
            }
        }

        func requestAllPermissionsAndRefresh() {
            Task { [weak self] in
                guard let self else { return }
                _ = try? await self.healthKitManager.requestPermission()
                let snap = await self.healthKitManager.fetchActivitySnapshot()
                await MainActor.run {
                    self.needShowInformationTextForSetPermissions = !self.healthKitManager.hasGlucoseWritePermission()
                    self.activitySnapshot = snap
                }
            }
        }
    }
}

extension AppleHealthKit.StateModel: SettingsObserver {
    func settingsDidChange(_: TrioSettings) {
        units = settingsManager.settings.units
    }
}
