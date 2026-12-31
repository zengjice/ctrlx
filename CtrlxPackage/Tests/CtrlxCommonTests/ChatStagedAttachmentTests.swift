import CtrlxNetworking
import Dependencies
import Foundation
import Testing
@testable import CtrlxCommon
@testable import CtrlxCore

#if os(macOS)
    import AppKit
    import CoreGraphics
    import ImageIO
    import SwiftUI
    import UniformTypeIdentifiers
    import WebKit
#endif

@MainActor
@Suite(.serialized)
struct ChatStagedAttachmentTests {
    private static let sampleUUID = "0167015B-595B-4A88-9DE6-7AEC9C41A5D0"
    private static let secondUUID = "A2345678-1234-4567-89AB-CDEF01234567"

    // MARK: - Parser & Truncation Tests (P2-1)

    @Test
    func parsesChatStagedAndTerminalDropPathsAndStripsChatIndexPrefix() {
        let chatImage = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg"
        let chatSecond = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/12-photo-1.png"
        let chatPDF = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/2-spec.pdf"
        let termImage = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-\(Self.secondUUID)/My\\ Screenshot\\ \\(1\\).png"
        let termUnescaped = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-\(Self.secondUUID)/My Screenshot (1).png"

        let text = "请看附件\n\n<\(chatImage)> <\(chatSecond)> <\(chatPDF)>\n\(termImage)"
        let attachments = ChatStagedAttachmentParser.extractAttachments(from: text)

        #expect(attachments.count == 4)
        #expect(attachments[0] == .init(rawPath: chatImage, displayName: "Image.jpg", isImage: true, isTruncated: false))
        #expect(attachments[1] == .init(rawPath: chatSecond, displayName: "photo-1.png", isImage: true, isTruncated: false))
        #expect(attachments[2] == .init(rawPath: chatPDF, displayName: "spec.pdf", isImage: false, isTruncated: false))
        #expect(attachments[3] == .init(rawPath: termUnescaped, displayName: "My Screenshot (1).png", isImage: true, isTruncated: false))

        let fallback = ChatStagedAttachmentParser.displayText(for: text)
        #expect(!fallback.contains("ctrlx-drop"))
        #expect(fallback.contains("[Image.jpg]"))
        #expect(fallback.contains("[photo-1.png]"))
        #expect(fallback.contains("[spec.pdf]"))
        #expect(fallback.contains("[My Screenshot (1).png]"))
    }

    @Test
    func ignoresCodeBlocksBackticksSkillsWorkspacePathsAndMalformedPaths() {
        let valid = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg"
        let text = """
        普通正文 /Users/me/project/Image.jpg 和 <repo:outputs/image.png> 和 https://example.com/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg
        行内代码 `<\(valid)>`
        ```
        <\(valid)>
        /tmp/ctrlx-drop-\(Self.secondUUID)/shot.png
        ```
        <skill>
        <name>demo</name>
        <path>/skills/demo/SKILL.md</path>
        <\(valid)>
        </skill>
        </tmp/ctrlx-drop-buf-\(Self.sampleUUID)/1-Image.jpg>
        </tmp/ctrlx-drop-chat-not-a-uuid/1-Image.jpg>
        </tmp/ctrlx-drop-chat-\(Self.sampleUUID)/nested/1-Image.jpg>
        </tmp/../ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg>
        """
        #expect(ChatStagedAttachmentParser.extractAttachments(from: text).isEmpty)
        #expect(ChatStagedAttachmentParser.displayText(for: text) == text)
    }

    @Test
    func truncatedPreviewHidesPartialTempPathAcross4096And256ByteBoundaries() {
        let fullPath = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg"
        let cuts = [
            // Cut mid-filename
            "查看问题\n\n</var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Imag",
            // Cut mid-UUID
            "查看问题\n\n</var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-0167015B-59",
            // Cut mid-prefix
            "查看问题\n\n</var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-dro",
            // Cut at 256-byte boundary before ctrlx-drop- even appears (bracketed Chat drop)
            String(repeating: "a", count: 230) + "\n\n</var/folders/lj/k5dn64",
            // Cut bare terminal drop mid-prefix
            String(repeating: "b", count: 4_060) + " /var/folders/lj/x/T/ctrlx-dro",
            // Cut bare terminal drop BEFORE ctrlx-drop- even appears at 256 / 4,096 byte boundary (P2-1)
            String(repeating: "c", count: 220) + " /var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx",
            String(repeating: "d", count: 230) + " /var/folders/lj/k5dn64",
            String(repeating: "e", count: 4_070) + " /tmp/ctrlx",
            // Cut bare dotfile (`.env`) right at the first `.` or `..` (P2-1)
            String(repeating: "f", count: 180) + " /var/folders/lj/x/T/ctrlx-drop-\(Self.secondUUID)/.",
            String(repeating: "g", count: 4_020) + " /var/folders/lj/x/T/ctrlx-drop-\(Self.secondUUID)/..",
            // Cut bare `photo.jpg.txt` right at `photo.jpg` at 256 / 4,096 byte boundary (P2-1)
            String(repeating: "h", count: 180) + " /var/folders/lj/x/T/ctrlx-drop-\(Self.secondUUID)/photo.jpg",
            String(repeating: "i", count: 4_020) + " /var/folders/lj/x/T/ctrlx-drop-\(Self.secondUUID)/photo.jpg",
        ]
        for cut in cuts {
            let segments = ChatStagedAttachmentParser.parse(cut, isTruncatedPreview: true)
            let truncatedItems = segments.compactMap { segment -> ChatStagedAttachment? in
                if case let .attachment(item) = segment {
                    return item
                }
                return nil
            }
            #expect(truncatedItems.count == 1, "Expected truncated attachment for: \(cut.suffix(60))")
            #expect(truncatedItems.first?.isTruncated == true)
            // Security extractors must never treat truncated paths as loadable attachments.
            #expect(ChatStagedAttachmentParser.extractAttachments(from: cut, isTruncatedPreview: true).isEmpty)
            let display = ChatStagedAttachmentParser.displayText(for: cut, isTruncatedPreview: true)
            #expect(!display.contains("/var/folders/"))
            #expect(!display.contains("/tmp/ctrlx"))
            #expect(!display.contains("ctrlx-drop"))
        }

        // Complete non-truncated message ending with bare `photo.jpg` still parses as loadable image.
        let bareComplete = "看图 /var/folders/lj/x/T/ctrlx-drop-\(Self.secondUUID)/photo.jpg"
        let bareParsed = ChatStagedAttachmentParser.extractAttachments(from: bareComplete)
        #expect(bareParsed.count == 1 && bareParsed[0].displayName == "photo.jpg" && bareParsed[0].isImage && !bareParsed[0].isTruncated)

        // Non-truncated ordinary messages ending with `ctrlx-drop-deadbeef` or temp directories must NOT be misclassified (P2-1).
        let ordinaryComplete = [
            "检查目录 /repo/ctrlx-drop-deadbeef",
            "路径 </var/folders/lj/k5dn64",
            "缓存 /var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/C/clang",
        ]
        for line in ordinaryComplete {
            #expect(ChatStagedAttachmentParser.displayText(for: line, isTruncatedPreview: false) == line)
            #expect(ChatStagedAttachmentParser.extractAttachments(from: line).isEmpty)
        }

        // Traversal or non-T temp subpaths must NEVER be classified as truncated attachments even when truncated (P2-1).
        let rejectedTruncated = [
            "越界 </var/folders/../../etc/ctrlx-drop-deadbeef",
            "越界 /var/folders/../ctrlx-drop-deadbeef",
            "无关缓存 /var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/C/clang",
            "无关工具 /var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/other-tool",
            "无关临时 </tmp/other-notes",
        ]
        for line in rejectedTruncated {
            #expect(ChatStagedAttachmentParser.displayText(for: line, isTruncatedPreview: true) == line)
        }

        // Once the full text arrives, complete path parses normally.
        let complete = "查看问题\n\n<\(fullPath)>"
        let parsed = ChatStagedAttachmentParser.extractAttachments(from: complete)
        #expect(parsed.count == 1 && parsed[0].rawPath == fullPath && parsed[0].displayName == "Image.jpg" && parsed[0].isImage)
    }

