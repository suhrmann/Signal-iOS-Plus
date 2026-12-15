//
// Fork addition (not part of upstream Signal-iOS), based on SignalNSE/NSEEnvironment.swift.
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import SignalServiceKit

/// Process-wide setup for the SignalSiri extension: app context, logging and
/// database, done once per process like in the notification service extension.
final class SiriExtensionEnvironment {
    let appContext: SiriExtensionContext
    let appReadiness: AppReadinessSetter

    init() {
        self.appContext = SiriExtensionContext()
        SetCurrentAppContext(self.appContext, isRunningTests: false)
        appReadiness = AppReadinessImpl()
    }

    @MainActor private var didSetUpLogging = false
    @MainActor private var finalContinuation: AppSetup.FinalContinuation?
    @MainActor private var isSettingUpDatabase = false
    @MainActor private var setupWaiters: [CheckedContinuation<Void, Never>] = []
    @MainActor private var lastRefresh: Date?

    /// One Siri command calls `prepare()` several times (resolve, then handle).
    /// Reloading caches each time costs seconds, so refresh at most this often.
    private static let refreshInterval: TimeInterval = 15

    /// Brings up logging and the database (first call only), then refreshes
    /// caches and local identifiers so changes made by the main app are seen.
    /// Returns `false` if the database can't be opened (e.g. the iPhone has not
    /// been unlocked since restart) or the account isn't registered.
    @MainActor
    func prepare() async -> Bool {
        setUpLoggingIfNeeded()

        if finalContinuation == nil {
            if isSettingUpDatabase {
                await withCheckedContinuation { setupWaiters.append($0) }
            } else {
                isSettingUpDatabase = true
                do {
                    finalContinuation = try await setUpDatabase()
                } catch {
                    SiriEventLog.log("database setup failed: \(error)")
                }
                isSettingUpDatabase = false
                let waiters = setupWaiters
                setupWaiters = []
                waiters.forEach { $0.resume() }
            }
        }
        guard let finalContinuation else {
            return false
        }
        if appReadiness.isAppReady, let lastRefresh, -lastRefresh.timeIntervalSinceNow < Self.refreshInterval {
            return true
        }
        lastRefresh = Date()

        // Re-warm the caches to pick up changes made by the main app.
        finalContinuation.runLaunchTasksIfNeededAndReloadCaches()
        switch finalContinuation.setUpLocalIdentifiers(
            willResumeInProgressRegistration: false,
            canInitiateRegistration: false,
        ) {
        case .corruptRegistrationState:
            SiriEventLog.log("registration state not usable")
            return false
        case nil:
            setAppIsReady()
            return true
        }
    }

    @MainActor
    private func setUpLoggingIfNeeded() {
        guard !didSetUpLogging else { return }
        didSetUpLogging = true
        let debugLogger = DebugLogger.shared
        debugLogger.enableFileLogging(appContext: appContext, canLaunchInBackground: true)
        debugLogger.enableTTYLoggingIfNeeded()
        DebugLogger.registerLibsignal()
        DebugLogger.registerRingRTC(appContext: appContext)
    }

    @MainActor
    private func setUpDatabase() async throws -> AppSetup.FinalContinuation {
        let keychainStorage = KeychainStorageImpl(isUsingProductionService: TSConstants.isUsingProductionService)
        let databaseStorage = try SDSDatabaseStorage(
            appReadiness: appReadiness,
            databaseFileUrl: SDSDatabaseStorage.grdbDatabaseFileUrl,
            keychainStorage: keychainStorage,
        )
        databaseStorage.grdbStorage.setUpDatabasePathKVO()

        return await AppSetup()
            .start(
                appContext: appContext,
                databaseStorage: databaseStorage,
            )
            .migrateDatabaseSchema()
            .initGlobals(
                appContext: appContext,
                appReadiness: appReadiness,
                deviceBatteryLevelManager: nil,
                deviceSleepManager: nil,
                paymentsEvents: PaymentsEventsAppExtension(),
                mobileCoinHelper: MobileCoinHelperMinimal(),
                // Calls are not handled here; the main app handles them when it runs.
                callMessageHandler: NoopCallMessageHandler(),
                currentCallProvider: CurrentCallNoOpProvider(),
                notificationPresenter: NotificationPresenterImpl(),
            )
            .migrateDatabaseData()
    }

    @MainActor
    private func setAppIsReady() {
        if appReadiness.isAppReady {
            return
        }
        // Note that this does much more than set a flag; it will also run all deferred blocks.
        appReadiness.setAppIsReady()
        AppVersionImpl.shared.updateFirstVersionIfNeeded()
    }
}
