import Foundation

// The plain rules behind three ways Claude spends fewer steps in Tabmap: telling it what changed on a
// page after an action, recording a task once and replaying it, and a quick guess at which element a
// description means when no model is at hand. No AppKit here, so all of it is unit tested.

/// What changed between two readings of a page (lines as read_page prints them).
public enum PageDiff {
    /// Lines that differ only by these notes count as the same line.
    static let volatileNotes = [" (off-screen)", " focused"]

    static func normalized(_ line: String) -> String {
        var s = line
        for note in volatileNotes { s = s.replacingOccurrences(of: note, with: "") }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// The lines that went away and the lines that appeared, in page order, ignoring blank lines and
    /// lines that only moved on or off screen. Nil when nothing changed.
    public static func compute(before: [String], after: [String], maxLines: Int = 40) -> String? {
        let old = before.map(normalized).filter { !$0.isEmpty }
        let new = after.map(normalized).filter { !$0.isEmpty }
        var remaining: [String: Int] = [:]
        for line in old { remaining[line, default: 0] += 1 }
        var added: [String] = []
        for line in new {
            if let n = remaining[line], n > 0 { remaining[line] = n - 1 } else { added.append(line) }
        }
        var stillThere: [String: Int] = [:]
        for line in new { stillThere[line, default: 0] += 1 }
        var removed: [String] = []
        for line in old {
            if let n = stillThere[line], n > 0 { stillThere[line] = n - 1 } else { removed.append(line) }
        }
        guard !added.isEmpty || !removed.isEmpty else { return nil }
        var out: [String] = []
        var budget = maxLines
        func take(_ lines: [String], _ mark: String) {
            for line in lines {
                guard budget > 0 else { return }
                out.append(mark + line)
                budget -= 1
            }
        }
        take(added, "+ ")
        take(removed, "- ")
        let left = added.count + removed.count - out.count
        if left > 0 { out.append("… and \(left) more changed lines (read_page for all of it)") }
        return out.joined(separator: "\n")
    }
}

/// An element as remembered in a workflow: enough to find it again on a fresh copy of the page,
/// where read_page's numbers are different.
public struct WorkflowTarget: Codable, Equatable {
    public var role: String
    public var name: String
    public var tag: String
    public var id: String
    /// The form field's `name`.
    public var field: String
    public var placeholder: String
    public var type: String

    public init(role: String = "", name: String = "", tag: String = "", id: String = "", field: String = "",
                placeholder: String = "", type: String = "") {
        self.role = role
        self.name = name
        self.tag = tag
        self.id = id
        self.field = field
        self.placeholder = placeholder
        self.type = type
    }

    /// How it reads in a step list: `button "Submit"`.
    public var summary: String {
        let label = !name.isEmpty ? name : !placeholder.isEmpty ? placeholder : !field.isEmpty ? field : id
        return label.isEmpty ? (role.isEmpty ? tag : role) : "\(role.isEmpty ? tag : role) \"\(label)\""
    }
}

public struct WorkflowStep: Codable, Equatable {
    /// open, click, check, hover, type, select, press, wait, go. `check` sets a checkbox, radio button
    /// or switch to `value` ("true"/"false"), clicking only when it isn't so already.
    public var action: String
    public var target: WorkflowTarget?
    /// The address for open, the text for type, the option for select, the key for press,
    /// the text to wait for, or back/forward/reload for go.
    public var value: String
    /// type: clear first / press Enter after; wait: value is text that should go away; click: double-click.
    public var flags: [String]
    /// Replay stops before this step until the person has said yes (a final submit, a payment).
    public var confirm: Bool

    public init(action: String, target: WorkflowTarget? = nil, value: String = "", flags: [String] = [], confirm: Bool = false) {
        self.action = action
        self.target = target
        self.value = value
        self.flags = flags
        self.confirm = confirm
    }

    public var summary: String {
        switch action {
        case "open": return "open \(value)"
        case "type": return "type \"\(value)\" into \(target?.summary ?? "the focused field")" + (flags.contains("submit") ? " and press Enter" : "")
        case "select": return "choose \"\(value)\" in \(target?.summary ?? "a drop-down")"
        case "check": return (value == "false" ? "untick " : "tick ") + (target?.summary ?? "a checkbox")
        case "press": return "press \(value)"
        case "wait": return flags.contains("gone") ? "wait for \"\(value)\" to go" : "wait for \"\(value)\""
        case "go": return value
        default: return "\(action) \(target?.summary ?? "")"
        }
    }