    @Test("Parser handles 239/240-byte staged filenames and legacy angle-bracket names without leaking paths (P2-6)")
    func parserHandlesMaxLengthAndLegacyAngleBracketFilenames() {
        let name238 = String(repeating: "x", count: 234) + ".png"
        let name239 = String(repeating: "y", count: 235) + ".png"
        let name240 = String(repeating: "z", count: 236) + ".png"
        let base = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)"
        let p238 = "\(base)/1-\(name238)"
        let p239 = "\(base)/1-\(name239)"
        let p240 = "\(base)/16-\(name240)"
        let legacyLT = "\(base)/1-A<B.png"
        let legacyGT = "\(base)/2-A>B.png"
        let legacyGTSpace = "\(base)/3-A> B.png"
        let adjacentA = "\(base)/4-a.png"
        let adjacentB = "\(base)/5-b.png"
        let readmePath = "\(base)/6-README"

        let text = "<\(p238)> <\(p239)> <\(p240)> <\(legacyLT)> <\(legacyGT)> <\(legacyGTSpace)> <\(adjacentA)><\(adjacentB)> check x > y"
        let items = ChatStagedAttachmentParser.extractAttachments(from: text)
        #expect(items.count == 8)
        #expect(items[0].displayName == name238)
        #expect(items[1].displayName == name239)
        #expect(items[2].displayName == name240)
        #expect(items[3].displayName == "A<B.png" && items[3].rawPath == legacyLT)
        #expect(items[4].displayName == "A>B.png" && items[4].rawPath == legacyGT)
        #expect(items[5].displayName == "A> B.png" && items[5].rawPath == legacyGTSpace)
        #expect(items[6].displayName == "a.png")
        #expect(items[7].displayName == "b.png")
        let fallback = ChatStagedAttachmentParser.displayText(for: text)
        #expect(!fallback.contains("ctrlx-drop"))
        #expect(fallback.hasSuffix("check x > y"))

        // Adjacent CJK prose with `>`, adjacent `<repo:...>` link, and prose ending in `.png>` must NEVER be swallowed (P2-6).
        let imgPath = "\(base)/1-Image.jpg"
        let proseCase = "<\(imgPath)>，若x>0"
        #expect(ChatStagedAttachmentParser.extractAttachments(from: proseCase).map(\.displayName) == ["Image.jpg"])
        #expect(ChatStagedAttachmentParser.displayText(for: proseCase) == "[Image.jpg]，若x>0")

        let repoCase = "<\(imgPath)><repo:README.md>"
        #expect(ChatStagedAttachmentParser.extractAttachments(from: repoCase).map(\.displayName) == ["Image.jpg"])
        #expect(ChatStagedAttachmentParser.displayText(for: repoCase) == "[Image.jpg]<repo:README.md>")

        let readmeRepoCase = "<\(readmePath)><repo:README.md>"
        #expect(ChatStagedAttachmentParser.extractAttachments(from: readmeRepoCase).map(\.displayName) == ["README"])
        #expect(ChatStagedAttachmentParser.displayText(for: readmeRepoCase) == "[README]<repo:README.md>")

        let readmeProseCase = "<\(readmePath)>，若x>"
        #expect(ChatStagedAttachmentParser.extractAttachments(from: readmeProseCase).map(\.displayName) == ["README"])
        #expect(ChatStagedAttachmentParser.displayText(for: readmeProseCase) == "[README]，若x>")

