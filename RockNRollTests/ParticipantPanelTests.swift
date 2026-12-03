import UIKit
import XCTest
@testable import RockNRoll

@MainActor
final class ParticipantPanelTests: XCTestCase {
    func testDuplicateIncomingIDsDoNotKeepADepartedParticipant() {
        let panel = ParticipantPanelViewController()
        let first = person("a", "Alex")
        panel.update([first, person("b", "Blair")], pinnedKey: nil)
        panel.update([first, first], pinnedKey: nil)
        XCTAssertEqual(panel.roster.orderedIDs, ["a"])
        XCTAssertNil(panel.roster.participants["b"])
    }

    func testNameSearchFoldsCaseAndDiacriticsAndMatchesPartialTokensInAnyOrder() {
        var roster = ParticipantRoster()
        roster.update([person("1", "José María Álvarez"), person("2", "Артём Маршев"), person("3", "Alex Morgan")])
        for (query, expected) in [("  ALVA\tjos  ", ["1"]), ("марш артем", ["2"]),
                                  ("MOR\nAl", ["3"]), ("", ["1", "2", "3"]), ("not present", [])] {
            roster.query = query
            XCTAssertEqual(roster.visibleIDs, expected, query)
        }
    }

    func testStatusUpdatesKeepOrderAndSearchWhileRemovingDeparturesAndAppendingArrivals() {
        var roster = ParticipantRoster()
        roster.update([person("a", "Alex"), person("b", "Blair"), person("c", "Casey")])
        roster.query = "alex"
        let updated = person("a", "Alex", microphone: true, speaking: true, share: "new-share")
        roster.update([person("c", "Casey"), updated, person("d", "Drew")])
        XCTAssertEqual(roster.orderedIDs, ["a", "c", "d"])
        XCTAssertEqual(roster.visibleIDs, ["a"])
        XCTAssertNil(roster.participants["b"])
        XCTAssertEqual(roster.participants["a"], updated)
        roster.update([person("a", "Taylor"), person("c", "Casey"), person("d", "Drew")])
        XCTAssertTrue(roster.visibleIDs.isEmpty, "A changed name must be reflected in the active query")
    }

    func testDefaultGainIsQuietAndLocalMuteIsDistinctFromMicrophoneState() {
        let remote = person("r", "Remote", microphone: false, speaking: true)
        XCTAssertNil(remote.volumeAnnotation(nil))
        XCTAssertNil(remote.volumeAnnotation(1))
        XCTAssertNotNil(remote.volumeAnnotation(0.65))
        XCTAssertNotNil(remote.volumeAnnotation(0))
        XCTAssertFalse(remote.speaking, "A microphone-off participant must not be shown speaking")
        XCTAssertNil(person("local", "Local", local: true).volumeAnnotation(0))
    }

    func testVolumeDetailQuantizesGainAndMuteAndResetKeepOtherParticipantsUnchanged() {
        var levels = ["remote": 1.0, "other": 0.65]
        let controls = ParticipantVolumeControls(level: { levels[$0] ?? 1 }, setLevel: { levels[$1] = $0 })
        let status = person("remote", "Remote")
        let detail = ParticipantDetailViewController(status: status)
        detail.update(status, pinnedKey: nil, volumeControls: controls, canPin: false)
        detail.loadViewIfNeeded()
        detail.volumeSlider.value = 1.37
        detail.volumeSlider.sendActions(for: .valueChanged)
        XCTAssertEqual(levels["remote"]!, 1.35, accuracy: 0.001)
        detail.volumeSlider.accessibilityIncrement()
        XCTAssertEqual(levels["remote"]!, 1.4, accuracy: 0.001)
        detail.muteButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(levels["remote"], 0)
        detail.muteButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(levels["remote"], 1)
        detail.volumeSlider.value = 0.65
        detail.volumeSlider.sendActions(for: .valueChanged)
        detail.resetButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(levels["remote"], 1)
        XCTAssertFalse(detail.resetButton.isEnabled)
        XCTAssertEqual(levels["other"], 0.65)
    }

