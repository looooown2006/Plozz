import AppShelliOS
import AppRuntime
import CoreModels
import CoreUI
import FeatureSettings
import SwiftUI
import UIKit

private final class PlozziOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        PlozziOSWindowOrientation.supportedOrientations(for: window)
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions:
            [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        PlozziOSDownloadNotificationBridge.activate()
        PlozziOSBackgroundSessionBridge.activate()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        PlozziOSBackgroundSessionBridge.handleEvents(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}

@main
struct PlozziOSApp: App {
    @StateObject private var authStore = PlozzAuthStore()
    @State private var launchProfiles: ProfilesModel?
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(PlozziOSAppDelegate.self) private var appDelegate

    init() {
        PlozzIntegrityGuard.applyDebuggerProtection()
        _ = AppInstallation.current
        _launchProfiles = State(initialValue: SyncSetupLaunchPreparation.prepareProfiles())
        ProcessSignalPolicy.ignoreBrokenPipe()
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024,
            directory: nil
        )
        // Mirrors the tvOS entry point. `PLZSTALL=1` arms the opt-in main-actor
        // wake-up probe, which is how a device run can attribute the post-back
        // navigation lock to a real stall instead of a screenshot guess.
        MainActor.assumeIsolated {
            MainThreadStallProbe.startIfRequested()
            PlozziOSDirectRemuxBridge.register()
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if !authStore.isUnlocked {
                    PlozzAuthLockView(authStore: authStore)
                } else if !ReleaseChannelLaunch.shared.isReady {
                    ProgressView()
                } else if let launchProfiles {
                    PlozziOSRootView(profiles: launchProfiles)
                } else {
                    ICloudSetupUnavailableView {
                        launchProfiles = SyncSetupLaunchPreparation.prepareProfiles()
                    }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { @MainActor in
                        await authStore.handleBecomeActive()
                    }
                }
            }
            .diagnosticRecordingStatus()
            .plozzBrandScope()
        }
    }
}
