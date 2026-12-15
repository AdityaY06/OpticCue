import XCTest
@testable import OpticCue

final class PermissionRepairTests: XCTestCase {
    func testResetsOnlyWhenSigningChangedAndPermissionMissing() {
        let stable = "identifier \"com.sinofgreed.opticcue\" and certificate leaf = H\"da63\""
        XCTAssertFalse(PermissionRepair.shouldResetAtLaunch(previous: stable, current: stable, permissionsMissing: true), "same signature: never wipe grants")
        XCTAssertFalse(PermissionRepair.shouldResetAtLaunch(previous: "cdhash H\"aa\"", current: stable, permissionsMissing: false), "everything granted: leave it")
        XCTAssertTrue(PermissionRepair.shouldResetAtLaunch(previous: "cdhash H\"aa\"", current: stable, permissionsMissing: true))
        XCTAssertTrue(PermissionRepair.shouldResetAtLaunch(previous: nil, current: stable, permissionsMissing: true), "upgrade from a version that never recorded one")
        XCTAssertFalse(PermissionRepair.shouldResetAtLaunch(previous: nil, current: nil, permissionsMissing: true))
    }

    func testDetectsAdHocRequirement() {
        XCTAssertTrue(PermissionRepair.isAdHocRequirement("cdhash H\"6bc634029d\""))
        XCTAssertFalse(PermissionRepair.isAdHocRequirement("identifier \"com.sinofgreed.opticcue\" and certificate leaf = H\"da63\""))
    }
}
