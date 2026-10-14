import XCTest
@testable import RezkaloadCore

final class DistributionTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func info() throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent("Rezkaload/Info.plist"))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    // Uses the real application configuration: a private URL reproduces the
    // reported 404 even though all downloader/unit tests would otherwise pass.
    func testApplicationFeedUsesPublicDistributionRepository() throws {
        XCTAssertEqual(try info()["SUFeedURL"] as? String,
                       "https://github.com/almatkai/Rezkaload-updates/releases/latest/download/appcast.xml")
    }

    func testPublisherUsesSamePublicRepository() throws {
        let script = try String(contentsOf: root.appendingPathComponent("scripts/prepare-app-update.sh"), encoding: .utf8)
        XCTAssertTrue(script.contains("https://github.com/almatkai/Rezkaload-updates/releases/download/$TAG/"))
        XCTAssertFalse(script.contains("https://github.com/almatkai/Rezkaload/releases/download/"))
    }

    func testPublicHostingDoesNotDisableSignatureValidation() throws {
        let values = try info()
        XCTAssertEqual(values["SURequireSignedFeed"] as? Bool, true)
        XCTAssertEqual(values["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
        XCTAssertEqual(values["SUEnableInstallerLauncherService"] as? Bool, true)
        let key = try XCTUnwrap(values["SUPublicEDKey"] as? String)
        XCTAssertEqual(Data(base64Encoded: key)?.count, 32)
    }
}
