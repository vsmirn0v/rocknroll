import AppKit
import CoreGraphics
import CoreImage
import Foundation
import SwiftUI

struct DesktopStagePosterKey: Hashable, Sendable {
    let participantID: String
    let source: NativeDesktopVideoSource
}

struct DesktopStagePosterEntry {
    let image: CGImage
    let crop: CGRect?
    let capturedAt: Date
    let generation: UInt64
}

/// Memory-only, bounded cache of the last decoded video frame per active stream.
/// Materializes standalone CGImages off-main so WebRTC CVPixelBuffers return to
/// the decoder pool immediately instead of being pinned across occlusion/background.
@MainActor
final class DesktopStagePosterCache: ObservableObject {
    @Published private(set) var entries: [DesktopStagePosterKey: DesktopStagePosterEntry] = [:]
    private var epochs: [DesktopStagePosterKey: UInt64] = [:]
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let maxEntries: Int
    private let maxLongEdge: CGFloat

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    init(maxEntries: Int = 2, maxLongEdge: CGFloat = 1920, observeMemoryPressure: Bool = true) {
        self.maxEntries = max(1, maxEntries)
        self.maxLongEdge = max(64, maxLongEdge)
        if observeMemoryPressure {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak self] in
                self?.evictAll()
            }
            source.resume()
            memoryPressureSource = source
        }
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    func entry(for participantID: String, source: NativeDesktopVideoSource) -> DesktopStagePosterEntry? {
        entries[DesktopStagePosterKey(participantID: participantID, source: source)]
    }

    func store(key: DesktopStagePosterKey, ciImage: CIImage, crop: CGRect?) {
        let epoch = bumpEpoch(for: key)
        let edge = maxLongEdge
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let cgImage = Self.materialize(ciImage, maxLongEdge: edge) else { return }
            await MainActor.run {
                guard let self, self.epochs[key] == epoch else { return }
                self.insert(key: key, image: cgImage, crop: crop, epoch: epoch)
            }
        }
    }

    func store(key: DesktopStagePosterKey, cgImage: CGImage, crop: CGRect?, capturedAt: Date = Date()) {
        let epoch = bumpEpoch(for: key)
        insert(key: key, image: cgImage, crop: crop, epoch: epoch, capturedAt: capturedAt)
    }

    func evict(key: DesktopStagePosterKey) {
        _ = bumpEpoch(for: key)
        entries.removeValue(forKey: key)
    }

    func evictInactive(activeKeys: Set<DesktopStagePosterKey>) {
        let stale = Set(entries.keys).union(epochs.keys).subtracting(activeKeys)
        for key in stale {
            _ = bumpEpoch(for: key)
            entries.removeValue(forKey: key)
        }
    }

    func evictAll() {
        for key in Set(entries.keys).union(epochs.keys) {
            _ = bumpEpoch(for: key)
        }
        entries.removeAll()
    }

    private func bumpEpoch(for key: DesktopStagePosterKey) -> UInt64 {
        let next = (epochs[key] ?? 0) &+ 1
        epochs[key] = next
        return next
    }

    private func insert(
        key: DesktopStagePosterKey,
        image: CGImage,
        crop: CGRect?,
        epoch: UInt64,
        capturedAt: Date = Date()
    ) {
        entries[key] = DesktopStagePosterEntry(image: image, crop: crop, capturedAt: capturedAt, generation: epoch)
        trimIfNeeded(preserving: key)
    }

    private func trimIfNeeded(preserving newest: DesktopStagePosterKey) {
        while entries.count > maxEntries {
            // Prefer keeping screen shares and the newest entry over older camera posters.
            let candidate = entries
                .filter { $0.key != newest }
                .min { lhs, rhs in
                    if lhs.key.source != rhs.key.source {
                        return lhs.key.source != .screen
                    }
                    return lhs.value.capturedAt < rhs.value.capturedAt
                }?.key
            guard let victim = candidate else { break }
            _ = bumpEpoch(for: victim)
            entries.removeValue(forKey: victim)
        }
    }

    nonisolated static func materialize(_ image: CIImage, maxLongEdge: CGFloat = 1920) -> CGImage? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0,
              extent.width <= 16_384, extent.height <= 16_384,
              extent.width * extent.height <= 40_000_000 else { return nil }
        var normalized = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let longest = max(normalized.extent.width, normalized.extent.height)
        if longest > maxLongEdge {
            let scale = maxLongEdge / longest
            normalized = normalized.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        return ciContext.createCGImage(
            normalized,
            from: normalized.extent,
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB),
            deferred: false
        )
    }
}

struct NativeDesktopStagePosterView: View {
    let entry: DesktopStagePosterEntry
    @ObservedObject var viewport: NativeDesktopVideoViewport
    var crop: CGRect? = nil
    var staleHintThreshold: TimeInterval = 15
    @State private var showUpdatingPill = false

    var body: some View {
        GeometryReader { geometry in
            let displayImage = Self.croppedImage(entry.image, crop: crop ?? entry.crop)
            let imgW = CGFloat(displayImage.width)
            let imgH = CGFloat(displayImage.height)
            let bounds = geometry.size
            let fitScale = (imgW > 0 && imgH > 0 && bounds.width > 0 && bounds.height > 0)
                ? min(bounds.width / imgW, bounds.height / imgH)
                : 1
            let zoom = viewport.zoom.isFinite ? min(8, max(1, viewport.zoom)) : 1
            let panX = viewport.pan.width.isFinite ? min(1, max(-1, viewport.pan.width)) : 0
            let panY = viewport.pan.height.isFinite ? min(1, max(-1, viewport.pan.height)) : 0
            let drawW = max(1, imgW * fitScale * zoom)
            let drawH = max(1, imgH * fitScale * zoom)
            let offsetX = panX * max(0, drawW - bounds.width) / 2
            let offsetY = panY * max(0, drawH - bounds.height) / 2
            ZStack {
                Color.black
                Image(decorative: displayImage, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: drawW, height: drawH)
                    .offset(x: offsetX, y: offsetY)
            }
            .frame(width: bounds.width, height: bounds.height)
            .clipped()
            .overlay(alignment: .top) {
                if showUpdatingPill {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(L("Waiting for stream…"))
                            .font(.caption)
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.68), in: Capsule())
                    .padding(.top, 12)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
        }
        .task(id: entry.generation) {
            showUpdatingPill = false
            let age = Date().timeIntervalSince(entry.capturedAt)
            if age < staleHintThreshold {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
            withAnimation(.easeIn(duration: 0.15)) {
                showUpdatingPill = true
            }
        }
    }

    static func croppedImage(_ cgImage: CGImage, crop: CGRect?) -> CGImage {
        guard let crop,
              crop.origin.x.isFinite, crop.origin.y.isFinite,
              crop.width.isFinite, crop.height.isFinite,
              crop.width > 0, crop.height > 0 else { return cgImage }
        let w = CGFloat(cgImage.width), h = CGFloat(cgImage.height)
        let region = CGRect(
            x: crop.minX * w,
            y: crop.minY * h,
            width: crop.width * w,
            height: crop.height * h
        ).intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
        guard !region.isEmpty, let sub = cgImage.cropping(to: region) else { return cgImage }
        return sub
    }
}
