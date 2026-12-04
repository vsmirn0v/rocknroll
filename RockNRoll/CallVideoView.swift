import Combine
import CoreMedia
import LiveKit
import UIKit
import VideoToolbox

enum StagePosterImage {
    /// Converts a sample buffer to an oriented, memory-capped UIImage on CPU/VideoToolbox
    /// so background/resign transitions never rely on Metal or CIContext.
    static func make(from sample: CMSampleBuffer, rotation: Int, mirrored: Bool, maxLongEdge: CGFloat = 1280) -> (image: UIImage, displaySize: CGSize)? {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return nil }
        var rawCG: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &rawCG) == noErr, let sourceCG = rawCG else {
            return nil
        }
        let rawW = sourceCG.width
        let rawH = sourceCG.height
        guard rawW > 0, rawH > 0 else { return nil }
        let sideways = rotation == 90 || rotation == 270
        let displaySize = sideways ? CGSize(width: rawH, height: rawW) : CGSize(width: rawW, height: rawH)
        let longest = max(rawW, rawH)
        let finalCG: CGImage
        if CGFloat(longest) > maxLongEdge {
            let scale = maxLongEdge / CGFloat(longest)
            let targetW = max(1, Int((CGFloat(rawW) * scale).rounded()))
            let targetH = max(1, Int((CGFloat(rawH) * scale).rounded()))
            if let ctx = CGContext(
                data: nil,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: targetW * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(sourceCG, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
                finalCG = ctx.makeImage() ?? sourceCG
            } else {
                finalCG = sourceCG
            }
        } else {
            finalCG = sourceCG
        }
        let orientation: UIImage.Orientation
        switch rotation {
        case 90: orientation = mirrored ? .leftMirrored : .right
        case 180: orientation = mirrored ? .downMirrored : .down
        case 270: orientation = mirrored ? .rightMirrored : .left
        default: orientation = mirrored ? .upMirrored : .up
        }
        return (UIImage(cgImage: finalCG, scale: 1, orientation: orientation), displaySize)
    }
}

