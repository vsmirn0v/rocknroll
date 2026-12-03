import LiveKitWebRTC
import UIKit
import XCTest
@testable import RockNRoll

@MainActor
final class CallControlPlacementTests: XCTestCase {
    func testGalleryShareReturnDoesNotCoverTilesAndViewMoreKeepTheirPosition() throws {
        let call = RockCallViewController(title: "Meeting", catchUp: CatchUpStore(), chat: ChatStore())
        call.loadViewIfNeeded()
        let factory = LKRTCPeerConnectionFactory()
        let track = factory.videoTrack(with: factory.videoSource(), trackId: "shared-screen")
        var participants = (0..<12).map { index in
            CallParticipant(id: "person-\(index)", name: "Participant \(index)", isLocal: index == 0,
                microphoneOn: false, cameraOn: false, screenShareOn: false, isSpeaking: false, videoTracks: [])
        }
        participants[1].screenShareOn = true
        participants[1].videoTracks = [.init(id: "shared-screen", source: .screenShareVideo, track: .native(track))]
        call.render(snapshot: .init(participants: participants))
        let access = try XCTUnwrap(descendants(call.view).compactMap { $0 as? MeetingAccessControls }.first)
        let layout = try XCTUnwrap(descendants(call.view).compactMap { $0 as? MeetingLayoutControls }.first)
        let header = try XCTUnwrap(descendants(call.view).compactMap { $0 as? CompactCallHeader }.first)
        let row = try XCTUnwrap(descendants(call.view).compactMap { $0 as? SharedScreenReturnButton }.first)
        let tiles = try XCTUnwrap(descendants(call.view).compactMap { $0 as? CallTileContainer }.first)
        let viewport = try XCTUnwrap(tiles.superview as? UIScrollView)
        for width: CGFloat in [320, 390, 430] {
            call.view.frame = CGRect(x: 0, y: 0, width: width, height: 844)
            layout.onLayout?(.speaker)
            call.view.setNeedsLayout(); call.view.layoutIfNeeded()
            let viewFrame = access.viewButton.convert(access.viewButton.bounds, to: call.view)
            let moreFrame = access.moreButton.convert(access.moreButton.bounds, to: call.view)
            XCTAssertFalse(access.pinButton.isHidden)
            XCTAssertTrue(header.pin.isHidden)
            XCTAssertFalse(descendants(call.view).contains { $0.accessibilityIdentifier == "call.stage.presenter" })

            layout.onLayout?(.grid)
            call.view.layoutIfNeeded()
            XCTAssertFalse(row.isHidden)
            XCTAssertEqual(row.alpha, 1)
            XCTAssertGreaterThanOrEqual(row.bounds.height, 48)
            XCTAssertEqual(row.frame.width, viewport.frame.width, accuracy: 1)
            XCTAssertLessThanOrEqual(row.frame.maxY, viewport.frame.minY)
            XCTAssertEqual(access.viewButton.convert(access.viewButton.bounds, to: call.view), viewFrame)
            XCTAssertEqual(access.moreButton.convert(access.moreButton.bounds, to: call.view), moreFrame)

            row.sendActions(for: .touchUpInside)
            call.view.layoutIfNeeded()
            XCTAssertTrue(row.isHidden)
            XCTAssertFalse(access.pinButton.isHidden)
            XCTAssertTrue(header.pin.isHidden)
        }
        layout.onLayout?(.grid)
        call.setSharing(true)
        call.view.setNeedsLayout(); call.view.layoutIfNeeded()
        let presenting = try XCTUnwrap(descendants(call.view).first { $0.accessibilityIdentifier == "call.presenting.banner" })
        XCTAssertFalse(presenting.isHidden)
        XCTAssertGreaterThanOrEqual(row.frame.minY, presenting.frame.maxY)
        XCTAssertLessThanOrEqual(row.frame.maxY, viewport.frame.minY)
    }

    func testNarrowContextControlsWrapWithoutShrinkingOrOverlappingTargets() {
        let access = MeetingAccessControls()
        access.snapButton = UIButton()
        access.textButton = UIButton()
        access.scaleButton.isHidden = false
        let pin = UIButton(); pin.configuration = .plain()
        access.setSharePin(from: pin)
        for direction in [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft] {
            access.semanticContentAttribute = direction
            for width: CGFloat in [88, 132, 220, 264, 320] {
                access.frame = CGRect(origin: .zero, size: access.fittingSize(availableWidth: width))
                access.setNeedsLayout(); access.layoutIfNeeded()
                let buttons = [access.snapButton!, access.textButton!, access.scaleButton, access.pinButton,
                    access.viewButton, access.moreButton]
                for (i, button) in buttons.enumerated() {
                    XCTAssertGreaterThanOrEqual(button.bounds.width, 44)
                    XCTAssertGreaterThanOrEqual(button.bounds.height, 44)
                    XCTAssertTrue(access.bounds.contains(button.frame), "\(width): \(button.frame)")
                    for other in buttons.dropFirst(i + 1) {
                        XCTAssertFalse(button.frame.intersects(other.frame), "\(width): \(button.frame), \(other.frame)")
                    }
                }
            }
        }
    }

    func testSharedScreenReturnSupportsLongNamesAndConstrainedAccessibilityHeight() {
        let host = UIViewController(), child = UIViewController()
        host.addChild(child); host.view.addSubview(child.view)
        host.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge), forChild: child)
        let button = SharedScreenReturnButton()
        child.view.addSubview(button)
        button.update(presenter: "Александр Сергеевич Тимошенко")
        for width: CGFloat in [220, 320, 390] {
            for height in [CGFloat(48), button.sizeThatFits(CGSize(width: width, height: 1000)).height] {
                button.frame = CGRect(x: 0, y: 0, width: width, height: height)
                button.setNeedsLayout(); button.layoutIfNeeded()
                for label in button.subviews.compactMap({ $0 as? UILabel }).filter({ !$0.isHidden }) {
                    XCTAssertTrue(button.bounds.contains(label.frame), "\(width), \(height): \(label.frame)")
                }
                XCTAssertTrue(button.accessibilityLabel?.contains("Александр Сергеевич Тимошенко") == true)
            }
        }
    }

    private func descendants(_ view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}