    /// Steps that send something off: Replay asks before these unless told otherwise.
    public var looksFinal: Bool {
        if action == "type" && flags.contains("submit") { return true }
        if action == "press" && value.lowercased().hasPrefix("enter") { return true }
        guard action == "click", let target else { return false }
        let words = (target.name + " " + target.field + " " + target.id).lowercased()
        let finals = ["submit", "send", "pay", "buy", "order", "place", "confirm", "publish", "post", "apply", "sign up",
                      "register", "checkout", "check out", "purchase", "donate", "finish", "complete"]
        return target.type == "submit" || finals.contains { words.contains($0) }
    }
}

public struct Workflow: Codable, Equatable {
    public var name: String
    public var site: String
    public var summary: String
    public var created: Date
    public var steps: [WorkflowStep]
    /// Names of the inputs that change from run to run ({{name}} in step values).
    public var inputs: [String]

    public init(name: String, site: String, summary: String, created: Date, steps: [WorkflowStep], inputs: [String]) {
        self.name = name
        self.site = site
        self.summary = summary
        self.created = created
        self.steps = steps
        self.inputs = inputs
    }

    /// Tidies a raw recording: typing into the same field in a row becomes one step, and waits for
    /// nothing in particular are dropped.
    public static func compact(_ steps: [WorkflowStep]) -> [WorkflowStep] {
        var out: [WorkflowStep] = []
        for step in steps {
            if step.action == "wait" && step.value.isEmpty { continue }
            if step.action == "type", let last = out.last, last.action == "type", last.target == step.target,
               step.target != nil, !last.flags.contains("submit") {
                var merged = step
                if !step.flags.contains("clear") {
                    merged.value = last.value + step.value
                    merged.flags = Array(Set(last.flags + step.flags)).sorted()
                }
                out[out.count - 1] = merged
                continue
            }
            out.append(step)
        }
        return out
    }

    /// Turns the values given for each input into {{input}} placeholders.
    public static func parametrize(_ steps: [WorkflowStep], inputs: [String: String]) -> [WorkflowStep] {
        // Longest values first, so one value inside another is not cut in two.
        let pairs = inputs.filter { !$0.value.isEmpty }.sorted { $0.value.count > $1.value.count }
        return steps.map { step in
            var s = step
            for (name, value) in pairs { s.value = s.value.replacingOccurrences(of: value, with: "{{\(name)}}") }
            return s
        }
    }

    /// Marks which steps wait for a yes: the ones given, or else every step that looks like a final send.
    public static func markConfirmations(_ steps: [WorkflowStep], explicit: [Int]?) -> [WorkflowStep] {
        steps.enumerated().map { index, step in
            var s = step
            s.confirm = explicit.map { $0.contains(index + 1) } ?? step.looksFinal
            return s
        }
    }

    public enum FillError: Error, Equatable {
        case missing([String])
    }

    /// The step with its placeholders filled in.
    public static func fill(_ step: WorkflowStep, with inputs: [String: String]) throws -> WorkflowStep {
        var s = step
        var missing: [String] = []
        var text = s.value
        while let open = text.range(of: "{{"), let close = text.range(of: "}}", range: open.upperBound..<text.endIndex) {
            let key = String(text[open.upperBound..<close.lowerBound])
            guard let value = inputs[key] else {
                missing.append(key)
                text.replaceSubrange(open.lowerBound..<close.upperBound, with: "")
                continue
            }
            text.replaceSubrange(open.lowerBound..<close.upperBound, with: value)
        }
        if !missing.isEmpty { throw FillError.missing(missing) }
        s.value = text
        return s
    }

    public var outline: String {
        steps.enumerated().map { i, step in "\(i + 1). \(step.summary)\(step.confirm ? "  [asks first]" : "")" }
            .joined(separator: "\n")
    }
}

/// When the on-device model isn't there: picks the read_page line that shares the most words with a description.
public enum ElementGuess {
    static func words(_ s: String) -> Set<String> {
        Set(s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { $0.count > 1 })
    }

    /// The best line (one with a [ref]), or nil when none shares a word with the description.
    public static func best(_ lines: [String], for description: String) -> String? {
        let wanted = words(description)
        var best: (line: String, score: Double)?
        for line in lines where line.contains("[") {
            let have = words(line)
            let shared = Double(wanted.intersection(have).count)
            guard shared > 0 else { continue }
            let score = shared / Double(max(1, wanted.count)) + shared / Double(max(4, have.count)) * 0.25
            if best == nil || score > best!.score { best = (line, score) }
        }
        return best?.line
    }
}
