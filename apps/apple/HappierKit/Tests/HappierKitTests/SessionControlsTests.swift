import Foundation
import Testing
@testable import HappierKit

/// Composer controls (`packages/agents/src/sessionControls/**`, `apps/ui/sources/sync/domains/{models,permissions,sessionControl}`).
@Suite struct SessionControlsTests {
    @Test func claudeFallsBackToStaticCatalogWithEffort() {
        let controls = SessionControls(metadata: ["flavor": "claude"], agentId: "claude")
        #expect(controls.selectedModelId == "default")
        #expect(controls.models.first?.id == "claude-fable-5-2")
        #expect(controls.models.first?.name == "Fable 5.2")
        let opus = controls.models.first { $0.id == "claude-opus-5-5" }
        #expect(opus?.effortLevels == ["low", "medium", "high", "xhigh", "max"])
        #expect(opus?.defaultEffort == "medium")
        #expect(opus?.supportsUltracode == true)
        #expect(controls.models.first { $0.id == "claude-haiku-4-5" }?.effortLevels == [])
    }

    @Test func newSessionModelsComeFromTheAgentsLatestSession() throws {
        func session(_ id: String, flavor: String, updatedAt: Double, models: [String]) throws -> Session {
            let available = models.map { #"{"id":"\#($0)","name":"\#($0.uppercased())"}"# }.joined(separator: ",")
            let metadata = #"{"path":"/a","flavor":"\#(flavor)","sessionModelsV1":{"v":1,"provider":"\#(flavor)","updatedAt":5,"availableModels":[\#(available)]}}"#
            return try Session(row: ["id": .string(id), "encryptionMode": "plain", "metadata": .string(metadata), "metadataVersion": 1,
                                     "updatedAt": .number(updatedAt)], keys: nil)
        }
        let sessions = [
            try session("old", flavor: "codex", updatedAt: 1, models: ["gpt-old"]),
            try session("new", flavor: "codex", updatedAt: 9, models: ["gpt-a", "gpt-b"]),
            try session("other", flavor: "gemini", updatedAt: 20, models: ["gem"]),
        ]
        #expect(SessionControls.newSessionModels(agentId: "codex", sessions: sessions).map(\.id) == ["gpt-a", "gpt-b"])
        // Claude falls back to its catalog; an agent never run here has nothing to offer yet.
        #expect(SessionControls.newSessionModels(agentId: "claude", sessions: sessions).first?.id == "claude-fable-5-2")
        #expect(SessionControls.newSessionModels(agentId: "opencode", sessions: sessions).isEmpty)
        // What the machine lists now wins over a session's older report (a model released since).
        let listed = [ModelChoice(id: "gpt-6.3-astra", name: "GPT 6.3 Astra", description: nil, effortLevels: [], defaultEffort: nil, supportsUltracode: false)]
        #expect(SessionControls.newSessionModels(agentId: "codex", sessions: sessions, listedByMachine: listed).map(\.id) == ["gpt-6.3-astra"])
    }

    @Test func readsTheModelsAMachineListsForAnAgent() {
        // `capabilities.invoke` → `cli.codex` `probeModels`, as the daemon answers it (`agentModelsProbe.ts`).
        let answer: JSONValue = ["ok": true, "result": [
            "provider": "codex", "source": "dynamic", "supportsFreeform": false, "observedAt": 1_765_000_000_000,
            "availableModels": [
                ["id": "default", "name": "Default"],
                ["id": "gpt-6.3-astra", "name": "GPT 6.3 Astra", "description": "Frontier model for complex coding.", "modelOptions": [
                    ["id": "reasoning_effort", "name": "Reasoning", "type": "select", "currentValue": "medium",
                     "options": [["value": "low", "name": "Low"], ["value": "medium", "name": "Medium"], ["value": "high", "name": "High"]]],
                ]],
                ["id": "gpt-6.2-sol", "name": "GPT 6.2 Sol"],
            ],
        ]]
        let models = SessionControls.listedModels(fromProbe: answer, agentId: "codex")
        // "Default" is the picker's own "Use CLI Settings" row, not a model of the list.
        #expect(models?.map(\.id) == ["gpt-6.3-astra", "gpt-6.2-sol"])
        #expect(models?.first?.description == "Frontier model for complex coding.")
        #expect(models?.first?.effortLevels == ["low", "medium", "high"])
        #expect(models?.first?.defaultEffort == "medium")
        // A list the agent kept from before a failed refresh is still what it last said.
        let retained: JSONValue = ["ok": true, "result": ["source": "dynamic", "refreshError": true, "availableModels": [["id": "gpt-6.2-sol", "name": "GPT 6.2 Sol"]]]]
        #expect(SessionControls.listedModels(fromProbe: retained, agentId: "codex")?.map(\.id) == ["gpt-6.2-sol"])
        // The CLI's built-in fallback (it couldn't ask the agent) and errors tell nothing new.
        let builtIn: JSONValue = ["ok": true, "result": ["source": "static", "availableModels": [["id": "gpt-5", "name": "GPT-5"]]]]
        #expect(SessionControls.listedModels(fromProbe: builtIn, agentId: "codex") == nil)
        #expect(SessionControls.listedModels(fromProbe: ["ok": false, "error": ["code": "preflight-catalog-unavailable", "message": "x"]], agentId: "codex") == nil)
        #expect(SessionControls.listedModels(fromProbe: ["ok": true, "result": ["source": "dynamic", "availableModels": [["id": "default", "name": "Default"]]]], agentId: "codex") == nil)
    }

    @Test func aRunningSessionOffersWhatItsMachineListsNow() {
        // A session's runtime reports its models once, when it starts (`runClaude.ts`): a model
        // released since is missing from that report for as long as the session keeps running.
        let metadata: JSONValue = [
            "sessionModelsV1": ["v": 1, "provider": "claude", "updatedAt": 1_000, "currentModelId": "claude-opus-5-5", "availableModels": [
                ["id": "claude-opus-5-5", "name": "Opus 5.5", "contextWindowTokens": 1_000_000],
                ["id": "claude-opus-4-8", "name": "Opus 4.8"], ["id": "claude-opus-4-7", "name": "Opus 4.7"], ["id": "claude-opus-4-6", "name": "Opus 4.6"],
            ]],
            "modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": "claude-opus-4-8"],
            "sessionAppliedModelV1": ["v": 1, "provider": "claude", "updatedAt": 2, "modelId": "claude-opus-4-7"],
        ]
        func choice(_ id: String, _ name: String) -> ModelChoice {
            ModelChoice(id: id, name: name, description: nil, effortLevels: ["low", "high"], defaultEffort: "high", supportsUltracode: false)
        }
        let listed = [choice("claude-opus-5-6", "Opus 5.6"), choice("claude-opus-5-5", "Opus 5.5")]
        let reported = ["claude-opus-5-5", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6"]
        #expect(SessionControls(metadata: metadata, agentId: "claude").models.map(\.id) == reported)

        // Asked after the report (`updatedAt` is in ms): the machine's models, then the ones the
        // session is set to and running, which stay offered though the machine doesn't list them.
        let later = SessionControls.MachineListing(models: listed, at: Date(timeIntervalSince1970: 5))
        let controls = SessionControls(metadata: metadata, agentId: "claude", listedByMachine: later)
        #expect(controls.models.map(\.id) == ["claude-opus-5-6", "claude-opus-5-5", "claude-opus-4-8", "claude-opus-4-7"])
        #expect(controls.models.first?.effortLevels == ["low", "high"])
        #expect(controls.selectedModel?.id == "claude-opus-4-8")
        // A model both know keeps what its own runtime reported about it.
        #expect(controls.models.first { $0.id == "claude-opus-5-5" }?.contextWindowTokens == 1_000_000)

        // A report newer than the answer wins: the runtime started after the machine was asked.
        let earlier = SessionControls.MachineListing(models: listed, at: Date(timeIntervalSince1970: 0.5))
        #expect(SessionControls(metadata: metadata, agentId: "claude", listedByMachine: earlier).models.map(\.id) == reported)
        // Another agent's report says nothing about this one: the machine's list as it is.
        #expect(SessionControls(metadata: metadata, agentId: "codex", listedByMachine: earlier).models.map(\.id) == ["claude-opus-5-6", "claude-opus-5-5"])
    }

    @Test func effortShowsEvenWhenTheRunningModelIsMissingFromTheReportedList() {
        // Claude reported a model list without the applied model: the catalog still knows it.
        let metadata: JSONValue = [
            "sessionModelsV1": ["v": 1, "provider": "claude", "updatedAt": 5, "availableModels": [["id": "default", "name": "Default"]]],
            "sessionAppliedModelV1": ["v": 1, "provider": "claude", "updatedAt": 2, "modelId": "claude-opus-5-5"],
        ]
        let controls = SessionControls(metadata: metadata, agentId: "claude")
        #expect(controls.effortModel?.id == "claude-opus-5-5")
        #expect(controls.displayEffort == "medium")
        // A chosen effort shows even when no model is known at all.
        let chosen: JSONValue = ["sessionConfigOptionOverridesV1": ["v": 1, "updatedAt": 4, "overrides": ["reasoning_effort": ["updatedAt": 4, "value": "high"]]]]
        #expect(SessionControls(metadata: chosen, agentId: "codex").displayEffort == "high")
    }

    @Test func claudeModelsReportedWithoutEffortStillOfferIt() {
        // Some Claude runtimes report their models without `modelOptions` (session cmvhdaw4x…).
        let metadata: JSONValue = [
            "sessionModelsV1": ["v": 1, "provider": "claude", "updatedAt": 5, "currentModelId": "claude-opus-5-5", "availableModels": [
                ["id": "default", "name": "Default"], ["id": "opus", "name": "Opus"],
                ["id": "claude-opus-5-5", "name": "Opus 5.5"], ["id": "claude-opus-4-7", "name": "Opus 4.7"],
            ]],
            "modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": "claude-opus-4-7"],
        ]
        let controls = SessionControls(metadata: metadata, agentId: "claude")
        #expect(controls.models.first { $0.id == "claude-opus-5-5" }?.effortLevels.isEmpty == false)
        #expect(controls.effortModel?.id == "claude-opus-4-7")
        #expect(controls.displayEffort != nil)
    }

