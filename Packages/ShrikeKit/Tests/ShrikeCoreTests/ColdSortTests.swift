import Foundation
import XCTest
@testable import ShrikeCore

final class ColdSortTests: XCTestCase {

    /// Lists moved from `sorted` to `coldSorted` keep their order, equal elements included.
    func testSameOrderAsSortedAlsoForEqualElements() {
        let rows = (0..<500).map { (key: ($0 * 7919) % 13, position: $0) }
        let a = rows.sorted { $0.key < $1.key }, b = rows.coldSorted { $0.key < $1.key }
        XCTAssertEqual(a.map(\.position), b.map(\.position))
        XCTAssertEqual(["b", "a", "C"].coldSorted(), ["b", "a", "C"].sorted())
        XCTAssertEqual([Int]().coldSorted(), [])
    }

    /// Two groups with the same files are equal and hash alike, whoever made them.
    func testGroupsCompareByTheirFiles() {
        func group(_ name: String, raw: Bool = false) -> ImageGroup {
            ImageGroup(primary: URL(fileURLWithPath: "/p/\(name).jpg"),
                       companions: raw ? [.init(url: URL(fileURLWithPath: "/p/\(name).orf"), kind: .raw)] : [])
        }
        XCTAssertEqual(group("a"), group("a"))
        XCTAssertEqual(Set([group("a"), group("a"), group("a", raw: true)]).count, 2)
        XCTAssertNotEqual(group("a"), group("b"))
        XCTAssertNotEqual(group("a"), group("a", raw: true))
    }
}
