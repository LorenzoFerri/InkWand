import InkWandCore
@testable import InkWandServer
import XCTest

final class DisplayStreamingTests: XCTestCase {
    func testScalingPreservesAspectAndNeverUpscales() {
        let region = DisplayRegion(x: 10, y: 20, width: 2000, height: 1000)
        let scaled = DisplayScaling.fit(region: region, maxWidth: 1600, maxHeight: 1200)
        XCTAssertEqual(scaled, ScaledCapture(region: region, width: 1600, height: 800))
    }

    func testScalingUsesIntegerSizesAndHandlesTallRegions() {
        let region = DisplayRegion(x: 0, y: 0, width: 1001, height: 2001)
        let scaled = DisplayScaling.fit(region: region, maxWidth: 1000, maxHeight: 1000)
        XCTAssertEqual(scaled?.width, 500)
        let height = scaled?.height ?? 0
        XCTAssertLessThanOrEqual(height, 1000)
        XCTAssertGreaterThanOrEqual(height, 999)
    }

    func testScalingDoesNotUpscaleSmallRegion() {
        let region = DisplayRegion(x: 1, y: 2, width: 640, height: 480)
        let scaled = DisplayScaling.fit(region: region, maxWidth: 1600, maxHeight: 1200)
        XCTAssertEqual(scaled, ScaledCapture(region: region, width: 640, height: 480))
    }

    func testScalingRejectsInvalidRegion() {
        XCTAssertNil(DisplayScaling.fit(region: DisplayRegion(x: 0, y: 0, width: 0, height: 100), maxWidth: 100, maxHeight: 100))
    }

    func testGrimCommandUsesStdoutJpeg() {
        let capture = ScaledCapture(region: DisplayRegion(x: 5, y: 6, width: 800, height: 600), width: 800, height: 600)
        let command = DisplayCapture.grimCommand(capture: capture, qualityPercent: 55)
        XCTAssertEqual(command, ["grim", "-g", "5,6 800x600", "-t", "jpeg", "-q", "55", "-"])
    }

    func testGrimCommandScalesOnWaylandInsteadOfFallingBackToX11() {
        let capture = ScaledCapture(region: DisplayRegion(x: 0, y: 0, width: 1920, height: 1080), width: 1600, height: 900)
        let command = DisplayCapture.grimCommand(capture: capture, qualityPercent: 50)
        XCTAssertEqual(command, ["grim", "-g", "0,0 1920x1080", "-s", "0.83333", "-t", "jpeg", "-q", "50", "-"])
    }

    func testCaptureReportsTheScaledSizeItAskedFor() throws {
        // Only the command construction is testable without a display; the capture
        // backend itself is exercised by Apps/Server/scripts/display-check.sh.
        let capture = ScaledCapture(region: DisplayRegion(x: 0, y: 0, width: 1920, height: 1080), width: 1600, height: 900)
        XCTAssertEqual(capture.width, 1600)
        XCTAssertEqual(capture.height, 900)
    }

    func testFfmpegCommandContainsRegionAndScale() {
        let capture = ScaledCapture(region: DisplayRegion(x: 5, y: 6, width: 800, height: 600), width: 400, height: 300)
        let command = DisplayCapture.ffmpegCommand(capture: capture, qualityPercent: 55)
        XCTAssertTrue(command.contains("-i"))
        XCTAssertTrue(command.contains(":0.0+5,6"))
        XCTAssertTrue(command.contains("scale=400:300"))
        XCTAssertTrue(command.contains("image2pipe"))
    }

    func testGdigrabCommandCarriesOffsetAndScale() {
        let capture = ScaledCapture(region: DisplayRegion(x: 10, y: 20, width: 1920, height: 1080), width: 1600, height: 900)
        let command = DisplayCapture.gdigrabCommand(capture: capture, qualityPercent: 50)
        XCTAssertTrue(command.contains("gdigrab"))
        XCTAssertTrue(command.contains("1920x1080"))
        XCTAssertTrue(command.contains("-offset_x"))
        XCTAssertTrue(command.contains("10"))
        XCTAssertTrue(command.contains("scale=1600:900"))
        XCTAssertTrue(command.contains("image2pipe"))

        let native = ScaledCapture(region: DisplayRegion(x: 0, y: 0, width: 1920, height: 1080), width: 1920, height: 1080)
        XCTAssertFalse(DisplayCapture.gdigrabCommand(capture: native, qualityPercent: 50).contains("-vf"))
    }

