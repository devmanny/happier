import Foundation

/// Raw record → content blocks (`apps/ui/sources/sync/typesRaw/normalize.ts`).
enum Normalizer {
    enum Block: Equatable {
        case userText(String, attachments: [MessageAttachment])
        case text(String, thinking: Bool)
        case toolCall(id: String, name: String, input: JSONValue, title: String?)
        /// `append` streams terminal output into an existing result.
        case toolResult(id: String, content: JSONValue, isError: Bool, append: Bool, structured: JSONValue? = nil)
        case event(kind: String, data: JSONValue)
    }

    /// `sidechain`: reading a subagent's own thread, whose rows the main transcript leaves out.
    static func blocks(for record: JSONValue, sidechain: Bool = false) -> [Block] {
        let meta = record["meta"]
        if !sidechain, meta?["sidechainId"]?.stringValue != nil { return [] }
        switch record["role"]?.stringValue {
        case "user":
            if meta?["happier"]?["kind"]?.stringValue == "tool-answer-delivery.v1" { return [] }
            guard let text = record["content"]?["text"]?.stringValue else { return [] }
            if let command = LocalCommandLine.blocks(for: text) { return command }
            return [.userText(shownUserText(text, meta: meta), attachments: MessageAttachment.list(in: meta))]
        case "agent":
            guard let content = record["content"] else { return [] }
            switch content["type"]?.stringValue {
            case "output": return output(content["data"] ?? .null, sidechain: sidechain)
            case "event": return event(content["data"] ?? .null)
            case "codex", "acp": return providerData(content["data"] ?? .null, sidechain: sidechain)
            default: return []
            }
        default:
            return []
        }
    }

    /// The words a user message shows, sent or still queued: what the sender typed (`displayText`,
    /// empty for files sent without words) rather than the file list the agent reads; session
    /// messages and automatic notices keep their own text.
    static func shownUserText(_ text: String, meta: JSONValue?) -> String {
        let preservesOriginal = SessionMessageOrigin.parse(meta) != nil || (MessageAttachment.list(in: meta).isEmpty && SessionNotice.parse(text) != nil)
        return preservesOriginal ? text : meta?["displayText"]?.stringValue ?? text
    }

    // MARK: Claude JSONL output

    private static func output(_ data: JSONValue, sidechain: Bool) -> [Block] {
        if (!sidechain && data["isSidechain"]?.boolValue == true) || data["isMeta"]?.boolValue == true || data["isCompactSummary"]?.boolValue == true {
            return []
        }
        if !sidechain, data["parent_tool_use_id"]?.stringValue != nil { return [] }
        let content = data["message"]?["content"]
        switch data["type"]?.stringValue {
        case "assistant":
            if let text = content?.stringValue { return [.text(text, thinking: false)] }
            return (content?.arrayValue ?? []).compactMap(contentBlock)
        case "user":
            if let text = content?.stringValue { return LocalCommandLine.blocks(for: text) ?? [.userText(text, attachments: [])] }
            let blocks = content?.arrayValue ?? []
            if let text = blocks.first(where: { $0["type"]?.stringValue == "text" })?["text"]?.stringValue,
               let command = LocalCommandLine.blocks(for: text) { return command }
            // `toolUseResult` describes the message's tool result; with several it can't be told apart.
            let resultCount = blocks.count { ["tool_result", "tool-call-result"].contains($0["type"]?.stringValue ?? "") }
            let structured = resultCount == 1 ? data["toolUseResult"].flatMap { $0.isNull ? nil : $0 } : nil
            return blocks.compactMap { block in
                // A subagent's thread opens with the prompt it was given.
                if sidechain, block["type"]?.stringValue == "text", let text = block["text"]?.stringValue {
                    return .userText(text, attachments: [])
                }
                guard ["tool_result", "tool-call-result"].contains(block["type"]?.stringValue ?? "") else { return nil }
                let id = block["tool_use_id"]?.stringValue ?? block["callId"]?.stringValue ?? ""
                return .toolResult(id: id, content: block["content"] ?? .null, isError: block["is_error"]?.boolValue ?? false, append: false,
                                   structured: structured)
            }
        default:
            return []
        }
    }

