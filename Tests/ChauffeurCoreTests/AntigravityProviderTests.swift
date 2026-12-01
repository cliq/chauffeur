import Foundation
import Testing
@testable import ChauffeurCore

struct AntigravityProviderTests {
    let provider = AntigravityProvider()
    /// `agy --help` from Antigravity CLI 1.5.15 (abridged; printed on stderr).
    static let help = """
    Usage of agy:
      --add-dir                       Add a directory to the workspace (repeatable) (default [])
      --conversation                  Resume a previous conversation by ID
      --dangerously-skip-permissions  Auto-approve all tool permission requests without prompting
      --prompt-interactive            Run an initial prompt interactively and continue the session
    """

    @Test func identifiesTheCLIButNotTheIDELauncher() {
        #expect(provider.identifies(version: "1.5.15", help: Self.help))
        // The Antigravity IDE ships its own `agy` editor launcher.
        let launcher = "Antigravity 1.104.0\n\nUsage: antigravity [options] [paths...]\n"
        #expect(!provider.identifies(version: "1.104.0\n450b6b28083d737992adc5d19637f22c95ffba7b\narm64", help: launcher))
        #expect(!provider.identifies(version: "1.5.15", help: launcher))
        #expect(!provider.identifies(version: "0.9.1", help: Self.help))
        #expect(CLIKind.antigravity.provider?.displayName == "Antigravity")
    }

    @Test func singleProfileExportsNoVariable() throws {
        var team = PresetSet(name: "Personal", agentSelection: .allBase)
        #expect(team.configurationDirectory(for: .antigravity, home: "/tmp/person") == Paths.canonical("/tmp") + "/person/.gemini/antigravity-cli")
        team.configurationDirectories = ["antigravity": "/tmp/elsewhere"]
        #expect(provider.environment(configurationDirectory: "/tmp/elsewhere").isEmpty)
        #expect(!team.configurationEnvironment.keys.contains(provider.configurationEnvironmentKey))
        let env = SetupEnvironment.make(base: ["ANTIGRAVITY_CONVERSATION_ID": "12345678-1234-1234-1234-123456789abc", "AGY_CLI_THEME": "dark", "PATH": "/bin"], kind: .antigravity, directory: "/tmp/elsewhere")
        // A parent agy's conversation must not leak into a launched one.
        #expect(env["ANTIGRAVITY_CONVERSATION_ID"] == nil)
        #expect(env["AGY_CLI_THEME"] == "dark")
        #expect(CopyCategory.supported(for: .antigravity).isEmpty)
    }

    @Test func managedOptionsCannotChangeLaunchMode() throws {
        for args in [["--conversation", "x"], ["--conversation=x"], ["-c"], ["-p", "task"], ["--prompt-interactive=task"], ["-itask"], ["--settings", "{}"], ["--remote-agent"]] {
            #expect(throws: ChauffeurError.self) { try LaunchPolicy.validateArguments(args, kind: .antigravity) }
        }
        try LaunchPolicy.validateArguments(["--model", "gemini-3.8-flash-high", "--effort", "high", "--mode", "plan", "--sandbox", "--dangerously-skip-permissions"], kind: .antigravity)
        #expect(provider.recognize("--model=gemini-3.8-flash-low", field: .model) == .inline("gemini-3.8-flash-low"))
        #expect(provider.recognize("--effort", field: .reasoning) == .separate)
        #expect(provider.canonical(.reasoning, value: "max") == ["--effort", "max"])
    }

    // MARK: Composer

    static let rule = String(repeating: "─", count: 60)
    func screen(_ composer: String, footer: String = "? for shortcuts                       auto · Gemini 3.8 Flash · high", cursorX: Int = 2) -> ComposerScreen {
        ComposerScreen(lines: ["  DONE", Self.rule, composer, Self.rule, footer], cursorX: cursorX, cursorY: 2)
    }

    @Test func recognizesTheIdleComposer() {
        #expect(provider.composerReadiness(screen: screen(">")) == .ready)
        // The mode hint is a placeholder: the cursor stays at its start.
        #expect(provider.composerReadiness(screen: screen("> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)")) == .ready)
    }

    @Test func busyDraftsAndDialogsAreNotReady() {
        #expect(provider.composerReadiness(screen: screen(">", footer: "esc to cancel                         auto · Gemini 3.8 Flash · high")) == .unrecognized)
        #expect(provider.composerReadiness(screen: screen("> draft text", cursorX: 12)) == .inputPending)
        #expect(provider.composerReadiness(screen: screen("> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)", cursorX: 30)) == .inputPending)
        let dialog = ComposerScreen(lines: ["chauffeur_chauffeur/inbox", "Allow calling this tool?", "> 1. Yes, allow tool call", "  2. No, deny tool call"], cursorX: 0, cursorY: 2)
        #expect(provider.composerReadiness(screen: dialog) == .unrecognized)
        let trust = ComposerScreen(lines: ["Do you trust the contents of this project?", "", "> Yes, I trust this folder", "  No, exit"], cursorX: 117, cursorY: 2)
        #expect(provider.composerReadiness(screen: trust) == .unrecognized)
    }

    // MARK: Hooks

    static let conversation = "72b6e802-c16f-4d88-961f-a842d628a294"

