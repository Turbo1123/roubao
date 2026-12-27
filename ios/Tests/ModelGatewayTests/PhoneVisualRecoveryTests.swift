import XCTest
import AgentRunKit
@testable import RoubaoModel

final class PhoneVisualRecoveryTests: XCTestCase {
    private let folder = PhoneVisualTarget(target: "folder", left: 0.3, top: 0.7, right: 0.4,
                                           bottom: 0.8, confidence: 0.99, evidenceID: nil)

    func testFifteenIdenticalLookupsDoNotCauseFifteenImageRequestsOrAnAutomaticTap() async throws {
        let harness = PhoneHarnessTests()
        var (config, session, root, calls, callbacks) = harness.setup()
        defer { try? FileManager.default.removeItem(at: root) }
        config.maxSteps = 18
        let target = folder
        callbacks.execute = { [calls] name, _, _ in
            XCTAssertEqual(name, "locate_visual_target")
            await calls.execute()
            return String(decoding: try JSONEncoder().encode(target), as: UTF8.self)
        }
        MockTransport.scripted = (0..<15).map { _ in
            harness.response("locate_visual_target", args: #"{"target":"folder"}"#)
        } + [harness.response("done", args: #"{"summary":"observations only"}"#)]
        _ = try await PhoneHarness.run(prompt: "inspect", config: config, callbacks: callbacks,
                                       checkpointDirectory: root, session: session)
        let body = try PhoneConversationTests().requestBody()
        XCTAssertTrue(body.contains("VISUAL_STALL: 15"))
        XCTAssertTrue(body.contains("VISUAL_TARGET_READY"))
        XCTAssertTrue(body.contains(target.id))
        let counts = await calls.counts()
        XCTAssertEqual(counts.1, 1)
        XCTAssertEqual(MockTransport.requests.count, 16) // All planner turns still ran.
    }

    func testRepeatedObservationStillRequiresOneExplicitTap() async throws {
        let state = PhoneHarnessState()
        let screen = PhoneStallTests().frame()
        _ = await state.observed(screen)
        let (_, _, _, calls, setup) = PhoneHarnessTests().setup()
        var callbacks = setup
        let target = folder
        callbacks.execute = { name, _, _ in
            if name == "locate_visual_target" {
                return String(decoding: try JSONEncoder().encode(target), as: UTF8.self)
            }
            XCTAssertEqual(name, "tap")
            await calls.execute()
            return "ok"
        }
        let tools = PhoneHarness.tools(state: state, callbacks: callbacks)
        let locate = try XCTUnwrap(tools.first { $0.name == "locate_visual_target" })
        let tap = try XCTUnwrap(tools.first { $0.name == "tap_visual_target" })
        for query in ["folder", " folder "] {
            _ = await state.observed(screen)
            _ = try await locate.execute(arguments: Data(#"{"target":"\#(query)"}"#.utf8), context: EmptyContext())
        }
        let before = await calls.counts()
        XCTAssertEqual(before.1, 0)
        let args = Data(#"{"id":"\#(target.id)"}"#.utf8)
        let first = try await tap.execute(arguments: args, context: EmptyContext())
        let replay = try await tap.execute(arguments: args, context: EmptyContext())
        XCTAssertFalse(first.isError)
        XCTAssertTrue(replay.isError)
        let after = await calls.counts()
        XCTAssertEqual(after.1, 1)
        let feedback = await state.context()
        XCTAssertFalse(feedback.contains("VISUAL_TARGET_READY"))
    }

    func testMalformedReplacementRetiresIDBeforeAnyImageRequest() async throws {
        let state = PhoneHarnessState()
        let screen = PhoneStallTests().frame()
        _ = await state.observed(screen)
        let (_, _, _, calls, callbacks) = PhoneHarnessTests().setup()
        let tools = PhoneHarness.tools(state: state, callbacks: callbacks)
        let locate = try XCTUnwrap(tools.first { $0.name == "locate_visual_target" })
        for raw in ["{", "{}", #"{"target":"  "}"#] {
            try await state.storeVisualTarget(folder, frame: screen)
            do {
                _ = try await locate.execute(arguments: Data(raw.utf8), context: EmptyContext())
                XCTFail("Invalid lookup accepted")
            } catch {}
            do {
                _ = try await state.consumeVisualTarget(folder.id)
                XCTFail("Invalid replacement left a usable ID")
            } catch PhoneHarnessError.staleScreen {}
        }
        let counts = await calls.counts()
        XCTAssertEqual(counts.1, 0)
    }

    func testAnswerSwipeOrRotationClearsTarget() async throws {
        let state = PhoneHarnessState()
        let screen = PhoneFrame(data: Data([1]), width: 400, height: 800)
        for change in ["answer", "swipe", "rotation"] {
            _ = await state.observed(screen)
            try await state.storeVisualTarget(folder, frame: screen)
            switch change {
            case "answer": await state.storeAnswer("Open another folder instead")
            case "swipe": await state.attempted("swipe_up", arguments: Data())
            default: _ = await state.observed(PhoneFrame(data: screen.data, width: 800, height: 400))
            }
            _ = await state.observed(screen)
            do {
                _ = try await state.consumeVisualTarget(folder.id)
                XCTFail("Unexpected reuse after \(change)")
            } catch PhoneHarnessError.staleScreen {}
        }
    }

    func testVisualRecoveryDoesNotBypassFinalActionGuard() async throws {
        let state = PhoneHarnessState()
        let target = folder
        let screen = PhoneFrame(data: Data([1]), width: 400, height: 800, text: [
            .init(id: "t1", text: "发送", x: 120, y: 590, width: 40, height: 20, confidence: 1)
        ])
        _ = await state.observed(screen)
        try await state.storeVisualTarget(target, frame: screen)
        _ = await state.observed(screen)
        let (_, _, _, calls, callbacks) = PhoneHarnessTests().setup()
        let tools = PhoneHarness.tools(state: state, callbacks: callbacks)
        let tap = try XCTUnwrap(tools.first { $0.name == "tap_visual_target" })
        let result = try await tap.execute(arguments: Data(#"{"id":"\#(target.id)"}"#.utf8), context: EmptyContext())
        XCTAssertTrue(result.isError)
        let counts = await calls.counts()
        XCTAssertEqual(counts.1, 0)
        let context = await state.context()
        XCTAssertFalse(context.contains("VISUAL_TARGET_READY"))
    }

    func testTwoNoProgressClicksRequireImageGroundingAndResetAfterScreenChange() async {
        let state = PhoneHarnessState(); let screen = PhoneStallTests().frame()
        _ = await state.observed(screen)
        for i in 1...2 {
            await state.attempted("tap_text", arguments: Data(#"{"id":"t1"}"#.utf8)); _ = await state.observed(screen)
            let required = await state.requiresMultimodal(); XCTAssertEqual(required, i == 2)
        }
        let context = await state.context(); XCTAssertTrue(context.contains("MULTIMODAL_RECOVERY_REQUIRED"))
        _ = await state.observed(PhoneStallTests().frame("不同的文件选择页面"))
        let recovered = await state.requiresMultimodal(); XCTAssertFalse(recovered)
    }
    func testTwoUncertainLocatorsRequireImageGroundingWithoutAnyPhoneAction() async {
        let state = PhoneHarnessState()
        await state.locatorFailed(); let first = await state.requiresMultimodal(); XCTAssertFalse(first)
        await state.locatorFailed(); let second = await state.requiresMultimodal(); XCTAssertTrue(second)
        let metrics = await state.metrics(); XCTAssertEqual(metrics.actions, 0)
    }
    func testGroundedTargetIsSingleUseAndRejectsChangedScreen() async throws {
        let state = PhoneHarnessState(); let screen = PhoneStallTests().frame()
        _ = await state.observed(screen)
        let target = PhoneVisualTarget(target: "文件夹图标", left: 0.3, top: 0.7, right: 0.4, bottom: 0.8, confidence: 0.99, evidenceID: nil)
        try await state.storeVisualTarget(target, frame: screen)
        let first = try await state.consumeVisualTarget(target.id); XCTAssertEqual(first.x, 0.35, accuracy: 0.001)
        do { _ = try await state.consumeVisualTarget(target.id); XCTFail("Must not replay target") } catch {}
        try await state.storeVisualTarget(target, frame: screen)
        _ = await state.observed(PhoneStallTests().frame("changed page"))
        do { _ = try await state.consumeVisualTarget(target.id); XCTFail("Must reject stale target") } catch {}
    }
    func testHarnessForcesPrimaryVisualGroundingBeforeAnotherClick() async throws {
        var (config, session, root, calls, callbacks) = PhoneHarnessTests().setup(); config.maxSteps = 10
        defer { try? FileManager.default.removeItem(at: root) }
        callbacks.capture = { PhoneStallTests().frame() }
        let target = PhoneVisualTarget(target: "文件夹图标", left: 0.3, top: 0.7, right: 0.4, bottom: 0.8, confidence: 0.99, evidenceID: nil)
        callbacks.execute = { [calls] name, _, _ in
            if name == "locate_visual_target" { return String(decoding: try JSONEncoder().encode(target), as: UTF8.self) }
            await calls.execute(); return "ok"
        }
        let response = PhoneHarnessTests()
        MockTransport.scripted = [response.response("tap_text", args: #"{"id":"t1"}"#),response.response("tap_text", args: #"{"id":"t1"}"#),
            response.response("tap", args: #"{"x":240,"y":1188}"#), // blocked
            response.response("locate_visual_target", args: #"{"target":"文件夹图标"}"#),
            response.response("tap_visual_target", args: "{\"id\":\"\(target.id)\"}"),
            response.response("tap_visual_target", args: "{\"id\":\"\(target.id)\"}"), // consumed target blocked
            response.response("done", args: #"{"summary":"visual recovery verified"}"#)]
        let result = try await PhoneHarness.run(prompt: "test", config: config, callbacks: callbacks, checkpointDirectory: root, session: session)
        XCTAssertEqual(result, "done: visual recovery verified")
        let count = await calls.counts(); XCTAssertEqual(count.1, 3)
    }
    func testPrimaryGroundingActuallySendsImageWithoutOCRAndRejectsLowConfidence() async throws {
        let (config, session, root, _, _) = PhoneHarnessTests().setup(); defer { try? FileManager.default.removeItem(at: root) }
        let response = PhoneHarnessTests()
        let args = #"{"visible":true,"left":0.3,"top":0.7,"right":0.4,"bottom":0.8,"confidence":0.99,"reason":"icon"}"#
        MockTransport.scripted = [response.response("visual_target", args: args)]
        let frame = PhoneStallTests().frame("PRIVATE_OCR_SENTINEL")
        let result = try await ModelGateway.locateVisualTarget(target: "folder icon", frame: frame, config: config, session: session)
        XCTAssertEqual(result.y, 0.75, accuracy: 0.001)
        let body = try PhoneConversationTests().requestBody()
        XCTAssertTrue(body.contains("image_url")); XCTAssertFalse(body.contains("PRIVATE_OCR_SENTINEL"))
        let bad = try JSONSerialization.jsonObject(with: response.response("visual_target", args: args.replacingOccurrences(of: "0.99", with: "0.4"))) as! [String: Any]
        // response helper wraps the assistant; parse expects its message.
        let message = ((bad["choices"] as! [[String: Any]])[0]["message"] as! [String: Any])
        XCTAssertThrowsError(try PhoneVisualTarget.parse(message, target: "icon", evidenceID: nil))
    }
}
