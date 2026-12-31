@testable import CtrlxCore
import CoreGraphics
import CtrlxNetworking
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CtrlxServerCore
@testable import CtrlxServerWorkflows

struct AgentChatAttachmentStoreTests {
    private func makePNG(width: Int, height: Int, noisy: Bool = false) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        if noisy, let raw = context.data {
            let buffer = raw.bindMemory(to: UInt8.self, capacity: width * height * 4)
            var state: UInt64 = 0x9E3779B97F4A7C15
            for i in 0..<(width * height * 4) {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                buffer[i] = UInt8(truncatingIfNeeded: state >> 56)
            }
        } else {
            context.setFillColor(red: 0.3, green: 0.5, blue: 0.8, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @Test
    func attachmentsArePrivateDistinctFilesWithoutTerminalInput() async throws {
        let files = [DroppedFile(name: "same.txt", data: Data("one".utf8)), DroppedFile(name: "same.txt", data: Data("two".utf8)), DroppedFile(name: "empty.txt", data: Data())]
        let paths = try await AgentChatAttachmentStore.liveValue.stage(files)
        let directory = try URL(fileURLWithPath: #require(paths.first)).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(Set(paths).count == files.count)
        #expect(directory.lastPathComponent.hasPrefix("ctrlx-drop-chat-"))
        #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
        for (path, file) in zip(paths, files) {
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == file.data)
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test(arguments: ["..", ".", "bad\nname", String(repeating: "a", count: 241)])
    func invalidAttachmentNamesAreRejectedBeforeWriting(name: String) async {
        await #expect(throws: AgentWorkflowError.self) {
            try await AgentChatAttachmentStore.liveValue.stage([.init(name: name, data: Data([1]))])
        }
    }

    @Test
    func theWholeBatchSharesTheTransferBudget() async {
        let data = Data(repeating: 1, count: SendDroppedFiles.maxRawBytes / 2 + 1)
        await #expect(throws: AgentWorkflowError.self) {
            try await AgentChatAttachmentStore.liveValue.stage([.init(name: "a.txt", data: data), .init(name: "b.txt", data: data)])
        }
    }

    @Test
    func readPreviewValidatesRealImagesDownscalesLargeDropsAndRejectsDisguisedOrUnsafeTargets() async throws {
        let fm = FileManager.default
        let isolatedTmp = fm.temporaryDirectory.appendingPathComponent("ctrlx-preview-test-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: isolatedTmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: isolatedTmp) }

        let chatDir = isolatedTmp.appendingPathComponent("ctrlx-drop-chat-\(UUID())", isDirectory: true)
        let dropDir = isolatedTmp.appendingPathComponent("ctrlx-drop-\(UUID())", isDirectory: true)
        let bufDir = isolatedTmp.appendingPathComponent("ctrlx-drop-buf-\(UUID())", isDirectory: true)
        let outsideFile = isolatedTmp.appendingPathComponent("outside.png")
        try fm.createDirectory(at: chatDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dropDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: bufDir, withIntermediateDirectories: true)

        let smallPNG = try makePNG(width: 24, height: 24)
        let largePNG = try makePNG(width: 900, height: 900, noisy: true)
        #expect(largePNG.count > SendDroppedFiles.maxRawBytes)

        // 1. Valid small PNG & valid SVG succeed.
        let validPNG = chatDir.appendingPathComponent("1-Image.png")
        try smallPNG.write(to: validPNG)
        #expect(try await AgentChatAttachmentStore.readPreview(at: validPNG.path, temporaryDirectory: isolatedTmp) == smallPNG)

        let validSVG = chatDir.appendingPathComponent("2-chart.svg")
        let svgBytes = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><rect width="16" height="16"/></svg>"#.utf8)
        try svgBytes.write(to: validSVG)
        #expect(try await AgentChatAttachmentStore.readPreview(at: validSVG.path, temporaryDirectory: isolatedTmp) == svgBytes)

        // 2. Large local terminal drop (> 512 KiB) is downscaled to <= 512 KiB valid JPEG.
        let largeDrop = dropDir.appendingPathComponent("big-screenshot.png")
        try largePNG.write(to: largeDrop)
        let downscaled = try #require(try await AgentChatAttachmentStore.readPreview(at: largeDrop.path, temporaryDirectory: isolatedTmp))
        #expect(!downscaled.isEmpty && downscaled.count <= SendDroppedFiles.maxRawBytes)
        #expect(CGImageSourceCreateWithData(downscaled as CFData, nil) != nil)

        // 3. Disguised text/PDF/corrupted bytes/invalid SVG/XXE SVG are rejected (P2-2).
        let disguisedPNG = chatDir.appendingPathComponent("3-fake.png")
        try Data("not an image at all".utf8).write(to: disguisedPNG)
        #expect(try await AgentChatAttachmentStore.readPreview(at: disguisedPNG.path, temporaryDirectory: isolatedTmp) == nil)

        let disguisedPDF = chatDir.appendingPathComponent("3b-doc.png")
        let minimalPDF = "%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n"
        try Data(minimalPDF.utf8).write(to: disguisedPDF)
        #expect(try await AgentChatAttachmentStore.readPreview(at: disguisedPDF.path, temporaryDirectory: isolatedTmp) == nil)

        let fakeSVG = chatDir.appendingPathComponent("4-fake.svg")
        try Data("<html><body>not svg</body></html>".utf8).write(to: fakeSVG)
        #expect(try await AgentChatAttachmentStore.readPreview(at: fakeSVG.path, temporaryDirectory: isolatedTmp) == nil)

        let xxeSVG = chatDir.appendingPathComponent("5-xxe.svg")
        try Data(#"<!DOCTYPE svg [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><svg>&xxe;</svg>"#.utf8).write(to: xxeSVG)
        #expect(try await AgentChatAttachmentStore.readPreview(at: xxeSVG.path, temporaryDirectory: isolatedTmp) == nil)

        let corruptedPNG = chatDir.appendingPathComponent("6-corrupt.png")
        try Data(smallPNG.prefix(24)).write(to: corruptedPNG)
        #expect(try await AgentChatAttachmentStore.readPreview(at: corruptedPNG.path, temporaryDirectory: isolatedTmp) == nil)

        // 4. Non-image, buf dir, missing file, symlinked file, symlinked dir, nested subdir, and FIFO all return nil.
        let txtFile = chatDir.appendingPathComponent("7-notes.txt")
        try Data("hello".utf8).write(to: txtFile)
        #expect(try await AgentChatAttachmentStore.readPreview(at: txtFile.path, temporaryDirectory: isolatedTmp) == nil)

        let bufPNG = bufDir.appendingPathComponent("1-buf.png")
        try smallPNG.write(to: bufPNG)
        #expect(try await AgentChatAttachmentStore.readPreview(at: bufPNG.path, temporaryDirectory: isolatedTmp) == nil)

        #expect(try await AgentChatAttachmentStore.readPreview(at: chatDir.appendingPathComponent("missing.png").path, temporaryDirectory: isolatedTmp) == nil)

        try smallPNG.write(to: outsideFile)
        let symlinkFile = chatDir.appendingPathComponent("8-link.png")
        try fm.createSymbolicLink(at: symlinkFile, withDestinationURL: outsideFile)
        #expect(try await AgentChatAttachmentStore.readPreview(at: symlinkFile.path, temporaryDirectory: isolatedTmp) == nil)

        let symlinkDir = isolatedTmp.appendingPathComponent("ctrlx-drop-chat-\(UUID())")
        try fm.createSymbolicLink(at: symlinkDir, withDestinationURL: chatDir)
        #expect(try await AgentChatAttachmentStore.readPreview(at: symlinkDir.appendingPathComponent("1-Image.png").path, temporaryDirectory: isolatedTmp) == nil)

        let nestedDir = chatDir.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedPNG = nestedDir.appendingPathComponent("nested.png")
        try smallPNG.write(to: nestedPNG)
        #expect(try await AgentChatAttachmentStore.readPreview(at: nestedPNG.path, temporaryDirectory: isolatedTmp) == nil)

        let fifoURL = chatDir.appendingPathComponent("9-pipe.png")
        #expect(mkfifo(fifoURL.path, 0o600) == 0)
        #expect(try await AgentChatAttachmentStore.readPreview(at: fifoURL.path, temporaryDirectory: isolatedTmp) == nil)
    }

    @Test("Staging 239/240-byte filenames and angle-bracket names stays parseable and previewable (P2-6)")
    func stagingMaxLengthAndAngleBracketNamesStayParseableAndPreviewable() async throws {
        let png = try makePNG(width: 16, height: 16)
        let name239 = String(repeating: "a", count: 235) + ".png"
        let name240 = String(repeating: "b", count: 236) + ".png"
        #expect(name239.utf8.count == 239 && name240.utf8.count == 240)

        let paths = try await AgentChatAttachmentStore.liveValue.stage([
            .init(name: name239, data: png),
            .init(name: name240, data: png),
            .init(name: "A<B.png", data: png),
            .init(name: "A>B.png", data: png),
        ])
        let directory = try URL(fileURLWithPath: #require(paths.first)).deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }

        let message = paths.map { "<\($0)>" }.joined(separator: " ")
        let parsed = ChatStagedAttachmentParser.extractAttachments(from: message)
        #expect(parsed.count == 4)
        #expect(parsed[0].displayName == name239)
        #expect(parsed[1].displayName == name240)
        #expect(parsed[2].displayName == "A_B.png")
        #expect(parsed[3].displayName == "A_B.png")
        #expect(!ChatStagedAttachmentParser.displayText(for: message).contains("ctrlx-drop"))
        for path in paths {
            #expect(!path.contains("<") && !path.contains(">"))
            #expect(try await AgentChatAttachmentStore.liveValue.readPreview(path) == png)
        }
    }
}
