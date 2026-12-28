#if os(iOS) && canImport(UIKit)
import CoreModels
import EnginePlozzigen
import FeaturePersonalMedia
import FeaturePlayback
import UIKit

@MainActor
public enum PlozziOSDirectRemuxBridge {
    private static var registered = false

    public static func register() {
        guard !registered else { return }
        registered = true
        DirectRemuxPlayerBridge.makeSession = {
            guard let engine = try? PlozzigenVideoEngine() else { return nil }
            return PlozzigenDirectRemuxSession(engine: engine)
        }
    }
}

@MainActor
private final class PlozzigenDirectRemuxSession: DirectRemuxPlaybackSession {
    private let engine: PlozzigenVideoEngine
    private var hasStartedLoad = false
    private var didReportFailure = false

    var currentTime: TimeInterval { engine.currentTime }
    var duration: TimeInterval { engine.duration }
    var isPaused: Bool { engine.isPaused }
    var isBuffering: Bool {
        switch engine.status {
        case .idle:
            return hasStartedLoad
        case .loading:
            return true
        case .ready:
            return !engine.hasPresentedVideoFrame
        case .failed:
            return false
        }
    }

    var onProgress: (@MainActor () -> Void)?
    var onEnded: (@MainActor () -> Void)?
    var onFailure: (@MainActor (String) -> Void)?
    var onReady: (@MainActor () -> Void)?

    init(engine: PlozzigenVideoEngine) {
        self.engine = engine
        self.engine.onProgress = { [weak self] in
            guard let self else { return }
            if self.engine.status == .ready && self.engine.hasPresentedVideoFrame {
                self.onReady?()
            }
            self.onProgress?()
        }
        self.engine.onEnded = { [weak self] in
            self?.onEnded?()
        }
        self.engine.onFailure = { [weak self] error in
            guard let self, !self.didReportFailure else { return }
            self.didReportFailure = true
            let message = String(localized: error.userMessage)
            self.onFailure?(message.isEmpty ? "视频加载失败" : message)
        }
    }

    func makeVideoOutputView() -> UIView {
        engine.makeVideoOutputView()
    }

    func load(url: URL, title: String, id: String, startPosition: TimeInterval) async {
        hasStartedLoad = true
        didReportFailure = false
        let item = MediaItem(id: id, title: title, kind: .video)
        let request = PlaybackRequest(
            item: item,
            streamURL: url,
            startPosition: startPosition,
            sourceProvider: .mediaShare
        )
        await engine.load(request: request, startPosition: startPosition)
        switch engine.status {
        case .ready:
            engine.play()
            if engine.hasPresentedVideoFrame {
                onReady?()
            }
        case .failed(let error):
            guard !didReportFailure else { return }
            didReportFailure = true
            let message = String(localized: error.userMessage)
            onFailure?(message.isEmpty ? "视频加载失败" : message)
        default:
            break
        }
    }

    func play() {
        engine.play()
    }

    func pause() {
        engine.pause()
    }

    func seek(to seconds: TimeInterval) async {
        await engine.seek(to: seconds)
    }

    func setSpeed(_ speed: Double) {
        engine.setPlaybackSpeed(speed)
    }

    func setVolume(_ volume: Float) {
        engine.nowPlayingPlayer?.volume = max(0, min(1, volume))
    }

    func stop() {
        hasStartedLoad = false
        didReportFailure = false
        onReady = nil
        onProgress = nil
        onEnded = nil
        onFailure = nil
        engine.onProgress = nil
        engine.onEnded = nil
        engine.onFailure = nil
        engine.stop()
    }
}
#endif
