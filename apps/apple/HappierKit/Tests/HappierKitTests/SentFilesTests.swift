import AVFoundation
import Foundation
import Testing
@testable import HappierKit

/// Files the agent sent with Claude Code's `SendUserFile` (`{files, caption?, status, display?}`,
/// structured result `{caption?, display?, attachments: [{path, size, isImage, media_type?}]}`,
/// Claude Code 2.1.322): what the conversation shows of them.
@Suite struct SentFilesTests {
    private let path = "/private/tmp/claude-501/-Users-manny-Projects-radar/12ccad1a-7379-47c9-91ee-6f1a3dd8103c/scratchpad/manny-v2-prueba.mp3"
    private let caption = "Prueba de «Manny v2» con el modelo que usan los videos (eleven_v4)"

    private func send(_ input: JSONValue, id: String = "toolu_1", state: ToolCall.State = .completed, structured: JSONValue? = nil,
                      permission: ToolPermission? = nil) -> ToolCall {
        var call = ToolCall(id: id, itemId: "i-\(id)", name: "SendUserFile", input: input, title: nil, state: state,
                            result: state == .running ? nil : "1 file delivered to user.", permission: permission, createdAt: .now)
        call.structuredResult = structured
        return call
    }

    /// The rows Claude Code wrote for the real send (session cmvhdaw4x7lotnw01rib8trqr, trimmed).
    @Test func theRealSendShowsTheAudioFileItSentWithItsCaption() throws {
        let call: JSONValue = ["role": "agent", "content": ["type": "output", "data": [
            "type": "assistant", "isSidechain": false,
            "message": ["role": "assistant", "content": [[
                "type": "tool_use", "id": "toolu_01LCoooHZGH2dVpq6rpd7gwE", "name": "SendUserFile",
                "input": ["files": [.string(path)], "caption": .string(caption), "status": "normal"],
            ]]],
        ]]]
        let result: JSONValue = ["role": "agent", "content": ["type": "output", "data": [
            "type": "user", "isSidechain": false,
            "message": ["role": "user", "content": [[
                "tool_use_id": "toolu_01LCoooHZGH2dVpq6rpd7gwE", "type": "tool_result",
                "content": .string("1 file delivered to user.\n  \(path) → file_uuid: dffc144c-9e14-494c-b902-4164f3b8a125"),
            ]]],
            "toolUseResult": ["caption": .string(caption), "attachments": [[
                "path": .string(path), "size": 69006, "isImage": false, "media_type": "audio/mpeg",
                "pathValidated": true, "file_uuid": "dffc144c-9e14-494c-b902-4164f3b8a125",
            ]]],
        ]]]
        var transcript = Transcript()
        transcript.apply([
            TranscriptMessage(id: "a", seq: 30, localId: nil, createdAt: .now, record: call),
            TranscriptMessage(id: "b", seq: 31, localId: nil, createdAt: .now, record: result),
        ])
        guard case .toolCall(let tool)? = transcript.items.first else { Issue.record("no tool call"); return }
        let sent = try #require(tool.sentFiles)
        #expect(sent.caption == caption)
        #expect(sent.files.count == 1)
        let file = try #require(sent.files.first)
        #expect(file.name == "manny-v2-prueba.mp3")
        #expect(file.path == path)
        #expect(file.mimeType == "audio/mpeg")
        #expect(file.sizeBytes == 69006)
        #expect(!sent.attachOnly)
    }

    @Test func severalFilesShowFromTheCallBeforeItsResultAndABlankCaptionIsNone() throws {
        let running = send(["files": ["/Users/manny/out/chart.png", "docs/report.pdf"], "caption": "  ", "status": "normal"], state: .running)
        let sent = try #require(running.sentFiles)
        #expect(sent.files.map(\.name) == ["chart.png", "report.pdf"])
        // A relative path stays relative: the download route resolves it in the session's folder.
        #expect(sent.files.map(\.path) == ["/Users/manny/out/chart.png", "docs/report.pdf"])
        #expect(sent.caption == nil)
        #expect(sent.files[0].isImage)
        // The tool also takes one path as a string.
        #expect(send(["files": "notes.md", "status": "normal"]).sentFiles?.files.map(\.name) == ["notes.md"])
    }

    @Test func aProactiveSendOrOneWithoutAStatusShowsTheSameFiles() {
        let normal = send(["files": ["/r/a.pdf"], "caption": "Report", "status": "normal"]).sentFiles
        #expect(normal != nil)
        #expect(send(["files": ["/r/a.pdf"], "caption": "Report", "status": "proactive"]).sentFiles == normal)
        #expect(send(["files": ["/r/a.pdf"], "caption": "Report"]).sentFiles == normal)
    }

    @Test func attachDisplayAsksForFileCardsInsteadOfInlinePreviews() {
        #expect(send(["files": ["/r/a.png"], "status": "normal", "display": "attach"]).sentFiles?.attachOnly == true)
        #expect(send(["files": ["/r/a.png"], "status": "normal", "display": "render"]).sentFiles?.attachOnly == false)
        #expect(send(["files": ["/r/a.png"], "status": "normal"]).sentFiles?.attachOnly == false)
    }

