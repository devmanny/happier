import CryptoKit
import Foundation
import Testing
@testable import HappierKit

/// Session attachment uploads (`transferChunkEncryption.ts`, `uploadAttachmentDraftsToSession.ts`,
/// `buildAttachmentMessageMeta.ts`).
@Suite struct AttachmentTests {
    @Test func chunkDecryptsWithRecipientKeyAndIsBoundToItsPosition() throws {
        let recipientSecret = Data(repeating: 5, count: 32)
        let recipientPublic = try HappierCrypto.boxPublicKey(secretKey: HappierCrypto.boxSecretKey(fromSeed: recipientSecret))
        let payload = Data("hello attachment".utf8)
        let chunk = try TransferChunk.encrypt(payload, uploadId: "up-1", index: 3, recipientPublicKeyBase64: recipientPublic.base64EncodedString())

        // What the CLI does: open the data key, then AES-GCM with AAD "0:<uploadId>:<index>".
        func open(uploadId: String, index: Int) throws -> Data {
            let envelope = try #require(Data(base64Encoded: chunk.encryptedDataKeyEnvelopeBase64))
            let dataKey = try #require(HappierCrypto.openDataKeyEnvelope(envelope, secretKey: recipientSecret))
            let bytes = try #require(Data(base64Encoded: chunk.payloadBase64))
            #expect(bytes.first == 0)
            let box = try AES.GCM.SealedBox(combined: bytes.dropFirst())
            return try AES.GCM.open(box, using: SymmetricKey(data: dataKey), authenticating: Data("0:\(uploadId):\(index)".utf8))
        }
        #expect(try open(uploadId: "up-1", index: 3) == payload)
        #expect(throws: (any Error).self) { try open(uploadId: "up-1", index: 4) }
    }

    @Test func messageCarriesAttachmentBlockDisplayTextAndStructuredImages() {
        let image = UploadedAttachment(name: "IMG_1.png", path: ".happier/uploads/messages/L/a-IMG_1.png", mimeType: "image/png", sizeBytes: 10, sha256: "abc")
        let doc = UploadedAttachment(name: "spec.pdf", path: ".happier/uploads/messages/L/b-spec.pdf", mimeType: "application/pdf", sizeBytes: 20, sha256: "def")
        let message = AttachmentMessage(text: "look at these", attachments: [image, doc])
        #expect(message.text == """
        look at these

        Attachments: open and analyze these files before answering.
        [attachments]
        - .happier/uploads/messages/L/a-IMG_1.png (IMG_1.png, image/png, 10 bytes)
        - .happier/uploads/messages/L/b-spec.pdf (spec.pdf, application/pdf, 20 bytes)
        [/attachments]
        """)
        #expect(message.meta["displayText"] == "look at these")
        #expect(message.meta["happier"]?["kind"] == "attachments.v1")
        #expect(message.meta["happier"]?["payload"]?["attachments"]?.arrayValue?.count == 2)
        let structured = message.meta["happierStructuredInputV1"]
        #expect(structured?["v"] == 1)
        #expect(structured?["attachments"] == [[
            "type": "localImage", "kind": "image", "localPath": .string(image.path), "path": .string(image.path),
            "provenance": ["kind": "sessionAttachmentUpload"], "name": "IMG_1.png", "mimeType": "image/png",
            "sizeBytes": 10, "sha256": "abc",
        ]])
    }

    @Test func transcriptShowsAttachmentNamesUnderDisplayText() {
        let message = AttachmentMessage(text: "mira", attachments: [UploadedAttachment(name: "a.png", path: "p", mimeType: "image/png", sizeBytes: 1, sha256: "x")])
        var transcript = Transcript()
        transcript.apply([TranscriptMessage(id: "m", seq: 1, localId: "L", createdAt: .now, record: [
            "role": "user", "content": ["type": "text", "text": .string(message.text)], "meta": .object(message.meta)])])
        guard case .userText(let user)? = transcript.items.first else { Issue.record("no user item"); return }
        #expect(user.text == "mira")
        #expect(user.attachments == ["a.png"])
    }

    @Test func draftsOverTheUploadLimitAreTurnedAwayUpFront() {
        let small = AttachmentDraft(name: "shot.png", mimeType: "image/png", data: Data(count: 10))
        let large = AttachmentDraft(name: "movie.mov", mimeType: "video/quicktime", data: Data(count: HappierStore.maxAttachmentBytes + 1))
        let screened = HappierStore.screenAttachments([small, large])
        #expect(screened.accepted.map(\.name) == ["shot.png"])
        #expect(screened.tooLarge == ["movie.mov"])
    }

    /// Two screenshots of the same web page arrive with the page's title as their name. This device
    /// finds an attachment's preview and kept copy by name, so the second one showed (and opened as)
    /// the first.
    @Test func everyAttachmentOnThisDeviceGoesByItsOwnName() {
        var names = AttachmentNames()
        let page = "CertifiedRx · Selección de fotografía.heic"
        let first = names.claim(AttachmentDraft(name: page, mimeType: "image/heic", data: Data([1])))
        let second = names.claim(AttachmentDraft(name: page, mimeType: "image/heic", data: Data([2])))
        let third = names.claim(AttachmentDraft(name: page, mimeType: "image/heic", data: Data([3])))
        #expect(first.name == page)
        #expect(second.name == "CertifiedRx · Selección de fotografía 2.heic")
        #expect(third.name == "CertifiedRx · Selección de fotografía 3.heic")
        #expect([first, second, third].map(\.data) == [Data([1]), Data([2]), Data([3])])
        #expect(second.mimeType == "image/heic")

        // A name an earlier launch left a copy under is taken too; one without an extension still numbers.
        let kept = names.claim(AttachmentDraft(name: "notes.pdf", mimeType: "application/pdf", data: Data([4]))) { $0 == "notes.pdf" }
        #expect(kept.name == "notes 2.pdf")
        #expect(names.claim(AttachmentDraft(name: "README", mimeType: nil, data: Data([5]))).name == "README")
        #expect(names.claim(AttachmentDraft(name: "README", mimeType: nil, data: Data([6]))).name == "README 2")
    }

    @Test func uploadProgressCountsBytesAcrossAllAttachments() {
        var progress = UploadProgress(totalBytes: 1000)
        #expect(progress.fraction == 0)
        progress.add(250)
        progress.add(250)
        #expect(progress.fraction == 0.5)
        progress.add(900)  // never past done
        #expect(progress.fraction == 1)
        #expect(UploadProgress(totalBytes: 0).fraction == 1)
    }

    @Test func combinedProgressWeighsUploadsByTheirSize() {
        var big = UploadProgress(totalBytes: 900)
        big.add(450)
        var small = UploadProgress(totalBytes: 100)
        small.add(100)
        #expect(UploadProgress.combinedFraction([big, small]) == 0.55)
        #expect(UploadProgress.combinedFraction([]) == 1)
    }
}
