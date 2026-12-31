import Foundation
import Testing
@testable import HappierKit

/// Each step's icon says what it does; most are commands, told apart by the phrase the agent wrote for them.
@Suite struct StepIconTests {
    private func icon(_ name: String, _ input: JSONValue = [:]) -> String {
        ToolRendering.icon(ToolCall(id: "t", itemId: "t", name: name, input: input, title: nil, state: .completed, result: nil, permission: nil, createdAt: .now))
    }

    private func command(_ phrase: String) -> String { icon("Bash", ["command": "x", "description": .string(phrase)]) }

    @Test func aCommandsIconFollowsItsVerb() {
        #expect(command("Look for a screenshot sent in the last few minutes") == "magnifyingglass")
        #expect(command("Read how the reader tracks its place") == "doc.text")
        #expect(command("Check the pull request") == "checkmark.circle")
        #expect(command("Build the app for iOS") == "hammer")
        #expect(command("Add the reading scene to the harness") == "pencil")
        #expect(command("Wait for the checks") == "clock")
        #expect(command("Commit the change and push its branch") == "arrow.triangle.branch")
        #expect(command("Upload the build") == "arrow.up.circle")
        #expect(command("Remove the old copies") == "trash")
        #expect(command("Photograph the three styles") == "camera")
        // The agents that write in Spanish.
        #expect(command("Buscar la factura") == "magnifyingglass")
        #expect(command("Revisar el correo") == "checkmark.circle")
    }

    @Test func doingItAgainOrWithAHyphenIsTheSameStep() {
        #expect(command("Rerun the tests") == command("Run the tests"))
        #expect(command("Re-check the logs") == command("Check the logs"))
        #expect(command("Read-only look at the database") == command("Read the database"))
        #expect(command("Squash-merge the branch") == command("Merge the branch"))
        // Not "record" as doing a "cord" again.
        #expect(command("Record the decision") == "pencil")
    }

    @Test func whatHasNoIconOfItsOwnSharesOne() {
        #expect(command("Ponder the results") == ToolRendering.generic)
        #expect(icon("SomethingNew") == ToolRendering.generic)
    }

    @Test func aCommandWithoutAPhraseGoesByItsProgram() {
        #expect(icon("Bash", ["command": "git status"]) == "arrow.triangle.branch")
        #expect(icon("CodexBash", ["command": "rg WorkRow"]) == "magnifyingglass")
    }

    @Test func otherToolsKeepTheirsAndConnectorsGoByTheirAction() {
        #expect(icon("Read", ["file_path": "/a/b.swift"]) == "doc.text")
        #expect(icon("Edit", ["file_path": "/a", "old_string": "a", "new_string": "b"]) == "pencil")
        #expect(icon("WebSearch", ["query": "x"]) == "globe")
        #expect(icon("Agent", ["description": "Read the plan"]) == "person.2")
        #expect(icon("ToolSearch", ["query": "x"]) == "magnifyingglass")
        #expect(icon("TaskStop", ["task_id": "x"]) == "stop.circle")
        #expect(icon("mcp__slack__slack_read_channel") == "doc.text")
        #expect(icon("mcp__openwa__MessageSendText", ["text": "Delete it"]) == "paperplane")
        #expect(icon("mcp__happier__memoria_buscar") == "magnifyingglass")
        #expect(icon("mcp__calendar__ponder_all_now") == "puzzlepiece.extension")
    }
}
