import AVFoundation
import Foundation
import Observation

/// Owns the AVPlayer: loading, transport, seeking (coalesced), in/out looping.
@MainActor
@Observable
final class PlayerController {
    var currentTime: Double = 0
    var duration: Double = 0
    var isPlaying = false
    var fps: Double = 30
    var loop = true
    var inPoint: Double?
    var outPoint: Double?
    var rate: Float = 1

    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored weak var renderer: PreviewRenderer?
    @ObservationIgnored private var output: AVPlayerItemVideoOutput?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var seekInFlight = false
    @ObservationIgnored private var pendingSeek: (Double, Bool)?

    var hasItem: Bool { player.currentItem != nil }

    init() {
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = false
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
    }

    func load(url: URL, fps: Double, orientation: CGImagePropertyOrientation, startAt: Double) {
        let item = AVPlayerItem(url: url)
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: PreviewRenderer.outputAttributes)
        item.add(out)
        output = out
        renderer?.showVideo(output: out, orientation: orientation)
        renderer?.invalidate()
        isPlaying = false
        player.pause()
        player.replaceCurrentItem(with: item)
        self.fps = fps > 0 ? fps : 30
        currentTime = startAt
        duration = 0
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didReachEnd() }
        }
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .readyToPlay else { return }
            DispatchQueue.main.async {
                guard let self, self.player.currentItem === item else { return }
                self.duration = item.duration.seconds
                self.seek(to: startAt, exact: true)
            }
        }
    }

    func unload() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        output = nil
        isPlaying = false
        duration = 0; currentTime = 0
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard hasItem else { return }
        let start = inPoint ?? 0
        let end = outPoint ?? duration
        if currentTime >= end - 0.05 || currentTime < start - 0.05 { seek(to: start, exact: true) }
        player.rate = rate
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func setRate(_ r: Double) {
        rate = Float(r)
        if isPlaying { player.rate = rate }
    }

    /// Coalesced seeking: only one seek in flight, the latest request wins.
    func seek(to t: Double, exact: Bool = true) {
        let target = min(max(t, 0), duration > 0 ? duration : t)
        currentTime = target
        if seekInFlight { pendingSeek = (target, exact); return }
        seekInFlight = true
        let tol: CMTime = exact ? .zero : CMTime(seconds: 0.25, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 6000), toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.seekInFlight = false
                self.renderer?.invalidate()
                if let (t, e) = self.pendingSeek {
                    self.pendingSeek = nil
                    self.seek(to: t, exact: e)
                }
            }
        }
    }

    func step(_ frames: Int) {
        pause()
        player.currentItem?.step(byCount: frames)
        currentTime = player.currentTime().seconds
        renderer?.invalidate()
    }

    private func tick(_ t: Double) {
        guard t.isFinite, !seekInFlight else { return }
        currentTime = t
        if isPlaying, let out = outPoint, t >= out {
            if loop { seek(to: inPoint ?? 0) } else { pause() }
        }
        if !isPlaying, player.rate != 0 { isPlaying = true }
    }

    private func didReachEnd() {
        if loop, isPlaying {
            seek(to: inPoint ?? 0)
            player.rate = rate
        } else {
            isPlaying = false
        }
    }
}
