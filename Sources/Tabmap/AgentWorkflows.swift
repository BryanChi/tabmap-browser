import AppKit
import WebKit
import TabMapCore
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Ways for Claude to get more done per call, so tasks are faster and cheaper:
/// - Every action reports what changed on the page (PageDiff), so Claude rarely has to read it again.
/// - run_steps and fill_form do several actions in one call.
/// - A task done once can be recorded and replayed (record_workflow, run_workflow). Replay finds each
///   element again by what it is (role, name, field), and stops before anything that sends or submits
///   until Claude has asked the person.
/// - find_element and ask_page use the Mac's on-device model for small questions about a page.
@MainActor
final class AgentWorkflowStore {
    static let shared = AgentWorkflowStore()

    struct Recording {
        var name: String
        var steps: [WorkflowStep]
    }

    struct PendingRun {
        var workflow: Workflow
        var next: Int
        var inputs: [String: String]
        var tab: TabID
        var log: [String]
    }

    private(set) var recording: Recording?
    var pending: [String: PendingRun] = [:]
    private var cache: [Workflow]?

    private var fileURL: URL {
        ProfileContext.current.dataDirectory.appendingPathComponent("agent-workflows.json")
    }

    var workflows: [Workflow] {
        if let cache { return cache }
        let loaded = (try? Data(contentsOf: fileURL)).flatMap { data -> [Workflow]? in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode([Workflow].self, from: data)
        } ?? []
        cache = loaded
        return loaded
    }

    func workflow(named name: String) -> Workflow? {
        workflows.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func save(_ workflow: Workflow) throws {
        var all = workflows.filter { $0.name.caseInsensitiveCompare(workflow.name) != .orderedSame }
        all.append(workflow)
        try write(all)
    }

    func delete(_ name: String) throws -> Bool {
        let all = workflows
        let kept = all.filter { $0.name.caseInsensitiveCompare(name) != .orderedSame }
        guard kept.count != all.count else { return false }
        try write(kept)
        return true
    }

    private func write(_ all: [Workflow]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(all).write(to: fileURL, options: .atomic)
        cache = all
    }

    func startRecording(_ name: String, first: WorkflowStep?) {
        recording = Recording(name: name, steps: first.map { [$0] } ?? [])
    }

    func note(_ step: WorkflowStep) {
        recording?.steps.append(step)
    }

    func stopRecording() -> Recording? {
        defer { recording = nil }
        return recording
    }
}

extension AgentTools {
    static let actionTools: Set<String> = ["go", "click", "hover", "type_text", "press_key", "scroll", "select_option", "wait_for"]

    // MARK: Actions, recorded when a recording is on

    /// One page action by tool name. Steps of run_steps and fill_form come through here too, so a
    /// recording catches them.
    func perform(_ name: String, _ args: [String: Any]) async throws -> String {
        let store = AgentWorkflowStore.shared
        var target: WorkflowTarget?
        if store.recording != nil, ["click", "hover", "type_text", "select_option"].contains(name), args["ref"] != nil {
            target = try? await describeTarget(args)
        }
        let result: String
        switch name {
        case "go": result = try await go(args)
        case "click": result = try await click(args, hoverOnly: false)
        case "hover": result = try await click(args, hoverOnly: true)
        case "type_text": result = try await typeText(args)
        case "press_key": result = try await pressKey(args)
        case "scroll": result = try await scroll(args)
        case "select_option": result = try await selectOption(args)
        case "wait_for": result = try await waitFor(args)
        default: throw Failure.message("Unknown action: \(name)")
        }
        if store.recording != nil, var step = recordedStep(name, args, target: target) {
            // A checkbox is remembered by the state it was left in, so a replay never flips it the wrong way.
            if name == "click", let role = target?.role, Self.toggleRoles.contains(role),
               let state = try? await checkedState(args) {
                step = WorkflowStep(action: "check", target: target, value: state ? "true" : "false")
            }
            store.note(step)
        }
        return result
    }

