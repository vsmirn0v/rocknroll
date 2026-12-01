import UIKit
import CloudKit
import ConferenceCore

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    static let instantMeetingShortcutType = "dev.vsmirn0v.conferenceguest.instantRoom"
    private var launchHitchWatchdog: MainThreadHitchWatchdog?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let launchStartedAt = ProcessInfo.processInfo.systemUptime
        AppDiagnostics.start()
        if NSClassFromString("XCTestCase") == nil {
            let watchdog = MainThreadHitchWatchdog(launchStartedAt: launchStartedAt)
            watchdog.start()
            launchHitchWatchdog = watchdog
        }
        #if DEBUG
        ColdJoinDeviceFixture.bootstrap()
        #endif
        NativeH264ColorEncoder.prepare()
        CalendarReminderBroker.shared.install()
        application.shortcutItems = [
            UIApplicationShortcutItem(
                type: Self.instantMeetingShortcutType,
                localizedTitle: L("Instant meeting"),
                localizedSubtitle: L("Create, copy link & join"),
                icon: UIApplicationShortcutIcon(systemImageName: "video.badge.plus")
            )
        ]
        AppDiagnostics.log("startup-timing", [
            "phase": "did-finish-launching",
            "ms": Int(((ProcessInfo.processInfo.systemUptime - launchStartedAt) * 1000).rounded())
        ])
        return true
    }
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        let subscription = CKNotification(fromRemoteNotificationDictionary: userInfo)?.subscriptionID
        guard subscription == "SavedJamsChanges" ||
                subscription == "ActiveJamsChanges" ||
                subscription == "MeetingLibraryChanges" ||
                subscription == "MeetingTranscriptsChanges" ||
                subscription == "MeetingScheduleChanges" else {
            completionHandler(.noData); return
        }
        Task { @MainActor in
            if subscription == "ActiveJamsChanges" {
                await MeetingContinuationCoordinator.active?.refresh()
                completionHandler(.newData); return
            }
            if subscription == "MeetingLibraryChanges" ||
                subscription == "MeetingTranscriptsChanges" ||
                subscription == "MeetingScheduleChanges" {
                let zones: Set<IOSWorkspaceCoordinator.SyncZoneKind> = switch subscription {
                case "MeetingLibraryChanges": [.library]
                case "MeetingTranscriptsChanges": [.transcripts]
                default: [.schedule]
                }
                if let workspace = IOSWorkspaceCoordinator.active {
                    if let savedAt = workspace.lastCloudSaveCompletedAt, Date().timeIntervalSince(savedAt) < 5 {
                        completionHandler(.noData); return
                    }
                    workspace.scheduleSync(zones: zones, delayMilliseconds: 250)
                }
                completionHandler(.newData); return
            }
            guard let sync = RoomSyncCoordinator.active, sync.enabled else { completionHandler(.noData); return }
            await sync.synchronizeForNotification()
            completionHandler(.newData)
        }
    }
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

private final class MainThreadHitchWatchdog: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.vsmirn0v.ios.hitch-watchdog", qos: .utility)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var inFlightStartedAt: TimeInterval?
    private var reportedCurrentHitch = false
    private let launchStartedAt: TimeInterval
    private let deadline: TimeInterval

    init(launchStartedAt: TimeInterval, duration: TimeInterval = 30) {
        self.launchStartedAt = launchStartedAt
        self.deadline = launchStartedAt + duration
    }

    func start() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(25))
        source.setEventHandler { [weak self] in
            self?.tick()
        }
        lock.lock()
        timer = source
        lock.unlock()
        source.resume()
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if now >= deadline {
            stop()
            return
        }
        var activeDurationMs: Int?
        var shouldPing = false
        lock.lock()
        if let pending = inFlightStartedAt {
            let elapsed = now - pending
            if elapsed >= 0.25, !reportedCurrentHitch {
                reportedCurrentHitch = true
                activeDurationMs = Int((elapsed * 1000).rounded())
            }
        } else {
            inFlightStartedAt = now
            reportedCurrentHitch = false
            shouldPing = true
        }
        lock.unlock()
        if let activeDurationMs {
            AppDiagnostics.log("main-thread-hitch", [
                "blockedMs": activeDurationMs,
                "sinceLaunchMs": Int(((now - launchStartedAt) * 1000).rounded()),
                "pending": true
            ])
        }
        guard shouldPing else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let completed = ProcessInfo.processInfo.systemUptime
            var finishedBlockedMs: Int?
            self.lock.lock()
            if let started = self.inFlightStartedAt {
                let elapsed = completed - started
                if elapsed >= 0.25 {
                    finishedBlockedMs = Int((elapsed * 1000).rounded())
                }
            }
            self.inFlightStartedAt = nil
            self.reportedCurrentHitch = false
            self.lock.unlock()
            if let finishedBlockedMs {
                AppDiagnostics.log("main-thread-hitch", [
                    "blockedMs": finishedBlockedMs,
                    "sinceLaunchMs": Int(((completed - self.launchStartedAt) * 1000).rounded()),
                    "pending": false
                ])
            }
        }
    }

    func stop() {
        lock.lock()
        let active = timer
        timer = nil
        inFlightStartedAt = nil
        reportedCurrentHitch = false
        lock.unlock()
        active?.cancel()
    }
}
