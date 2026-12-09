import Foundation
import XCTest
@testable import MacPulseCore

final class CleanMaintenanceTests: XCTestCase {
    func testReleaseGateAndReadOnlyPeriodicReview() async throws {
        let fixture = try CleanFixture()
        let unit = CleanMaintenance(directory: fixture.support, home: fixture.root, commands: fixture.commands(),
                                    os: .init(majorVersion: 27, minorVersion: 0, patchVersion: 0), qualified: false, settle: 0)
        let dns = await unit.availability(.dns)
        XCTAssertFalse(dns.enabled)
        let result = try await unit.run(.periodicReview, confirmed: true, cacheReviewCount: 3)
        XCTAssertEqual(result.outcome, .completed)
        XCTAssertEqual(result.before.count, 3)
        XCTAssertEqual(result.after.count, 3)
    }

    func testFixedPrivilegeCommandAndCancellationAreVerifiedWithFakeRunner() async throws {
        let fixture = try CleanFixture()
        let runner = CleanCommandRunner { executable, args, _, _, _ in
            switch executable {
            case "/usr/bin/dscacheutil":
                XCTAssertEqual(args, ["-h"])
                return .init(status: 0, output: Data("-flushcache".utf8))
            case "/usr/bin/osascript":
                XCTAssertEqual(args, ["-e", "do shell script \"/usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder\" with administrator privileges"])
                return .init(status: 1, output: Data("User canceled. (-128)".utf8))
            default: return .init(status: nil)
            }
        }
        let unit = CleanMaintenance(directory: fixture.support, home: fixture.root, commands: runner,
                                    os: .init(majorVersion: 14, minorVersion: 4, patchVersion: 0), qualified: true, settle: 0)
        let result = try await unit.run(.dns, confirmed: true)
        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertFalse(CleanMaintenance.validHostname("a; /bin/sh"))
        XCTAssertTrue(CleanMaintenance.validHostname("example.test"))
        do {
            _ = try await unit.run(.dns, confirmed: false)
            XCTFail("Unconfirmed command accepted")
        } catch {}
    }

    func testUnknownServiceStatusFailsClosed() {
        XCTAssertNil(CleanAppInventory.disabledLabels("unknown output"))
        XCTAssertNil(CleanAppInventory.disabledLabels("disabled services {\n \"example.job\" => maybe\n}"))
        XCTAssertEqual(CleanAppInventory.disabledLabels("disabled services {\n \"example.job\" => enabled\n}"),
                       ["example.job": false])
    }
}
