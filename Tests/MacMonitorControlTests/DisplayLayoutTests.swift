import CoreGraphics
import XCTest
@testable import MacMonitorControl

final class DisplayLayoutTests: XCTestCase {
    func testHiDPIScalingChoicesDeduplicateSizesAndPreferCurrentRefreshRate() {
        func mode(_ width: Int, scale: Int = 2, refresh: Double) -> ModeSignature {
            let height = width * 9 / 16
            return ModeSignature(width: width, height: height, pixelWidth: width * scale,
                                 pixelHeight: height * scale, refreshRate: refresh)
        }
        let current = mode(1728, refresh: 120)
        let preferred = mode(1280, refresh: 120)
        let choices = ModeSignature.scalingChoices(
            from: [mode(1280, refresh: 60), current, mode(2560, scale: 1, refresh: 120),
                   mode(1728, refresh: 60), preferred, preferred], current: current
        )
        XCTAssertEqual(choices, [preferred, current])
    }

    func testSoftwareImageAdjustmentsPreserveNeutralAndBoundContrastAndWarmth() {
        let samples: [CGGammaValue] = [0, 0.25, 0.5, 0.75, 1]
        let original = DisplayGammaTable(red: samples, green: samples, blue: samples)
        XCTAssertEqual(original.applying(.init()), original)

        let contrast = original.applying(.init(contrast: 0.5))
        XCTAssertLessThan(contrast.red[1], samples[1])
        XCTAssertGreaterThan(contrast.red[3], samples[3])
        XCTAssertEqual(contrast.red[0], 0)
        XCTAssertEqual(contrast.red[2], 0.5)
        XCTAssertEqual(contrast.red[4], 1)

        let warm = original.applying(.init(warmth: 0.5))
        let cool = original.applying(.init(warmth: -0.5))
        XCTAssertEqual(warm.red, samples)
        XCTAssertLessThan(warm.blue[4], warm.green[4])
        XCTAssertEqual(cool.blue, samples)
        XCTAssertLessThan(cool.red[4], cool.green[4])
    }

    @MainActor
    func testColorProfileFavoritesFollowDisplayIdentityAcrossRelaunch() throws {
        let suite = "MacMonitorControl-color-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = SimulatedTopologyBackend.display(id: 100, uuid: "screen-a")
        let reassigned = SimulatedTopologyBackend.display(id: 200, uuid: "screen-a")
        let other = SimulatedTopologyBackend.display(id: 100, uuid: "screen-b")
        let profile = DisplayColorProfile(url: URL(fileURLWithPath: "/tmp/example.icc"), name: "Example")
        DisplayColorProfiles(defaults: defaults).toggleFavorite(profile, for: original)

        let relaunched = DisplayColorProfiles(defaults: defaults)
        XCTAssertTrue(relaunched.isFavorite(profile, for: reassigned))
        XCTAssertFalse(relaunched.isFavorite(profile, for: other))
        relaunched.toggleFavorite(profile, for: reassigned)
        XCTAssertFalse(DisplayColorProfiles(defaults: defaults).isFavorite(profile, for: original))
    }

    func testPictureInPictureCropKeepsContentCenteredAfterQuarterTurns() {
        let source = CGSize(width: 400, height: 200)
        let available = CGSize(width: 600, height: 600)
        let crop = PreviewTransform(top: 0.25, left: 0.25)
        let upright = crop.layout(source: source, available: available)
        XCTAssertEqual(upright.viewport, CGSize(width: 600, height: 300))
        XCTAssertEqual(upright.video, CGSize(width: 800, height: 400))
        XCTAssertEqual(upright.center.x, 200, accuracy: 0.001)
        XCTAssertEqual(upright.center.y, 100, accuracy: 0.001)

        var rotated = crop
        rotated.quarterTurns = 1
        let clockwise = rotated.layout(source: source, available: available)
        XCTAssertEqual(clockwise.viewport, CGSize(width: 300, height: 600))
        XCTAssertEqual(clockwise.center.x, 200, accuracy: 0.001)
        XCTAssertEqual(clockwise.center.y, 200, accuracy: 0.001)
        rotated.quarterTurns = 3
        let counterclockwise = rotated.layout(source: source, available: available)
        XCTAssertEqual(counterclockwise.center.x, 100, accuracy: 0.001)
        XCTAssertEqual(counterclockwise.center.y, 400, accuracy: 0.001)
    }