    private func recordedStep(_ name: String, _ args: [String: Any], target: WorkflowTarget?) -> WorkflowStep? {
        func flag(_ key: String) -> Bool { args[key] as? Bool ?? false }
        switch name {
        case "go": return WorkflowStep(action: "go", value: args["action"] as? String ?? "")
        case "click": return WorkflowStep(action: "click", target: target, flags: flag("double") ? ["double"] : [])
        case "hover": return WorkflowStep(action: "hover", target: target)
        case "type_text":
            var flags: [String] = []
            if flag("clear") { flags.append("clear") }
            if flag("submit") { flags.append("submit") }
            return WorkflowStep(action: "type", target: target, value: args["text"] as? String ?? "", flags: flags)
        case "press_key": return WorkflowStep(action: "press", value: args["key"] as? String ?? "")
        case "select_option": return WorkflowStep(action: "select", target: target, value: args["option"] as? String ?? "")
        case "wait_for":
            if let gone = args["gone"] as? String, !gone.isEmpty { return WorkflowStep(action: "wait", value: gone, flags: ["gone"]) }
            return WorkflowStep(action: "wait", value: args["text"] as? String ?? "")
        default: return nil  // Scrolling is redone as needed on replay.
        }
    }

    static let toggleRoles: Set<String> = ["checkbox", "radio", "switch", "menuitemcheckbox"]

    /// Whether the checkbox (or radio button, or switch) behind a ref is on now.
    private func checkedState(_ args: [String: Any]) async throws -> Bool? {
        let page = try await prepare(try targetID(args))
        let ref: Int
        switch parseRef(args["ref"]) {
        case .dom(let n)?: ref = n
        default:
            guard let target = try? await describeTarget(args) else { return nil }
            let wanted: [String: Any] = ["role": target.role, "name": target.name, "tag": target.tag, "id": target.id,
                                         "field": target.field, "placeholder": target.placeholder, "type": target.type]
            guard let found = try await js(Self.resolveScript, ["t": wanted, "wait": 0], in: page.view) as? [String: Any],
                  let n = found["ref"] as? Int else { return nil }
            ref = n
        }
        return try await js(Self.checkedScript, ["ref": ref], in: page.view) as? Bool
    }

    static let checkedScript = """
        const el = elOf(args.ref);
        if (!el) return null;
        return typeof el.checked === 'boolean' ? el.checked : el.getAttribute('aria-checked') === 'true';
        """

    /// open_url, with its address remembered when a recording is on.
    func openURLRecorded(_ args: [String: Any]) async throws -> String {
        let result = try await openURL(args)
        if AgentWorkflowStore.shared.recording != nil, let raw = args["url"] as? String {
            let url = currentTab.flatMap { BrowserStore.shared.page(for: $0)?.webView.url?.absoluteString } ?? raw
            AgentWorkflowStore.shared.note(WorkflowStep(action: "open", value: url))
        }
        return result
    }

    /// What the element behind a ref is, to find it again on a later visit.
    private func describeTarget(_ args: [String: Any]) async throws -> WorkflowTarget? {
        let page = try await prepare(try targetID(args))
        var call: [String: Any] = [:]
        switch parseRef(args["ref"]) {
        case .dom(let ref)?: call["ref"] = ref
        case .ax?:
            let target = try await findTarget(args, in: page)
            call["x"] = target.x
            call["y"] = target.y
        case nil: return nil
        }
        guard let info = try await js(Self.describeScript, call, in: page.view) as? [String: Any] else { return nil }
        func s(_ key: String) -> String { info[key] as? String ?? "" }
        return WorkflowTarget(role: s("role"), name: s("name"), tag: s("tag"), id: s("id"), field: s("field"),
                              placeholder: s("placeholder"), type: s("type"))
    }

    // MARK: What changed

    /// The page as read_page's HTML reading sees it, line by line, for comparing before and after.
    private func snapshot(_ id: TabID) async -> (url: URL?, lines: [String])? {
        guard let page = try? await prepare(id),
              let result = try? await js(Self.readScript, ["maxChars": 60000, "interactiveOnly": false], in: page.view) as? [String: Any],
              let text = result["text"] as? String else { return nil }
        let lines = text.components(separatedBy: "\n").enumerated().filter { index, line in
            !(index < 3 && (line.hasPrefix("Title: ") || line.hasPrefix("URL: ") || line.hasPrefix("Viewport ")))
        }.map(\.element)
        return (page.view.url, lines)
    }

