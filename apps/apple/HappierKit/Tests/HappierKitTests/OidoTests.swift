import AVFoundation
import Foundation
import Testing
@testable import HappierKit

/// Oído capture: the same speech gate and chunking as the Python client (`oido/vad.py`,
/// `oido/chunker.py`, vectors ported from `tests/test_core.py`), the spool the Mac mini's inbox
/// reads, and the upload over the daemon's bulk-transfer RPCs.
@Suite struct OidoTests {
    private static let sr = Oido.sampleRate

    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "oido-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Speech gate (vad.py)

    private func regions(_ probs: [Float], _ params: OidoVADParameters) -> [Range<Int>] {
        var h = OidoHysteresis(params)
        var out: [Range<Int>] = []
        for (i, p) in probs.enumerated() { out += h.push(i, p) }
        return out + h.finish(probs.count)
    }

    @Test func hysteresisFindsTheSameRegionsAsThePythonClient() {
        // 1 s silence, 2 s speech, 1 s silence, 40 s speech, 1 s silence (test_hysteresis_regions_and_clips).
        let probs = [Float](repeating: 0, count: 31) + [Float](repeating: 0.9, count: 62) + [Float](repeating: 0, count: 31)
            + [Float](repeating: 0.9, count: 1250) + [Float](repeating: 0, count: 31)
        let found = regions(probs, OidoVADParameters(minSilenceSeconds: 0.5, padSeconds: 0.2, maxSpanSeconds: nil))
        // Padded by 6 frames (0.2 s) on both sides, ending after 16 frames (0.5 s) of quiet.
        #expect(found == [25..<99, 118..<1380])
    }