    @Test func onlyDeliveredOrDeliveringSendsAreSentFiles() {
        let input: JSONValue = ["files": ["/r/a.pdf"], "status": "normal"]
        // Refused or failed: nothing reached the user, it stays an ordinary failed step.
        #expect(send(input, state: .error).sentFiles == nil)
        // Waiting for approval: the approval card asks first.
        #expect(send(input, state: .running, permission: ToolPermission(id: "toolu_1", status: .pending, kind: .permission, reason: nil, decision: nil)).sentFiles == nil)
        #expect(send(["files": [], "status": "normal"]).sentFiles == nil)
        let other = ToolCall(id: "t", itemId: "t", name: "Read", input: ["files": ["/r/a.pdf"]], title: nil, state: .completed,
                             result: nil, permission: nil, createdAt: .now)
        #expect(other.sentFiles == nil)
    }

    /// The tool re-sends a file when it changed; the computer only has its newest bytes, so each
    /// send keeps its own download instead of showing another send's copy.
    @MainActor @Test func sendsOfOnePathAreDownloadedSeparately() throws {
        let input: JSONValue = ["files": ["/r/chart.png"], "status": "normal"]
        let first = try #require(send(input, id: "toolu_1").sentFiles?.files.first)
        let again = try #require(send(input, id: "toolu_1").sentFiles?.files.first)
        let later = try #require(send(input, id: "toolu_2").sentFiles?.files.first)
        let sessionId = "sent-files-test-" + UUID().uuidString
        let urls = [first, again, later].map { HappierStore.attachmentCacheURL(for: $0, sessionId: sessionId) }
        defer { for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
        #expect(urls[0] == urls[1])
        #expect(urls[0] != urls[2])
        #expect(urls.allSatisfy { $0.lastPathComponent == "chart.png" })
    }
}

/// A video the agent sent shows its first frame and length, like the user's own.
@Suite struct SentVideoPreviewTests {
    /// Two seconds of a plain picture, as a real movie file.
    private func writeVideo(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 128])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for second in 0..<3 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 128, kCVPixelFormatType_32BGRA, nil, &buffer)
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            #expect(adaptor.append(try #require(buffer), withPresentationTime: CMTime(value: CMTimeValue(second), timescale: 1)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1))
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    /// Again and again: the row comes back every time the conversation scrolls to it.
    @MainActor @Test(arguments: [4_008_828, 90_000_000]) func aVideoOnThisDeviceShowsItsFirstFrameAndLength(sizeBytes: Int) async throws {
        let sessionId = "sent-video-test-" + UUID().uuidString
        let file = MessageAttachment(name: "propuestas.mp4", path: "/s/propuestas.mp4", mimeType: "video/mp4", sizeBytes: sizeBytes, revision: "toolu_1")
        let url = HappierStore.attachmentCacheURL(for: file, sessionId: sessionId)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await writeVideo(to: url)
        let store = HappierStore(server: URL(string: "http://127.0.0.1:1")!)
        for _ in 0..<2 {
            let thumbnail = try #require(await store.attachmentThumbnail(file, in: sessionId))
            #expect(thumbnail.height > thumbnail.width)
            #expect(try abs(#require(thumbnail.durationSeconds) - 2) < 0.1)
        }
    }

    /// Small ones come down by themselves, as images do, so they are here even if the agent
    /// deletes them; a long one waits to be asked for, and so does one of unknown size.
    @Test func onlySmallFilesComeDownByThemselves() {
        func file(_ name: String, _ size: Int?) -> MessageAttachment { MessageAttachment(name: name, path: "/s/" + name, sizeBytes: size) }
        #expect(HappierStore.downloadsForPreview(file("a.mp4", 4_008_828)))
        #expect(!HappierStore.downloadsForPreview(file("a.mp4", 90_000_000)))
        #expect(!HappierStore.downloadsForPreview(file("a.mp4", nil)))
        #expect(HappierStore.downloadsForPreview(file("a.png", nil)))
        #expect(!HappierStore.downloadsForPreview(file("a.png", 90_000_000)))
        #expect(!HappierStore.downloadsForPreview(file("a.pdf", 1_000)))
    }
}

/// What the preview swipes through: the conversation's images and videos, in order.
@Suite struct ConversationMediaTests {
    private func sendRecord(_ id: String, files: [String], display: String? = nil) -> JSONValue {
        var input: [String: JSONValue] = ["files": .array(files.map(JSONValue.string)), "status": "normal"]
        if let display { input["display"] = .string(display) }
        return ["role": "agent", "content": ["type": "output", "data": [
            "type": "assistant", "isSidechain": false,
            "message": ["role": "assistant", "content": [["type": "tool_use", "id": .string(id), "name": "SendUserFile", "input": .object(input)]]],
        ]]]
    }

    @Test func theAgentsImagesAndVideosInOrderWithoutCardsOrOtherFiles() {
        var transcript = Transcript()
        transcript.apply([
            TranscriptMessage(id: "a", seq: 1, localId: nil, createdAt: .now, record: sendRecord("t1", files: ["/s/uno.png", "/s/notas.pdf", "/s/dos.jpg"])),
            TranscriptMessage(id: "b", seq: 2, localId: nil, createdAt: .now, record: sendRecord("t2", files: ["/s/tarjeta.png"], display: "attach")),
            TranscriptMessage(id: "c", seq: 3, localId: nil, createdAt: .now, record: sendRecord("t3", files: ["/s/video.mov", "/s/tres.png"])),
        ])
        #expect(transcript.media.map(\.name) == ["uno.png", "dos.jpg", "video.mov", "tres.png"])
    }
}