        let trailingFileProseCase = "<\(imgPath)> check b.png>"
        #expect(ChatStagedAttachmentParser.extractAttachments(from: trailingFileProseCase).map(\.displayName) == ["Image.jpg"])
        #expect(ChatStagedAttachmentParser.displayText(for: trailingFileProseCase) == "[Image.jpg] check b.png>")
    }

    // MARK: - Cache Tests

    @Test
    func cacheIsolatesHostsAndConversationsMigratesAndEvictsLRU() async throws {
        let cache = ChatStagedAttachmentCache(maxEntries: 2, maxTotalBytes: 4_096, maxSingleEntryBytes: 2_048)
        let path = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg"
        let bytesA = Data(repeating: 0x11, count: 1_500)
        let bytesB = Data(repeating: 0x22, count: 1_500)
        let bytesC = Data(repeating: 0x33, count: 1_500)

        let hostAConv1 = ChatStagedAttachmentCache.Key(hostScope: "host-a", conversationScope: "process:rt-1", path: path)
        let hostAConv2 = ChatStagedAttachmentCache.Key(hostScope: "host-a", conversationScope: "conversation:codex:other", path: path)
        let hostBConv1 = ChatStagedAttachmentCache.Key(hostScope: "host-b", conversationScope: "process:rt-1", path: path)

        cache.store(bytesA, for: hostAConv1)
        #expect(cache.data(for: hostAConv1) == bytesA)
        #expect(cache.data(for: hostAConv2) == nil)
        #expect(cache.data(for: hostBConv1) == nil)

        // Migrating process scope -> conversation scope preserves the cached preview under the new scope only.
        cache.migrate(hostScope: "host-a", from: "process:rt-1", to: "conversation:codex:thread-1")
        let migratedKey = ChatStagedAttachmentCache.Key(hostScope: "host-a", conversationScope: "conversation:codex:thread-1", path: path)
        #expect(cache.data(for: hostAConv1) == nil)
        #expect(cache.data(for: migratedKey) == bytesA)

        // Oversized single entry is ignored.
        let oversized = ChatStagedAttachmentCache.Key(hostScope: "host-a", conversationScope: "conversation:codex:thread-1", path: path + ".big")
        cache.store(Data(repeating: 0x99, count: 3_000), for: oversized)
        #expect(cache.data(for: oversized) == nil)

        // LRU eviction keeps recently accessed entries within maxEntries / maxTotalBytes.
        let key2 = ChatStagedAttachmentCache.Key(hostScope: "host-a", conversationScope: "conversation:codex:thread-1", path: "/tmp/2")
        let key3 = ChatStagedAttachmentCache.Key(hostScope: "host-a", conversationScope: "conversation:codex:thread-1", path: "/tmp/3")
        cache.store(bytesB, for: key2)
        // Touch migratedKey so key2 becomes LRU.
        #expect(cache.data(for: migratedKey) == bytesA)
        cache.store(bytesC, for: key3)
        #expect(cache.data(for: key2) == nil)
        #expect(cache.data(for: migratedKey) == bytesA)
        #expect(cache.data(for: key3) == bytesC)

        // Concurrent loads coalesce into a single fetch.
        var fetches = 0
        let gate = AsyncStream<Void>.makeStream()
        let sharedKey = ChatStagedAttachmentCache.Key(hostScope: "host-c", conversationScope: "conv-c", path: path)
        let first = Task {
            try await cache.load(for: sharedKey) {
                fetches += 1
                for await _ in gate.stream {
                    break
                }
                return bytesA
            }
        }
        let second = Task {
            try await cache.load(for: sharedKey) {
                fetches += 1
                return bytesB
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        gate.continuation.yield()
        gate.continuation.finish()
        let firstResult = try await first.value
        let secondResult = try await second.value
        #expect(fetches == 1 && firstResult == bytesA && secondResult == bytesA)
    }

    @Test
    func draftsPersistenceStoresMetadataOnlyAndNeverWritesImageBytesToUserDefaults() {
        let preferences = PreferencesService.inMemory()
        let drafts = ChatDrafts(preferences: preferences)
        let path = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg"
        drafts.setText("看看", host: "local", conversation: "conv-1")
        drafts.setAttachments([.init(name: "Image.jpg", path: path)], host: "local", conversation: "conv-1")
        let storageKey = "orbie.chat.draft." + Data("local\0conv-1".utf8).base64EncodedString()
        let raw = preferences.data(forKey: storageKey)
        #expect(raw != nil && (raw?.count ?? 0) < 1_024)
        #expect(drafts.persistedDraft(host: "local", conversation: "conv-1").attachments.map(\.path) == [path])
        #expect(drafts.draft(host: "local", conversation: "conv-1").messageText == "看看\n\n<\(path)>")
    }

    // MARK: - WebKit Rendering Tests (macOS & iOS compact mode, P2-1 / P2-2 / P2-3 / P2-4)

    #if os(macOS)
        private func samplePNGBytes(width: Int = 24, height: Int = 24) throws -> Data {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let context = try #require(CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let image = try #require(context.makeImage())
            let output = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            #expect(CGImageDestinationFinalize(destination))
            return output as Data
        }

        private func mount(_ view: WKWebView, width: CGFloat = 390, height: CGFloat = 700) -> NSWindow {
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: width, height: height), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            window.orderBack(nil)
            return window
        }

        private func wait(_ web: WKWebView, _ expression: String, timeout: Duration = .seconds(5), sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if (try? await web.evaluateJavaScript(expression)) as? Bool == true {
                    return
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            let final = (try? await web.evaluateJavaScript(expression)) as? Bool == true
            #expect(final, "Timed out waiting for JS: \(expression)", sourceLocation: sourceLocation)
        }

        private func bool(_ web: WKWebView, _ expression: String) async throws -> Bool {
            try await web.evaluateJavaScript(expression) as? Bool ?? false
        }

        @Test("Pending user bubble renders inline thumbnail, non-image file chip, hides raw temp path, and survives streaming replies while expanded", arguments: [true, false])
        func userBubbleRendersThumbnailsFileChipsAndKeepsExpandedPreviewAcrossStreamingReplies(compactIOS: Bool) async throws {
            _ = NSApplication.shared
            let png = try samplePNGBytes()
            let imgPath = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg"
            let pdfPath = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/2-report.pdf"
            let termPath = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-\(Self.secondUUID)/My\\ Shot.png"
            let termUnescaped = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-\(Self.secondUUID)/My Shot.png"
            let id = UUID()
            let text = "请排查图中的问题\n\n<\(imgPath)> <\(pdfPath)>\n\(termPath)"

            var requestedPaths: [String] = []
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            renderer.mobileResources = compactIOS
            renderer.userAttachmentImageLoader = { _, path in
                requestedPaths.append(path)
                return png
            }

            // Initial state: pending with answer == nil ("Working..."), matching the reported iOS screenshot.
            renderer.update(
                messages: [.init(id: id, text: text, answer: nil, pending: true)],
                title: "Codex",
                dark: false,
                attachmentPreviewToken: "1|1|gen1"
            )
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web, width: compactIOS ? 390 : 1_000, height: 700)
            defer {
                renderer.stop()
                window.close()
            }

            try await wait(web, "document.querySelectorAll('.user .user-attachment-image').length === 2")
            #expect(try await bool(web, "!document.querySelector('.user').innerText.includes('/var/folders/') && !document.querySelector('.user').innerText.includes('ctrlx-drop')"))
            #expect(try await bool(web, "document.querySelector('.user').innerText.includes('请排查图中的问题')"))
            #expect(try await bool(web, "document.querySelectorAll('.user .user-attachment-chip.is-file').length === 1 && document.querySelector('.user .user-attachment-chip.is-file').textContent.includes('report.pdf')"))
            #expect(requestedPaths.contains(imgPath) && requestedPaths.contains(termUnescaped))
            #expect(!requestedPaths.contains(pdfPath))

            // Open the user thumbnail zoom preview, then stream multiple assistant replies (P2-4).
            _ = try await web.evaluateJavaScript("document.querySelector('.user .user-attachment-image').click(); true")
            if compactIOS {
                try await wait(web, "!!document.querySelector('dialog.resource-modal[open]')")
            } else {
                try await wait(web, "document.querySelector('.user .user-attachment-image').classList.contains('expanded-image') && document.querySelector('article').classList.contains('expanding')")
            }

            for chunk in ["正在定位中…", "正在定位中…\n\n已完成第一步检查。", "正在定位中…\n\n已完成第一步检查。\n\n给出最终结论。"] {
                renderer.update(
                    messages: [.init(id: id, text: text, answer: chunk, pending: chunk != "正在定位中…\n\n已完成第一步检查。\n\n给出最终结论。")],
                    title: "Codex",
                    dark: false,
                    attachmentPreviewToken: "1|1|gen1"
                )
                try await wait(web, "document.querySelector('.reply').textContent.includes('\(chunk.components(separatedBy: "\n").last ?? chunk)')")
                if compactIOS {
                    #expect(try await bool(web, "!!document.querySelector('dialog.resource-modal[open]')"))
                } else {
                    #expect(try await bool(web, "document.querySelector('.user .user-attachment-image').classList.contains('expanded-image')"))
                }
            }

            // Close expanded preview cleanly (even after transitioning to an offline preview token, P2-8).
            if compactIOS {
                #expect(renderer.isResourceExpanded)
                renderer.update(
                    messages: [.init(id: id, text: text, answer: "正在定位中…\n\n已完成第一步检查。\n\n给出最终结论。", pending: false)],
                    title: "Codex",
                    dark: false,
                    attachmentPreviewToken: "0|0|0|0|gen1"
                )
                try await Task.sleep(for: .milliseconds(50))
                #expect(try await bool(web, "!!document.querySelector('dialog.resource-modal[open]')"))
                _ = try await web.evaluateJavaScript("document.querySelector('dialog.resource-modal header button').click(); true")
                try await wait(web, "!document.querySelector('dialog.resource-modal[open]')")
                try await Task.sleep(for: .milliseconds(50))
                #expect(!renderer.isResourceExpanded)
            } else {
                _ = try await web.evaluateJavaScript("document.querySelector('.user .user-attachment-image.expanded-image').click(); true")
                try await wait(web, "!document.querySelector('.user .user-attachment-image.expanded-image')")
            }
        }

        @Test("Unavailable/corrupt images degrade to placeholder chip, SVG is sanitized, reconnect retries automatically, and stale responses are discarded (P2-2, P2-3)")
        func fallbackSanitizationReconnectRetryAndStaleDiscard() async throws {
            _ = NSApplication.shared
            let png = try samplePNGBytes()
            let id = UUID()
            let imgPath = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg"
            let svgPath = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)/2-diagram.svg"
            let text = "看看\n\n<\(imgPath)> <\(svgPath)>"

            var online = false
            var corruptOnce = true
            let staleGate = AsyncStream<Void>.makeStream()
            defer { staleGate.continuation.finish() }
            var holdStale = false
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            renderer.mobileResources = true
            renderer.userAttachmentImageLoader = { _, path in
                if holdStale, path == imgPath {
                    for await _ in staleGate.stream {
                        break
                    }
                    return png
                }
                guard online else { return nil }
                if path == imgPath, corruptOnce {
                    corruptOnce = false
                    return Data("not-a-real-image".utf8)
                }
                if path == svgPath {
                    return Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><script>window.svgPwned=true</script><rect width="20" height="20"/></svg>"#.utf8)
                }
                return png
            }

            // 1. Offline: both fall back cleanly to placeholder chips without error banners or raw paths.
            renderer.update(messages: [.init(id: id, text: text, answer: nil, pending: true)], title: "Codex", dark: false, attachmentPreviewToken: "0|0|offline")
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer {
                renderer.stop()
                window.close()
            }

            try await wait(web, "document.querySelectorAll('.user .user-attachment-chip.is-image:not(.is-loading)').length === 2")
            #expect(try await bool(web, "document.querySelector('.user').innerText.includes('Image.jpg') && document.querySelector('.user').innerText.includes('diagram.svg') && !document.querySelector('.user').innerText.includes('/var/folders/') && !document.querySelector('.user .issue')"))

            // 2. Reconnect: SVG loads sanitized (no script execution), corrupt img degrades cleanly to placeholder.
            online = true
            renderer.update(messages: [.init(id: id, text: text, answer: nil, pending: true)], title: "Codex", dark: false, attachmentPreviewToken: "1|1|gen-online-1")
            try await wait(web, "document.querySelectorAll('.user .user-attachment-image').length === 1 && document.querySelectorAll('.user .user-attachment-chip.is-image:not(.is-loading)').length === 1")
            #expect(try await bool(web, "!window.svgPwned"))

            // 3. Stale response during token transition is discarded, and subsequent reconnect loads the real thumbnail.
            holdStale = true
            renderer.update(messages: [.init(id: id, text: text, answer: nil, pending: true)], title: "Codex", dark: false, attachmentPreviewToken: "1|1|gen-stale")
            try await Task.sleep(for: .milliseconds(60))
            // Switch token to offline before stale response resolves -> must NOT render stale image!
            holdStale = false
            online = false
            renderer.update(messages: [.init(id: id, text: text, answer: nil, pending: true)], title: "Codex", dark: false, attachmentPreviewToken: "0|0|offline-2")
            staleGate.continuation.yield()
            try await Task.sleep(for: .milliseconds(80))
            #expect(try await bool(web, "document.querySelectorAll('.user .user-attachment-image').length === 1"))

            // Final reconnect loads the remaining image cleanly.
            online = true
            renderer.update(messages: [.init(id: id, text: text, answer: nil, pending: true)], title: "Codex", dark: false, attachmentPreviewToken: "1|1|gen-online-2")
            try await wait(web, "document.querySelectorAll('.user .user-attachment-image').length === 2")
        }

        @Test("Truncated input preview hides partial temp path and upgrades to thumbnail when full text arrives (P2-1)")
        func truncatedPreviewUpgradesToThumbnailWhenFullTextLoads() async throws {
            _ = NSApplication.shared
            let png = try samplePNGBytes()
            let id = UUID()
            let fullPath = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Image.jpg"
            let truncatedText = "检查日志\n\n</var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-Imag"
            let fullText = "检查日志\n\n<\(fullPath)>"

            var loaderCalls = 0
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            renderer.mobileResources = true
            renderer.userAttachmentImageLoader = { _, _ in
                loaderCalls += 1
                return png
            }

            renderer.update(
                messages: [.init(id: id, text: truncatedText, answer: nil, pending: true)],
                title: "Codex",
                dark: false,
                inputPreviewIDs: [id],
                attachmentPreviewToken: "1|1|gen1"
            )
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer {
                renderer.stop()
                window.close()
            }

            try await wait(web, "document.querySelectorAll('.user .user-attachment-chip').length === 1")
            #expect(try await bool(web, "!document.querySelector('.user').innerText.includes('/var/folders/') && !document.querySelector('.user').innerText.includes('ctrlx-drop')"))
            #expect(loaderCalls == 0)

            // Full text loads -> upgrades immediately to real thumbnail.
            renderer.update(
                messages: [.init(id: id, text: fullText, answer: nil, pending: true)],
                title: "Codex",
                dark: false,
                inputPreviewIDs: [],
                attachmentPreviewToken: "1|1|gen1"
            )
            try await wait(web, "document.querySelectorAll('.user .user-attachment-image').length === 1")
            #expect(loaderCalls == 1)
        }

        @Test("ChatConversationView uses session-scoped cache offline and on old Hosts without RPC, isolates Hosts/sessions, and recovers previews on reconnect")
        func conversationViewCacheFirstOldHostGateAndReconnectRecovery() async throws {
            try await withDependencies {
                $0[PreferencesService.self] = .inMemory()
                $0[ClipboardClient.self].setString = { _ in }
            } operation: {
                _ = NSApplication.shared
                let png = try samplePNGBytes()
                let hostID = UUID()
                let instance = AgentWorkflowInstance(
                    hostID: hostID,
                    pluginID: "codex",
                    processID: 42,
                    processRuntimeID: "rt-42",
                    workspacePane: .init(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID()),
                    paneID: "%9",
                    conversationID: "conv-cache-test",
                    displayName: "Codex",
                    workingDirectory: "/work",
                    capabilities: nil,
                    readiness: .ready
                )
                let cachedPath = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-cached.png"
                let remotePath = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.secondUUID)/2-remote.png"
                let messageID = UUID()
                let message = RichChatMessage(
                    id: messageID,
                    text: "查看两张图\n\n<\(cachedPath)> <\(remotePath)>",
                    answer: nil,
                    pending: true,
                    source: .init(instance)
                )

                let cache = ChatStagedAttachmentCache()
                let sessionScope = "conversation:codex:conv-cache-test"
                cache.store(png, for: .init(hostScope: "host-a", conversationScope: sessionScope, path: cachedPath))
                // Store remotePath under a DIFFERENT host/conversation to verify strict isolation.
                cache.store(png, for: .init(hostScope: "host-b", conversationScope: sessionScope, path: remotePath))
                cache.store(png, for: .init(hostScope: "host-a", conversationScope: "conversation:codex:other", path: remotePath))

                @MainActor
                final class ConnectionBox {
                    var connected = true
                    var supportsPreview = false
                    var generation = UUID()
                    var hostPreviewRequests = 0
                }
                let stateBox = ConnectionBox()

                let adapter = ChatSessionAdapter(
                    id: "host-a:pane",
                    draftScopeHost: "host-a",
                    initialDraftScope: sessionScope,
                    isRoleSession: false,
                    title: "Codex",
                    pluginID: "codex",
                    readScopeKey: "read-host-a",
                    targetIdentityKey: "target-host-a",
                    isConnected: { stateBox.connected },
                    isReady: { stateBox.connected },
                    isSupported: { true },
                    generation: { stateBox.generation },
                    loadStagedAttachment: { _, path, state in
                        guard state.supportsStagedAttachmentPreview else { return nil }
                        stateBox.hostPreviewRequests += 1
                        return path == remotePath ? png : nil
                    },
                    loadSnapshot: { _, _, _, _, _, _ in
                        ChatPageSnapshot(
                            hostID: hostID,
                            conversationID: instance.conversationID,
                            title: "Codex",
                            instance: instance,
                            source: .native,
                            messages: [message],
                            supportsStagedAttachmentPreview: stateBox.supportsPreview
                        )
                    },
                    loadText: { _, _, _ in "" },
                    send: { _ in .init() },
                    receipt: { _ in .init() },
                    stopWaiting: { _, _ in .init() },
                    respond: { _, _, _, _, _ in .init() },
                    interrupt: { _, _, _ in .init() },
                    models: { _, _, _, _ in .init(runtimeID: "rt-42", models: [], selection: nil, unavailableReason: nil) }
                )

                let drafts = ChatDrafts(preferences: .inMemory())
                let host = NSHostingView(rootView: ChatConversationView(
                    adapter: adapter,
                    drafts: drafts,
                    stagedAttachmentCache: cache,
                    isVisible: true,
                    refreshRevision: 0
                ).environment(\.scenePhase, .active))
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 420, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }

                @MainActor
                func findWebView(_ view: NSView?) -> WKWebView? {
                    guard let view else { return nil }
                    if let web = view as? WKWebView {
                        return web
                    }
                    for subview in view.subviews {
                        if let web = findWebView(subview) {
                            return web
                        }
                    }
                    return nil
                }

                let deadline = ContinuousClock.now + .seconds(5)
                var foundWeb: WKWebView?
                while foundWeb == nil, ContinuousClock.now < deadline {
                    foundWeb = findWebView(host)
                    if foundWeb == nil {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                }
                let web = try #require(foundWeb)

                // Old Host (supportsStagedAttachmentPreview == false):
                // 1) cachedPath hits same-session memory cache -> renders thumbnail
                // 2) remotePath misses (isolated from host-b & other session) -> clean placeholder chip
                // 3) ZERO Host RPCs sent to the old Host!
                try await wait(web, "document.querySelectorAll('.user .user-attachment-image').length === 1 && document.querySelectorAll('.user .user-attachment-chip.is-image:not(.is-loading)').length === 1")
                #expect(stateBox.hostPreviewRequests == 0)
                #expect(try await bool(web, "document.querySelector('.user').innerText.includes('remote.png') && !document.querySelector('.user').innerText.includes('/var/folders/')"))

                // Reconnect to updated Host (supportsStagedAttachmentPreview == true, new generation):
                // remotePath placeholder automatically retries and upgrades to thumbnail!
                stateBox.connected = true
                stateBox.supportsPreview = true
                stateBox.generation = UUID()
                host.rootView = ChatConversationView(
                    adapter: adapter,
                    drafts: drafts,
                    stagedAttachmentCache: cache,
                    isVisible: true,
                    refreshRevision: 1
                ).environment(\.scenePhase, .active)
                try await wait(web, "document.querySelectorAll('.user .user-attachment-image').length === 2")
                #expect(stateBox.hostPreviewRequests == 1)
            }
        }

        @Test("Cache never stores late bytes after clear, waiter cancellation, or invalidation predicate (P2-7)")
        func cacheDoesNotStoreStaleBytesAfterClearCancellationOrInvalidation() async throws {
            let cache = ChatStagedAttachmentCache(maxEntries: 8, maxTotalBytes: 64 * 1_024, maxSingleEntryBytes: 16 * 1_024)
            let bytes = Data(repeating: 0x5A, count: 256)

            // 1. Fetcher ignores cancellation and returns bytes AFTER cache.clear() -> cache stays empty.
            let key1 = ChatStagedAttachmentCache.Key(hostScope: "h1", conversationScope: "c1", path: "/tmp/1.png")
            let started1 = AsyncStream<Void>.makeStream()
            let gate1 = AsyncStream<Void>.makeStream()
            let load1 = Task {
                try await cache.load(for: key1) {
                    started1.continuation.yield(())
                    for await _ in gate1.stream {
                        break
                    }
                    return bytes
                }
            }
            for await _ in started1.stream {
                break
            }
            cache.clear()
            gate1.continuation.yield(())
            gate1.continuation.finish()
            _ = try? await load1.value
            try await Task.sleep(for: .milliseconds(25))
            #expect(cache.isEmpty && cache.data(for: key1) == nil)

            // 2. Fetcher ignores cancellation and returns bytes AFTER the sole waiter cancels -> cache stays empty.
            let key2 = ChatStagedAttachmentCache.Key(hostScope: "h1", conversationScope: "c1", path: "/tmp/2.png")
            let started2 = AsyncStream<Void>.makeStream()
            let gate2 = AsyncStream<Void>.makeStream()
            let load2 = Task {
                try await cache.load(for: key2) {
                    started2.continuation.yield(())
                    for await _ in gate2.stream {
                        break
                    }
                    return bytes
                }
            }
            for await _ in started2.stream {
                break
            }
            load2.cancel()
            gate2.continuation.yield(())
            gate2.continuation.finish()
            _ = try? await load2.value
            try await Task.sleep(for: .milliseconds(25))
            #expect(cache.isEmpty && cache.data(for: key2) == nil)

            // 3. shouldStore returning false prevents stale bytes from entering the cache.
            let key3 = ChatStagedAttachmentCache.Key(hostScope: "h1", conversationScope: "c1", path: "/tmp/3.png")
            var stillValid = true
            let started3 = AsyncStream<Void>.makeStream()
            let gate3 = AsyncStream<Void>.makeStream()
            let load3 = Task {
                try await cache.load(for: key3, shouldStore: { stillValid }) {
                    started3.continuation.yield(())
                    for await _ in gate3.stream {
                        break
                    }
                    return bytes
                }
            }
            for await _ in started3.stream {
                break
            }
            stillValid = false
            gate3.continuation.yield(())
            gate3.continuation.finish()
            _ = try await load3.value
            #expect(cache.isEmpty && cache.data(for: key3) == nil)
        }

        @Test("WebKit JS parser matches Swift on P2-1 truncation/ordinary paths and P2-6 239/240-byte and angle-bracket names")
        func webKitJSParserMatchesSwiftOnTruncationAndFilenameBoundaries() async throws {
            _ = NSApplication.shared
            let png = try samplePNGBytes()
            let renderer = RichChatRenderer()
            let base = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-chat-\(Self.sampleUUID)"
            let dropBase = "/var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx-drop-\(Self.secondUUID)"
            let name240 = String(repeating: "n", count: 236) + ".png"
            let idTruncBare = UUID()
            let idTruncDot = UUID()
            let idTruncPhotoPrefix = UUID()
            let idOrdinary = UUID()
            let idTraversal = UUID()
            let idNames = UUID()
            let idAdjacentProse = UUID()
            var requestedPaths: [String] = []
            let imgPath = "\(base)/1-Image.jpg"
            let messages: [RichChatMessage] = [
                .init(id: idTruncBare, text: String(repeating: "a", count: 220) + " /var/folders/lj/k5dn64f52psc95qksnhl53cr0000gn/T/ctrlx", answer: "ok"),
                .init(id: idTruncDot, text: String(repeating: "b", count: 180) + " \(dropBase)/.", answer: "ok"),
                .init(id: idTruncPhotoPrefix, text: String(repeating: "c", count: 180) + " \(dropBase)/photo.jpg", answer: "ok"),
                .init(id: idOrdinary, text: "普通目录 /repo/ctrlx-drop-deadbeef", answer: "ok"),
                .init(id: idTraversal, text: "越界 </var/folders/../../etc/ctrlx-drop-deadbeef", answer: "ok"),
                .init(id: idNames, text: "<\(base)/16-\(name240)> <\(base)/1-A<B.png> <\(base)/2-A>B.png> <\(base)/3-A> B.png> keep > text", answer: "ok"),
                .init(id: idAdjacentProse, text: "<\(imgPath)>，若x>0 <\(imgPath)><repo:README.md>", answer: "ok"),
            ]
            renderer.userAttachmentImageLoader = { _, path in
                requestedPaths.append(path)
                return path == imgPath ? png : nil
            }
            renderer.update(
                messages: messages,
                title: "Codex",
                dark: false,
                inputPreviewIDs: [idTruncBare, idTruncDot, idTruncPhotoPrefix, idTraversal],
                attachmentPreviewToken: "v1"
            )
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web, width: 390)
            defer {
                renderer.stop()
                window.close()
            }

            try await wait(web, "document.querySelectorAll('article').length === 7")
            try await wait(web, "document.querySelectorAll('article[data-message-id=\"\(idAdjacentProse.uuidString)\"] .user .user-attachment-image').length === 2")

            // 1. Bare terminal drop truncated before ctrlx-drop- is hidden as Attachment….
            #expect(try await bool(web, """
            (() => {
              const el = document.querySelector('article[data-message-id="\(idTruncBare.uuidString)"] .user');
              return el.querySelectorAll('.user-attachment-chip').length === 1 && !el.innerText.includes('/var/folders/');
            })()
            """))
            // 2. Truncated dotfile `/.` hides full temp path & UUID as Attachment… (P2-1).
            #expect(try await bool(web, """
            (() => {
              const el = document.querySelector('article[data-message-id="\(idTruncDot.uuidString)"] .user');
              return el.querySelectorAll('.user-attachment-chip').length === 1
                && el.querySelector('.user-attachment-name').textContent === 'Attachment…'
                && !el.innerText.includes('/var/folders/')
                && !el.innerText.includes('\(Self.secondUUID)');
            })()
            """))
            // 3. Truncated bare `photo.jpg` at EOF stays a non-loading truncated chip with ZERO image requests (P2-1).
            #expect(try await bool(web, """
            (() => {
              const el = document.querySelector('article[data-message-id="\(idTruncPhotoPrefix.uuidString)"] .user');
              return el.querySelectorAll('.user-attachment-chip:not(.is-loading)').length === 1
                && el.querySelectorAll('.user-attachment-slot').length === 0
                && !el.innerText.includes('/var/folders/');
            })()
            """))
            #expect(!requestedPaths.contains("\(dropBase)/photo.jpg"))
            // 4. Non-truncated ordinary `/repo/ctrlx-drop-deadbeef` stays plain text.
            #expect(try await bool(web, """
            (() => {
              const el = document.querySelector('article[data-message-id="\(idOrdinary.uuidString)"] .user');
              return el.querySelectorAll('.user-attachment-chip').length === 0 && el.innerText.includes('/repo/ctrlx-drop-deadbeef');
            })()
            """))
            // 5. Traversal path even in truncated preview is NOT replaced with an attachment chip.
            #expect(try await bool(web, """
            (() => {
              const el = document.querySelector('article[data-message-id="\(idTraversal.uuidString)"] .user');
              return el.querySelectorAll('.user-attachment-chip').length === 0 && el.innerText.includes('..');
            })()
            """))
            // 6. 240-byte staged name + legacy A<B.png, A>B.png, and A> B.png all parse cleanly without leaking temp path.
            #expect(try await bool(web, """
            (() => {
              const el = document.querySelector('article[data-message-id="\(idNames.uuidString)"] .user');
              const names = [...el.querySelectorAll('.user-attachment-name')].map(n => n.textContent);
              return names.length === 4
                && names[0] === '\(name240)'
                && names[1] === 'A<B.png'
                && names[2] === 'A>B.png'
                && names[3] === 'A> B.png'
                && !el.innerText.includes('/var/folders/')
                && el.innerText.includes('keep > text');
            })()
            """))
            // 7. Adjacent CJK prose (`，若x>0`) and `<repo:README.md>` are preserved while both Image.jpg thumbnails load (P2-6).
            #expect(try await bool(web, """
            (() => {
              const el = document.querySelector('article[data-message-id="\(idAdjacentProse.uuidString)"] .user');
              return el.querySelectorAll('.user-attachment-image').length === 2
                && el.innerText.includes('，若x>0')
                && el.innerText.includes('<repo:README.md>')
                && !el.innerText.includes('/var/folders/');
            })()
            """))
        }

        @Test("Delayed reconnect waits for ready+verified, recovers same-capability images, avoids old-Host RPCs, prevents stale cache writes, and allows closing/viewing modals offline (P2-3, P2-7, P2-8)")
        func delayedReconnectStaleWriteGuardAndOfflineModalClosing() async throws {
            try await withDependencies {
                $0[ClipboardClient.self].setString = { _ in }
            } operation: {
                _ = NSApplication.shared
                let png = try samplePNGBytes()
                let cache = ChatStagedAttachmentCache(maxEntries: 16, maxTotalBytes: 2 * 1_024 * 1_024, maxSingleEntryBytes: 1_024 * 1_024)
                let hostID = UUID()
                let pane = WorkspacePaneIdentity(serverID: "srv", sessionID: UUID(), windowID: UUID(), paneID: UUID())
                let instance = AgentWorkflowInstance(
                    hostID: hostID, pluginID: "codex", processID: 77, processRuntimeID: "rt-77",
                    workspacePane: pane, paneID: "%7", conversationID: "thread-77",
                    displayName: "Codex", workingDirectory: "/repo", capabilities: nil, readiness: .ready
                )
                let sessionScope = "conversation:codex:thread-77"
                let cachedPath = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)/1-cached.png"
                let remotePath = "/var/folders/lj/x/T/ctrlx-drop-chat-\(Self.sampleUUID)/2-remote.png"
                let message = RichChatMessage(
                    id: UUID(),
                    text: "查看图片\n\n<\(cachedPath)> <\(remotePath)>",
                    answer: "See `<repo:report.md>`",
                    actions: [.init(id: "copy", title: "Copy Reply")],
                    source: .init(instance)
                )
                cache.store(png, for: .init(hostScope: "host-a", conversationScope: sessionScope, path: cachedPath))

                @MainActor
                final class HarnessState {
                    var connected = true
                    var ready = true
                    var supportsPreview = true
                    var generation = UUID()
                    var previewRequests = 0
                    var returnNilOnNextPreview = true
                    var blockNextPreview = false
                    var previewStarted: AsyncStream<Void>.Continuation?
                    var previewRelease: AsyncStream<Void>.Continuation?
                    var referenceClicks = 0
                }
                let box = HarnessState()

                let adapter = ChatSessionAdapter(
                    id: "host-a:pane-7",
                    draftScopeHost: "host-a",
                    initialDraftScope: sessionScope,
                    isRoleSession: false,
                    title: "Codex",
                    pluginID: "codex",
                    readScopeKey: "read-host-a-7",
                    targetIdentityKey: "target-host-a-7",
                    isConnected: { box.connected },
                    isReady: { box.ready },
                    isSupported: { true },
                    generation: { box.generation },
                    openFileReference: { _, _, _ in box.referenceClicks += 1 },
                    loadStagedAttachment: { _, path, state in
                        guard box.ready, state.supportsStagedAttachmentPreview else { return nil }
                        box.previewRequests += 1
                        if box.returnNilOnNextPreview {
                            box.returnNilOnNextPreview = false
                            return nil
                        }
                        if box.blockNextPreview {
                            box.blockNextPreview = false
                            let gate = AsyncStream<Void>.makeStream()
                            box.previewRelease = gate.continuation
                            box.previewStarted?.yield(())
                            for await _ in gate.stream {
                                break
                            }
                        }
                        return path == remotePath ? png : nil
                    },
                    loadSnapshot: { _, _, _, _, _, _ in
                        ChatPageSnapshot(
                            hostID: hostID,
                            conversationID: instance.conversationID,
                            title: "Codex",
                            instance: instance,
                            source: .native,
                            messages: [message],
                            supportsStagedAttachmentPreview: box.supportsPreview
                        )
                    },
                    loadText: { _, _, _ in "" },
                    send: { _ in .init() },
                    receipt: { _ in .init() },
                    stopWaiting: { _, _ in .init() },
                    respond: { _, _, _, _, _ in .init() },
                    interrupt: { _, _, _ in .init() },
                    models: { _, _, _, _ in .init(runtimeID: "rt-77", models: [], selection: nil, unavailableReason: nil) }
                )

                let drafts = ChatDrafts(preferences: .inMemory())
                @MainActor
                func makeRoot(revision: Int) -> AnyView {
                    AnyView(
                        ChatConversationView(
                            adapter: adapter,
                            drafts: drafts,
                            stagedAttachmentCache: cache,
                            isVisible: true,
                            refreshRevision: revision
                        )
                        .environment(\.scenePhase, .active)
                    )
                }

                let host = NSHostingView(rootView: makeRoot(revision: 0))
                let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 390, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderBack(nil)
                defer {
                    window.contentView = nil
                    window.close()
                }

                @MainActor
                func findWebView(_ view: NSView?) -> WKWebView? {
                    guard let view else { return nil }
                    if let web = view as? WKWebView {
                        return web
                    }
                    for subview in view.subviews {
                        if let web = findWebView(subview) {
                            return web
                        }
                    }
                    return nil
                }

                let deadline = ContinuousClock.now + .seconds(5)
                var foundWeb: WKWebView?
                while foundWeb == nil, ContinuousClock.now < deadline {
                    foundWeb = findWebView(host)
                    if foundWeb == nil {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                }
                let web = try #require(foundWeb)

                // Initial load: cachedPath renders thumbnail, remotePath returned nil once -> stays placeholder.
                try await wait(web, "document.querySelectorAll('.user .user-attachment-image').length === 1 && document.querySelectorAll('.user .user-attachment-chip.is-image:not(.is-loading)').length === 1")
                #expect(box.previewRequests == 1)

                // P2-8: Expand the cached thumbnail, then disconnect (verified becomes false).
                // Hit-testing stays enabled for local preview viewing/closing, while remote actions remain blocked.
                _ = try await web.evaluateJavaScript("document.querySelector('.user .user-attachment-image').click(); void 0")
                try await wait(web, "document.querySelector('.user img.expanded-image') !== null")

                box.connected = false
                box.ready = false
                host.rootView = makeRoot(revision: 1)
                try await Task.sleep(for: .milliseconds(80))

                // Real AppKit hitTest confirms conversation view still receives clicks when verified == false.
                let hitOffline = host.hitTest(NSPoint(x: 195, y: 350))
                #expect(hitOffline != nil && (hitOffline === web || hitOffline?.isDescendant(of: web) == true))

                // Clicking the expanded image while offline closes it cleanly.
                _ = try await web.evaluateJavaScript("document.querySelector('.user img.expanded-image').click(); void 0")
                try await wait(web, "document.querySelector('.user img.expanded-image') === null")

                // While still offline, cached user image can be reopened AND closed, while remote file link is blocked.
                _ = try await web.evaluateJavaScript("document.querySelector('.user .user-attachment-image').click(); void 0")
                try await wait(web, "document.querySelector('.user img.expanded-image') !== null")
                _ = try await web.evaluateJavaScript("document.querySelector('.user img.expanded-image').click(); void 0")
                try await wait(web, "document.querySelector('.user img.expanded-image') === null")
                _ = try await web.evaluateJavaScript("document.querySelector('.file-link')?.click(); void 0")
                try await Task.sleep(for: .milliseconds(50))
                #expect(box.referenceClicks == 0)

                // P2-3 (delayed downgrade handshake): peerHello sets connected=true while ready=false,
                // retained snapshot still has supportsPreview=true -> ZERO premature RPCs!
                let requestsBeforeReconnect = box.previewRequests
                box.connected = true
                box.ready = false
                box.generation = UUID()
                box.supportsPreview = false
                host.rootView = makeRoot(revision: 2)
                try await Task.sleep(for: .milliseconds(120))
                #expect(box.previewRequests == requestsBeforeReconnect)

                // Handshake finishes with old Host (supportsPreview=false) -> STILL zero RPCs!
                box.ready = true
                host.rootView = makeRoot(revision: 3)
                try await Task.sleep(for: .milliseconds(150))
                #expect(box.previewRequests == requestsBeforeReconnect)

                // P2-3 (delayed same-capability reconnect): first reconnect back to supportsPreview=true
                // with a blocked fetch that finishes AFTER another disconnect -> P2-7 asserts late bytes are NOT cached!
                let startedStream = AsyncStream<Void>.makeStream()
                box.previewStarted = startedStream.continuation
                box.blockNextPreview = true
                box.supportsPreview = true
                box.generation = UUID()
                host.rootView = makeRoot(revision: 4)
                for await _ in startedStream.stream {
                    break
                }
                #expect(box.previewRequests == requestsBeforeReconnect + 1)
                // Disconnect while fetch is in flight, then release stale bytes.
                box.connected = false
                box.ready = false
                host.rootView = makeRoot(revision: 5)
                try await Task.sleep(for: .milliseconds(80))
                box.previewRelease?.yield(())
                box.previewRelease?.finish()
                try await Task.sleep(for: .milliseconds(100))
                let remoteKey = ChatStagedAttachmentCache.Key(hostScope: "host-a", conversationScope: sessionScope, path: remotePath)
                #expect(cache.data(for: remoteKey) == nil)

                // Now reconnect with same capability (true -> true) via delayed handshake (connected first, ready second):
                // ZERO premature RPCs while ready=false, then auto-recovers once ready+verified!
                let requestsBeforeSameCap = box.previewRequests
                box.connected = true
                box.ready = false
                box.generation = UUID()
                host.rootView = makeRoot(revision: 6)
                try await Task.sleep(for: .milliseconds(120))
                #expect(box.previewRequests == requestsBeforeSameCap)

                box.ready = true
                host.rootView = makeRoot(revision: 7)
                try await wait(web, "document.querySelectorAll('.user .user-attachment-image').length === 2")
                #expect(box.previewRequests == requestsBeforeSameCap + 1)
                #expect(cache.data(for: remoteKey) == png)
            }
        }
    #endif
}
