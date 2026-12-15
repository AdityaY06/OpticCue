// Minimal XCTest stand-in used by scripts/run-tests.sh. The app shares its bundle ID with the
// installed OpticCue, so tests run as a plain command-line binary with an isolated HOME instead of
// an XCTest host app (which would touch the real app's settings, keychain file and permissions).

import Foundation
import CoreGraphics

nonisolated(unsafe) var shimFailures: [String] = []
nonisolated(unsafe) var shimCurrentTest = ""

func shimFail(_ message: String, _ file: StaticString, _ line: UInt) {
    shimFailures.append("\(shimCurrentTest) \(("\(file)" as NSString).lastPathComponent):\(line): \(message)")
}
class XCTestCase { required init() {} }
struct XCTShimUnwrapError: Error {}

func XCTAssertTrue(_ e: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if (try? e()) != true { shimFail("XCTAssertTrue failed \(m())", file, line) }
}
func XCTAssertFalse(_ e: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if (try? e()) != false { shimFail("XCTAssertFalse failed \(m())", file, line) }
}
func XCTAssertNil<T>(_ e: @autoclosure () throws -> T?, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if let x = (try? e()) ?? nil { shimFail("XCTAssertNil failed: \(x) \(m())", file, line) }
}
func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let x = try? a(), y = try? b()
    if x != y { shimFail("XCTAssertEqual failed: \(String(describing: x)) != \(String(describing: y)) \(m())", file, line) }
}
func XCTAssertEqual<T: FloatingPoint>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, accuracy: T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    guard let x = try? a(), let y = try? b(), abs(x - y) <= accuracy else { shimFail("XCTAssertEqual(accuracy) failed \(m())", file, line); return }
}
func XCTAssertNotEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if (try? a()) == (try? b()) { shimFail("XCTAssertNotEqual failed \(m())", file, line) }
}
func XCTAssertGreaterThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    guard let x = try? a(), let y = try? b(), x > y else { shimFail("XCTAssertGreaterThan failed \(m())", file, line); return }
}
func XCTUnwrap<T>(_ e: @autoclosure () throws -> T?, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let v = try e() else { shimFail("XCTUnwrap nil \(m())", file, line); throw XCTShimUnwrapError() }
    return v
}

func XCTAssertNotNil<T>(_ e: @autoclosure () throws -> T?, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if ((try? e()) ?? nil) == nil { shimFail("XCTAssertNotNil failed \(m())", file, line) }
}
func XCTAssertLessThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    guard let x = try? a(), let y = try? b(), x < y else { shimFail("XCTAssertLessThan failed \(m())", file, line); return }
}
func XCTAssertLessThanOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    guard let x = try? a(), let y = try? b(), x <= y else { shimFail("XCTAssertLessThanOrEqual failed \(m())", file, line); return }
}
func XCTFail(_ m: String = "", file: StaticString = #filePath, line: UInt = #line) {
    shimFail("XCTFail \(m)", file, line)
}
func XCTAssertGreaterThanOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if !((try? a() >= b()) ?? false) { shimFail("XCTAssertGreaterThanOrEqual \(m())", file, line) }
}
