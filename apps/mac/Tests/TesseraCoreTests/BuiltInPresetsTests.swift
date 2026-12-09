import XCTest
@testable import TesseraCore

final class BuiltInPresetsTests: XCTestCase {
    func testCatalogIsCuratedAndOrganized() {
        let all = BuiltInPresets.all
        XCTAssertTrue((30...40).contains(all.count))
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "ids are unique")
        XCTAssertEqual(Set(all.map(\.name)).count, all.count, "names are unique")
        for category in BuiltInPreset.Category.allCases {
            XCTAssertGreaterThanOrEqual(BuiltInPresets.presets(in: category).count, 5, category.title)
        }
        XCTAssertEqual(BuiltInPresets.presets(in: nil).count, all.count)
    }

    func testEveryLookIsANumericMergePatch() throws {
        for look in BuiltInPresets.all {
            let settings = look.settings
            XCTAssertFalse(settings.isEmpty, look.name)
            XCTAssertNil(settings["white_balance"], "\(look.name): absolute white balance does not suit every photo")
            func walk(_ node: Any) {
                if let object = node as? [String: Any] { object.values.forEach(walk) } else {
                    XCTAssertTrue(node is NSNumber, "\(look.name): only numbers fade")
                }
            }
            walk(settings)
        }
    }

    func testAmountScalesAnyLookFromZeroToTwoHundredPercent() throws {
        let look = try XCTUnwrap(BuiltInPresets.all.first { $0.id == "builtin/clean-crisp" })
        let without = #"{"tone":{"contrast":0.0,"clarity":0.0}}"#
        let with = #"{"tone":{"contrast":14.0,"clarity":18.0}}"#
        XCTAssertFalse(look.settings.isEmpty)
        let double = try XCTUnwrap(AgentFade.patch(current: [:], withoutJSON: without, withJSON: with, amount: 2))
        let tone = try XCTUnwrap(double["tone"] as? [String: Any])
        XCTAssertEqual((tone["contrast"] as! NSNumber).doubleValue, 28, accuracy: 1e-12)
        XCTAssertEqual(AgentFade.percent(2), "200 %")
        XCTAssertEqual(AgentFade.percent(5), "200 %", "clamped")
        let grain = try XCTUnwrap(AgentFade.blend(without: ["a": 10.0], with: ["a": 4.0], amount: 2) as? [String: Any])
        XCTAssertEqual((grain["a"] as! NSNumber).doubleValue, 0, accuracy: 1e-12, "never extrapolates below zero")
    }
}