    @Test func longSpeechIsSplitIntoContiguousSpans() {
        let found = regions([Float](repeating: 0.9, count: 100), OidoVADParameters(padSeconds: 0, maxSpanSeconds: 1.0))
        #expect(found.first?.lowerBound == 0 && found.last?.upperBound == 100 && found.count > 1)
        for (a, b) in zip(found, found.dropFirst()) { #expect(a.upperBound == b.lowerBound) }
    }

    @Test func segmenterReturnsThePaddedSamplesOfEachSpan() {
        var segmenter = OidoSegmenter(OidoVADParameters(minSilenceSeconds: 0.5, padSeconds: 0.2))
        var spans: [OidoSpeechSpan] = []
        for i in 0..<200 {
            let speaking = (31..<93).contains(i)
            spans += segmenter.push([Float](repeating: Float(i), count: Oido.frameSamples), probability: speaking ? 0.9 : 0)
        }
        spans += segmenter.finish()
        #expect(spans.count == 1)
        #expect(spans[0].startFrame == 25)
        #expect(spans[0].samples.count == (99 - 25) * Oido.frameSamples)
        #expect(spans[0].samples.first == 25 && spans[0].samples.last == 98)
    }

    // MARK: Chunks (chunker.py)

    @Test func chunkBuilderJoinsSpansWithASpeechMap() {
        var b = OidoChunkBuilder(deviceId: "t", source: "file", targetSpeechSeconds: 3, maxSpanSeconds: 600, gapSeconds: 0.5,
                                 makeId: { "id" })
        let base = 1_000_000.0
        let second = [Float](repeating: 0.1, count: Self.sr)
        #expect(b.add(start: Date(timeIntervalSince1970: base + 10), samples: second).isEmpty)
        #expect(b.add(start: Date(timeIntervalSince1970: base + 11), samples: second).isEmpty) // contiguous: merged
        let out = b.add(start: Date(timeIntervalSince1970: base + 30), samples: second)        // 3 s of speech
        #expect(out.count == 1)
        #expect(out[0].startedAt.timeIntervalSince1970 == base + 10)
        #expect(out[0].speechMap == [[0, 0, 2], [2.5, 20, 1]])
        #expect(out[0].samples.count == Int(3.5 * Double(Self.sr)))
        #expect(b.isEmpty)
    }

    @Test func chunkBuilderFlushesOnSilenceAndOnMaxSpan() {
        var b = OidoChunkBuilder(deviceId: "t", source: "mic", targetSpeechSeconds: 100, maxSpanSeconds: 60, flushAfterSilenceSeconds: 5)
        let second = [Float](repeating: 0.1, count: Self.sr)
        _ = b.add(start: Date(timeIntervalSince1970: 0), samples: second)
        #expect(b.tick(now: Date(timeIntervalSince1970: 3)) == nil)
        #expect(b.tick(now: Date(timeIntervalSince1970: 6.5)) != nil)
        _ = b.add(start: Date(timeIntervalSince1970: 100), samples: second)
        let out = b.add(start: Date(timeIntervalSince1970: 170), samples: second) // would exceed the span
        #expect(out.count == 1 && out[0].startedAt.timeIntervalSince1970 == 100)
        #expect(b.flush()?.startedAt.timeIntervalSince1970 == 170)
    }

    // MARK: Conversation chunks

    private func seconds(_ n: Double, value: Float = 0.1) -> [Float] { [Float](repeating: value, count: Int(n * Double(Self.sr))) }

    private func conversationBuilder() -> OidoChunkBuilder {
        let ids = Counter()
        return OidoChunkBuilder(deviceId: "t", source: "mic", conversation: OidoConversationTiming(), makeId: { "c\(ids.next())" })
    }

    @Test func conversationSendsAfterTwoSecondsOfSilence() {
        var b = conversationBuilder()
        #expect(b.add(start: Date(timeIntervalSince1970: 0), samples: seconds(3), atPause: true).isEmpty)
        #expect(b.tick(now: Date(timeIntervalSince1970: 4.5)) == nil) // 1.5 s quiet: maybe just a breath
        let chunk = b.tick(now: Date(timeIntervalSince1970: 5))
        #expect(chunk?.speechSeconds == 3 && chunk?.conversation == true && chunk?.overlapSeconds == 0)
        #expect(b.isEmpty)
    }

    @Test func aShortAnswerWaitsForWhatFollowsOrGoesAloneAfterFiveSeconds() {
        var b = conversationBuilder()
        _ = b.add(start: Date(timeIntervalSince1970: 0), samples: seconds(1), atPause: true) // "sí"
        #expect(b.tick(now: Date(timeIntervalSince1970: 3.5)) == nil) // too short to send on a 2 s pause
        _ = b.add(start: Date(timeIntervalSince1970: 4), samples: seconds(2), atPause: true)
        let joined = b.tick(now: Date(timeIntervalSince1970: 8))
        #expect(joined?.speechMap.count == 2 && joined?.speechSeconds == 3)

        _ = b.add(start: Date(timeIntervalSince1970: 20), samples: seconds(1), atPause: true)
        #expect(b.tick(now: Date(timeIntervalSince1970: 25.9)) == nil)
        #expect(b.tick(now: Date(timeIntervalSince1970: 26.1))?.speechSeconds == 1)
    }

    @Test func pastTenSecondsTheNextShortPauseSends() {
        var b = conversationBuilder()
        #expect(b.add(start: Date(timeIntervalSince1970: 0), samples: seconds(6), atPause: false).isEmpty)
        #expect(b.add(start: Date(timeIntervalSince1970: 6), samples: seconds(5), atPause: false).isEmpty) // still talking
        let out = b.add(start: Date(timeIntervalSince1970: 11), samples: seconds(1), atPause: true)
        #expect(out.count == 1 && out[0].speechSeconds == 12 && out[0].speechMap == [[0, 0, 12]])
    }

    @Test func speechWithoutPausesIsCutAtThirtySecondsAndTheNextChunkRepeatsTheLastFive() throws {
        var b = conversationBuilder()
        var cut: [OidoChunk] = []
        for i in 0..<30 {
            cut += b.add(start: Date(timeIntervalSince1970: Double(i)), samples: seconds(1, value: Float(i)), atPause: false)
        }
        #expect(cut.count == 1)
        let first = try #require(cut.first)
        #expect(first.speechSeconds == 30 && first.overlapSeconds == 0 && first.samples.last == 29)
        #expect(!b.isEmpty) // the last 5 s already start the next chunk
        _ = b.add(start: Date(timeIntervalSince1970: 30), samples: seconds(1, value: 30), atPause: true)
        let ticked = b.tick(now: Date(timeIntervalSince1970: 33))
        let next = try #require(ticked)
        #expect(next.overlapSeconds == 5 && next.previousChunkId == first.clientChunkId)
        #expect(next.startedAt.timeIntervalSince1970 == 25)
        #expect(next.speechMap == [[0, 0, 6]])
        #expect(next.samples.first == 25 && next.samples.last == 30)
    }

    // MARK: Live transcript

    private static let feedJSON = """
    {"v":1,"generated_at":1794672000.5,
     "sources":[{"device_id":"mac-mini","source":"happier-macos","mode":"conversation","last_chunk_at":1794671990,
                 "last_heard_at":1794671989.2,"speakers":["Tú","Ellos"]},
                {"device_id":"ipad","source":"happier-ios","mode":null,"last_chunk_at":1794660000,"last_heard_at":null,"speakers":[]}],
     "segments":[{"id":7,"device_id":"mac-mini","speaker":"Ellos","start_ts":1794671980,"end_ts":1794671982,"text":" ¿Y el CRM"},
                 {"id":8,"device_id":"mac-mini","speaker":"Ellos","start_ts":1794671982.5,"end_ts":1794671984,"text":"entra o va aparte?"},
                 {"id":9,"device_id":"ipad","speaker":null,"start_ts":1794671983,"end_ts":1794671985,"text":"otra cosa"},
                 {"id":10,"device_id":"mac-mini","speaker":"Tú","start_ts":1794671985,"end_ts":1794671988,"text":"Va en la fase dos."}],
     "bindings":[{"session_id":"s1","device_id":"mac-mini","active":true,"since":1794671000,"title":"Llamada",
                  "last_delivery_at":null,"last_error":null}]}
    """

    @Test func liveFeedReadsWhatTheServerWrites() throws {
        let answer: JSONValue = ["success": true, "content": .string(Data(Self.feedJSON.utf8).base64EncodedString())]
        let feed = try OidoLiveFeed(readFileAnswer: answer)
        #expect(feed.sources.map(\.deviceId) == ["mac-mini", "ipad"])
        #expect(feed.sources[0].isLive(at: Date(timeIntervalSince1970: 1_794_672_000)))
        #expect(!feed.sources[1].isLive(at: Date(timeIntervalSince1970: 1_794_672_000)))
        #expect(feed.binding(for: "s1")?.deviceId == "mac-mini" && feed.binding(for: "s2") == nil)
        // One speaker's consecutive phrases read as one line; another device's never mix in.
        let lines = feed.lines(for: "mac-mini")
        #expect(lines.map(\.speaker) == ["Ellos", "Tú"])
        #expect(lines[0].text == "¿Y el CRM entra o va aparte?")
        #expect(lines[0].start == Date(timeIntervalSince1970: 1_794_671_980))

        let refused: JSONValue = ["success": false, "error": "ENOENT: no such file"]
        #expect(throws: OidoLiveFeed.Unavailable.self) { try OidoLiveFeed(readFileAnswer: refused) }
        // An older server (no bindings yet) still reads.
        let old = try OidoLiveFeed(json: Data(#"{"v":1,"generated_at":1,"sources":[],"segments":[]}"#.utf8))
        #expect(old.bindings.isEmpty)
    }

    @Test func oidoFilesLiveBesideTheInbox() {
        let paths = OidoPaths(inbox: ".local/share/oido/inbox/")
        #expect(paths.feed == ".local/share/oido/live/feed.json")
        #expect(paths.binding(sessionId: "s1") == ".local/share/oido/bindings/s1.json")
        #expect(OidoPaths(inbox: "/srv/oido/inbox").feed == "/srv/oido/live/feed.json")
    }

    @Test func aBindingIsWhatTheServerReads() throws {
        let binding = OidoSessionBinding(sessionId: "s1", deviceId: "mac-mini", active: true,
                                         since: Date(timeIntervalSince1970: 1_794_671_000), title: "Llamada")
        let json = try JSONValue.parse(binding.encoded())
        #expect(json["session_id"]?.stringValue == "s1" && json["device_id"]?.stringValue == "mac-mini")
        #expect(json["active"]?.boolValue == true && json["since"]?.doubleValue == 1_794_671_000)
        #expect(json["interval_s"]?.doubleValue == 90 && json["v"]?.intValue == 1)
    }

    // MARK: Late classifier windows

    @Test func framesWaitForTheClassifierWindowsThatCoverThem() {
        var scorer = OidoFrameScorer(silenceFloorDBFS: -60)
        let loud = [Float](repeating: 0.1, count: Oido.frameSamples)
        let quiet = [Float](repeating: 0.000_01, count: Oido.frameSamples)
        for i in 0..<4 { scorer.append(frame: i == 3 ? quiet : loud) }
        // Windows overlap by half (Apple's: 3 s, every 1.5 s). The first one alone settles nothing:
        // the next may still cover the same frames with more confidence (it lost a sentence's first word).
        #expect(scorer.add([OidoSpeechWindow(start: 0, end: 1536, confidence: 0.2)]).isEmpty)
        // Once a window starts after a frame, every window over that frame is known.
        let first = scorer.add([OidoSpeechWindow(start: 768, end: 2304, confidence: 0.9)])
        #expect(first.map(\.probability) == [0.2])
        // A frame takes its most confident window.
        let next = scorer.add([OidoSpeechWindow(start: 1536, end: 3072, confidence: 0.1)])
        #expect(next.map(\.probability) == [0.9, 0.9])
        // The end of the stream scores what's left; a quiet frame is never speech.
        #expect(scorer.flush().map(\.probability) == [0])
    }

    // MARK: Spool

    @Test func spoolWritesWhatTheInboxReads() throws {
        let dir = try tempDir()
        let spool = try OidoSpool(directory: dir)
        let chunk = OidoChunk(clientChunkId: "abc", deviceId: "abundia-pro", source: "happier-macos",
                              startedAt: Date(timeIntervalSince1970: 1_794_672_000.25), samples: [0, 0.5, -0.5],
                              speechMap: [[0, 0, 1.5]], final: true)
        let url = try spool.put(chunk) { samples, url in try Data(samples.map { UInt8(($0 + 1) * 100) }).write(to: url) }
        #expect(url.lastPathComponent == "1794672000250_abc.json")
        let json = try #require(try JSONValue.parse(Data(contentsOf: url)))
        #expect(json["client_chunk_id"]?.stringValue == "abc")
        #expect(json["device_id"]?.stringValue == "abundia-pro")
        #expect(json["audio_file"]?.stringValue == "1794672000250_abc.m4a")
        #expect(json["size_bytes"]?.intValue == 3)
        #expect(json["sha256"]?.stringValue == OidoHash.sha256(Data([100, 150, 50])))
        #expect(json["final"]?.boolValue == true)
        #expect(json["speech_map"] == [[0, 0, 1.5]])
        #expect(OidoManifest.timestamp(chunk.startedAt, timeZone: TimeZone(identifier: "America/Mexico_City")!)
            == "2026-11-14T10:00:00.250-06:00")
        #expect(spool.pending() == [url])
        spool.remove(url)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func spoolDropsAudioThatNeverGotItsManifest() throws {
        let dir = try tempDir()
        try Data([1]).write(to: dir.appending(path: "1_a.partial.m4a"))
        try Data([1]).write(to: dir.appending(path: "2_b.m4a"))
        try Data([1]).write(to: dir.appending(path: "3_c.m4a"))
        try Data("{}".utf8).write(to: dir.appending(path: "3_c.json"))
        let spool = try OidoSpool(directory: dir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["3_c.json", "3_c.m4a"])
        #expect(spool.count == 1)
    }

    @Test func encoderWritesMonoAAC() throws {
        let url = try tempDir().appending(path: "tone.m4a")
        let samples = (0..<(20 * Self.sr)).map { Float(sin(2 * Double.pi * 220 * Double($0) / Double(Self.sr)) * 0.3) }
        try OidoAudioEncoder.writeM4A(samples, to: url)
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.channelCount == 1 && file.fileFormat.sampleRate == 16_000)
        #expect(abs(Double(file.length) / 16_000 - 20) < 0.2)
        // At most 32 kbit/s plus the container: a fraction of the 640 KB the same 20 s take as WAV.
        #expect(try Data(contentsOf: url).count < 20 * 32_000 / 8 + 30_000)
    }

    // MARK: Upload

    /// The daemon's bulk-transfer handlers, as far as the app sees them (their responses and the
    /// real chunk cipher); stands in for the relay.
    private actor Daemon {
        let recipient = try! TransferRecipient(seed: Data(repeating: 7, count: 32))
        var files: [String: Data] = [:]
        var inits: [JSONValue] = []
        var aborted = 0
        var failNextChunk = false
        private var uploads: [String: (path: String, data: Data)] = [:]

        func setFailNextChunk() { failNextChunk = true }

        func rpc(_ method: String, _ params: JSONValue) throws -> JSONValue {
            switch method {
            case "daemon.bulkTransfer.upload.init":
                inits.append(params)
                let id = "u\(inits.count)"
                uploads[id] = (params["path"]!.stringValue!, Data())
                return ["success": true, "uploadId": .string(id), "chunkSizeBytes": 1000,
                        "recipientPublicKeyBase64": .string(recipient.publicKeyBase64)]
            case "daemon.bulkTransfer.upload.chunk":
                if failNextChunk {
                    failNextChunk = false
                    throw URLError(.networkConnectionLost)
                }
                let id = params["uploadId"]!.stringValue!
                let bytes = try TransferChunk.decrypt(payloadBase64: params["payloadBase64"]!.stringValue!,
                                                      encryptedDataKeyEnvelopeBase64: params["encryptedDataKeyEnvelopeBase64"]!.stringValue!,
                                                      transferId: id, index: params["index"]!.intValue!, recipient: recipient)
                uploads[id]!.data.append(bytes)
                return ["success": true]
            case "daemon.bulkTransfer.upload.finalize":
                let upload = uploads[params["uploadId"]!.stringValue!]!
                files[upload.path] = upload.data
                return ["success": true, "path": .string(upload.path), "sizeBytes": .number(Double(upload.data.count))]
            case "daemon.bulkTransfer.upload.abort":
                aborted += 1
                return ["success": true]
            default:
                throw URLError(.unsupportedURL)
            }
        }
    }

    @Test func relayTransportWritesTheFileAtItsPathThroughEncryptedChunks() async throws {
        let daemon = Daemon()
        let transport = OidoRelayTransport { method, params in try await daemon.rpc(method, params) }
        let data = Data((0..<2500).map { UInt8($0 % 251) })
        try await transport.put(data, at: ".local/share/oido/inbox/mac/a.m4a", sha256: "abc")
        #expect(await daemon.files[".local/share/oido/inbox/mac/a.m4a"] == data)
        let request = try #require(await daemon.inits.first)
        #expect(request["t"]?.stringValue == "session_file_upload_v1")
        #expect(request["overwrite"]?.boolValue == true && request["sha256"]?.stringValue == "abc")
        #expect(request["sizeBytes"]?.intValue == 2500)

        await daemon.setFailNextChunk()
        await #expect(throws: URLError.self) { try await transport.put(data, at: "b", sha256: "x") }
        #expect(await daemon.aborted == 1)
        #expect(await daemon.files["b"] == nil)
    }

    @Test func relayTransportReportsTheDaemonsRefusal() async {
        let transport = OidoRelayTransport { _, _ in ["success": false, "error": "Access denied"] }
        await #expect(throws: OidoRelayTransport.Rejected.self) { try await transport.put(Data([1]), at: "/x", sha256: "s") }
    }

    @Test func uploaderSendsAudioThenManifestOldestFirstAndKeepsWhatFailed() async throws {
        let dir = try tempDir()
        let spool = try OidoSpool(directory: dir)
        let encode: ([Float], URL) throws -> Void = { samples, url in try Data(repeating: 9, count: samples.count).write(to: url) }
        for (i, id) in ["b", "a"].enumerated() {
            try spool.put(OidoChunk(clientChunkId: id, deviceId: "mac", source: "s", startedAt: Date(timeIntervalSince1970: Double(10 + i)),
                                    samples: [0, 0], speechMap: [[0, 0, 0.1]], final: false), encode: encode)
        }
        let daemon = Daemon()
        let statuses = Statuses()
        let uploader = OidoUploader(spool: spool, remoteDirectory: "inbox/", transport: nil, onStatus: { statuses.add($0) })
        #expect(await uploader.drainOnce() == false)
        #expect(statuses.last?.lastError != nil && spool.count == 2)

        await daemon.setFailNextChunk()
        await uploader.configure(transport: OidoRelayTransport { try await daemon.rpc($0, $1) }, remoteDirectory: "inbox/")
        #expect(await uploader.drainOnce() == false)
        #expect(spool.count == 2 && statuses.last?.lastError != nil)

        #expect(await uploader.drainOnce() == true)
        #expect(spool.count == 0)
        let paths = await daemon.inits.compactMap { $0["path"]?.stringValue }
        #expect(Array(paths.suffix(4)) == ["inbox/mac/10000_b.m4a", "inbox/mac/10000_b.json", "inbox/mac/11000_a.m4a", "inbox/mac/11000_a.json"])
        let manifest = try #require(await daemon.files["inbox/mac/10000_b.json"])
        #expect(try JSONDecoder().decode(OidoManifest.self, from: manifest).sha256 == OidoHash.sha256(Data(repeating: 9, count: 2)))
        let last = try #require(statuses.last)
        #expect(last.lastError == nil && last.uploadedCount == 2 && last.pending == 0 && last.lastUploadAt != nil)
    }

    @Test func retriesBackOffUpToAMinute() {
        #expect((1...7).map { OidoUploader.retryDelay(afterFailures: $0) } == [2, 4, 8, 16, 32, 60, 60].map { Duration.seconds($0) })
        #expect(OidoUploader.remotePath(directory: "/srv/inbox//", deviceId: "d", file: "f") == "/srv/inbox/d/f")
    }

    @Test func uploaderRetriesOnItsOwnAfterAFailure() async throws {
        let dir = try tempDir()
        let spool = try OidoSpool(directory: dir)
        try spool.put(OidoChunk(clientChunkId: "a", deviceId: "mac", source: "s", startedAt: Date(), samples: [0],
                                speechMap: [[0, 0, 0.1]], final: false)) { _, url in try Data([1]).write(to: url) }
        let daemon = Daemon()
        await daemon.setFailNextChunk()
        let uploader = OidoUploader(spool: spool, remoteDirectory: "i", transport: OidoRelayTransport { try await daemon.rpc($0, $1) },
                                    sleep: { _ in try await Task.sleep(for: .milliseconds(10)) })
        await uploader.start()
        for _ in 0..<200 where spool.count > 0 { try await Task.sleep(for: .milliseconds(10)) }
        await uploader.stop()
        #expect(spool.count == 0)
        #expect(await daemon.aborted == 1)
    }

    @Test func deviceIdsAreWhatTheServerAccepts() {
        #expect(Oido.deviceId(from: "Abundia-Pro") == "abundia-pro")
        #expect(Oido.deviceId(from: "iPad de Manny") == "ipad-de-manny")
        #expect(Oido.deviceId(from: "…") == nil)
        #expect(Oido.deviceId(from: String(repeating: "a", count: 80))?.count == 64)
    }

    // MARK: Pipeline

    @Test func pipelineChunksSpeechByTheStreamClock() throws {
        let dir = try tempDir()
        let spool = try OidoSpool(directory: dir)
        var settings = OidoPipeline.Settings(deviceId: "mac", source: "test")
        settings.flushAfterSilenceSeconds = 5
        let pipeline = OidoPipeline(settings: settings, spool: spool, makeClassifier: { OidoLoudnessClassifier() },
                                    encode: { samples, url in try Data(count: samples.count * 2).write(to: url) })
        let start = Date(timeIntervalSince1970: 1_794_672_000)
        pipeline.begin(at: start)
        var noise = SystemRandomNumberGenerator()
        func room(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(Self.sr))).map { _ in Float.random(in: -0.001...0.001, using: &noise) } }
        func voice(_ seconds: Double) -> [Float] {
            (0..<Int(seconds * Double(Self.sr))).map { Float(sin(2 * Double.pi * 180 * Double($0) / Double(Self.sr)) * 0.3) }
        }
        var queued: [URL] = []
        for piece in [room(3), voice(2), room(1), voice(1), room(8), voice(1.5), room(1)] {
            // Odd slice sizes, like a microphone tap.
            var rest = piece[...]
            while !rest.isEmpty {
                queued += try pipeline.append(Array(rest.prefix(4_410)))
                rest = rest.dropFirst(4_410)
            }
        }
        #expect(queued.count == 1) // the long silence closed the first chunk
        queued += try pipeline.end(final: true)
        #expect(queued.count == 2)
        let first = try spool.manifest(at: queued[0])
        let second = try spool.manifest(at: queued[1])
        #expect(first.speechMap.count == 2 && !first.final && second.final)
        let firstStart = try #require(ISO8601DateFormatter.withFractions.date(from: first.startedAt))
        // Speech began 3 s in; the gate keeps ≤ 0.3 s of padding before it.
        #expect(abs(firstStart.timeIntervalSince(start) - 3) < 0.35)
        #expect(abs(first.speechMap[1][1] - (6 - firstStart.timeIntervalSince(start))) < 0.35)
        let secondStart = try #require(ISO8601DateFormatter.withFractions.date(from: second.startedAt))
        #expect(abs(secondStart.timeIntervalSince(start) - 15) < 0.35)
        #expect(first.mode == nil && first.overlapS == nil && first.previousChunkId == nil)
    }

