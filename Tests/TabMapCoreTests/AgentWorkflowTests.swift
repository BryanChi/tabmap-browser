import XCTest
@testable import TabMapCore

final class AgentWorkflowTests: XCTestCase {
    func testDiffShowsWhatAppearedAndWent() {
        let before = ["# Submit your track", "[3] textbox \"Track link\"", "[4] button \"Send\"", "Waiting"]
        let after = ["# Submit your track", "[3] textbox \"Track link\" value=\"x\"", "[4] button \"Send\" (off-screen)", "Thanks! We got it.", "[9] link \"Submit another\""]
        let diff = PageDiff.compute(before: before, after: after)
        XCTAssertEqual(diff, """
        + [3] textbox "Track link" value="x"
        + Thanks! We got it.
        + [9] link "Submit another"
        - [3] textbox "Track link"
        - Waiting
        """)
    }

    func testDiffIsNilWhenOnlyScrolled() {
        XCTAssertNil(PageDiff.compute(before: ["[1] link \"A\"", ""], after: ["[1] link \"A\" (off-screen)"]))
    }

    func testDiffIsCapped() {
        let after = (1...100).map { "line \($0)" }
        let diff = PageDiff.compute(before: [], after: after, maxLines: 5)!
        XCTAssertEqual(diff.components(separatedBy: "\n").count, 6)
        XCTAssertTrue(diff.hasSuffix("… and 95 more changed lines (read_page for all of it)"))
    }

    private let email = WorkflowTarget(role: "textbox", name: "Email", tag: "input", field: "email", type: "email")
    private let submit = WorkflowTarget(role: "button", name: "Submit track", tag: "button", type: "submit")

    func testCompactMergesTyping() {
        let steps = [
            WorkflowStep(action: "type", target: email, value: "me@"),
            WorkflowStep(action: "type", target: email, value: "example.com"),
            WorkflowStep(action: "wait"),
            WorkflowStep(action: "click", target: submit),
        ]
        let out = Workflow.compact(steps)
        XCTAssertEqual(out.map(\.action), ["type", "click"])
        XCTAssertEqual(out[0].value, "me@example.com")
    }

    func testCompactKeepsAClearedRetype() {
        let out = Workflow.compact([WorkflowStep(action: "type", target: email, value: "oops"),
                                    WorkflowStep(action: "type", target: email, value: "me@example.com", flags: ["clear"])])
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].value, "me@example.com")
    }

    func testParametrizeAndFill() {
        let steps = Workflow.parametrize([
            WorkflowStep(action: "open", value: "https://dailyplaylists.com/submit"),
            WorkflowStep(action: "type", target: email, value: "https://open.spotify.com/track/abc"),
            WorkflowStep(action: "type", target: email, value: "Nori — the only one"),
        ], inputs: ["track": "https://open.spotify.com/track/abc", "title": "the only one"])
        XCTAssertEqual(steps[1].value, "{{track}}")
        XCTAssertEqual(steps[2].value, "Nori — {{title}}")
        XCTAssertEqual(try Workflow.fill(steps[2], with: ["title": "Blue hour"]).value, "Nori — Blue hour")
        XCTAssertThrowsError(try Workflow.fill(steps[1], with: [:])) { error in
            XCTAssertEqual(error as? Workflow.FillError, .missing(["track"]))
        }
    }

    func testFinalStepsAskFirst() {
        let steps = Workflow.markConfirmations([
            WorkflowStep(action: "click", target: WorkflowTarget(role: "link", name: "Pricing")),
            WorkflowStep(action: "type", target: email, value: "x"),
            WorkflowStep(action: "click", target: submit),
        ], explicit: nil)
        XCTAssertEqual(steps.map(\.confirm), [false, false, true])
        let chosen = Workflow.markConfirmations(steps, explicit: [2])
        XCTAssertEqual(chosen.map(\.confirm), [false, true, false])
    }

    func testCheckStepsReadAsTickAndUntick() {
        let box = WorkflowTarget(role: "checkbox", name: "I agree")
        XCTAssertEqual(WorkflowStep(action: "check", target: box, value: "true").summary, "tick checkbox \"I agree\"")
        XCTAssertEqual(WorkflowStep(action: "check", target: box, value: "false").summary, "untick checkbox \"I agree\"")
        XCTAssertFalse(WorkflowStep(action: "check", target: box, value: "true").looksFinal)
    }

    func testWorkflowRoundTrips() throws {
        let flow = Workflow(name: "Daily Playlists", site: "dailyplaylists.com", summary: "Submit a track",
                            created: Date(timeIntervalSince1970: 0),
                            steps: [WorkflowStep(action: "click", target: submit, confirm: true)], inputs: ["track"])
        let data = try JSONEncoder().encode([flow])
        XCTAssertEqual(try JSONDecoder().decode([Workflow].self, from: data), [flow])
        XCTAssertEqual(flow.outline, "1. click button \"Submit track\"  [asks first]")
    }

    func testElementGuess() {
        let lines = ["# Sign in", "[1] link \"Forgot password?\"", "[2] textbox \"Email address\"", "[3] button \"Continue\""]
        XCTAssertEqual(ElementGuess.best(lines, for: "the email field"), "[2] textbox \"Email address\"")
        XCTAssertEqual(ElementGuess.best(lines, for: "continue button"), "[3] button \"Continue\"")
        XCTAssertNil(ElementGuess.best(lines, for: "shopping cart"))
    }
}
