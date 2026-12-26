import XCTest

@testable import NanoTeams

/// Handler-level pins: each computer-use tool validates its args and emits the right
/// `.computerUse(action)` signal, or a non-signalling `INVALID_ARGS` error on bad input.
final class ComputerUseHandlersTests: XCTestCase {

    private let context = ToolExecutionContext(
        workFolderRoot: URL(fileURLWithPath: "/tmp"), taskID: 1, runID: 0, roleID: "role")

    private func action(_ result: ToolExecutionResult) -> ComputerUseAction? {
        if case .computerUse(let a)? = result.signal { return a }
        return nil
    }

    // MARK: - screen_capture

    func testScreenCapture_emitsCaptureSignal() async {
        let r = await ScreenCaptureTool().handle(context: context, args: ["target": "Safari", "window_title": "GitHub"])
        XCTAssertFalse(r.isError)
        guard case .capture(let t, let w)? = action(r) else { return XCTFail("expected .capture") }
        XCTAssertEqual(t, "Safari")
        XCTAssertEqual(w, "GitHub")
    }

    func testScreenCapture_missingTarget_defaultsToScreen() async {
        let r = await ScreenCaptureTool().handle(context: context, args: [:])
        guard case .capture(let t, let w)? = action(r) else { return XCTFail("expected .capture") }
        XCTAssertEqual(t, "screen")
        XCTAssertNil(w)
    }

    // MARK: - ui_click

    func testUIClick_emitsClickSignal() async {
        let r = await UIClickTool().handle(context: context, args: ["x": 10, "y": 20])
        guard case .click(let x, let y, let button, let dbl, _)? = action(r) else { return XCTFail("expected .click") }
        XCTAssertEqual(x, 10)
        XCTAssertEqual(y, 20)
        XCTAssertEqual(button, "left")   // default
        XCTAssertFalse(dbl)
    }

    func testUIClick_rightDouble() async {
        let r = await UIClickTool().handle(context: context, args: ["x": 1, "y": 2, "button": "right", "double": true])
        guard case .click(_, _, let button, let dbl, _)? = action(r) else { return XCTFail("expected .click") }
        XCTAssertEqual(button, "right")
        XCTAssertTrue(dbl)
    }

    func testUIClick_missingCoordinate_errorsWithoutSignal() async {
        let r = await UIClickTool().handle(context: context, args: ["x": 10])
        XCTAssertTrue(r.isError)
        XCTAssertNil(r.signal)
    }

    // MARK: - ui_type

    func testUIType_emitsSignal() async {
        let r = await UITypeTool().handle(context: context, args: ["text": "hello"])
        guard case .typeText(let t, _)? = action(r) else { return XCTFail("expected .typeText") }
        XCTAssertEqual(t, "hello")
    }

    func testUIType_emptyText_errorsWithoutSignal() async {
        let r = await UITypeTool().handle(context: context, args: ["text": ""])
        XCTAssertTrue(r.isError)
        XCTAssertNil(r.signal)
    }

    // MARK: - ui_key

    func testUIKey_emitsSignal() async {
        let r = await UIKeyTool().handle(context: context, args: ["keys": "cmd+s"])
        guard case .pressKey(let k, _)? = action(r) else { return XCTFail("expected .pressKey") }
        XCTAssertEqual(k, "cmd+s")
    }

    func testUIKey_missing_errorsWithoutSignal() async {
        let r = await UIKeyTool().handle(context: context, args: [:])
        XCTAssertTrue(r.isError)
        XCTAssertNil(r.signal)
    }

    // MARK: - ui_scroll

    func testUIScroll_defaultsDeltasToZero() async {
        let r = await UIScrollTool().handle(context: context, args: ["x": 5, "y": 6])
        guard case .scroll(let x, let y, let dx, let dy, _)? = action(r) else { return XCTFail("expected .scroll") }
        XCTAssertEqual(x, 5)
        XCTAssertEqual(y, 6)
        XCTAssertEqual(dx, 0)
        XCTAssertEqual(dy, 0)
    }

    // MARK: - T3 & T26 strict validation & schema parity

    func testScreenCaptureSchema_targetIsOptional() {
        XCTAssertEqual(ScreenCaptureTool.schema.parameters.required ?? [], [])
    }