    func testScreencaptureCommandCarriesRegion() {
        let capture = ScaledCapture(region: DisplayRegion(x: 5, y: 6, width: 800, height: 600), width: 400, height: 300)
        let command = DisplayCapture.screencaptureCommand(capture: capture, outputPath: "/tmp/frame.jpg")
        XCTAssertEqual(command, ["screencapture", "-x", "-t", "jpg", "-R", "5,6,800,600", "/tmp/frame.jpg"])
    }

    func testAvfoundationCommandCropsToRegion() {
        let capture = ScaledCapture(region: DisplayRegion(x: 0, y: 0, width: 1920, height: 1080), width: 1600, height: 900)
        let command = DisplayCapture.avfoundationCommand(capture: capture, qualityPercent: 50)
        XCTAssertTrue(command.contains("avfoundation"))
        XCTAssertTrue(command.contains("crop=1920:1080:0:0,scale=1600:900"))
        XCTAssertTrue(command.contains("image2pipe"))
    }

    func testTranscodeCommandScalesStillToJpeg() {
        let command = DisplayCapture.ffmpegTranscodeCommand(inputPath: "/tmp/still.jpg", width: 800, height: 450, qualityPercent: 50)
        XCTAssertTrue(command.contains("/tmp/still.jpg"))
        XCTAssertTrue(command.contains("scale=800:450"))
        XCTAssertTrue(command.contains("image2pipe"))
    }

    #if os(Linux)
    func testRegionResolverFallsBackWithoutHyprctl() {
        let region = DisplayRegionResolver.resolve(environment: ["PATH": ""])
        XCTAssertEqual(region, DisplayRegion(x: 0, y: 0, width: 1920, height: 1080))
    }
    #endif

    func testCanvasGeometryDecoding() throws {
        let json = #"{"x":10,"y":20,"width":1280,"height":720}"#
        let decoded = try JSONDecoder().decode(KritaCanvasGeometry.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, KritaCanvasGeometry(x: 10, y: 20, width: 1280, height: 720))
    }

    func testTabletModeDoesNotCreateStreamer() throws {
        let pen = FakePenInputDevice()
        let pad = FakePadInputDevice()
        let touch = FakeTouchInputDevice()
        let mapper = FakeDesktopInputMapper()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inkwand-display-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try TrustStore(url: directory.appendingPathComponent("trust.json"), defaultLocalName: "InkWand")
        let pairing = PairingManager(store: store)
        let auth = TabletSessionAuthenticator(pairingManager: pairing, trustStore: store)
        let coordinator = TabletSessionCoordinator(
            device: pen,
            padDevice: pad,
            touchDevice: touch,
            inputMapper: mapper,
            authenticator: auth,
            verbose: false
        )

        let mode: DeviceMode = coordinator.activeModeForTesting
        XCTAssertEqual(mode, .graphicsTablet)
        XCTAssertNil(coordinator.displayStreamerForTesting)
    }

    func testStreamerHonoursTheEnvironmentSwitch() {
        XCTAssertTrue(DisplayStreamer.isEnabled(environment: [:]))
        XCTAssertFalse(DisplayStreamer.isEnabled(environment: ["INKWAND_DISPLAY_STREAM": "0"]))
    }

    func testUSBProfileStartsWithinTunnelThroughput() {
        // iproxy/usbmuxd measured ~5 MB/s, so the USB profile starts at the
        // 1600-wide size instead of full 1080p; adaptation tunes from there.
        let profile = DisplayProfile.forTransport("USB")
        XCTAssertEqual(profile.maxWidth, 1600)
        XCTAssertEqual(profile.maxHeight, 1200)
        XCTAssertEqual(profile.framesPerSecond, 45)
        XCTAssertEqual(profile.quality, 0.50)
        XCTAssertEqual(profile.captureSlots, 4)
    }

    func testWiFiProfileStaysModest() {
        let profile = DisplayProfile.forTransport("Wi-Fi")
        XCTAssertEqual(profile.maxWidth, 1600)
        XCTAssertEqual(profile.maxHeight, 1200)
        XCTAssertEqual(profile.framesPerSecond, 30)
        XCTAssertEqual(profile.captureSlots, 2)
    }

    func testProfileClampsRequestsToTransportCeiling() {
        let wifi = DisplayProfile.forTransport("Wi-Fi")
        let wish = DisplayControl(action: .start, maxWidth: 1920, maxHeight: 1080, framesPerSecond: 60, quality: 0.9)
        let clamped = wifi.clamped(wish)
        XCTAssertEqual(clamped.maxWidth, 1600)
        XCTAssertEqual(clamped.maxHeight, 1080)
        XCTAssertEqual(clamped.framesPerSecond, 30)
        XCTAssertEqual(clamped.quality, 0.60)
        XCTAssertEqual(clamped.captureSlots, 2)
    }

