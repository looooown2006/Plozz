import Foundation

/// Reference-counted orientation unlock flag shared by `FeaturePersonalMedia`
/// (`DirectMediaPlayerSheet`) and `AppShelliOS` (`PlozziOSWindowOrientation`).
///
/// When non-zero, the key window temporarily allows portrait and landscape
/// rotations so direct cloud/local video playback auto-rotates on iPhone without
/// coupling `FeaturePersonalMedia` directly to `AppShelliOS`.
@MainActor
public enum PlozzPlaybackOrientationLock {
    private static var activeCount = 0

    public static var isUnlocked: Bool {
        activeCount > 0
    }

    public static func acquire() {
        activeCount += 1
    }

    public static func release() {
        activeCount = max(0, activeCount - 1)
    }
}