    private static func contentBlock(_ block: JSONValue) -> Block? {
        switch block["type"]?.stringValue {
        case "text":
            return block["text"]?.stringValue.map { .text($0, thinking: false) }
        case "thinking":
            return block["thinking"]?.stringValue.map { .text($0, thinking: true) }
        case "tool_use", "tool-call":
            let id = block["id"]?.stringValue ?? block["callId"]?.stringValue ?? ""
            let input = parsedInput(block["input"])
            return .toolCall(id: id, name: block["name"]?.stringValue ?? "tool", input: input, title: input["description"]?.stringValue)
        case "tool_result", "tool-call-result":
            let id = block["tool_use_id"]?.stringValue ?? block["callId"]?.stringValue ?? ""
            return .toolResult(id: id, content: block["content"] ?? .null, isError: block["is_error"]?.boolValue ?? false, append: false)
        default:
            return nil
        }
    }

    // MARK: Session events

    static func event(_ data: JSONValue) -> [Block] {
        guard let kind = data["type"]?.stringValue else { return [] }
        switch kind {
        case "ready", "task-lifecycle", "terminal-composer-draft-blocked": return []
        case "runtime-config-outcome":
            // A model or effort change the runner applied is a line in the conversation; other
            // runtime outcomes (restarts, launch options) stay out of it.
            let keys = data["changes"]?.arrayValue?.compactMap { $0["key"]?.stringValue } ?? []
            let isModelOrEffort = keys.contains("model") || keys.contains("reasoningEffort")
            return isModelOrEffort && data["status"]?.stringValue == "applied" && data["message"]?.stringValue != nil
                ? [.event(kind: kind, data: data)] : []
        default: return [.event(kind: kind, data: data)]
        }
    }

    // MARK: Codex / ACP

    private static func providerData(_ data: JSONValue, sidechain: Bool) -> [Block] {
        if !sidechain, data["sidechainId"]?.stringValue != nil { return [] }
        switch data["type"]?.stringValue {
        case "message", "reasoning":
            return data["message"]?.stringValue.map { [.text($0, thinking: false)] } ?? []
        case "thinking":
            return data["text"]?.stringValue.map { [.text($0, thinking: true)] } ?? []
        case "tool-call":
            let input = parsedInput(data["input"])
            let title = input["_acp"]?["title"]?.stringValue ?? input["description"]?.stringValue
            return [.toolCall(id: callId(data), name: data["name"]?.stringValue ?? "tool", input: input, title: title)]
        case "tool-result", "tool-call-result":
            return [.toolResult(id: callId(data), content: data["output"] ?? .null, isError: data["isError"]?.boolValue ?? false, append: false)]
        case "terminal-output":
            return [.toolResult(id: callId(data), content: data["data"] ?? .null, isError: false, append: true)]
        case "file-edit":
            let id = data["id"]?.stringValue ?? UUID().uuidString
            let input: JSONValue = ["file_path": data["filePath"] ?? .null, "description": data["description"] ?? .null, "diff": data["diff"] ?? .null]
            return [.toolCall(id: id, name: "file-edit", input: input, title: data["description"]?.stringValue),
                    .toolResult(id: id, content: data["diff"] ?? .null, isError: false, append: false)]
        case "permission-request":
            let id = data["permissionId"]?.stringValue ?? ""
            return [.toolCall(id: id, name: data["toolName"]?.stringValue ?? "tool", input: data["options"] ?? .null, title: data["description"]?.stringValue)]
        case "context-compaction":
            return [.event(kind: "context-compaction", data: data)]
        default:
            return []
        }
    }

    private static func callId(_ data: JSONValue) -> String {
        data["callId"]?.stringValue ?? data["id"]?.stringValue ?? ""
    }

    private static func parsedInput(_ input: JSONValue?) -> JSONValue {
        if let string = input?.stringValue, let parsed = try? JSONValue.parse(string) { return parsed }
        return input ?? .null
    }
}