    private func changeReport(_ id: TabID, since before: (url: URL?, lines: [String])) async -> String {
        guard let after = await snapshot(id) else { return "" }
        if after.url != before.url {
            let top = after.lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.prefix(30)
            return "\n\nNow on a new page (tab \(shortID(id))). Its start:\n" + top.joined(separator: "\n")
                + (after.lines.count > 30 ? "\n… (read_page for the rest)" : "")
        }
        guard let diff = PageDiff.compute(before: before.lines, after: after.lines) else {
            return "\n\nNothing changed on the page in tab \(shortID(id))."
        }
        return "\n\nWhat changed on the page (+ new, - gone):\n" + diff
    }

    /// A page action, followed by what it changed, unless report_changes is false.
    func performReporting(_ name: String, _ args: [String: Any]) async throws -> String {
        guard args["report_changes"] as? Bool ?? (name != "scroll"), let id = try? targetID(args),
              let before = await snapshot(id) else {
            return try await perform(name, args)
        }
        let result = try await perform(name, args)
        return result + (await changeReport(id, since: before))
    }

    // MARK: Several actions in one call

    static let stepNames: [String: String] = [
        "click": "click", "hover": "hover", "type": "type_text", "type_text": "type_text", "press": "press_key",
        "press_key": "press_key", "select": "select_option", "select_option": "select_option", "scroll": "scroll",
        "wait": "wait_for", "wait_for": "wait_for", "go": "go",
    ]

    /// Runs steps in order in one tab, then reports what changed once. Stops at the first failure
    /// (unless told not to), and always at a hand-over to the person or Stop.
    private func runBatch(_ steps: [[String: Any]], tabArgs: [String: Any], stopOnError: Bool) async throws -> Outcome {
        guard !steps.isEmpty else { throw Failure.message("Give at least one step.") }
        guard steps.count <= 50 else { throw Failure.message("At most 50 steps per call.") }
        let id = try targetID(tabArgs)
        let before = await snapshot(id)
        var log: [String] = []
        var failed = false
        var refusal: String?
        for (index, step) in steps.enumerated() {
            guard let raw = step["action"] as? String, let name = Self.stepNames[raw.lowercased()] else {
                log.append("\(index + 1). ✗ unknown action \(step["action"] ?? "none")")
                failed = true
                if stopOnError { break } else { continue }
            }
            var args = step
            args["tab"] = id.uuidString
            // A step's own "action" is the step kind; `go` takes back/forward/reload from "to".
            args["action"] = name == "go" ? (step["to"] ?? step["value"] ?? "") : nil
            do {
                let result = try await perform(name, args)
                log.append("\(index + 1). ✓ \(result.prefix(220))")
            } catch AgentControl.Refusal.stopped {
                throw AgentControl.Refusal.stopped
            } catch AgentControl.Refusal.needsYou(let reason) {
                log.append("\(index + 1). ⏸ Paused: \(reason).")
                refusal = reason
                break
            } catch Failure.message(let message) {
                log.append("\(index + 1). ✗ \(message)")
                failed = true
                if stopOnError { break }
            }
        }
        let done = log.count
        if done < steps.count { log.append("Steps \(done + 1)–\(steps.count) were not run.") }
        var body = log.joined(separator: "\n")
        if let before { body += await changeReport(id, since: before) }
        if refusal != nil {
            body += "\n\nThe user has been sent a notification and will handle it themselves. Do not try to get past it. Call wait_for_user, then carry on."
        }
        return Outcome(content: [["type": "text", "text": body]], isError: failed || refusal != nil)
    }

    func runSteps(_ args: [String: Any]) async throws -> Outcome {
        guard let steps = args["steps"] as? [[String: Any]] else { throw Failure.message("Give steps: a list of {action, …}.") }
        return try await runBatch(steps, tabArgs: args, stopOnError: args["stop_on_error"] as? Bool ?? true)
    }