    private let frames: [CGDirectDisplayID: CGRect] = [
        10: CGRect(x: 0, y: 0, width: 1800, height: 1000),
        20: CGRect(x: 1800, y: 0, width: 1200, height: 800),
        30: CGRect(x: 3000, y: 0, width: 1600, height: 900)
    ]

    @MainActor
    func testReadsCurrentDisplayModeFromWindowServer() throws {
        let displays = DisplaySystem.displays()
        guard !displays.isEmpty else { throw XCTSkip("No display session is available.") }
        let main = try XCTUnwrap(displays.first(where: \.isMain))
        let current = try XCTUnwrap(main.currentMode)
        XCTAssertGreaterThan(current.value.pixelWidth, 0)
        XCTAssertTrue(DisplaySystem.modes(for: main).contains { $0.id == current.id })
    }

    func testDiagramCentersLayoutAndPreservesDisplayPositions() throws {
        let source: [CGDirectDisplayID: CGRect] = [
            10: CGRect(x: -100, y: 0, width: 100, height: 60),
            20: CGRect(x: 0, y: -100, width: 60, height: 100)
        ]
        let tiles = DisplayLayout.diagram(source, in: CGSize(width: 320, height: 160))
        let left = try XCTUnwrap(tiles[10])
        let top = try XCTUnwrap(tiles[20])

        XCTAssertLessThan(left.maxX, top.minX)
        XCTAssertLessThan(top.maxY, left.minY)
        XCTAssertEqual(left.union(top).midX, 160, accuracy: 0.001)
        XCTAssertEqual(left.union(top).midY, 80, accuracy: 0.001)
        XCTAssertTrue(DisplayLayout.diagram([10: .zero], in: CGSize(width: 320, height: 160)).isEmpty)
    }

    func testChangingMainKeepsRelativePositions() {
        let origins = DisplayLayout.rebase(frames, main: 20)
        XCTAssertEqual(origins[10], CGPoint(x: -1800, y: 0))
        XCTAssertEqual(origins[20], .zero)
        XCTAssertEqual(origins[30], CGPoint(x: 1200, y: 0))
    }

    func testPlacesDisplayAboveReference() throws {
        let origins = try DisplayLayout.origins(frames, moving: 30, beside: 10, position: .above, main: 10)
        XCTAssertEqual(origins[30], CGPoint(x: 0, y: -900))
        XCTAssertEqual(origins[20], frames[20]?.origin)
    }

    func testRejectsOverlappingScreens() {
        XCTAssertThrowsError(try DisplayLayout.origins(frames, moving: 30, beside: 10, position: .right, main: 10))
    }

    func testDraggedDisplaySnapsToNearestFreeEdge() throws {
        let above = try DisplayLayout.origins(frames, moving: 30, to: CGPoint(x: 100, y: -850), main: 10)
        XCTAssertEqual(above[30], CGPoint(x: 100, y: -900))
        // Dropped on top of display 10, it lands on the closest edge that does not overlap.
        let dropped = try DisplayLayout.origins(frames, moving: 30, to: CGPoint(x: 200, y: 900), main: 10)
        XCTAssertEqual(dropped[30], CGPoint(x: 200, y: 1000))
    }

    func testRejectsMovingBridgeScreen() {
        XCTAssertThrowsError(try DisplayLayout.origins(frames, moving: 20, beside: 10, position: .left, main: 10))
    }
}


final class DisplayConnectionTests: XCTestCase {
    func testDiagnosticsReportMatchingRegistrationsWithoutSerialsOrUUIDs() {
        let monitor = DisplayConnection.Identity(uuid: "private-display-uuid", vendor: 10, model: 20, serial: 987654321)
        let report = DisplayConnection.diagnosticLines(registered: [4: monitor, 2: monitor]) { $0 == 2 }
            .joined(separator: "\n")

        XCTAssertTrue(report.hasPrefix("Display 2 (external): active or mirrored"))
        XCTAssertTrue(report.contains("Display 4 (external): registered, inactive"))
        XCTAssertTrue(report.contains("matching registrations 2"))
        XCTAssertFalse(report.contains("987654321"))
        XCTAssertFalse(report.contains("private-display-uuid"))
    }

    func testLastIndependentDisplayCannotBeDisconnected() {
        XCTAssertFalse(DisplayConnection.canDisconnect(10, desktopIDs: [10]))
        XCTAssertFalse(DisplayConnection.canDisconnect(10, desktopIDs: []))
        XCTAssertTrue(DisplayConnection.canDisconnect(10, desktopIDs: [10, 20]))
    }