    func testDetailsUseCurrentStreamsAndCannotActAfterParticipantLeaves() {
        var writes = 0
        var pins: [String?] = []
        let controls = ParticipantVolumeControls(level: { _ in 1 }, setLevel: { _, _ in writes += 1 })
        let initial = person("remote", "Remote", camera: "camera-1", share: "share-1")
        let detail = ParticipantDetailViewController(status: initial)
        detail.onPin = { pins.append($0) }
        detail.update(initial, pinnedKey: nil, volumeControls: controls, canPin: true)
        detail.loadViewIfNeeded()
        detail.pinScreenButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(pins.count, 1)
        XCTAssertEqual(pins[0], "share-1")
        let replacement = person("remote", "Remote renamed", camera: "camera-2")
        detail.update(replacement, pinnedKey: "camera-2", volumeControls: controls, canPin: true)
        XCTAssertTrue(detail.pinScreenButton.isHidden)
        detail.pinScreenButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(pins.count, 1, "A stale hidden share action must not pin the removed stream")
        detail.pinVideoButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(pins.count, 2)
        XCTAssertNil(pins[1], "The current pinned stream is unpinned")
        detail.update(nil, pinnedKey: nil, volumeControls: controls, canPin: true)
        XCTAssertFalse(detail.volumeSlider.isEnabled)
        XCTAssertFalse(detail.muteButton.isEnabled)
        XCTAssertTrue(detail.pinVideoButton.isHidden)
        detail.muteButton.sendActions(for: .touchUpInside)
        detail.pinVideoButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(pins.count, 2)
    }

    func testOwnParticipantAndUnsupportedEngineDoNotOfferAudioAdjustments() {
        var writes = 0
        let controls = ParticipantVolumeControls(level: { _ in 1 }, setLevel: { _, _ in writes += 1 })
        for (status, availableControls) in [(person("local", "You", local: true), Optional(controls)),
                                             (person("remote", "Remote"), nil)] {
            let detail = ParticipantDetailViewController(status: status)
            detail.update(status, pinnedKey: nil, volumeControls: availableControls, canPin: false)
            detail.loadViewIfNeeded()
            XCTAssertFalse(isVisible(detail.volumeSlider))
            XCTAssertFalse(detail.volumeSlider.isEnabled)
            detail.muteButton.sendActions(for: .touchUpInside)
        }
        XCTAssertEqual(writes, 0)
    }

    func testLiveListUpdateRetainsSearchCellIdentityAndScrollPosition() async throws {
        let panel = ParticipantPanelViewController()
        let participants = (0..<30).map { person("id-\($0)", "Person \($0)") }
        panel.update(participants, pinnedKey: nil)
        let navigation = UINavigationController(rootViewController: panel)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        panel.loadViewIfNeeded()
        window.layoutIfNeeded()
        await Task.yield()
        panel.searchBar.text = "person"
        panel.searchBar(panel.searchBar, textDidChange: "person")
        panel.tableView.layoutIfNeeded()
        panel.tableView.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
        panel.tableView.layoutIfNeeded()
        let path = try XCTUnwrap(panel.tableView.indexPathsForVisibleRows?.first)
        let cell = try XCTUnwrap(panel.tableView.cellForRow(at: path))
        let offset = panel.tableView.contentOffset.y
        panel.update(participants.reversed().map {
            person($0.id, $0.name, microphone: true, speaking: true)
        }, pinnedKey: nil)
        XCTAssertEqual(panel.roster.orderedIDs, participants.map(\.id))
        XCTAssertEqual(panel.searchBar.text, "person")
        XCTAssertEqual(panel.roster.query, "person")
        XCTAssertTrue(panel.tableView.cellForRow(at: path) === cell)
        XCTAssertEqual(panel.tableView.contentOffset.y, offset, accuracy: 1)
        XCTAssertFalse(descendants(of: panel.view).contains { $0 is UISlider })
    }

    private func person(_ id: String, _ name: String, local: Bool = false,
                        microphone: Bool = false, speaking: Bool = false,
                        camera: String? = nil, share: String? = nil) -> ParticipantStatus {
        ParticipantStatus(id: id, name: name, isLocal: local, microphoneOn: microphone,
            cameraOn: camera != nil, screenShareOn: share != nil, isSpeaking: speaking,
            videoKey: camera, shareKey: share)
    }

    private func isVisible(_ view: UIView) -> Bool {
        if view.isHidden { return false }
        return view.superview.map(isVisible) ?? true
    }

    private func descendants(of view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
}
