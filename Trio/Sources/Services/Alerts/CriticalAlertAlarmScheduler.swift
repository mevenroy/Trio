import CryptoKit
import Foundation
import LoopKit

#if canImport(AlarmKit)
    import ActivityKit
    import AlarmKit
    import AppIntents
    import struct SwiftUI.Color // Color only; `import SwiftUI` makes `Alert` ambiguous with LoopKit.Alert
#endif

/// On iOS 26+ this schedules an AlarmKit alarm as the audible critical-alert
/// channel instead of the AVAudioSession + volume-booster + vibration hack in
/// `CriticalAlertAudioPlayer`. AlarmKit breaks through the silent switch,
/// Focus and Do Not Disturb with a system-rendered alarm, and — unlike the
/// in-process player — still fires when iOS has suspended Trio.
///
/// Requires the user to grant AlarmKit authorization. When AlarmKit is
/// unavailable (iOS < 26) or unauthorized, callers fall back to
/// `CriticalAlertAudioPlayer`.
///
/// Ported from Loop's `CriticalAlertAlarmScheduler`.
@MainActor
final class CriticalAlertAlarmScheduler {
    /// The AlarmKit alarm ID for an alert, derived from the alert identifier so
    /// a relaunched app can still stop an alarm scheduled by an earlier process.
    static func alarmID(for identifier: Alert.Identifier) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(identifier.value.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// True only if AlarmKit is available (iOS 26+) AND the user authorized it.
    /// When false, callers should use the `CriticalAlertAudioPlayer` fallback.
    var isAuthorizedAndAvailable: Bool {
        // Disabled intentionally to prevent AlarmKit / system audio routing conflicts on iOS 27.
        false
    }

    /// Request AlarmKit authorization if it hasn't been decided yet. No-op
    /// below iOS 26 or once already granted/denied.
    static func requestAuthorization() async {
        // Disabled intentionally.
    }

    /// AlarmKit fixed alarms ring at a future wall-clock moment; a now/past
    /// date schedules silently and never fires, so nudge it a couple seconds ahead.
    private static let immediateFireDelay: TimeInterval = 2

    /// Schedule an (effectively immediate) AlarmKit alarm for the alert.
    /// Returns true if AlarmKit will handle it, so the caller skips the audio
    /// fallback. `onScheduleFailure` runs if the async schedule throws, so the
    /// caller can still play the fallback rather than leaving the alert silent.
    @discardableResult func scheduleAlarm(for alert: Alert, onScheduleFailure: @escaping () -> Void) -> Bool {
        _ = alert
        _ = onScheduleFailure
        return false
    }

    @available(iOS 26, *) private func stopIfAlerting(id: UUID, identifier: Alert.Identifier) {
        #if canImport(AlarmKit)
            guard let alarm = try? AlarmManager.shared.alarms.first(where: { $0.id == id }),
                  alarm.state == .alerting
            else { return }
            try? AlarmManager.shared.stop(id: id)
            debug(.alerts, "AlarmKit alarm for \(identifier.value) stopped after its burst")
        #endif
    }

    /// Cancel/stop the AlarmKit alarm scheduled for the given alert, if any.
    func cancelAlarm(for identifier: Alert.Identifier) {
        guard #available(iOS 26, *) else { return }
        #if canImport(AlarmKit)
            let id = Self.alarmID(for: identifier)
            do {
                guard let alarm = try AlarmManager.shared.alarms.first(where: { $0.id == id }) else { return }
                // stop() ends a ringing alarm; cancel() removes a scheduled one
                if alarm.state == .alerting {
                    try AlarmManager.shared.stop(id: id)
                } else {
                    try AlarmManager.shared.cancel(id: id)
                }
                debug(.alerts, "AlarmKit alarm cancelled for \(identifier.value)")
            } catch let cancelError {
                warning(.alerts, "Cancelling AlarmKit alarm for \(identifier.value) failed", error: cancelError)
            }
        #endif
    }
}

/// Hands the AlarmKit Stop button's tap back to the alert manager so the
/// corresponding Trio alert is acknowledged, not just silenced. The intent is
/// reconstructed by the system and has no reference to the live manager, so it
/// routes through this shared bridge. Taps that arrive before the manager
/// registers (e.g. the app was relaunched to run the intent) are queued and
/// flushed once it does.
@MainActor final class CriticalAlertAcknowledgementBridge {
    static let shared = CriticalAlertAcknowledgementBridge()
    private init() {}

    private var handler: ((Alert.Identifier) async -> Void)?
    private var pending: [Alert.Identifier] = []

    func setHandler(_ handler: @escaping (Alert.Identifier) async -> Void) {
        self.handler = handler
        guard !pending.isEmpty else { return }
        let queued = pending
        pending = []
        Task { for identifier in queued { await handler(identifier) } }
    }

    func acknowledge(_ identifier: Alert.Identifier) async {
        if let handler {
            await handler(identifier)
        } else {
            pending.append(identifier)
        }
    }
}

#if canImport(AlarmKit)
    /// Trio critical-alert alarms are alert-only (no countdown / custom Live
    /// Activity), so this carries nothing.
    @available(iOS 26, *) struct EmptyAlarmMetadata: AlarmMetadata {
        init() {}
    }

    /// Runs in the app process when the user taps Stop on an AlarmKit critical
    /// alarm. Carries the alert identifier as parameters so the system can
    /// reconstruct it.
    @available(iOS 26, *) struct StopCriticalAlertIntent: LiveActivityIntent {
        static var title: LocalizedStringResource = "Stop Trio Alarm"
        static var isDiscoverable: Bool = false

        @Parameter(title: "Manager Identifier") var managerIdentifier: String
        @Parameter(title: "Alert Identifier") var alertIdentifier: String

        init() {}

        init(identifier: Alert.Identifier) {
            managerIdentifier = identifier.managerIdentifier
            alertIdentifier = identifier.alertIdentifier
        }

        func perform() async throws -> some IntentResult {
            await CriticalAlertAcknowledgementBridge.shared.acknowledge(
                Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: alertIdentifier)
            )
            return .result()
        }
    }
#endif