    /// Fills each field the way its kind needs (typing, a drop-down, a checkbox), then optionally clicks submit.
    func fillForm(_ args: [String: Any]) async throws -> Outcome {
        guard let fields = args["fields"] as? [[String: Any]], !fields.isEmpty else {
            throw Failure.message("Give fields: a list of {ref, value}.")
        }
        let page = try await prepare(try targetID(args))
        var steps: [[String: Any]] = []
        for field in fields {
            guard let ref = field["ref"] else { continue }
            let value = field["value"].map { "\($0)" } ?? ""
            var kind = "textbox"
            var checked: Bool?
            if case .dom(let n)? = parseRef(ref),
               let info = try? await js("""
                    const el = elOf(args.ref);
                    if (!el) return null;
                    return { role: roleOf(el) || '', checked: typeof el.checked === 'boolean' ? el.checked : el.getAttribute('aria-checked') === 'true' };
                    """, ["ref": n], in: page.view) as? [String: Any] {
                kind = info["role"] as? String ?? kind
                checked = info["checked"] as? Bool
            }
            switch kind {
            case "select":
                steps.append(["action": "select", "ref": ref, "option": value])
            case "checkbox", "radio", "switch", "menuitemcheckbox":
                let want = ["true", "yes", "on", "1", "checked", "x"].contains(value.lowercased())
                if kind == "radio" ? (checked != true) : (checked != want) { steps.append(["action": "click", "ref": ref]) }
            default:
                steps.append(["action": "type", "ref": ref, "text": value, "clear": true])
            }
        }
        if let submit = args["submit_ref"] { steps.append(["action": "click", "ref": submit]) }
        return try await runBatch(steps, tabArgs: args, stopOnError: true)
    }

    // MARK: Workflows

    func recordWorkflow(_ args: [String: Any]) async throws -> String {
        guard let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            throw Failure.message("Give the workflow a name.")
        }
        var first: WorkflowStep?
        if args["start_here"] as? Bool ?? true, let id = try? targetID(args),
           let url = BrowserStore.shared.page(for: id)?.webView.url ?? BrowserStore.shared.map.tab(id)?.url {
            first = WorkflowStep(action: "open", value: url.absoluteString)
        }
        AgentWorkflowStore.shared.startRecording(name, first: first)
        return "Recording “\(name)”\(first.map { ", starting at \($0.value)" } ?? ""). Do the task with the usual tools (open_url, click, type_text, run_steps, fill_form…); then call save_workflow. Typed text you want to change from run to run goes in save_workflow's inputs."
    }