    func testReconnectUsesCurrentIDEvenIfOriginalIDWasReused() {
        let display = DisplayConnection.Identity(uuid: "target", vendor: 10, model: 20, serial: 30)
        let replacement = DisplayConnection.Identity(uuid: "replacement", vendor: 10, model: 20, serial: 30)
        XCTAssertEqual(display.resolve(in: [1: replacement, 2: display]), 2)
        XCTAssertNil(display.resolve(in: [2: display, 3: display]))
    }

    func testReconnectFallsBackToUniqueEDIDSerial() {
        let saved = DisplayConnection.Identity(uuid: "before", vendor: 10, model: 20, serial: 30)
        let changed = DisplayConnection.Identity(uuid: "after", vendor: 10, model: 20, serial: 30)
        let noSerial = DisplayConnection.Identity(uuid: nil, vendor: 10, model: 20, serial: 0)

        XCTAssertEqual(saved.resolve(in: [3: changed]), 3)
        XCTAssertNil(saved.resolve(in: [3: changed, 4: changed]))
        XCTAssertNil(noSerial.resolve(in: [3: noSerial]))
    }

    func testRecoveryListsEachInactiveExternalMonitorOnce() {
        let laptop = DisplayConnection.Identity(uuid: "laptop", vendor: 10, model: 20, serial: 1, isBuiltIn: true)
        let monitor = DisplayConnection.Identity(uuid: nil, vendor: 10, model: 20, serial: 2)
        let ghost = DisplayConnection.Identity(uuid: nil, vendor: 0, model: 0, serial: 0)
        let registered: [CGDirectDisplayID: DisplayConnection.Identity] = [1: laptop, 4: monitor, 8: ghost]

        XCTAssertEqual(DisplayConnection.recoverableDisconnectedIDs(
            registered: registered, isConnected: { _ in false }
        ), [4])
        XCTAssertTrue(DisplayConnection.recoverableDisconnectedIDs(
            registered: registered, isConnected: { $0 == 4 }
        ).isEmpty)
        // A stale duplicate registration of the same monitor yields one entry, and none once either ID is live.
        let duplicated = registered.merging([5: monitor]) { original, _ in original }
        XCTAssertEqual(DisplayConnection.recoverableDisconnectedIDs(
            registered: duplicated, isConnected: { _ in false }
        ), [4])
        XCTAssertTrue(DisplayConnection.recoverableDisconnectedIDs(
            registered: duplicated, isConnected: { $0 == 5 }
        ).isEmpty)
        XCTAssertEqual(monitor.matches(in: duplicated), [4, 5])
    }

    func testWindowServerListContainsOnlineDisplays() throws {
        guard DisplayConnection.isAvailable else { throw XCTSkip("Display disconnect is unavailable.") }
        let online = DisplaySystem.onlineIDs()
        guard !online.isEmpty else { throw XCTSkip("No display session is available.") }
        let candidates = try DisplayConnection.registeredDisplays()
        XCTAssertTrue(online.allSatisfy { candidates[$0] != nil })
    }
}


final class DisplayTopologyTests: XCTestCase {
    func testMatchingRuntimeIDsRequireSameMonitorUUIDs() {
        let before = DisplayTopology([1: "built-in", 2: "original"])
        let replaced = DisplayTopology([1: "built-in", 2: "replacement"])

        XCTAssertTrue(before.matches(before))
        XCTAssertFalse(before.matches(replaced))
        XCTAssertEqual(before.verifiedIDs(in: replaced), [1])
    }

    func testReenumeratedMonitorsAreNotTargetsForSavedTransactions() {
        let before = DisplayTopology([1: "built-in", 2: "external"])
        let reenumerated = DisplayTopology([1: "built-in", 3: "external"])

        XCTAssertFalse(before.matches(reenumerated))
        XCTAssertEqual(before.verifiedIDs(in: reenumerated), [1])
    }

    func testMissingAndDuplicateUUIDsAreExcludedFromRestoration() {
        let before = DisplayTopology([1: "built-in", 2: "external", 3: nil])
        let ambiguous = DisplayTopology([1: "built-in", 2: "external", 3: "external"])

        XCTAssertFalse(before.matches(before))
        XCTAssertFalse(ambiguous.matches(ambiguous))
        XCTAssertEqual(before.verifiedIDs(in: ambiguous), [1])
        XCTAssertEqual(before.reidentifiedIDs(in: ambiguous), [1: 1])
    }
}
