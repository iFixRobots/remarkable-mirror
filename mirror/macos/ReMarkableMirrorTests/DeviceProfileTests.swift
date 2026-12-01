import Foundation
import XCTest
@testable import ReMarkableMirror

final class DeviceProfileTests: XCTestCase {
    func testRefreshingLastVerifiedAllowsNilWiFiConfiguration() throws {
        let verifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let bootID = UUID()
        let capability = VerifiedTabletCapability(
            verifiedAt: verifiedAt,
            bootID: bootID,
            activeRoot: "/",
            osVersion: "3.26.1",
            osBuild: "3.26.1.0",
            kernelRelease: "6.6.0",
            probeVersion: "0.2.3",
            transportVersion: "0.2.3",
            transportSchema: "rmmirror.transport/v1",
            xoviVersion: "0.19.0"
        )
        let ready = try DeviceProfile(
            schema: DeviceProfile.currentSchema,
            profileID: UUID(),
            pairingState: .ready,
            sshHostKeyAlias: DeviceProfile.requiredHostKeyAlias,
            sshFingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
            identityFile: DeviceProfileStore.privateKeyFileName,
            knownHostsFile: DeviceProfileStore.knownHostsFileName,
            wifi: nil,
            lastVerified: capability
        ).validated()

        let updatedCapability = VerifiedTabletCapability(
            verifiedAt: verifiedAt.addingTimeInterval(60),
            bootID: bootID,
            activeRoot: "/",
            osVersion: "3.26.2",
            osBuild: "3.26.2.0",
            kernelRelease: "6.6.0",
            probeVersion: "0.2.3",
            transportVersion: "0.2.3",
            transportSchema: "rmmirror.transport/v1",
            xoviVersion: "0.19.0"
        )
        let refreshed = try ready.refreshingLastVerified(with: updatedCapability)
        XCTAssertNil(refreshed.wifi)
        XCTAssertEqual(refreshed.lastVerified?.osVersion, "3.26.2")
    }

    func testDeviceProfileStoreDefaultRootRespectsEnvironmentOverride() {
        let customRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appending(path: "rmmirror-test-home-\(UUID().uuidString)", directoryHint: .isDirectory)
        let resolved = DeviceProfileStore.defaultRootURL(environment: [
            "RMMIRROR_DEV_HOME": customRoot.path,
        ])
        XCTAssertEqual(
            resolved.standardizedFileURL,
            customRoot.appending(path: "com.ifixrobots.ReMarkableMirror", directoryHint: .isDirectory).standardizedFileURL
        )
    }
}