    func saveWorkflow(_ args: [String: Any]) throws -> String {
        let store = AgentWorkflowStore.shared
        if args["discard"] as? Bool == true {
            _ = store.stopRecording()
            return "Recording thrown away."
        }
        guard let recording = store.stopRecording() else { throw Failure.message("Nothing is being recorded. Call record_workflow first.") }
        let name = (args["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? recording.name
        let inputs = (args["inputs"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
        var steps = Workflow.compact(recording.steps)
        guard !steps.isEmpty else { throw Failure.message("The recording has no steps.") }
        steps = Workflow.parametrize(steps, inputs: inputs)
        let explicit = (args["confirm_steps"] as? [Any])?.compactMap { int($0) }
        steps = Workflow.markConfirmations(steps, explicit: explicit)
        let site = steps.first(where: { $0.action == "open" }).flatMap { URL(string: $0.value)?.host } ?? ""
        let workflow = Workflow(name: name, site: site, summary: args["description"] as? String ?? "", created: Date(),
                                steps: steps, inputs: inputs.keys.sorted())
        try store.save(workflow)
        let unused = inputs.keys.filter { key in !steps.contains { $0.value.contains("{{\(key)}}") } }
        return "Saved “\(name)” (\(steps.count) steps)\(inputs.isEmpty ? "" : ", inputs: \(workflow.inputs.joined(separator: ", "))"):\n\(workflow.outline)"
            + (unused.isEmpty ? "" : "\nNote: these inputs' values were never typed, so they do nothing: \(unused.joined(separator: ", ")).")
            + "\nSteps marked [asks first] pause run_workflow until you continue_workflow; ask the user before continuing."
    }

    func listWorkflows() -> String {
        let all = AgentWorkflowStore.shared.workflows
        if all.isEmpty { return "No saved workflows. Do a task once with record_workflow on, then save_workflow." }
        return all.sorted { $0.name < $1.name }.map { flow in
            "“\(flow.name)” — \(flow.site), \(flow.steps.count) steps" + (flow.inputs.isEmpty ? "" : ", inputs: \(flow.inputs.joined(separator: ", "))")
                + (flow.summary.isEmpty ? "" : ". \(flow.summary)") + "\n" + flow.outline
        }.joined(separator: "\n\n")
    }

    func deleteWorkflow(_ args: [String: Any]) throws -> String {
        guard let name = args["name"] as? String else { throw Failure.message("Give the workflow's name.") }
        return try AgentWorkflowStore.shared.delete(name) ? "Deleted “\(name)”." : "No workflow is called “\(name)”."
    }

    func runWorkflow(_ args: [String: Any]) async throws -> Outcome {
        guard let name = args["name"] as? String, let workflow = AgentWorkflowStore.shared.workflow(named: name) else {
            throw Failure.message("No workflow is called “\(args["name"] as? String ?? "")”. Use list_workflows.")
        }
        let inputs = (args["inputs"] as? [String: Any] ?? [:]).mapValues { "\($0)" }
        let missing = workflow.inputs.filter { inputs[$0] == nil }
        guard missing.isEmpty else { throw Failure.message("Give inputs for: \(missing.joined(separator: ", ")).") }
        var start = 0
        var log: [String] = []
        let tab: TabID
        if args["tab"] == nil, let first = workflow.steps.first, first.action == "open" {
            let url = try Workflow.fill(first, with: inputs).value
            _ = try await openURL(["url": url, "background": args["background"] as? Bool ?? true])
            guard let opened = currentTab else { throw Failure.message("Tabmap couldn't open a tab.") }
            tab = opened
            log.append("1. ✓ opened \(url) in tab \(shortID(tab))")
            start = 1
        } else {
            tab = try targetID(args)
        }
        let run = AgentWorkflowStore.PendingRun(workflow: workflow, next: start, inputs: inputs, tab: tab, log: log)
        return try await resume(run, runID: String(UUID().uuidString.prefix(6)).lowercased(),
                                askFirst: args["confirm"] as? Bool ?? true, approved: nil)
    }

    func continueWorkflow(_ args: [String: Any]) async throws -> Outcome {
        let store = AgentWorkflowStore.shared
        let given = (args["run_id"] as? String)?.lowercased()
        guard let runID = given ?? store.pending.keys.first, var run = store.pending[runID] else {
            throw Failure.message("No paused workflow run\(given.map { " has the id \($0)" } ?? ""). Use run_workflow.")
        }
        store.pending[runID] = nil
        if args["stop"] as? Bool == true { return Outcome(content: [["type": "text", "text": "Stopped that run. The tab stays as it is."]], isError: false) }
        if args["skip"] as? Bool == true {
            run.log.append("\(run.next + 1). – skipped")
            run.next += 1
        }
        return try await resume(run, runID: runID, askFirst: true, approved: run.next)
    }

    private func resume(_ start: AgentWorkflowStore.PendingRun, runID: String, askFirst: Bool, approved: Int?) async throws -> Outcome {
        var run = start
        let before = await snapshot(run.tab)
        currentTab = run.tab
        let steps = run.workflow.steps
        func paused(_ message: String, error: Bool) async -> Outcome {
            AgentWorkflowStore.shared.pending[runID] = run
            var body = "Workflow “\(run.workflow.name)”, run \(runID), tab \(shortID(run.tab)):\n" + run.log.joined(separator: "\n") + "\n\n" + message
            if let before { body += await changeReport(run.tab, since: before) }
            return Outcome(content: [["type": "text", "text": body]], isError: error)
        }
        while run.next < steps.count {
            let index = run.next
            let step = steps[index]
            if step.confirm && askFirst && approved != index {
                return await paused("Paused before step \(index + 1): \(step.summary). It sends or submits something, so ask the user first. If they agree, call continue_workflow with run_id \(runID); stop: true ends the run here.", error: false)
            }
            do {
                let filled = try Workflow.fill(step, with: run.inputs)
                let result = try await execute(filled, tab: run.tab)
                run.log.append("\(index + 1). ✓ \(filled.summary) — \(result.prefix(160))")
                run.next += 1
            } catch AgentControl.Refusal.stopped {
                throw AgentControl.Refusal.stopped
            } catch AgentControl.Refusal.needsYou(let reason) {
                return await paused("Paused at step \(index + 1) (\(step.summary)): \(reason). The user has been notified. Call wait_for_user, then continue_workflow with run_id \(runID).", error: true)
            } catch Failure.message(let message) {
                return await paused("Step \(index + 1) (\(step.summary)) failed: \(message). Do this step by hand in tab \(shortID(run.tab)) and call continue_workflow with run_id \(runID) and skip: true, or stop: true.", error: true)
            } catch Workflow.FillError.missing(let names) {
                return await paused("Step \(index + 1) needs inputs: \(names.joined(separator: ", ")).", error: true)
            }
        }
        var body = "Workflow “\(run.workflow.name)” done in tab \(shortID(run.tab)):\n" + run.log.joined(separator: "\n")
        if let before { body += await changeReport(run.tab, since: before) }
        return Outcome(content: [["type": "text", "text": body]], isError: false)
    }

    /// One recorded step, on the page as it is now: the element is found again by what it is.
    private func execute(_ step: WorkflowStep, tab: TabID) async throws -> String {
        var args: [String: Any] = ["tab": tab.uuidString]
        if let target = step.target {
            let page = try await prepare(tab)
            let wanted: [String: Any] = ["role": target.role, "name": target.name, "tag": target.tag, "id": target.id,
                                         "field": target.field, "placeholder": target.placeholder, "type": target.type]
            let found = try await js(Self.resolveScript, ["t": wanted, "wait": 8000], in: page.view) as? [String: Any]
            guard let ref = found?["ref"] as? Int else {
                throw Failure.message("couldn't find \(target.summary) on the page (the site may have changed)")
            }
            args["ref"] = ref
        }
        switch step.action {
        case "open": return try await openURL(["url": step.value, "new_tab": false, "tab": tab.uuidString])
        case "click":
            args["double"] = step.flags.contains("double")
            return try await click(args, hoverOnly: false)
        case "hover": return try await click(args, hoverOnly: true)
        case "check":
            let want = step.value != "false"
            let page = try await prepare(tab)
            let now = try await js(Self.checkedScript, ["ref": args["ref"] ?? 0], in: page.view) as? Bool
            if now == want { return "Already \(want ? "ticked" : "unticked"); left as it is." }
            return try await click(args, hoverOnly: false)
        case "type":
            args["text"] = step.value
            args["clear"] = step.flags.contains("clear") || step.target != nil
            args["submit"] = step.flags.contains("submit")
            return try await typeText(args)
        case "select":
            args["option"] = step.value
            return try await selectOption(args)
        case "press":
            args["key"] = step.value
            return try await pressKey(args)
        case "wait":
            args[step.flags.contains("gone") ? "gone" : "text"] = step.value
            args["seconds"] = 20
            return try await waitFor(args)
        case "go":
            args["action"] = step.value
            return try await go(args)
        default:
            throw Failure.message("unknown step \(step.action)")
        }
    }

    // MARK: On-device model

    static var localModelAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) { return SystemLanguageModel.default.availability == .available }
        #endif
        return false
    }

    private func askLocalModel(instructions: String, prompt: String, maxTokens: Int) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard SystemLanguageModel.default.availability == .available else { return nil }
            let session = LanguageModelSession(instructions: instructions)
            let options = GenerationOptions(temperature: 0.1, maximumResponseTokens: maxTokens)
            return try? await session.respond(to: prompt, options: options).content
        }
        #endif
        return nil
    }

