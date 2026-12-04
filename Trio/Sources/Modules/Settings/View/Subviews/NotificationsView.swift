//
//  FeatureSettingsView.swift
//  Trio
//
//  Created by Deniz Cengiz on 26.07.24.
//
import Foundation
import LoopKitUI
import SwiftUI
import Swinject
import UserNotifications

struct NotificationsView: BaseView {
    let resolver: Resolver

    @ObservedObject var state: Settings.StateModel
    @ObservedObject private var glucoseAlertsStore = GlucoseAlertsStore.shared
    @State var notificationsDisabled = false
    @State var showAlert = false
    @State private var showSnoozeSheet = false
    @State private var shouldDisplayHint: Bool = false
    @State private var authorizationStatusText: String = "…"
    @State private var testResultMessage: String?
    @State var hintDetent = PresentationDetent.large
    @State var selectedVerboseHint: AnyView? = AnyView(
        VStack(alignment: .leading, spacing: 10) {
            Text("Notifications give you important Trio information without requiring you to open the app.")
            Text(
                "Keep these turned ON in your phone’s settings to ensure you receive Trio Notifications, Critical Alerts, and Time Sensitive Notifications."
            )
        }
    )
    @State var hintLabel: String? = String(localized: "Manage iOS Preferences")

    @Environment(\.colorScheme) var colorScheme
    @Environment(AppState.self) var appState

    var body: some View {
        List {
            Section(
                header: Text("Mute Trio Alarms"),
                content: {
                    VStack {
                        Button {
                            showSnoozeSheet = true
                        } label: {
                            HStack {
                                Image(systemName: "zzz").foregroundStyle(.tint)
                                Text("Snooze All Alarms").bold()
                            }
                            .font(.title3)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .buttonStyle(.bordered)
                    }.padding(.vertical)
                }
            ).listRowBackground(Color.chart)

            Section(
                header: Text("Manage iOS Preferences"),
                footer: testResultMessage.map { Text($0) },
                content: {
                    notificationsEnabledStatus

                    HStack {
                        Text("Statut iOS")
                        Spacer()
                        Text(authorizationStatusText)
                            .foregroundStyle(.secondary)
                    }

                    Toggle(isOn: $glucoseAlertsStore.configuration.forceTrioAlertsWhenCGMProvidesOwn) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Forcer les alertes glycémie Trio")
                            Text("Active les notifications Trio même si Dexcom G7 / xDrip est utilisé")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        requestOrTestNotification()
                    } label: {
                        HStack {
                            Image(systemName: "bell.badge.fill").foregroundStyle(.tint)
                            Text("Autoriser & Tester une notification (2 s)")
                        }
                    }

                    manageNotifications
                }
            ).listRowBackground(Color.chart)

            Section(
                header: Text("Notification Center"),
                content: {
                    Text("Glucose Alarms")
                        .navigationLink(to: .glucoseAlerts, from: self)

                    Text("Device Alarms")
                        .navigationLink(to: .deviceAlarms, from: self)

                    Text("Day & Night Windows")
                        .navigationLink(to: .alarmWindows, from: self)
                }
            ).listRowBackground(Color.chart)

            Section(
                header: Text("Other Notifications"),
                content: {
                    if #available(iOS 16.2, *) {
                        Text("Live Activity").navigationLink(to: .liveActivitySettings, from: self)
                    }

                    Text("Calendar Events").navigationLink(to: .calendarEventSettings, from: self)
                }
            ).listRowBackground(Color.chart)
        }
        .listSectionSpacing(sectionSpacing)
        .onAppear {
            refreshNotificationStatus()
        }
        .onReceive(
            resolver.resolve(AlertPermissionsChecker.self)!.$notificationsDisabled,
            perform: {
                if notificationsDisabled != $0 {
                    notificationsDisabled = $0
                    if notificationsDisabled {
                        showAlert = true
                    }
                }
            }
        )
        .alert(
            isPresented: self.$showAlert,
            content: { self.notificationReminder() }
        )
        .sheet(isPresented: $shouldDisplayHint) {
            SettingInputHintView(
                hintDetent: $hintDetent,
                shouldDisplayHint: $shouldDisplayHint,
                hintLabel: hintLabel ?? "",
                hintText: selectedVerboseHint ?? AnyView(EmptyView()),
                sheetTitle: String(localized: "Help", comment: "Help sheet title")
            )
        }
        .sheet(isPresented: $showSnoozeSheet) {
            SnoozeAlertsSheetView(resolver: resolver, isPresented: $showSnoozeSheet)
        }
        .scrollContentBackground(.hidden)
        .background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.automatic)
    }
}

