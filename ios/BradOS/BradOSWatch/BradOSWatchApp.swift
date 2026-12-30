import SwiftUI
import HealthKit
import WatchKit
import UserNotifications

@main
struct BradOSWatchApp: App {
    @WKApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            WatchRootView()
                .environmentObject(appDelegate.workoutManager)
        }
        .backgroundTask(.watchConnectivity) {
            await WatchMorningCheckIn.shared.waitForDelivery()
        }
    }
}

class AppDelegate: NSObject, WKApplicationDelegate {
    let workoutManager = WorkoutManager(
        presentationController: WatchPresentationController(),
        configureSystemIntegrations: !WatchMorningCheckIn.isPreviewingSurvey
    )

    /// Called when the app launches
    func applicationDidFinishLaunching() {
        UNUserNotificationCenter.current().delegate = WatchMorningCheckIn.shared
        #if DEBUG
        print("[AppDelegate] Brad OS Watch app launched")
        #endif
    }

    #if !targetEnvironment(simulator)
    /// Called when a workout configuration is sent from iOS (for mirrored sessions)
    /// Note: This is used for HKWorkoutSession mirroring, which we're not using
    /// in favor of WatchConnectivity for more control
    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        Task {
            do {
                try await workoutManager.startWorkout(with: workoutConfiguration)
                #if DEBUG
                print("[AppDelegate] Started mirrored workout: \(workoutConfiguration.activityType.rawValue)")
                #endif
            } catch {
                #if DEBUG
                print("[AppDelegate] Failed to start mirrored workout: \(error)")
                #endif
            }
        }
    }
    #endif
}