    /// The page's elements as read_page prints them (HTML reading, so refs are plain numbers).
    private func elementLines(_ page: Page) async throws -> [String] {
        let result = try await js(Self.readScript, ["maxChars": 30000, "interactiveOnly": true], in: page.view) as? [String: Any]
        return (result?["text"] as? String ?? "").components(separatedBy: "\n").filter { $0.hasPrefix("[") }
    }

    func findElement(_ args: [String: Any]) async throws -> String {
        guard let description = args["description"] as? String, !description.isEmpty else {
            throw Failure.message("Describe the element, like “the email field” or “the Submit button”.")
        }
        let page = try await prepare(try targetID(args))
        try begin("Finding \(description)", page)
        let lines = try await elementLines(page)
        guard !lines.isEmpty else { throw Failure.message("The page has no elements to act on.") }
        // The model's window is small: the first few hundred elements fit.
        var listed: [String] = []
        var size = 0
        for line in lines where size + line.count < 9000 {
            listed.append(line)
            size += line.count + 1
        }
        if let answer = await askLocalModel(
            instructions: "You pick the one element of a web page that matches a description. The elements are listed one per line, each starting with its number in brackets. Reply with only that number, or 0 if none matches.",
            prompt: "Description: \(description)\n\nElements:\n" + listed.joined(separator: "\n"), maxTokens: 8),
           let number = Int(answer.trimmingCharacters(in: CharacterSet.decimalDigits.inverted)), number > 0,
           let line = lines.first(where: { $0.hasPrefix("[\(number)]") }) {
            return "\(line)\n(Picked by the Mac's on-device model; use the number with click, type_text and so on.)"
        }
        if let line = ElementGuess.best(lines, for: description) {
            return "\(line)\n(Best word match\(Self.localModelAvailable ? "" : "; the on-device model isn't available on this Mac"). Check it fits before acting.)"
        }
        throw Failure.message("Nothing on the page matches “\(description)”. Try read_page with find.")
    }

