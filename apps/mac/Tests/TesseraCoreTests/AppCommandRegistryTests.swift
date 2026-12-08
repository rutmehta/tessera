import XCTest
@testable import Tessera
@testable import TesseraCore

@MainActor
final class AppCommandRegistryTests: XCTestCase {
    func testDiscoveryUsesTheDispatchIDsAndTheirParameterTypes() async throws {
        let registry = AppCommandRegistry(model: AppModel())
        let packet = Data(#"{"version":1,"command":"commands","params":{}}"#.utf8)
        let response = await registry.handle(packet)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(envelope["ok"] as? [String: Any])
        let commands = try XCTUnwrap(result["commands"] as? [[String: Any]])
        XCTAssertEqual(commands.compactMap { $0["id"] as? String }, AppCommandID.allCases.map(\.rawValue))
        let grade = try XCTUnwrap(commands.first { $0["id"] as? String == "cull.grade" })
        let schema = try XCTUnwrap(grade["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["grade"])
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(properties["grade"]?["maximum"] as? Int, 3)
    }

    func testWrongTypesRangesAndUnknownFieldsNeverDispatch() async {
        let model = AppModel()
        let registry = AppCommandRegistry(model: model)
        for packet in [
            #"{"version":true,"command":"commands","params":{}}"#,
            #"{"version":1,"command":"commands","params":[]}"#,
            #"{"version":1,"command":"cull.grade","params":{"grade":true}}"#,
            #"{"version":1,"command":"cull.grade","params":{"grade":2.5}}"#,
            #"{"version":1,"command":"cull.grade","params":{"grade":4}}"#,
            #"{"version":1,"command":"cull.grade","params":{"grade":2,"extra":null}}"#,
            #"{"version":1,"command":"cull.grade","params":{}}"#,
            #"{"version":1,"command":"workspace.mode","params":{"mode":"document"}}"#,
            #"{"version":1,"command":"control.set_value","params":{"id":"develop.basic.exposure","value":"0.3"}}"#,
            #"{"version":1,"command":"unknown","params":{}}"#,
        ] {
            let answer = await registry.handle(Data(packet.utf8))
            XCTAssertTrue(AppCommandWire.makesErrorReply(answer, code: "invalid_params"), packet)
        }
        XCTAssertFalse(model.canUndo)
    }

    func testDispatchedGradeIsOneUndoStep() throws {
        let model = AppModel()
        model.loadStubItems(count: 5)
        model.select(position: 0)
        let item = try XCTUnwrap(model.focusedItem)
        let previous = model.state(id: item.id)
        let action = try XCTUnwrap(AppCommandID.grade.action(["grade": 3]))
        XCTAssertTrue(model.dispatch(action))
        let edited = model.state(id: item.id)
        XCTAssertNotEqual(edited, previous)
        XCTAssertTrue(model.canUndo)
        model.dispatch(.undo)
        XCTAssertEqual(model.state(id: item.id), previous)
        XCTAssertFalse(model.canUndo)
        model.dispatch(.redo)
        XCTAssertEqual(model.state(id: item.id), edited)
    }
}