extension NotificationsView {
    func notificationReminder() -> Alert {
        Alert(
            title: Text("\u{2757} Notifications are Required"),
            message: Text(
                "Please authorize notifications by tapping 'Open iOS Settings' > 'Notifications' and enable 'Allow Notifications' for 'Notification Center' and 'Banners' Alerts."
            ),
            dismissButton: .default(Text("Ok"))
        )
    }

    @ViewBuilder private func onOff(_ val: Bool) -> some View {
        if val {
            Text(String(localized: "On", comment: "Notification Setting Status is On"))
        } else {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.critical)
                Text(String(localized: "Off", comment: "Notification Setting Status is Off"))
            }
        }
    }

    private var manageNotifications: some View {
        Button(action: { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }) {
            HStack {
                Text(String(localized: "Open iOS Settings", comment: "Manage Permissions in Settings button text"))
                Spacer()
                Image(systemName: "chevron.right").foregroundColor(.gray).font(.footnote)
            }
        }
        .accentColor(.primary)
    }

    private var notificationsEnabledStatus: some View {
        HStack {
            Text(String(localized: "Notifications", comment: "Notifications Status text"))
            Spacer()
            onOff(!notificationsDisabled)
        }
    }

    private func refreshNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                switch settings.authorizationStatus {
                case .authorized: authorizationStatusText = "Autorisées"
                case .provisional: authorizationStatusText = "Provisoires"
                case .ephemeral: authorizationStatusText = "Éphémères"
                case .denied: authorizationStatusText = "Refusées dans Réglages iOS"
                case .notDetermined: authorizationStatusText = "Non demandées"
                @unknown default: authorizationStatusText = "Inconnu"
                }
                notificationsDisabled = settings.authorizationStatus == .denied ||
                    settings.authorizationStatus == .notDetermined ||
                    settings.alertSetting == .disabled
            }
        }
    }

    private func requestOrTestNotification() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                let handleResult: (Bool) -> Void = { granted in
                    Task { await CriticalAlertAlarmScheduler.requestAuthorization() }
                    refreshNotificationStatus()
                    if granted {
                        scheduleTestNotification()
                    } else {
                        DispatchQueue.main.async {
                            testResultMessage = "Permission refusée. Ouvre Réglages iOS > Trio > Notifications."
                        }
                    }
                }
                if let manager = resolver.resolve(UserNotificationsManager.self) {
                    manager.requestNotificationPermissions(completion: handleResult)
                } else {
                    center.requestAuthorization(options: [.badge, .sound, .alert]) { granted, _ in
                        handleResult(granted)
                    }
                }
            } else if settings.authorizationStatus == .denied || settings.alertSetting == .disabled {
                DispatchQueue.main.async {
                    testResultMessage = "Les notifications sont bloquées dans Réglages iOS > Trio > Notifications."
                    showAlert = true
                }
            } else {
                scheduleTestNotification()
            }
        }
    }

    private func scheduleTestNotification() {
        let content = UNMutableNotificationContent()
        content.title = "Test Trio Notifications"
        content.body = "Les notifications et sons Trio fonctionnent correctement."
        content.sound = .default
        content.interruptionLevel = .active

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false)
        let request = UNNotificationRequest(
            identifier: "Trio.testNotification.\(UUID().uuidString)",
            content: content,
            trigger: trigger
        )
        UNUserNotificationCenter.current().add(request) { error in
            DispatchQueue.main.async {
                if let error {
                    testResultMessage = "Erreur iOS : \(error.localizedDescription)"
                } else {
                    testResultMessage = "Notification test programmée dans 2 secondes !"
                }
                refreshNotificationStatus()
            }
        }
    }
}