    func askPage(_ args: [String: Any]) async throws -> String {
        guard let question = args["question"] as? String, !question.isEmpty else { throw Failure.message("Give a question.") }
        guard Self.localModelAvailable else {
            throw Failure.message("The Mac's on-device model isn't available (it needs Apple Intelligence on macOS 26). Use read_page with find instead.")
        }
        let page = try await prepare(try targetID(args))
        try begin("Reading the page on this Mac", page)
        let result = try await js(Self.readScript, ["maxChars": 9000, "interactiveOnly": false], in: page.view) as? [String: Any]
        let text = result?["text"] as? String ?? ""
        guard let answer = await askLocalModel(
            instructions: "You answer questions about one web page, using only the page text given. Be brief: a few words or one sentence. If the page text doesn't say, reply exactly: not on the page.",
            prompt: "Page:\n\(text)\n\nQuestion: \(question)", maxTokens: 120) else {
            throw Failure.message("The on-device model didn't answer. Use read_page with find instead.")
        }
        let cut = text.count >= 8900 ? " Only the first part of a long page was read." : ""
        return answer.trimmingCharacters(in: .whitespacesAndNewlines) + "\n(Answered by the Mac's on-device model from the page text.\(cut) Check anything important with read_page.)"
    }

    // MARK: Tool list

    static func withChangeReports(_ tools: [[String: Any]]) -> [[String: Any]] {
        tools.map { tool in
            guard let name = tool["name"] as? String, actionTools.contains(name), name != "scroll",
                  var schema = tool["inputSchema"] as? [String: Any],
                  var properties = schema["properties"] as? [String: Any] else { return tool }
            properties["report_changes"] = ["type": "boolean", "description": "Say what changed on the page afterwards (new and gone lines, with refs). Default true."]
            schema["properties"] = properties
            var out = tool
            out["inputSchema"] = schema
            return out
        }
    }

    static let workflowDefinitions: [[String: Any]] = [
        pageTool("run_steps", "Do several actions in one call, in order, in one tab: like clicking through a menu or filling and sending a form. Stops at the first failure and at anything that needs the user. Returns each step's result and what changed on the page.",
                 ["steps": ["type": "array", "description": "Each step: {action: click|hover|type|press|select|scroll|wait|go, …the same arguments as that tool (ref, text, clear, submit, key, option, direction, amount, gone, seconds); go uses to: back|forward|reload}.", "items": ["type": "object"]] as [String: Any],
                  "stop_on_error": ["type": "boolean", "description": "Default true."]], required: ["steps"]),
        pageTool("fill_form", "Fill a whole form in one call: text fields are typed into (replacing what is there), drop-downs chosen, checkboxes and radio buttons set. Use refs from read_page. Optionally click a submit button at the end; ask the user before submitting anything that sends, buys or posts.",
                 ["fields": ["type": "array", "description": "{ref, value}; for checkboxes value is true or false.", "items": ["type": "object"]] as [String: Any],
                  "submit_ref": refParam], required: ["fields"]),
        pageTool("record_workflow", "Start recording a task so it can be replayed later without working through each step again. Do the task with the usual tools, then save_workflow. By default the recording starts at the page your current tab (or `tab`) is on.",
                 ["name": ["type": "string"], "start_here": ["type": "boolean", "description": "Begin with the current page's address. Default true."]], required: ["name"]),
        tool("save_workflow", "Stop recording and save the workflow. Values you typed that change from run to run become inputs: give each a name and the value you typed, e.g. {\"track_link\": \"https://open.spotify.com/track/…\"}. Steps that send or submit are marked to ask first.",
             ["name": ["type": "string", "description": "Default: the name given to record_workflow."],
              "description": ["type": "string"],
              "inputs": ["type": "object", "description": "Input name → the value you typed for it while recording."],
              "confirm_steps": ["type": "array", "items": ["type": "integer"], "description": "Step numbers that must wait for the user's yes. Default: the ones that look like a final submit."] as [String: Any],
              "discard": ["type": "boolean", "description": "Throw the recording away instead."]]),
        tool("list_workflows", "List saved workflows with their steps and inputs.", [:]),
        tool("delete_workflow", "Delete a saved workflow.", ["name": ["type": "string"]], required: ["name"]),
        tool("run_workflow", "Replay a saved workflow with new inputs. If it starts by opening a page, that opens in a new background tab (unless `tab` is given). Each element is found again by its role, name and field, so changes on the site are tolerated. It pauses before steps marked to ask first (a final submit): ask the user, then continue_workflow.",
             ["name": ["type": "string"], "inputs": ["type": "object"], "tab": tabParam,
              "background": ["type": "boolean", "description": "Open the first page out of sight. Default true."],
              "confirm": ["type": "boolean", "description": "Pause before submit steps. Default true; only set false if the user said to submit without asking."]], required: ["name"]),
        tool("continue_workflow", "Carry on a paused workflow run: after the user agreed to a submit step, after wait_for_user, or after you did a failed step by hand (skip: true).",
             ["run_id": ["type": "string"], "skip": ["type": "boolean"], "stop": ["type": "boolean", "description": "End the run instead."]]),
        pageTool("find_element", "Find the one element matching a description (“the email field”, “the second Submit button”) without reading the whole page yourself. The Mac's on-device model picks it, or a word match when that model isn't available. Returns its read_page line and ref.",
                 ["description": ["type": "string"]], required: ["description"]),
        pageTool("ask_page", "Ask a short question about a page's text (a price, a date, whether something is in stock) and get a short answer from the Mac's on-device model, without reading the page yourself. Reads only the start of long pages; check anything important.",
                 ["question": ["type": "string"]], required: ["question"]),
    ]

