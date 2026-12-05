import BackgroundTasks
import SwiftUI
import UIKit
import UserNotifications

@main
struct HealthPanePhoneApp: App {
    @UIApplicationDelegateAdaptor private var delegate: PhoneAppDelegate
    @Environment(\.scenePhase) private var scenePhase

    private var model: PhoneModel { delegate.model }

    var body: some Scene {
        WindowGroup {
            PhoneScreen(model: model)
                #if DEBUG
                .task {
                    // `-pairWith <code>` pairs on launch, for testing in the simulator without taps.
                    let arguments = ProcessInfo.processInfo.arguments
                    if let index = arguments.firstIndex(of: "-pairWith"), index + 1 < arguments.count {
                        model.pair(withCode: arguments[index + 1])
                    }
                }
                #endif
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    // Opening the app is the most reliable moment to sync: the phone is unlocked.
                    case .active: model.becameActive()
                    case .background:
                        model.scheduleRefresh()
                        model.leftFront()
                    default: break
                    }
                }
        }
        // Registers the refresh task at launch. SwiftUI marks it complete (`setTaskCompleted`) when this
        // returns, and cancels it when iOS's time is up, which makes it return at once.
        .backgroundTask(.appRefresh(PhoneModel.refreshTaskID)) { [model] in
            await model.refreshInBackground()
        }
    }
}

/// It owns the model, made at launch, including when HealthKit or a silent push launches the app in the
/// background: that's when `PhoneModel` starts listening for Health changes, and a push can't arrive
/// before the model exists.
@MainActor
final class PhoneAppDelegate: NSObject, UIApplicationDelegate {
    let model = PhoneModel()

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Silent pushes need no permission prompt. iOS answers with a token at every launch.
        if !PhoneModel.isDemo { application.registerForRemoteNotifications() }
        // Set at launch, so a tap on "Sync paused" that launches the app is handled.
        UNUserNotificationCenter.current().delegate = self
        // Continued-processing task for user-initiated syncs on iOS 26+. Must be registered once per identifier
        // (iOS terminates the app on duplicate registration); `.main` lets the handler call the MainActor model directly.
        if #available(iOS 26, *) {
            model.continuedTaskRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: PhoneModel.continuedTaskID, using: .main) { [model] task in
                MainActor.assumeIsolated { model.continuedTaskStarted(task) }
            }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        model.receivedPushToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        model.pushRegistrationFailed(error)
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        await model.wokenByPush(userInfo)
    }
}

extension PhoneAppDelegate: UNUserNotificationCenterDelegate {
    /// Uses the completion-handler delegate overload rather than the `async` form so UIKit receives the callback
    /// on the main thread during launch.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let identifier = response.notification.request.identifier
        MainActor.assumeIsolated {
            if identifier == PhoneModel.pausedNotificationID { model.carryOn() }
        }
        completionHandler()
    }
}