/// Shared bounded surface for decoded native and room tracks. Pixels enqueue
/// off-main on iOS 17+, while geometry, mirroring and layout stay on the UI.
@MainActor
final class CallVideoView: UIView, TrackDelegate {
    enum Layout { case fit, fill }
    private let video = GuestSampleBufferView()
    private let posterImageView = UIImageView()
    private var posterDisplaySize = CGSize.zero
    var hasActivePoster: Bool { !posterImageView.isHidden && posterImageView.image != nil }
    var hasLiveVideoSize: Bool {
        if !roomFallback.isHidden, let size = roomFallback.track?.dimensions {
            return size.width > 0 && size.height > 0
        }
        return video.displaySize.width > 0 && video.displaySize.height > 0
    }
    var displaySize: CGSize {
        if !roomFallback.isHidden, let size = roomFallback.track?.dimensions {
            return CGSize(width: Int(size.width), height: Int(size.height))
        }
        let live = video.displaySize
        if live.width > 0 && live.height > 0 { return live }
        return posterDisplaySize
    }
    var onDisplaySizeChanged: (() -> Void)?
    var onFirstFramePresented: (() -> Void)?
    func snapshotFrame() -> (CMSampleBuffer, Int)? { video.snapshotFrame() }
    func capturePosterImage() -> (image: UIImage, displaySize: CGSize)? {
        guard let (sample, rotation) = snapshotFrame() else { return nil }
        return StagePosterImage.make(from: sample, rotation: rotation, mirrored: isMirrored)
    }
    func setPoster(_ image: UIImage?, displaySize: CGSize) {
        posterImageView.image = image
        posterImageView.isHidden = (image == nil)
        posterDisplaySize = (image == nil) ? .zero : displaySize
        onDisplaySizeChanged?()
    }
    private let roomFallback = VideoView()
    private var sink: RoomFloatingVideoSink?
    private var delivery: SampleBufferFrameDelivery?
    private var cameraPreview: CameraCapturePreviewView?
    private var bindingRevision: UInt64 = 0
    private var energy: AnyCancellable?
    private var observers: [NSObjectProtocol] = []
    private var foreground = UIApplication.shared.applicationState != .background
    private var lastRenderingEnabled = false
    private var renderingEnabled: Bool { isEnabled && foreground }
    var isMirrored = false { didSet { video.mirrored = isMirrored; roomFallback.mirrorMode = isMirrored ? .mirror : .off; cameraPreview?.mirrored = isMirrored } }
    #if DEBUG
    var deliveryForTesting: SampleBufferFrameDelivery? { delivery }
    #endif
    var track: CallVideoSource? { didSet { if oldValue?.identity != track?.identity { bind(oldValue) } } }
    var isEnabled = true { didSet { refreshDemand() } }
    private func refreshDemand() {
        let enabled = renderingEnabled
        let resumed = enabled && !lastRenderingEnabled
        lastRenderingEnabled = enabled
        roomFallback.isEnabled = enabled
        delivery?.setEnabled(enabled)
        sink?.setWanted(enabled, fps: MediaEnergyBudget.shared.inlineFPS)
        sink?.setAdaptiveSize(enabled ? bounds.size : .zero)
        cameraPreview?.enabled = enabled
        if resumed {
            video.checkRecovery()
            if let sink {
                track?.replayLatestFrame(to: sink)
            }
        }
    }
    var layoutMode: Layout = .fit {
        didSet {
            roomFallback.layoutMode = layoutMode == .fit ? .fit : .fill
            video.contentMode = layoutMode == .fit ? .scaleAspectFit : .scaleAspectFill
            posterImageView.contentMode = video.contentMode
            cameraPreview?.contentMode = video.contentMode
        }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        video.onDisplaySizeChanged = { [weak self] in self?.onDisplaySizeChanged?() }
        roomFallback.renderMode = .sampleBuffer; roomFallback.mirrorMode = .off
        roomFallback.layoutMode = .fit; roomFallback.isHidden = true
        roomFallback.translatesAutoresizingMaskIntoConstraints = false; addSubview(roomFallback)
        NSLayoutConstraint.activate([roomFallback.leadingAnchor.constraint(equalTo: leadingAnchor), roomFallback.trailingAnchor.constraint(equalTo: trailingAnchor), roomFallback.topAnchor.constraint(equalTo: topAnchor), roomFallback.bottomAnchor.constraint(equalTo: bottomAnchor)])
        video.contentMode = .scaleAspectFit
        video.translatesAutoresizingMaskIntoConstraints = false; addSubview(video)
        NSLayoutConstraint.activate([video.leadingAnchor.constraint(equalTo: leadingAnchor), video.trailingAnchor.constraint(equalTo: trailingAnchor), video.topAnchor.constraint(equalTo: topAnchor), video.bottomAnchor.constraint(equalTo: bottomAnchor)])
        posterImageView.contentMode = .scaleAspectFit
        posterImageView.backgroundColor = .black
        posterImageView.clipsToBounds = true
        posterImageView.isUserInteractionEnabled = false
        posterImageView.isHidden = true
        posterImageView.translatesAutoresizingMaskIntoConstraints = false; addSubview(posterImageView)
        NSLayoutConstraint.activate([posterImageView.leadingAnchor.constraint(equalTo: leadingAnchor), posterImageView.trailingAnchor.constraint(equalTo: trailingAnchor), posterImageView.topAnchor.constraint(equalTo: topAnchor), posterImageView.bottomAnchor.constraint(equalTo: bottomAnchor)])
        energy = MediaEnergyBudget.shared.$pressure.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshDemand()
            }
        }
        lastRenderingEnabled = renderingEnabled
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.foreground = UIApplication.shared.applicationState != .background
                    self.refreshDemand()
                }
            })
        }
    }
    required init?(coder: NSCoder) { nil }
    private func bind(_ previous: CallVideoSource?) {
        previous?.roomTrack?.remove(delegate: self)
        track?.roomTrack?.add(delegate: self)
        bindingRevision &+= 1
        let revision = bindingRevision, retiredCamera = cameraPreview, retiredSink = sink, retiredDelivery = delivery
        cameraPreview = nil; sink = nil; delivery = nil
        retiredDelivery?.invalidate()
        if let retiredSink { retiredSink.retire(); previous?.remove(retiredSink) }
        retiredCamera?.stop(); retiredCamera?.removeFromSuperview()
        guard revision == bindingRevision else { return }
        video.clear()
        guard revision == bindingRevision else { return }
        roomFallback.track = nil
        guard revision == bindingRevision else { return }
        roomFallback.isHidden = true
        video.isHidden = track == nil
        if track == nil { setPoster(nil, displaySize: .zero) }
        guard let track else { return }
        if let source = track.cameraPreview {
            video.isHidden = true
            let preview = source.makeView()
            guard revision == bindingRevision else { preview.stop(); return }
            preview.mirrored = isMirrored; preview.enabled = renderingEnabled
            preview.contentMode = video.contentMode
            cameraPreview = preview
            preview.translatesAutoresizingMaskIntoConstraints = false; addSubview(preview)
            guard revision == bindingRevision else { return }
            NSLayoutConstraint.activate([preview.leadingAnchor.constraint(equalTo: leadingAnchor), preview.trailingAnchor.constraint(equalTo: trailingAnchor), preview.topAnchor.constraint(equalTo: topAnchor), preview.bottomAnchor.constraint(equalTo: bottomAnchor)])
            return
        }
        if let local = track.roomTrack as? LocalVideoTrack, local.source == .camera {
            // The public room-frame wrapper hides AVCapture crop offsets.
            // Normally local cameras use the borrowed preview above.
            video.isHidden = true; roomFallback.isHidden = false; roomFallback.track = local
            onDisplaySizeChanged?()
            return
        }
        let delivery = video.makeFrameDelivery { [weak self] _, _ in
            self?.handleLiveFramePresented()
        }
        delivery.setActive(true); delivery.setEnabled(renderingEnabled); self.delivery = delivery
        let sink = RoomFloatingVideoSink(primeWhenUnwanted: false, backgroundDeliver: { delivery.deliver($0, rotation: $1) })
        if let roomTrack = track.roomTrack {
            let identity = track.identity
            sink.onRoomGeometryMismatch = { [weak self] in
                guard let self, self.track?.identity == identity else { return }
                self.delivery?.invalidate(); self.delivery = nil
                if let sink = self.sink { sink.retire(); track.remove(sink) }
                self.sink = nil; self.video.clear(); self.video.isHidden = true
                self.roomFallback.isHidden = false; self.roomFallback.track = roomTrack
                self.onDisplaySizeChanged?()
            }
        }
        self.sink = sink; sink.setWanted(renderingEnabled, fps: MediaEnergyBudget.shared.inlineFPS)
        sink.setAdaptiveSize(renderingEnabled ? bounds.size : .zero)
        lastRenderingEnabled = renderingEnabled
        track.add(sink)
    }
    private func handleLiveFramePresented() {
        let hadPoster = hasActivePoster
        if hadPoster {
            posterImageView.image = nil
            posterImageView.isHidden = true
            posterDisplaySize = .zero
            onDisplaySizeChanged?()
        }
        onFirstFramePresented?()
    }
    override func layoutSubviews() { super.layoutSubviews(); sink?.setAdaptiveSize(renderingEnabled ? bounds.size : .zero) }
    nonisolated func track(_ track: VideoTrack, didUpdateDimensions dimensions: Dimensions?) {
        Task { @MainActor [weak self] in
            guard let self, self.track?.roomTrack === track else { return }
            self.onDisplaySizeChanged?()
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver); delivery?.invalidate(); if let sink { sink.retire(); track?.remove(sink) } }
}