    // MARK: Page scripts

    /// What an element is (by ref, or the clickable thing at a viewport point), for remembering it.
    static let describeScript = #"""
    let el = args.ref != null ? elOf(args.ref) : document.elementFromPoint(args.x, args.y);
    while (el && el.shadowRoot && args.ref == null) {
      const inner = el.shadowRoot.elementFromPoint(args.x, args.y);
      if (!inner || inner === el) break;
      el = inner;
    }
    while (el && args.ref == null && !isInteractive(el) && el.parentElement) el = el.parentElement;
    if (!el) return null;
    const role = roleOf(el) || '';
    return { role: role, name: role === 'password' ? '' : labelOf(el), tag: el.tagName.toLowerCase(), id: el.id || '',
             field: el.getAttribute('name') || '', placeholder: el.getAttribute('placeholder') || '',
             type: (typeof el.type === 'string' ? el.type : '').toLowerCase() };
    """#

    /// Finds the element that best matches a remembered one, waiting up to args.wait ms for it to appear.
    static let resolveScript = #"""
    const t = args.t;
    const lower = function (s) { return (s || '').toLowerCase(); };
    function score(el) {
      let s = 0;
      if (t.id && el.id === t.id) s += 5;
      if (t.field && el.getAttribute('name') === t.field) s += 4;
      const role = roleOf(el) || '';
      if (t.role && role === t.role) s += 2;
      if (t.tag && el.tagName.toLowerCase() === t.tag) s += 1;
      const name = labelOf(el);
      if (t.name && name === t.name) s += 4;
      else if (t.name && name && (lower(name).indexOf(lower(t.name)) >= 0 || lower(t.name).indexOf(lower(name)) >= 0)) s += 2;
      if (t.placeholder && el.getAttribute('placeholder') === t.placeholder) s += 3;
      if (t.type && lower(el.type) === t.type) s += 1;
      return s;
    }
    function collect(root, out) {
      root.querySelectorAll(INTERACTIVE).forEach(function (e) { out.push(e); });
      root.querySelectorAll('*').forEach(function (e) { if (e.shadowRoot) collect(e.shadowRoot, out); });
      return out;
    }
    const deadline = performance.now() + args.wait;
    while (true) {
      let best = null, bestScore = 0;
      for (const el of collect(document, [])) {
        let visible = false;
        try { visible = shown(el); } catch (e) {}
        if (!visible) continue;
        const sc = score(el);
        if (sc > bestScore) { best = el; bestScore = sc; }
      }
      if (best && bestScore >= 4) return { ref: refOf(best), score: bestScore };
      if (performance.now() > deadline) return { ref: null, score: bestScore };
      await new Promise(function (r) { setTimeout(r, 300); });
    }
    """#
}