    func testUIClick_unknownButton_refusesInsteadOfDefaultingToLeft() async {
        let middle = await UIClickTool().handle(context: context, args: ["x": 10, "y": 20, "button": "middle"])
        XCTAssertTrue(middle.isError, middle.outputJSON)
        XCTAssertNil(middle.signal)
        XCTAssertTrue(middle.outputJSON.contains("INVALID_ARGS"), middle.outputJSON)
        XCTAssertTrue(middle.outputJSON.contains("left, right"), middle.outputJSON)

        let paddedRight = await UIClickTool().handle(context: context, args: ["x": 10, "y": 20, "button": " RIGHT "])
        guard case .click(_, _, let button, _, _)? = action(paddedRight) else {
            return XCTFail("expected .click, got \(paddedRight.outputJSON)")
        }
        XCTAssertEqual(button, "right")
    }

    func testUITypeAndUIKey_distinguishEmptyFromMissing_andIgnoreRawInput() async {
        let missingType = await UITypeTool().handle(context: context, args: [:])
        XCTAssertTrue(missingType.isError)
        XCTAssertTrue(missingType.outputJSON.contains("Missing required argument: text"), missingType.outputJSON)

        let emptyType = await UITypeTool().handle(context: context, args: ["text": ""])
        XCTAssertTrue(emptyType.isError)
        XCTAssertTrue(emptyType.outputJSON.contains("must not be empty"), emptyType.outputJSON)
        XCTAssertFalse(emptyType.outputJSON.contains("Missing required"), emptyType.outputJSON)

        let rawType = await UITypeTool().handle(context: context, args: [ToolRuntime.rawInputKey: "hello"])
        XCTAssertTrue(rawType.isError)
        XCTAssertNil(rawType.signal)

        let missingKey = await UIKeyTool().handle(context: context, args: [:])
        XCTAssertTrue(missingKey.isError)
        XCTAssertTrue(missingKey.outputJSON.contains("Missing required argument: keys"), missingKey.outputJSON)

        let emptyKey = await UIKeyTool().handle(context: context, args: ["keys": ""])
        XCTAssertTrue(emptyKey.isError)
        XCTAssertTrue(emptyKey.outputJSON.contains("must not be empty"), emptyKey.outputJSON)
        XCTAssertFalse(emptyKey.outputJSON.contains("Missing required"), emptyKey.outputJSON)

        let rawKey = await UIKeyTool().handle(context: context, args: [ToolRuntime.rawInputKey: "return"])
        XCTAssertTrue(rawKey.isError)
        XCTAssertNil(rawKey.signal)
    }

    func testUIClick_nonStringButton_refusesWithTypeDetail() async {
        let numeric = await UIClickTool().handle(context: context, args: ["x": 10, "y": 20, "button": 123])
        XCTAssertTrue(numeric.isError, numeric.outputJSON)
        XCTAssertNil(numeric.signal)
        XCTAssertTrue(numeric.outputJSON.contains("INVALID_ARGS"), numeric.outputJSON)
        XCTAssertTrue(numeric.outputJSON.contains("must be a string"), numeric.outputJSON)
        XCTAssertTrue(numeric.outputJSON.contains("button"), numeric.outputJSON)

        XCTAssertThrowsError(
            try ComputerUseArguments.action(
                canonicalName: ToolNames.uiClick,
                args: ["x": 10, "y": 20, "button": true])
        ) { error in
            let message = (error as? ToolArgumentError)?.localizedDescription ?? ""
            XCTAssertTrue(message.contains("button"), message)
            XCTAssertTrue(message.contains("must be a string"), message)
        }
    }

    func testUITypeAndUIKey_nonStringValues_refuseWithTypeDetail() async {
        let numericType = await UITypeTool().handle(context: context, args: ["text": 42])
        XCTAssertTrue(numericType.isError, numericType.outputJSON)
        XCTAssertNil(numericType.signal)
        XCTAssertTrue(numericType.outputJSON.contains("INVALID_ARGS"), numericType.outputJSON)
        XCTAssertTrue(numericType.outputJSON.contains("must be a string"), numericType.outputJSON)
        XCTAssertFalse(numericType.outputJSON.contains("Missing required"), numericType.outputJSON)

        let arrayKeys = await UIKeyTool().handle(context: context, args: ["keys": ["return"]])
        XCTAssertTrue(arrayKeys.isError, arrayKeys.outputJSON)
        XCTAssertNil(arrayKeys.signal)
        XCTAssertTrue(arrayKeys.outputJSON.contains("INVALID_ARGS"), arrayKeys.outputJSON)
        XCTAssertTrue(arrayKeys.outputJSON.contains("must be a string"), arrayKeys.outputJSON)
        XCTAssertFalse(arrayKeys.outputJSON.contains("Missing required"), arrayKeys.outputJSON)
    }
}