    @Test func readsCamelCaseHookPayloads() {
        let start = HookPayload.parse(Data(#"{"artifactDirectoryPath":"/x","conversationId":"\#(Self.conversation)","hookEventName":"SessionStart","lastUserInput":"hi","modelName":"gemini-3.8-flash-high"}"#.utf8))
        #expect(start.hookEvent == "SessionStart")
        #expect(start.conversationID == Self.conversation)
        #expect(start.source == nil)
        let invocation = HookPayload.parse(Data(#"{"conversationId":"\#(Self.conversation)","hookEventName":"PreInvocation","initialNumSteps":3,"invocationNum":1}"#.utf8))
        #expect(invocation.invocationNumber == 1)
        let stop = HookPayload.parse(Data(#"{"continuationActive":false,"conversationId":"\#(Self.conversation)","executionNum":0,"fullyIdle":false,"hookEventName":"Stop","terminationReason":"NO_TOOL_CALL"}"#.utf8))
        #expect(stop.hookEvent == "Stop")
        #expect(!stop.stopHookActive)
        #expect(stop.backgroundTasksActive == 1)
        #expect(HookPayload.parse(Data(#"{"conversationId":"\#(Self.conversation)","fullyIdle":true,"hookEventName":"Stop"}"#.utf8)).backgroundTasksActive == nil)
    }

    @Test func recognizesSubagentEvents() {
        // A subagent has its own conversation and no user input.
        let subagent = HookPayload.parse(Data(#"{"conversationId":"6cb97738-95d6-40dc-a377-91ac6bb8a64b","hookEventName":"SessionStart","lastUserInput":"","modelName":"m"}"#.utf8))
        #expect(subagent.fromSubagent)
        #expect(HookPayload.parse(Data(#"{"conversationId":"6cb97738-95d6-40dc-a377-91ac6bb8a64b","fullyIdle":true,"hookEventName":"Stop"}"#.utf8)).fromSubagent)
        #expect(!HookPayload.parse(Data(#"{"conversationId":"\#(Self.conversation)","hookEventName":"SessionStart","lastUserInput":"hi"}"#.utf8)).fromSubagent)
        // Other providers' payloads have no `lastUserInput`.
        #expect(!HookPayload.parse(Data(#"{"hook_event_name":"Stop","session_id":"\#(Self.conversation)"}"#.utf8)).fromSubagent)
        // A prefix cut inside a long prompt is the main conversation.
        #expect(!HookPayload.parse(Data(#"{"conversationId":"\#(Self.conversation)","hookEventName":"PreInvocation","invocationNum":0,"lastUserInput":"aaaa"#.utf8)).fromSubagent)
        #expect(HookPayload.parse(Data(#"{"conversationId":"\#(Self.conversation)","hookEventName":"PostToolUse","lastUserInput":"","toolCall":{"args":"xxxx"#.utf8)).fromSubagent)
    }

    @Test func readsTruncatedCamelCasePayloads() {
        // Keys are sorted, so the identifiers precede the long prompt that gets cut.
        let prefix = Data(#"{"conversationId":"\#(Self.conversation)","hookEventName":"PreInvocation","initialNumSteps":1,"invocationNum":0,"lastUserInput":"aaaa"#.utf8)
        let payload = HookPayload.parse(prefix)
        #expect(payload.hookEvent == "PreInvocation")
        #expect(payload.conversationID == Self.conversation)
        #expect(payload.invocationNumber == 0)
        // A number the prefix cuts off is not trusted.
        #expect(HookPayload.parse(Data(#"{"hookEventName":"PreInvocation","invocationNum":1"#.utf8)).invocationNumber == nil)
        #expect(HookPayload.topLevelScalars(Data(#"{"a":{"invocationNum":2},"b":"x","n":-3,"#.utf8)) == ["b": "x", "n": "-3"])
    }

    @Test func everySessionStartMovesToItsConversation() {
        // No source: launch, /clear and /new all fire SessionStart on the first message.
        #expect(NativeConversation.adopts(kind: .antigravity, hookEvent: "SessionStart", source: nil))
        #expect(!NativeConversation.adopts(kind: .antigravity, hookEvent: "PreInvocation", source: nil))
        #expect(!NativeConversation.adopts(kind: .claude, hookEvent: "SessionStart", source: nil))
        #expect(NativeConversation.adopts(kind: .claude, hookEvent: "SessionStart", source: "clear"))
        #expect(provider.validatesConversationID(Self.conversation))
        #expect(!provider.preassignsConversationID)
    }

    @Test func inboxRemindersUseInjectedStepsAndStopContinuation() throws {
        let summary = InboxHintSummary(count: 2, results: 1, block: true)
        let text = InboxHintFormatter.text(summary)
        let stop = try JSONCoding.decode(JSONValue.self, from: InboxHintFormatter.antigravityOutput(event: "Stop", summary: summary))
        #expect(stop == .object(["decision": .string("continue"), "reason": .string(text)]))
        for event in ["UserPromptSubmit", "PostToolUse"] {
            let step = try JSONCoding.decode(JSONValue.self, from: InboxHintFormatter.antigravityOutput(event: event, summary: InboxHintSummary(count: 1)))
            #expect(step["injectSteps"].array.first?["ephemeralMessage"].string == InboxHintFormatter.text(InboxHintSummary(count: 1)))
        }
        // Nothing to say, or a Stop that may end: an empty object, never empty output.
        #expect(InboxHintFormatter.antigravityOutput(event: "Stop", summary: InboxHintSummary(count: 1)) == Data("{}".utf8))
        #expect(InboxHintFormatter.antigravityOutput(event: "PostToolUse", summary: nil) == Data("{}".utf8))
    }
}
