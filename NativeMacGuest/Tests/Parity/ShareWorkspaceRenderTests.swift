import AppKit
import CoreMedia
import LiveKitWebRTC
import SwiftUI
import XCTest
@testable import MeetingEngine
@testable import RockNativeDesktop

@MainActor final class ShareWorkspaceRenderTests: XCTestCase {
    func testPrivateWorkspaceAtCompactAndWideDesktopSizes() async throws {
        let suite = "ShareRender.\(UUID())", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = NativeDesktopPresenterSession(factory: { nil }, liveCamera: { nil },
            publish: { _, _ in XCTFail("Rendering private controls must not publish") }, unpublish: {}, preferences: preferences)
        session.supportsVP9 = true
        for size in [NSSize(width: 860, height: 600), NSSize(width: 1100, height: 760)] {
            let host = NSHostingView(rootView: NativeDesktopPresenterEditor(session: session))
            host.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; defer { window.close() }
            window.title = "Private Share workspace validation"; window.contentView = host; window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(100))
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = NSImage(size: size); image.addRepresentation(bitmap)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Private unified Share workspace \(Int(size.width))x\(Int(size.height))"
            attachment.lifetime = .keepAlways; add(attachment)
            if ProcessInfo.processInfo.environment["NATIVE_SHARE_RENDER_HOLD"] == "1" { try await Task.sleep(for: .seconds(25)) }
        }
        XCTAssertFalse(session.includeCamera); XCTAssertFalse(session.isSharing)
        XCTAssertNil(session.contentDraft)
        _ = await session.close()
    }

    func testStopSharingTimeoutClearsLocalStateAndAllowsSubsequentClose() async throws {
        LKRTCInitializeSSL()
        let factory = LKRTCPeerConnectionFactory(encoderFactory: LKRTCDefaultVideoEncoderFactory(), decoderFactory: LKRTCDefaultVideoDecoderFactory())
        let suite = "ShareTimeout.\(UUID())", preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }

        let capture = StubPresenterCapture()
        var unpublishAttempts = 0
        let session = NativeDesktopPresenterSession(
            factory: { factory },
            liveCamera: { nil },
            publish: { _, _ in },
            unpublish: {
                unpublishAttempts += 1
                if unpublishAttempts == 1 { throw GuestNativeCallError.timedOut("remove-screen-video") }
            },
            preferences: preferences,
            makeCapture: { _, _ in capture }
        )

        await session.open()
        try await session.startSharing()
        XCTAssertTrue(session.isSharing)

        do {
            try await session.stopSharing()
            XCTFail("Expected stopSharing to rethrow unpublish timeout")
        } catch let error as GuestNativeCallError {
            XCTAssertEqual(error, .timedOut("remove-screen-video"))
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }

        XCTAssertFalse(session.isSharing)
        XCTAssertFalse(session.isPublishing)
        XCTAssertNotNil(session.error)

        // Subsequent stopSharing must not stay latched to the prior failed Task.
        try await session.stopSharing()
        XCTAssertEqual(unpublishAttempts, 2)

        let closed = await session.close()
        XCTAssertFalse(closed)
        XCTAssertEqual(capture.stops, 1)
    }
}

private final class StubPresenterCapture: NativeDesktopPresenterCapture, @unchecked Sendable {
    var onEnd: (@Sendable (Error?) -> Void)?
    var onDimensions: (@Sendable (CGSize) -> Void)?
    var stops = 0

    func start() async throws -> GuestCameraInfo {
        .init(deviceName: "fixture", width: 1600, height: 1000, fps: 30,
              requestedWidth: 1600, requestedHeight: 1000, requestedFPS: 30, sessionPreset: "fixture",
              minimumFrameDuration: CMTime(value: 1, timescale: 30), maximumFrameDuration: CMTime(value: 1, timescale: 30),
              pixelFormat: kCVPixelFormatType_32BGRA, mirrored: false, rotationDegrees: 0)
    }
    func cancel() {}
    func stop() async throws { stops += 1 }
    func snapshot() -> GuestCameraSnapshot {
        .init(frames: 1, advancingPTS: 1, dropped: 0, width: 1600, height: 1000,
              pixelFormat: kCVPixelFormatType_32BGRA, systemBackgroundSelected: nil,
              systemBackgroundActive: nil, observedReaction: false)
    }
    func performReaction() async -> Bool { false }
    func setScene(_ scene: PresenterScene?) {}
    func setCamera(_ pixels: CVPixelBuffer?) {}
}