    @Test func conversationPipelineSendsAtPausesAndOverlapsForcedCuts() throws {
        let dir = try tempDir()
        let spool = try OidoSpool(directory: dir)
        var settings = OidoPipeline.Settings(deviceId: "mac", source: "test")
        settings.conversation = OidoConversationTiming()
        settings.speaker = "Tú"
        let pipeline = OidoPipeline(settings: settings, spool: spool, makeClassifier: { OidoLoudnessClassifier() },
                                    encode: { samples, url in try Data(count: samples.count * 2).write(to: url) })
        pipeline.begin(at: Date(timeIntervalSince1970: 1_794_672_000))
        var noise = SystemRandomNumberGenerator()
        func room(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(Self.sr))).map { _ in Float.random(in: -0.001...0.001, using: &noise) } }
        func voice(_ seconds: Double) -> [Float] {
            (0..<Int(seconds * Double(Self.sr))).map { Float(sin(2 * Double.pi * 180 * Double($0) / Double(Self.sr)) * 0.3) }
        }
        var queued: [URL] = []
        func feed(_ piece: [Float]) throws {
            var rest = piece[...]
            while !rest.isEmpty {
                queued += try pipeline.append(Array(rest.prefix(4_410)))
                rest = rest.dropFirst(4_410)
            }
        }
        try feed(room(1) + voice(3) + room(3))
        #expect(queued.count == 1) // sent on the pause, not minutes later
        try feed(voice(34))
        #expect(queued.count == 2) // nobody paused: cut at 30 s
        try feed(room(3))
        #expect(queued.count == 3)
        let short = try spool.manifest(at: queued[0])
        let forced = try spool.manifest(at: queued[1])
        let rest = try spool.manifest(at: queued[2])
        #expect(short.mode == "conversation" && short.speaker == "Tú" && short.overlapS == nil)
        #expect(abs(short.durationS - 3) < 0.7)
        #expect(forced.durationS >= 30 && forced.durationS < 31.1) // speech reaches the builder a second at a time
        let overlap = try #require(rest.overlapS)
        #expect(abs(overlap - 5) < 0.01 && rest.previousChunkId == forced.clientChunkId)
        let json = try JSONValue.parse(Data(contentsOf: queued[2]))
        #expect(json["mode"]?.stringValue == "conversation" && json["previous_chunk_id"]?.stringValue == forced.clientChunkId)
        #expect(json["overlap_s"] != nil && json["speaker"]?.stringValue == "Tú")
    }

    // MARK: Apple Watch recordings

    /// Apple's sound classifier stops answering once the iPhone locks (the app goes to the
    /// background): it fails with `operationFailed`, or just goes quiet, while the microphone goes
    /// on. A meeting was lost that way on 7 Dec 2026. What's said after that is still kept.
    @Test(arguments: [true, false])
    func speechIsKeptAfterTheClassifierStopsAnswering(reportsFailure: Bool) throws {
        let dir = try tempDir()
        let spool = try OidoSpool(directory: dir)
        var settings = OidoPipeline.Settings(deviceId: "iphone", source: "test")
        settings.flushAfterSilenceSeconds = 5
        let stopsAt = 4 * Self.sr
        let pipeline = OidoPipeline(settings: settings, spool: spool,
                                    makeClassifier: { ClassifierThatStops(after: stopsAt, reportsFailure: reportsFailure) },
                                    encode: { samples, url in try Data(count: samples.count * 2).write(to: url) })
        pipeline.begin(at: Date(timeIntervalSince1970: 1_794_672_000))
        var noise = SystemRandomNumberGenerator()
        func room(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(Self.sr))).map { _ in Float.random(in: -0.001...0.001, using: &noise) } }
        func voice(_ seconds: Double) -> [Float] {
            (0..<Int(seconds * Double(Self.sr))).map { Float(sin(2 * Double.pi * 180 * Double($0) / Double(Self.sr)) * 0.3) }
        }
        var queued: [URL] = []
        var rest = (room(1) + voice(2) + room(3) + voice(20) + room(8))[...]
        while !rest.isEmpty {
            queued += try pipeline.append(Array(rest.prefix(4_410)))
            rest = rest.dropFirst(4_410)
        }
        queued += try pipeline.end(final: true)
        let speech = try queued.map { try spool.manifest(at: $0) }.flatMap(\.speechMap).map { $0[2] }.reduce(0, +)
        // The 2 s before it stopped and the 20 s after.
        #expect(speech > 21)
    }

    @Test func aWatchRecordingIsNamedByItsStartAndRefusesAnyOtherName() throws {
        let start = Date(timeIntervalSince1970: 1_794_672_000.123)
        let middle = OidoWatchRecording(startedAt: start, final: false)
        let last = OidoWatchRecording(startedAt: start, final: true)
        #expect(OidoWatchRecording(fileName: middle.fileName) == middle)
        #expect(OidoWatchRecording(metadata: last.metadata) == last)
        #expect(OidoWatchRecording(fileName: last.fileName)?.final == true)
        #expect(abs(try #require(OidoWatchRecording(fileName: middle.fileName)).startedAt.timeIntervalSince(start)) < 0.001)
        // The iPhone writes the file under this name: nothing that leaves its folder or isn't one.
        for name in ["../\(middle.fileName)", "a/\(middle.fileName)", "1794672000123_x.m4a", "\(middle.fileName).json", ""] {
            #expect(OidoWatchRecording(fileName: name) == nil)
        }
        #expect(OidoWatchRecording(metadata: ["oidoRecording": 7]) == nil)
    }

    @Test func pipelineChunksARecordedFileFromTheMomentItStarted() throws {
        let dir = try tempDir()
        let spool = try OidoSpool(directory: dir.appending(path: "spool"))
        var noise = SystemRandomNumberGenerator()
        func room(_ seconds: Double) -> [Float] { (0..<Int(seconds * Double(Self.sr))).map { _ in Float.random(in: -0.001...0.001, using: &noise) } }
        func voice(_ seconds: Double) -> [Float] {
            (0..<Int(seconds * Double(Self.sr))).map { Float(sin(2 * Double.pi * 180 * Double($0) / Double(Self.sr)) * 0.3) }
        }
        let recording = dir.appending(path: "watch.m4a")
        try OidoAudioEncoder.writeM4A(room(4) + voice(3) + room(2), to: recording)
        let start = Date(timeIntervalSince1970: 1_794_672_000)
        let pipeline = OidoPipeline(settings: .init(deviceId: OidoWatchRecording.deviceId, source: OidoWatchRecording.source),
                                    spool: spool, makeClassifier: { OidoLoudnessClassifier() })
        let queued = try pipeline.ingest(recording, startedAt: start, final: true)
        let manifest = try spool.manifest(at: try #require(queued.last))
        #expect(queued.count == 1 && manifest.final && manifest.deviceId == "reloj" && manifest.source == "happier-watchos")
        let chunkStart = try #require(ISO8601DateFormatter.withFractions.date(from: manifest.startedAt))
        // Speech began 4 s into the recording; the gate keeps ≤ 0.3 s of padding (and AAC its priming).
        #expect(abs(chunkStart.timeIntervalSince(start) - 4) < 0.4)
        #expect(abs(manifest.durationS - 3) < 0.8)
    }
}

/// Apple's classifier as it behaves once the app is in the background: it answers (here, by
/// loudness) until `after` samples, then nothing more, saying why or not.
private final class ClassifierThatStops: OidoSpeechClassifier {
    private let answering = OidoLoudnessClassifier()
    private let after: Int
    private let reportsFailure: Bool
    private(set) var failure: String?

    init(after: Int, reportsFailure: Bool) {
        self.after = after
        self.reportsFailure = reportsFailure
    }

    func analyze(_ samples: [Float], at position: Int) -> [OidoSpeechWindow] {
        guard position + samples.count <= after else {
            if reportsFailure { failure = "SNErrorDomain error 2 (operationFailed)" }
            return []
        }
        return answering.analyze(samples, at: position)
    }

    func finish() -> [OidoSpeechWindow] { [] }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

private final class Statuses: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [OidoUploader.Status] = []
    func add(_ s: OidoUploader.Status) { lock.withLock { all.append(s) } }
    var last: OidoUploader.Status? { lock.withLock { all.last } }
}

private extension ISO8601DateFormatter {
    static var withFractions: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }
}