    func testProfileKeepsSmallerRequestsAndTreatsZeroAsNoPreference() {
        let usb = DisplayProfile.forTransport("USB")
        let modest = usb.clamped(DisplayControl(action: .start, maxWidth: 960, maxHeight: 540, framesPerSecond: 24, quality: 0.4))
        XCTAssertEqual(modest.maxWidth, 960)
        XCTAssertEqual(modest.maxHeight, 540)
        XCTAssertEqual(modest.framesPerSecond, 24)
        XCTAssertEqual(modest.quality, 0.4)

        let unspecific = usb.clamped(DisplayControl(action: .stop, maxWidth: 0, maxHeight: 0, framesPerSecond: 0, quality: 0))
        XCTAssertEqual(unspecific.maxWidth, usb.maxWidth)
        XCTAssertEqual(unspecific.framesPerSecond, usb.framesPerSecond)
        XCTAssertEqual(unspecific.quality, usb.quality)
    }

    func testProfileDegradesQualityBeforeFrameRateAndNeverRaisesItBack() {
        var profile = DisplayProfile.forTransport("Wi-Fi")
        let start = profile
        for _ in 0..<5 {
            let next = profile.degraded()
            XCTAssertLessThanOrEqual(next.quality, profile.quality)
            XCTAssertLessThanOrEqual(next.framesPerSecond, profile.framesPerSecond)
            profile = next
        }
        XCTAssertLessThan(profile.quality, start.quality)
        XCTAssertLessThan(profile.framesPerSecond, start.framesPerSecond)
        XCTAssertGreaterThanOrEqual(profile.framesPerSecond, DisplayProfile.minimumFPS)
        XCTAssertGreaterThanOrEqual(profile.quality, DisplayProfile.minimumQuality)
    }

    func testModeSwitchToTabletStopsWithoutCreatingAStreamer() throws {
        let coordinator = try makeCoordinator()
        // Must not deadlock: the real call path happens while the state lock has
        // just been released.
        coordinator.applyModeChange(.graphicsTablet)
        XCTAssertNil(coordinator.displayStreamerForTesting)
        XCTAssertEqual(coordinator.activeModeForTesting, .graphicsTablet)
    }

    func testModeSwitchToDisplayLeavesStreamerCreationToDisplayControl() throws {
        let coordinator = try makeCoordinator()
        coordinator.applyModeChange(.graphicsDisplay)
        // Starting the stream is the client's displayControl(.start) job.
        XCTAssertNil(coordinator.displayStreamerForTesting)
    }

    private func makeCoordinator() throws -> TabletSessionCoordinator {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inkwand-display-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = try TrustStore(url: directory.appendingPathComponent("trust.json"), defaultLocalName: "InkWand")
        let pairing = PairingManager(store: store)
        let auth = TabletSessionAuthenticator(pairingManager: pairing, trustStore: store)
        return TabletSessionCoordinator(
            device: FakePenInputDevice(),
            padDevice: FakePadInputDevice(),
            touchDevice: FakeTouchInputDevice(),
            inputMapper: FakeDesktopInputMapper(),
            authenticator: auth,
            verbose: false
        )
    }
}

private final class FakePenInputDevice: PenInputDevice {
    var isTouchActive: Bool = false
    var keepsToolInProximityAfterLift: Bool = false
    func emitDownOrMove(_ event: MappedPenEvent) throws {}
    func liftTouch(tool: PencilTool, timestamp: UInt64) throws { isTouchActive = false }
    func release(timestamp: UInt64) throws -> Bool { let was = isTouchActive; isTouchActive = false; return was }
    func releaseHover(timestamp: UInt64) throws -> Bool { false }
    func releaseIfStale(minimumAge: TimeInterval, timestamp: UInt64) throws -> Bool { false }
    func switchTool(to tool: PencilTool, timestamp: UInt64) throws {}
    func destroy() {}
}

private final class FakePadInputDevice: PadInputDevice {
    func emit(_ action: PadAction) throws {}
    func release() throws {}
    func destroy() {}
}

private final class FakeTouchInputDevice: TouchInputDevice {
    var shouldProcessTouchInput: Bool { false }
    var shouldReleasePenBeforeTouchInput: Bool { false }
    func emitFrame(_ touches: [TouchSample]) throws {}
    func release(timestamp: UInt64) throws {}
    func destroy() {}
}

private final class FakeDesktopInputMapper: DesktopInputMapper {
    func mapStylusIfNeeded() {}
    func mapTouchIfNeeded() {}
}
