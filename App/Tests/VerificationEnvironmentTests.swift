import Foundation
import XCTest

final class VerificationEnvironmentTests: XCTestCase {
    func testHostUsesIsolatedStorageAndRequestedLanguage() throws {
        let environment = ProcessInfo.processInfo.environment
        let bundle = Bundle.main
        XCTAssertNotNil(environment["XCTestConfigurationFilePath"])
        guard let expected = environment["CAPSO_VERIFY_ID"] else { return }
        XCTAssertEqual(bundle.bundleIdentifier, expected)
        let home = URL(fileURLWithPath: try XCTUnwrap(environment["CAPSO_VERIFY_HOME"]))
            .resolvingSymlinksInPath().path
        let files = FileManager.default
        let support = try XCTUnwrap(files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        XCTAssertEqual(URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path, home)
        XCTAssertEqual(support.resolvingSymlinksInPath().path, home + "/Library/Application Support")
        // Foundation uses the user's Darwin temp directory even when POSIX TMPDIR is set.
        let temp = URL(fileURLWithPath: try XCTUnwrap(environment["TMPDIR"])).resolvingSymlinksInPath()
        XCTAssertEqual(temp.path, home + "/tmp")
        XCTAssertTrue(files.isWritableFile(atPath: temp.path))
        if let language = environment["CAPSO_VERIFY_LANGUAGE"] {
            XCTAssertEqual(bundle.preferredLocalizations.first, language)
        }
    }
}