    @Test func anAliasChoiceUsesTheModelItRunsAs() {
        // Picking "opus" stores the alias; the effort belongs to the model it resolves to.
        let metadata: JSONValue = [
            "sessionModelsV1": ["v": 1, "provider": "claude", "updatedAt": 5, "currentModelId": "claude-opus-5-5", "availableModels": [
                ["id": "opus", "name": "Opus"], ["id": "claude-opus-5-5", "name": "Opus 5.5"],
            ]],
            "modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": "opus"],
            "sessionAppliedModelV1": ["v": 1, "provider": "claude", "updatedAt": 4, "modelId": "opus"],
        ]
        let controls = SessionControls(metadata: metadata, agentId: "claude")
        #expect(controls.effortModel?.id == "claude-opus-5-5")
        #expect(controls.displayEffort == "medium")
    }

    @Test func dynamicModelsRequireMatchingProviderAndNewestAlias() {
        let models: JSONValue = ["v": 1, "provider": "codex", "updatedAt": 10, "currentModelId": "gpt-a",
                                 "availableModels": [["id": "gpt-a", "name": "GPT A"], ["id": "gpt-b", "name": "GPT B"]]]
        let older: JSONValue = ["v": 1, "provider": "codex", "updatedAt": 5, "currentModelId": "old", "availableModels": [["id": "old", "name": "Old"]]]
        let controls = SessionControls(metadata: ["acpSessionModelsV1": models, "sessionModelsV1": older], agentId: "codex")
        #expect(controls.models.map(\.id) == ["gpt-a", "gpt-b"])
        let mismatched = SessionControls(metadata: ["sessionModelsV1": models], agentId: "claude")
        #expect(!mismatched.models.contains { $0.id == "gpt-a" })
    }

    @Test func readsSelectionAppliedModelEffortAndPermission() {
        let metadata: JSONValue = [
            "modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": "claude-opus-5-5"],
            "sessionAppliedModelV1": ["v": 1, "provider": "claude", "updatedAt": 2, "modelId": "claude-sonnet-5-5"],
            "sessionConfigOptionOverridesV1": ["v": 1, "updatedAt": 4, "overrides": ["reasoning_effort": ["updatedAt": 4, "value": "high"]]],
            "permissionMode": "bypassPermissions",
        ]
        let controls = SessionControls(metadata: metadata, agentId: "claude")
        #expect(controls.selectedModelId == "claude-opus-5-5")
        #expect(controls.appliedModelId == "claude-sonnet-5-5")
        #expect(controls.effort == "high")
        #expect(controls.permissionMode == .yolo)
        #expect(SessionControls(metadata: ["permissionMode": "acceptEdits"], agentId: "claude").permissionMode == .safeYolo)
        #expect(SessionControls(metadata: ["modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": .null]], agentId: "claude").selectedModelId == "default")
    }

    @Test func modelWriteForcesNewerTimestamp() {
        let metadata: JSONValue = ["path": "/a", "modelOverrideV1": ["v": 1, "updatedAt": 100, "modelId": "x"]]
        let edited = MetadataEdit.setModel("claude-opus-5-5", in: metadata, now: 50)
        #expect(edited["modelOverrideV1"] == ["v": 1, "updatedAt": 101, "modelId": "claude-opus-5-5"])
        #expect(edited["path"] == "/a")
    }

    @Test func permissionWriteIgnoresOlderTimestamps() {
        let metadata: JSONValue = ["permissionMode": "default", "permissionModeUpdatedAt": 100]
        #expect(MetadataEdit.setPermissionMode(.yolo, in: metadata, now: 200)["permissionMode"] == "yolo")
        #expect(MetadataEdit.setPermissionMode(.yolo, in: metadata, now: 200)["permissionModeUpdatedAt"] == 200)
        #expect(MetadataEdit.setPermissionMode(.yolo, in: metadata, now: 50) == metadata)
    }

    @Test func configOptionWriteMergesIntoBothAliases() {
        let metadata: JSONValue = ["sessionConfigOptionOverridesV1": ["v": 1, "updatedAt": 5, "overrides": ["ultracode": ["updatedAt": 5, "value": "true"]]]]
        let edited = MetadataEdit.setConfigOption("reasoning_effort", value: "max", in: metadata, now: 9)
        let expected: JSONValue = ["v": 1, "updatedAt": 9, "overrides": [
            "ultracode": ["updatedAt": 5, "value": "true"], "reasoning_effort": ["updatedAt": 9, "value": "max"]]]
        #expect(edited["sessionConfigOptionOverridesV1"] == expected)
        #expect(edited["acpConfigOptionOverridesV1"] == expected)
    }

    @Test func outgoingMetaCarriesModelAndClaudeEffort() {
        let metadata: JSONValue = [
            "permissionMode": "safe-yolo",
            "modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": "claude-opus-5-5"],
            "sessionConfigOptionOverridesV1": ["v": 1, "updatedAt": 4, "overrides": [
                "reasoning_effort": ["updatedAt": 4, "value": "High"], "ultracode": ["updatedAt": 4, "value": "false"]]],
        ]
        let meta = SessionControls(metadata: metadata, agentId: "claude").messageMeta
        #expect(meta == ["permissionMode": "safe-yolo", "model": "claude-opus-5-5", "reasoningEffort": "high", "ultracode": false])
        #expect(SessionControls(metadata: [:], agentId: "codex").messageMeta == ["permissionMode": "default"])
    }

    @Test func slashCommandsPreferDetailsAndIncludeDefaults() {
        let controls = SessionControls(metadata: ["slashCommandDetails": [["command": "review", "description": "Review code"]], "slashCommands": ["ignored"]], agentId: "claude")
        #expect(controls.slashCommands.map(\.command).prefix(3) == ["review", "compact", "clear"])
        #expect(!controls.slashCommands.contains { $0.command == "ignored" })
    }

    /// Manny, Dec 2026: Opus 5.6 ran at Extra High and the app said High. The runtime couldn't list the
    /// account's models when it started (`updatedAt` 0), but it does know the effort it runs with.
    @Test func theEffortShownIsTheOneTheRuntimeSaysItRunsWith() throws {
        let levels: JSONValue = .array(["low", "medium", "high", "xhigh", "max"].map { ["value": .string($0), "name": .string($0)] })
        func metadata(updatedAt: Double, effort: String?) -> JSONValue {
            var values: [String: JSONValue] = [
                "sessionModelsV1": ["v": 1, "provider": "claude", "updatedAt": .number(updatedAt), "currentModelId": "claude-opus-5-6", "availableModels": [
                    ["id": "claude-opus-5-6", "name": "Opus 5.6", "modelOptions": [["id": "reasoning_effort", "currentValue": "xhigh", "options": levels]]],
                ]],
                "modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": "claude-opus-5-6"],
            ]
            if let effort { values["sessionConfigOptionOverridesV1"] = ["v": 1, "updatedAt": 4, "overrides": ["reasoning_effort": ["value": .string(effort), "updatedAt": 4]]] }
            return .object(values)
        }
        let listed = SessionControls.MachineListing(models: [ModelChoice(id: "claude-opus-5-6", name: "Opus 5.6", description: nil,
            effortLevels: ["low", "medium", "high", "xhigh", "max"], defaultEffort: "high", supportsUltracode: true)], at: .now)
        for updatedAt in [0.0, 1_000] {
            #expect(SessionControls(metadata: metadata(updatedAt: updatedAt, effort: nil), agentId: "claude").displayEffort == "xhigh")
            #expect(SessionControls(metadata: metadata(updatedAt: updatedAt, effort: nil), agentId: "claude", listedByMachine: listed).displayEffort == "xhigh")
            // What you chose still goes first.
            #expect(SessionControls(metadata: metadata(updatedAt: updatedAt, effort: "low"), agentId: "claude", listedByMachine: listed).displayEffort == "low")
        }
        // A runtime that says nothing about it leaves the machine's word: Claude's own settings.
        let configured = SessionControls.MachineListing(models: [ModelChoice(id: "claude-opus-5-6", name: "Opus 5.6", description: nil,
            effortLevels: ["high", "xhigh"], defaultEffort: "xhigh", supportsUltracode: true)], at: .now)
        #expect(SessionControls(metadata: [
            "sessionModelsV1": ["v": 1, "provider": "claude", "updatedAt": 0, "currentModelId": "claude-opus-5-6", "availableModels": [["id": "claude-opus-5-6", "name": "Opus 5.6"]]],
            "modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": "claude-opus-5-6"],
        ], agentId: "claude", listedByMachine: configured).displayEffort == "xhigh")
        // A failed list still isn't one: the models offered are the machine's.
        #expect(SessionControls(metadata: metadata(updatedAt: 0, effort: nil), agentId: "claude", listedByMachine: listed).models.map(\.id) == ["claude-opus-5-6"])
        // Without any report, the built-in catalog knows the model's levels.
        #expect(SessionControls(metadata: ["modelOverrideV1": ["v": 1, "updatedAt": 3, "modelId": "claude-opus-5-6"]], agentId: "claude").effortModel?.effortLevels.contains("xhigh") == true)
    }
}
