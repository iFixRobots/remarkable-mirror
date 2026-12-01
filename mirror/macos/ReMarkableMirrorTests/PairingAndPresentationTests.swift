import CoreGraphics
import Metal
import XCTest
@testable import ReMarkableMirror

final class PairingAndPresentationTests: XCTestCase {
    func testPrerequisiteInstallerAllowsUntestedSoftwareWarningOnStderr() {
        let stderr = Data("rmmirror-prerequisite: tablet_software_untested:3.26.1/3.26.1\n".utf8)
        XCTAssertTrue(TabletPrerequisiteInstaller.isAllowedInstallStandardError(stderr))

        let unexpected = Data("rmmirror-prerequisite: tablet_software_untested:3.26.1/3.26.1\nsome real error\n".utf8)
        XCTAssertFalse(TabletPrerequisiteInstaller.isAllowedInstallStandardError(unexpected))
    }

    func testDirectUSBRouteVerifierRejectsDefaultGatewayWithoutMarkingUnsafe() {
        let routeOutput = Data("""
           route to: 10.11.99.1
        destination: default
               mask: default
            gateway: 192.168.1.1
          interface: en0
              flags: <UP,GATEWAY,DONE,STATIC,PRCLONING>
        """.utf8)
        XCTAssertEqual(DirectUSBRouteVerifier.classifyDirectRoute(routeOutput), .noDirectRoute)
        XCTAssertNil(DirectUSBRouteVerifier.parseDirectInterface(routeOutput))
    }

    func testDirectUSBRouteVerifierAcceptsUSBInterfaceRegardlessOfDisplayName() {
        let context = DirectUSBRouteVerifier.eligibleUSBContext(
            interfaceName: "en9",
            services: [
                DirectUSBServiceDescriptor(
                    interfaceName: "en9",
                    interfaceType: "Ethernet",
                    serviceName: "USB 10/100 LAN",
                    displayName: "USB 10/100 LAN",
                    isEnabled: true
                )
            ],
            usbRegistryEntryID: 12345
        )
        XCTAssertEqual(context?.interfaceName, "en9")
        XCTAssertEqual(context?.usbRegistryEntryID, 12345)
    }

    func testWindowLayoutClampsHeightToSmallerVisibleScreens() {
        let smallScreen = CGRect(x: 0, y: 0, width: 1280, height: 740)
        let frame = WindowLayout.fixed.initialFrame(in: smallScreen)
        XCTAssertLessThanOrEqual(frame.height, 716)
        XCTAssertEqual(frame.width, WindowLayout.fixed.compactWidth)
        XCTAssertGreaterThanOrEqual(frame.minY, smallScreen.minY)
    }

    @MainActor
    func testMetalFramePresentationAppliesFullAndPartialUpdatesAndSnapshots() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let presentation = try TabletFramePresentation(device: device)
        let full = RMM1FrameUpdate(
            sequence: 1,
            isFull: true,
            x: 0,
            y: 0,
            width: RMM1Protocol.frameWidth,
            height: RMM1Protocol.frameHeight,
            payload: Data(repeating: 240, count: RMM1Protocol.frameByteCount)
        )
        try presentation.apply(full)
        XCTAssertTrue(presentation.hasFrame)
        XCTAssertEqual(presentation.latestSequence, 1)

        let patch = RMM1FrameUpdate(
            sequence: 2,
            isFull: false,
            x: 10,
            y: 20,
            width: 30,
            height: 40,
            payload: Data(repeating: 32, count: 30 * 40 * 4)
        )
        try presentation.apply(patch)
        XCTAssertEqual(presentation.latestSequence, 2)

        let snapshot = try presentation.snapshot()
        XCTAssertEqual(snapshot.bgra.count, RMM1Protocol.frameByteCount)
    }
}
