#if os(macOS)
    import AppKit
    import CtrlxNetworking
    import Observation
    import SwiftUI
    import Testing
    import WebKit
    @testable import CtrlxCommon
    @testable import CtrlxCore

    @MainActor @Suite(.serialized)
    struct RichChatTests {
        private var sampleSkill: String {
            """
            <skill>
            <name>fix-accepted-findings</name>
            <path>/isolated/skills/fix-accepted-findings/SKILL.md</path>
            ---
            name: fix-accepted-findings
            description: 修复已确认的问题
            ---

            # 修复已确认的问题

            Keep the original instructions, including examples:
            ```xml
            </skill>
            ```
            <script>window.skillExecuted=true</script>
            <img src="https://example.com/skill.png">
            </skill>
            """
        }

        private func skillMessage(_ text: String, id: UUID = UUID(), plugin: String = "codex", actions: [RichChatMessage.Action] = []) -> RichChatMessage {
            let instance = AgentWorkflowInstance(hostID: UUID(), pluginID: plugin, processID: 123, processRuntimeID: "isolated-skill-runtime", workspacePane: .init(serverID: "isolated", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "isolated-skill", displayName: "Development", workingDirectory: "/isolated", capabilities: nil, readiness: .ready)
            return .init(id: id, text: text, answer: "Verified reply", actions: actions, source: .init(instance))
        }

        @Test(arguments: [390.0, 1_000.0], [false, true])
        func codexSkillsCollapseAndRemainInertAcrossRefreshes(width: Double, dark: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            let text = "Use these skills.\n\n" + sampleSkill + "\n\n" + sampleSkill.replacingOccurrences(of: "fix-accepted-findings", with: "second-skill") + "\nKeep this instruction."
            let message = skillMessage(text, id: id)
            renderer.plainReplies = true
            renderer.update(messages: [message], title: "Development", dark: dark)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: width, height: 700))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.skill').length===2")
            #expect(try await bool(web, "document.querySelectorAll('.skill[open]').length===0 && document.querySelector('.skill-name').textContent==='fix-accepted-findings'"))
            #expect(try await bool(web, "document.querySelector('.user').innerText.includes('Use these skills.') && document.querySelector('.user').innerText.includes('Keep this instruction.') && !document.querySelector('.user').innerText.includes('Keep the original instructions')"))
            #expect(try await bool(web, "document.documentElement.scrollWidth<=innerWidth+1 && !window.skillExecuted && !document.querySelector('.user img,.user script,.user iframe')"))
            #expect(try await bool(web, "document.querySelectorAll('.skill')[1].getBoundingClientRect().top-document.querySelector('.skill').getBoundingClientRect().bottom<=24"))
            try await saveEvidence(web, name: "skill-cards-\(Int(width))-\(dark ? "dark" : "light").png")
            _ = try await web.evaluateJavaScript("window.savedSkill=document.querySelector('.skill');savedSkill.querySelector('summary').click();true")
            #expect(try await bool(web, "savedSkill.open && savedSkill.innerText.includes('Keep the original instructions') && savedSkill.querySelector('.skill-body').textContent.includes('<script>window.skillExecuted=true</script>')"))
            renderer.update(messages: [.init(id: id, text: text, answer: "Updated reply", source: message.source)], title: "Development", dark: !dark)
            try await wait(web, "document.querySelector('.reply').textContent.includes('Updated reply')")
            #expect(try await bool(web, "savedSkill===document.querySelector('.skill') && savedSkill.open && !window.skillExecuted && document.documentElement.scrollWidth<=innerWidth+1"))
            if width == 390, !dark {
                try await saveEvidence(web, name: "skill-expanded-390-light.png")
            }
        }

        @Test(arguments: ["codex", "traex", "claude-code", "antigravity"], [false, true])
        func skillMarkupLeavesExamplesAndOtherAgentsLiteral(plugin: String, agentChat: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            let literal = ["```xml\n" + sampleSkill + "\n```", "    " + sampleSkill.replacingOccurrences(of: "\n", with: "\n    "), sampleSkill.replacingOccurrences(of: "<name>fix-accepted-findings</name>", with: "<name></name>"), String(sampleSkill.dropLast("</skill>".count)), "Example: " + sampleSkill]
            let valid = sampleSkill.replacingOccurrences(of: "\n", with: "\r\n")
            renderer.plainReplies = agentChat
            renderer.update(messages: (literal + [valid]).map { skillMessage($0, plugin: plugin) }, title: "Development", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.user').length===6")
            let actual = try await web.evaluateJavaScript("[...document.querySelectorAll('.user')].slice(0,5).map(element=>element.textContent)") as? [String]
            #expect(actual == literal)
            let count = try await web.evaluateJavaScript("document.querySelectorAll('.skill').length") as? Int
            #expect(count == (["codex", "traex"].contains(plugin) ? 1 : 0))
            #expect(try await bool(web, "!window.skillExecuted && !document.querySelector('.user img,.user script,.user iframe')"))
        }

        @Test
        func orbiterProposalStaysInlineAndRequiresAnExplicitAction() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            var actions: [(UUID, String)] = []
            renderer.onAction = { actions.append(($0, $1)) }
            let manual = RichChatMessage.Action(id: "save-bot", title: "Save as Orbiter…")
            let proposal = RichChatMessage.Action(id: "preview-bot", title: "<b>Watcher</b>")
            let dismiss = RichChatMessage.Action(id: "dismiss-bot", title: "Not now")
            renderer.update(messages: [.init(id: id, text: "Track", answer: "Verified report", actions: [manual, proposal, dismiss])], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.bot-suggestion button').length === 2")
            #expect(actions.isEmpty)
            #expect(try await bool(web, "document.querySelector('.bot-suggestion b') === null && document.querySelector('.bot-suggestion').textContent.includes('<b>Watcher</b>')"))
            _ = try await web.evaluateJavaScript("document.querySelector('.bot-suggestion button:last-child').click();true")
            let deadline = ContinuousClock.now + .seconds(2)
            while actions.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(actions.count == 1 && actions.first?.0 == id && actions.first?.1 == "dismiss-bot")
            renderer.update(messages: [.init(id: id, text: "Track", answer: "Verified report", actions: [manual])], title: "Orbie", dark: false)
            try await wait(web, "document.querySelector('.bot-suggestion button') === null && document.body.textContent.includes('Verified report') && document.body.textContent.includes('Save as Orbiter')")
        }

        @Test
        func truncatedSkillLoadsCompleteTextAndKeepsExpansion() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            let preview = String(sampleSkill.prefix(170))
            let action = RichChatMessage.Action(id: "load-text", title: "Load Complete Text")
            var actions: [(UUID, String)] = []
            renderer.onAction = { actions.append(($0, $1)) }
            renderer.plainReplies = true
            renderer.update(messages: [skillMessage(preview, id: id, actions: [action])], title: "Development", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.user') != null")
            #expect(try await bool(web, "document.querySelector('.skill') === null"))
            renderer.update(messages: [skillMessage(preview, id: id, actions: [action])], title: "Development", dark: false, inputPreviewIDs: [id])
            try await wait(web, "document.querySelector('.skill>button') != null")
            _ = try await web.evaluateJavaScript("document.querySelector('.skill>summary').click();document.querySelector('.skill>button').click();true")
            try await wait(web, "document.querySelector('.skill').open")
            let deadline = ContinuousClock.now + .seconds(3)
            while actions.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(actions.count == 1 && actions.first?.0 == id && actions.first?.1 == "load-text")
            renderer.update(messages: [skillMessage(sampleSkill, id: id, actions: [action])], title: "Development", dark: false)
            try await wait(web, "document.querySelector('.skill-body').textContent.includes('Keep the original instructions')")
            #expect(try await bool(web, "document.querySelector('.skill').open && !document.querySelector('.skill>button') && !window.skillExecuted"))
        }

        @Test(arguments: [390.0, 1_000.0], [false, true])
        func replyBubbleStyleIsIndependentOfSharedCapabilities(width: Double, plain: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            #expect(renderer.plainReplies == true)
            renderer.plainReplies = plain
            renderer.update(messages: [.init(id: UUID(), text: "请检查这个修改。", answer: "已经完成检查。\n\n- 保留原生 Agent 会话\n- 草稿不会自动发送"), .init(id: UUID(), text: "Continue", answer: nil, issue: "Sign-in expired", recovery: .init(retryMessageID: UUID(), phase: .restarting))], title: "Development", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: width, height: 700))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.reply li') != null")
            #expect(try await bool(web, "document.querySelectorAll('.answer-bubble').length === \(plain ? 1 : 0)"))
            if plain {
                #expect(try await bool(web, "document.querySelector('.answer-bubble p + ul')?.children.length===2"))
            }
            #expect(try await bool(web, "document.documentElement.scrollWidth<=innerWidth+1"))
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.reply')).backgroundColor === 'rgba(0, 0, 0, 0)'") == plain)
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.user')).borderRadius==='16px'") == plain)
            #expect(try await bool(web, "document.querySelector('main').getBoundingClientRect().width<=880"))
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.automatic-recovery')).backgroundColor!==getComputedStyle(document.querySelector('.reply')).backgroundColor"))
            try await saveEvidence(web, name: "agent-layout-\(Int(width))-\(plain ? "plain" : "orbie").png")
        }

        @Test(arguments: [390.0, 900.0], [false, true])
        func agentMessagesInOneTurnUseSeparateBubbles(width: Double, dark: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            let input = "上次聊到的消息气泡是怎么设计的？"
            let first = "我先翻一下最近几轮记录。"
            let second = "最近几轮聊的是输入框和附件。🔍 我再往前找找关于消息气泡的讨论。"
            let last = "找到了。**同一轮的进度更新** 各用一个浅色气泡，方便看出每次更新的内容。\n\n一条回复里的多个段落仍然放在一起，这样读长回答时就不会被打断。"
            let partial = first + "\n\n" + second
            let answer = partial + "\n\n" + last
            let starts = [first.utf16.count + 2, partial.utf16.count + 2]
            renderer.plainReplies = true
            renderer.update(messages: [.init(id: id, text: input, answer: partial, answerSegmentStarts: starts, pending: true)], title: "Development", dark: dark)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: width, height: width < 600 ? 500 : 340))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.answer-bubble').length===2 && !document.querySelector('.pending-status').hidden")
            renderer.update(messages: [.init(id: id, text: input, answer: answer, answerSegmentStarts: starts, actions: [.init(id: "copy", title: "Copy Reply")])], title: "Development", dark: dark)
            try await wait(web, "document.querySelectorAll('.answer-bubble').length===3")
            #expect(try await bool(web, """
            (() => {
              const [first, second, last] = document.querySelectorAll('.answer-bubble');
              const a = first.getBoundingClientRect(), b = second.getBoundingClientRect();
              const color = getComputedStyle(first).backgroundColor;
              return first.innerText === '\(first)' && second.innerText === '\(second)' &&
                last.querySelectorAll('p').length === 2 && last.querySelector('strong').textContent === '同一轮的进度更新' &&
                a.left === b.left && a.width < b.width && b.top > a.bottom && b.top - a.bottom <= 10 &&
                color !== getComputedStyle(document.body).backgroundColor && color !== 'rgba(0, 0, 0, 0)' &&
                document.querySelectorAll('article').length === 1 && document.querySelectorAll('.actions > button').length === 1 &&
                document.documentElement.scrollWidth <= innerWidth + 1;
            })()
            """))
            try await saveEvidence(web, name: "agent-bubbles-\(Int(width))-\(dark ? "dark" : "light").png")
            renderer.update(messages: [.init(id: id, text: input, answer: answer)], title: "Development", dark: dark)
            try await wait(web, "document.querySelectorAll('.answer-bubble').length===1 && document.querySelectorAll('.answer-bubble p').length===4")
        }

        @Test
        func agentReplyMarkdownAndMediaStayInTheirOwnBubbles() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            let first = "First\n\n```swift\nlet a = 1"
            let second = "**Next**\n\n<repo:preview.html>\n\n```swift\nlet b = 2\n```"
            renderer.plainReplies = true
            renderer.htmlLoader = { _, _ in Data("<p>Preview</p>".utf8) }
            renderer.update(messages: [.init(id: id, text: "Check", answer: first + "\n\n" + second, answerSegmentStarts: [first.utf16.count + 2])], title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 390, height: 800))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.answer-bubble + .answer-bubble iframe')?.title==='Interactive HTML preview'")
            #expect(try await bool(web, "document.querySelector('.answer-bubble + .answer-bubble strong')?.textContent==='Next' && document.querySelectorAll('.answer-bubble .repo').length===1"))
            #expect(try await bool(web, "window.orbieChat.code('\(id.uuidString)', 1)==='let a = 1' && window.orbieChat.code('\(id.uuidString)', 2)==='let b = 2'"))
            #expect(try await bool(web, "document.documentElement.scrollWidth<=innerWidth+1"))
        }

        @Test(arguments: [390.0, 900.0], [false, true])
        func automaticResumeUpdatesOneDistinctBubble(width: Double, dark: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID(), retryID = UUID()
            func message(_ phase: RichChatMessage.Recovery.Phase) -> RichChatMessage {
                .init(id: id, text: "Continue this task", answer: nil, issue: "Sign-in expired", recovery: .init(retryMessageID: retryID, phase: phase, detail: phase == .failed ? "A previous recovery attempt cannot be verified. Open the Agent terminal." : nil))
            }
            renderer.update(messages: [message(.restarting)], title: "Orbie", dark: dark)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: width, height: 900))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.automatic-recovery')?.textContent.includes('Restoring this Agent')===true")
            _ = try await web.evaluateJavaScript("window.recoveryBubble=document.querySelector('.automatic-recovery'); void 0")
            #expect(try await bool(web, "getComputedStyle(recoveryBubble).backgroundColor!==getComputedStyle(document.querySelector('.reply:not(.automatic-recovery)')).backgroundColor"))
            for phase in [RichChatMessage.Recovery.Phase.resending, .completed, .failed] {
                renderer.update(messages: [message(phase)], title: "Orbie", dark: dark)
                let text = switch phase {
                case .completed: "Recovery completed"
                case .failed: "A previous recovery attempt cannot be verified"
                default: "Retrying your last message…"
                }
                try await wait(web, "recoveryBubble.textContent.includes('\(text)')")
                #expect(try await bool(web, "document.querySelectorAll('.automatic-recovery:not([hidden])').length===1 && document.querySelector('.automatic-recovery')===recoveryBubble"))
            }
            renderer.update(messages: [message(.completed), .init(id: retryID, text: "", answer: "Here is the continued answer.")], title: "Orbie", dark: dark)
            try await wait(web, "document.querySelectorAll('article').length===2")
            #expect(try await bool(web, "[...document.querySelectorAll('.user')].filter(e=>getComputedStyle(e).display!=='none').length===1 && document.documentElement.scrollWidth<=innerWidth+1"))
            try await saveEvidence(web, name: "automatic-resume-\(Int(width))-\(dark ? "dark" : "light").png")
        }

        @Test(arguments: [390.0, 680.0, 1_000.0], [false, true])
        func bubbleLayoutAndPreviewMenusStayUsableWithoutRecreatingHTML(width: Double, dark: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            renderer.imageLoader = { _, _ in
                Data(##"<svg xmlns="http://www.w3.org/2000/svg" width="600" height="160"><rect width="600" height="160" rx="20" fill="#f5eee7"/><path d="M40 120H560M80 115V75M160 115V55M240 115V35M320 115V60M400 115V25M480 115V15" stroke="#ab6e51" stroke-width="26"/></svg>"##.utf8)
            }
            let answer = """
            图片和交互页面已经整理好了。

            ![本周趋势](plot.svg)

            ```html
            <div style="padding:20px"><strong>交互式对比</strong><p>切换查看你关心的内容。</p><button onclick="this.textContent='已切换'">日常通勤</button></div>
            ```

            | 项目 | 说明 |
            | --- | --- |
            | Orbie | 文字、图片与 HTML 混合展示 |
            """
            renderer.update(messages: [.init(id: id, text: "展示图片和交互式对比。", answer: answer, actions: [.init(id: "copy", title: "Copy Reply"), .init(id: "agent", title: "Open Agent Tab")])], title: "Orbie", dark: dark)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: width, height: 900))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview' && document.querySelector('img')?.naturalWidth===600")
            #expect(try await bool(web, "document.documentElement.scrollWidth<=innerWidth+1 && document.querySelector('.reply').getBoundingClientRect().right<=innerWidth"))
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.user')).backgroundColor!==getComputedStyle(document.querySelector('.reply')).backgroundColor"))
            if width < 600 {
                #expect(try await bool(web, "[...document.querySelectorAll('.card-header .icon-button,.card-header summary')].every(b=>b.getBoundingClientRect().height>=44)"))
            }
            _ = try await web.evaluateJavaScript("window.originalFrame=document.querySelector('iframe');document.querySelector('.card-header summary').click();[...document.querySelectorAll('.card-header button')].find(b=>b.textContent==='Source').click()")
            #expect(try await bool(web, "document.querySelector('.widget').hidden && !document.querySelector('.chat-menu').open && document.querySelector('iframe')===originalFrame"))
            _ = try await web.evaluateJavaScript("document.querySelector('.card-header summary').click();[...document.querySelectorAll('.card-header button')].find(b=>b.textContent==='Preview').click()")
            renderer.update(messages: [.init(id: id, text: "展示图片和交互式对比。", answer: answer, activity: ["Completed"], actions: [.init(id: "copy", title: "Copy Reply"), .init(id: "agent", title: "Open Agent Tab")])], title: "Orbie", dark: dark)
            try await wait(web, "document.querySelector('.activity details p')?.textContent==='Completed'")
            #expect(try await bool(web, "!document.querySelector('.widget').hidden && document.querySelector('iframe')===originalFrame"))
            try await saveEvidence(web, name: "dots-chat-\(Int(width))-\(dark ? "dark" : "light").png")
            window.setContentSize(.init(width: width, height: 300))
            try await Task.sleep(for: .milliseconds(80))
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-1}));document.querySelector('.card-header summary').scrollIntoView({block:'center'});document.querySelector('.card-header summary').click()")
            // The details toggle handler positions the fixed menu asynchronously.
            try await wait(web, "(()=>{const r=document.querySelector('.card-header .menu-items').getBoundingClientRect();return document.querySelector('.card-header details').open && r.height>40 && r.top>=0 && r.bottom<=innerHeight})()")
            #expect(try await bool(web, "(()=>{const r=document.querySelector('.card-header .menu-items').getBoundingClientRect();return r.top>=0 && r.bottom<=innerHeight})()"))
            _ = try await web.evaluateJavaScript("document.querySelector('.card-header summary').click();window.dispatchEvent(new WheelEvent('wheel',{deltaY:-1}));document.querySelector('.actions summary').scrollIntoView({block:'center'})")
            try await Task.sleep(for: .milliseconds(80))
            _ = try await web.evaluateJavaScript("document.querySelector('.actions summary').click()")
            try await wait(web, "document.querySelector('.actions details').open && document.querySelector('.actions .menu-items').getBoundingClientRect().height>40")
            #expect(try await bool(web, "(()=>{const b=[...document.querySelectorAll('.actions button')].find(b=>b.textContent==='Original replies'),r=b.getBoundingClientRect();return document.elementFromPoint(r.x+r.width/2,r.y+r.height/2)===b})()"))
            _ = try await web.evaluateJavaScript("[...document.querySelectorAll('.actions button')].find(b=>b.textContent==='Original replies').click()")
            for _ in 0..<100 {
                if renderer.error != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(renderer.error == "Original replies" && renderer.webView == nil)
        }

        @Test(arguments: [390.0, 900.0])
        func agentChatFirstTraversalKeepsPlainTextInPlace(width: Double) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            let messages = (0..<12).map { index in
                RichChatMessage(id: UUID(), text: "第 \(index) 条提问", answer: (0..<(index.isMultiple(of: 3) ? 10 : 20)).map { paragraph in
                    "第 \(index) 条回复，第 \(paragraph) 段。这是一段用于验证滚动位置的纯文字内容，没有任何图片或者交互式预览。"
                }.joined(separator: "\n\n"))
            }
            renderer.update(messages: messages, title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: width, height: 700))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('article:last-child .answer-bubble p') && scrollY+innerHeight>=document.documentElement.scrollHeight-2")
            #expect(try await bool(web, "document.querySelectorAll('.answer-bubble p').length===200"))
            // Read only the paragraph on screen: measuring offscreen rows would warm their layout.
            for direction in [-1, 1, -1] {
                _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-1}));window.scrollProbe={maxDrift:0,maxHeightChange:0,samples:0,reachedEnd:false}")
                for _ in 0..<240 {
                    _ = try await web.evaluateJavaScript("""
                    (()=>{
                      scrollBy(0,\(direction * 180));
                      const element=document.elementFromPoint(60,230)?.closest('p, .answer-bubble, article');
                      window.scrollSample={element,top:element?.getBoundingClientRect().top,height:document.documentElement.scrollHeight};
                    })()
                    """)
                    try await Task.sleep(for: .milliseconds(70))
                    let reachedEnd = try await bool(web, """
                    (()=>{
                      const phase=window.scrollProbe, sample=window.scrollSample;
                      if(sample.element?.isConnected) phase.maxDrift=Math.max(phase.maxDrift,Math.abs(sample.element.getBoundingClientRect().top-sample.top));
                      phase.maxHeightChange=Math.max(phase.maxHeightChange,Math.abs(document.documentElement.scrollHeight-sample.height));
                      phase.samples++;
                      phase.reachedEnd=\(direction)<0?scrollY<=0:scrollY+innerHeight>=document.documentElement.scrollHeight-2;
                      return phase.reachedEnd;
                    })()
                    """)
                    if reachedEnd {
                        break
                    }
                }
                let phase = try #require(try await web.evaluateJavaScript("window.scrollProbe") as? [String: Any])
                #expect(try #require(phase["maxDrift"] as? Double) <= 1)
                #expect(try #require(phase["maxHeightChange"] as? Double) <= 1)
                #expect(try #require(phase["samples"] as? Int) > 1)
                #expect(phase["reachedEnd"] as? Bool == true)
            }
            #expect(try await bool(web, "!document.getElementById('latest').hidden"))
            _ = try await web.evaluateJavaScript("document.getElementById('latest').click()")
            try await wait(web, "document.getElementById('latest').hidden && scrollY+innerHeight>=document.documentElement.scrollHeight-2")
        }

        @Test(arguments: [false, true])
        func prependingHistoryKeepsTheVisibleReplyInPlaceIncludingDelayedImages(agentChat: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = agentChat
            let current = (0..<3).map { RichChatMessage(id: UUID(), text: "Current \($0)", answer: String(repeating: "A paragraph being read.\n\n", count: 18)) }
            renderer.imageLoader = { _, _ in
                try await Task.sleep(for: .milliseconds(350))
                return Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="200" height="600"><rect width="200" height="600" fill="blue"/></svg>"#.utf8)
            }
            renderer.update(messages: current, title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('article').length===3 && document.documentElement.scrollHeight>innerHeight+1000")
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-80}));window.scrollTo(0,80)")
            try await wait(web, "!document.getElementById('latest').hidden")
            _ = try await web.evaluateJavaScript("window.replyTop=document.querySelector('article').getBoundingClientRect().top")
            let earlier = RichChatMessage(id: UUID(), text: "Earlier", answer: "Earlier reply.\n\n![History](history.svg)")
            renderer.update(messages: [earlier] + current, title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('article').length===4 && document.querySelector('img')?.naturalHeight===600")
            try await Task.sleep(for: .milliseconds(200))
            #expect(try await bool(web, "Math.abs(document.querySelectorAll('article')[1].getBoundingClientRect().top-replyTop)<2 && !document.getElementById('latest').hidden"))
        }

        @Test
        func diagramsLoadOnDemandOnceAndSurviveActivityAndThemeUpdates() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            renderer.update(messages: [.init(id: id, text: "Fast plain reply", answer: "Plain reply without diagrams.")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            web.configuration.userContentController.addUserScript(WKUserScript(source: "window.diagramLoads=0;document.addEventListener('orbie-native',event=>{if(JSON.parse(event.detail).kind==='mermaid')diagramLoads++;});", injectionTime: .atDocumentStart, forMainFrameOnly: true))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.body.textContent.includes('Plain reply without diagrams')")
            #expect(try await bool(web, "!window.mermaid && diagramLoads===0"))
            #expect(web.configuration.userContentController.userScripts.reduce(0) { $0 + $1.source.utf8.count } < 512 * 1_024)
            let answer = "```mermaid\nflowchart LR\nA-->B\n```\n\n```mermaid\nsequenceDiagram\nA->>B: Hello\n```"
            renderer.update(messages: [.init(id: id, text: "Fast plain reply", answer: answer)], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('.diagram img').length===2 && [...document.querySelectorAll('.diagram img')].every(image=>image.naturalWidth>0)")
            #expect(try await bool(web, "diagramLoads===1 && !document.body.textContent.includes('could not be rendered')"))
            _ = try await web.evaluateJavaScript("window.savedMermaid=window.mermaid;void 0;")
            renderer.update(messages: [.init(id: id, text: "Fast plain reply", answer: answer, activity: ["Updated"])], title: "Orbie", dark: true)
            try await wait(web, "document.documentElement.classList.contains('dark') && document.querySelectorAll('.diagram img').length===2")
            #expect(try await bool(web, "window.mermaid===savedMermaid && diagramLoads===1"))
        }

        @Test
        func stoppedBootstrapCannotReloadItsOldPage() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.update(messages: [.init(id: UUID(), text: "Old", answer: "Old reply")], title: "Orbie", dark: false)
            renderer.start()
            let old = try #require(renderer.webView)
            renderer.stop()
            renderer.update(messages: [.init(id: UUID(), text: "New", answer: "Current reply")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.body.textContent.includes('Current reply')")
            #expect(web !== old && old.configuration.userContentController.userScripts.isEmpty)
            #expect(try await bool(web, "!window.mermaid && !document.body.textContent.includes('Old reply')"))
        }

        @Test
        func referencesDecodeOnceAndRejectTraversal() {
            let text = "`<repo:docs/图%20片%2527.md>` <repo:.> (repo:src/file.swift) <repo:../secret> <repo:/etc/passwd> <repo:bad%ZZ> <repo:unfinished"
            let message = RichChatMessage(id: UUID(), text: "", answer: text)
            #expect(message.references.map(\.path) == ["docs/图 片%27.md", ".", "src/file.swift"])
        }

        @Test
        func previewKindsUseFileExtensionsAndPreserveExplicitDirectories() {
            let answer = "<repo:html> <repo:html/> <repo:png/> <repo:dir/page.html/> <repo:dir/page.svg%2F> <repo:page.HTML> <repo:plot.svg> <repo:literal%252F.svg>"
            let references = RichChatMessage(id: UUID(), text: "", answer: answer).references
            #expect(references.map(\.previewKind) == [nil, nil, nil, nil, nil, .html, .image, .image])
            #expect(references.last?.path == "literal%2F.svg")
        }

        @Test
        func agentChatOffscreenTextIsReadyWithoutLoadingItsMedia() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            var loaded: [String] = []
            renderer.imageLoader = { _, path in loaded.append(path)
                return try smallPNG()
            }
            renderer.htmlLoader = { _, path in loaded.append(path)
                return Data("<p>Earlier preview</p>".utf8)
            }
            let earlier = RichChatMessage(id: UUID(), text: "Earlier", answer: "Earlier text\n\n<repo:early.jpg>\n\n<repo:early.html>\n\n```mermaid\nflowchart LR\nA-->B\n```\n\n```html\n<p>Inline preview</p>\n```")
            let latest = RichChatMessage(id: UUID(), text: "Latest", answer: String(repeating: "Latest plain paragraph\n\n", count: 100))
            renderer.update(messages: [earlier, latest], title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('article:last-child .answer-bubble p') && scrollY+innerHeight>=document.documentElement.scrollHeight-2")
            try await Task.sleep(for: .milliseconds(200))
            #expect(try await bool(web, "document.querySelector('article .answer-bubble').textContent.includes('Earlier text') && !window.mermaid && !document.querySelector('iframe') && !document.querySelector('img[src]')"))
            #expect(loaded.isEmpty)
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-80}));window.scrollTo(0,0)")
            try await wait(web, "document.querySelectorAll('iframe').length===2 && document.querySelector('.diagram img')?.naturalWidth>0 && document.querySelector('img[data-image-key]')?.naturalWidth>0")
            #expect(loaded.sorted() == ["early.html", "early.jpg"])
        }

        @Test
        func agentChatLoadsNearbyPreviewsOnceAndReleasesOffscreenFrames() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            let bitmap = try #require(NSBitmapImageRep(data: smallPNG()))
            let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
            var loaded: [String] = []
            renderer.imageLoader = { _, path in
                loaded.append(path)
                return jpeg
            }
            renderer.htmlLoader = { _, path in
                loaded.append(path)
                return Data("<div style='height:1000px'>Tall</div>".utf8)
            }
            let answer = "<repo:early.html>\n\n<repo:early.jpg>\n\n" + String(repeating: "More content\n\n", count: 100) + "<repo:latest.jpg>"
            renderer.update(messages: [.init(id: UUID(), text: "Previews", answer: answer)], title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.images.length===2 && document.images[1].naturalWidth===16 && !document.images[1].classList.contains('image-placeholder')")
            #expect(loaded == ["latest.jpg"])
            #expect(try await bool(web, "document.images[1].src==='data:image/jpeg;base64,\(jpeg.base64EncodedString())'"))
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-80}));window.scrollTo(0,0)")
            try await wait(web, "document.images[0].naturalWidth===16 && document.querySelector('.widget')?.getBoundingClientRect().height===480 && document.querySelector('iframe')?.getBoundingClientRect().height===720")
            #expect(loaded.sorted() == ["early.html", "early.jpg", "latest.jpg"])
            let initialCardHeight = try #require(try await web.evaluateJavaScript("Math.round(document.querySelector('.html-card').getBoundingClientRect().height)") as? Int)
            _ = try await web.evaluateJavaScript("window.scrollTo(0, document.documentElement.scrollHeight)")
            try await wait(web, "!document.querySelector('iframe') && document.querySelector('.widget')?.getBoundingClientRect().height===480")
            let pausedCardHeight = try #require(try await web.evaluateJavaScript("Math.round(document.querySelector('.html-card').getBoundingClientRect().height)") as? Int)
            #expect(abs(pausedCardHeight - initialCardHeight) <= 1)
            #expect(try await bool(web, "document.querySelector('.html-card > .card-error').textContent==='' && document.querySelector('.html-card .widget .card-error').textContent.includes('paused while offscreen')"))
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-80}));window.scrollTo(0,0)")
            try await wait(web, "document.querySelector('.widget')?.getBoundingClientRect().height===480 && document.querySelector('iframe')?.getBoundingClientRect().height===720")
            let resumedCardHeight = try #require(try await web.evaluateJavaScript("Math.round(document.querySelector('.html-card').getBoundingClientRect().height)") as? Int)
            #expect(abs(resumedCardHeight - initialCardHeight) <= 1)
            #expect(try await bool(web, "!document.querySelector('.html-card .widget .card-error') && document.querySelector('.html-card > .card-error').textContent===''"))
            #expect(loaded.count == 3)
        }

        @Test
        func chatRasterPreviewsUseActualFormatAndBoundLargeImages() async throws {
            let png = try smallPNG()
            let direct = try await ArtifactPreviewImage.chatImage(from: png, path: "mislabeled.jpg")
            #expect(direct.mime == "image/png" && direct.base64 == png.base64EncodedString())
            let large = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3_200, pixelsHigh: 320, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let jpeg = try #require(large.representation(using: .jpeg, properties: [:]))
            let reduced = try await ArtifactPreviewImage.chatImage(from: jpeg, path: "large.jpeg")
            let bytes = try #require(Data(base64Encoded: reduced.base64))
            let decoded = try #require(NSBitmapImageRep(data: bytes))
            #expect(reduced.mime == "image/jpeg" && bytes.starts(with: [0xFF, 0xD8]))
            #expect(decoded.pixelsWide == 1_600 && decoded.pixelsHigh == 160)
            await #expect(throws: FileBrowserError.self) {
                try await ArtifactPreviewImage.chatImage(from: Data("bad".utf8), path: "broken.jpg")
            }
            #expect(throws: FileBrowserError.self) { try RichChatHTMLResource.validate(Data([0xFF]), path: "bad.svg") }
            #expect(throws: FileBrowserError.self) { try RichChatHTMLResource.validate(Data(repeating: 65, count: 512 * 1_024 + 1), path: "oversized.svg") }
        }

        @Test(arguments: [1, 2])
        func imageAliasesShareOneReadAndKeepExplicitMarkdownPositions(positions: Int) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.imageLoader = { _, path in
                paths.append(path)
                return Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="16"><rect width="24" height="16" fill="blue"/></svg>"#.utf8)
            }
            let answer = "![first](./图.svg)\n\n" + (positions == 2 ? "![second](folder/../%E5%9B%BE.svg)\n\n" : "") + "<repo:图.svg> <repo:%E5%9B%BE.svg>"
            renderer.update(messages: [.init(id: UUID(), text: "Aliases", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('img').length===\(positions) && [...document.querySelectorAll('img')].every(i=>i.naturalWidth===24 && !i.classList.contains('image-placeholder'))")
            #expect(paths == ["图.svg"])
            #expect(try await bool(web, "!document.querySelector('.file-image') && document.querySelectorAll('a.repo').length===2 && !document.querySelector('small.issue')"))
        }

        @Test
        func HTMLAliasesDoNotConsumeAnotherFilesPreviewSlot() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.htmlLoader = { _, path in paths.append(path)
                return Data("<p>\(path)</p>".utf8)
            }
            let answer = "<repo:图.html> <repo:%E5%9B%BE.html>\n\n<repo:b.htm>\n\n<repo:c.html>\n\n<repo:d.html>"
            renderer.update(messages: [.init(id: UUID(), text: "Four files", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.card').length===4 && [...document.querySelectorAll('iframe')].filter(f=>f.title==='Interactive HTML preview').length===4")
            #expect(paths.sorted() == ["b.htm", "c.html", "d.html", "图.html"])
            #expect(try await bool(web, "!document.body.innerText.includes('at most four HTML files') && !document.body.innerText.includes('Loading HTML preview') && document.querySelectorAll('a.repo').length===5"))
        }

        @Test
        func explicitDirectoryLinksNeverStartAnAutomaticPreview() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.imageLoader = { _, path in paths.append(path)
                throw FileBrowserError.message("Unexpected image")
            }
            renderer.htmlLoader = { _, path in paths.append(path)
                return Data("<p>Valid HTML</p>".utf8)
            }
            let answer = "<repo:html> <repo:html/> <repo:png/> <repo:dir/page.html/> <repo:dir/image.svg%2F>\n\n<repo:page.HTML>"
            renderer.update(messages: [.init(id: UUID(), text: "Directories", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview'")
            #expect(paths == ["page.HTML"])
            #expect(try await bool(web, "document.querySelectorAll('a.repo').length===6 && !document.querySelector('img') && !document.body.innerText.includes('Loading HTML preview')"))
        }

        @Test
        func repoImagesReadLiteralBackslashAndPercentFilenamesWithoutURLParsing() async throws {
            _ = NSApplication.shared
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let svg = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="16"><rect width="24" height="16" fill="red"/></svg>"#.utf8)
            for name in ["chart\\example.svg", "literal%2F.svg"] {
                try svg.write(to: root.appendingPathComponent(name))
            }
            let renderer = RichChatRenderer()
            var paths: [String] = [], references: [String] = []
            renderer.imageLoader = { _, path in paths.append(path)
                return try Data(contentsOf: root.appendingPathComponent(path))
            }
            renderer.onReference = { _, path in references.append(path) }
            renderer.update(messages: [.init(id: UUID(), text: "Literal names", answer: "`<repo:chart%5Cexample.svg>` <repo:literal%252F.svg>\n\n![Markdown remains restricted](chart%5Cexample.svg)")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('img').length===2 && [...document.querySelectorAll('img')].every(i=>i.naturalWidth===24) && document.querySelectorAll('small.issue').length===1")
            #expect(paths.sorted() == ["chart\\example.svg", "literal%2F.svg"])
            #expect(try await bool(web, "document.body.innerText.includes('Only files inside this workspace')"))
            _ = try await web.evaluateJavaScript("document.querySelector('a.repo').click()")
            try await Task.sleep(for: .milliseconds(50))
            #expect(references == ["chart\\example.svg"])
        }

        @Test(arguments: ["file", "fence", "implicit-fence"])
        func completeHTMLFilePreservesDocumentAttributesBeforeScriptsRun(mode: String) async throws {
            _ = NSApplication.shared
            let document = #"""
            <!doctype html><html lang="zh-CN" dir="rtl" data-document="kept"><head data-head="kept">
            <meta name="initial" content="41"><script>window.headParent=document.currentScript.parentElement===document.head;</script>
            <style>body.app > #result { color:rgb(12,34,56); }</style></head>
            <body id="page" class="app" data-initial="41" data-sample="x</script>y" onload="document.body.dataset.loaded='yes'">
            <p id="result">waiting</p><script>document.getElementById('result').textContent=Number(document.head.querySelector('meta[name=initial]').content)+1;</script>
            </body></html>
            """#
            let source = mode == "implicit-fence" ? document
                .replacingOccurrences(of: #"<!doctype html><html lang="zh-CN" dir="rtl" data-document="kept"><head data-head="kept">"#, with: "")
                .replacingOccurrences(of: "</head>", with: "")
                .replacingOccurrences(of: "</html>", with: "") : document
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let direct = WKWebView(frame: .zero, configuration: configuration), directWindow = mount(direct)
            defer { directWindow.close() }
            direct.loadHTMLString(source, baseURL: nil)
            try await wait(direct, "document.querySelector('#result')?.textContent==='42' && document.body.dataset.loaded==='yes'")
            let inspect = "return {value:document.getElementById('result').textContent,color:getComputedStyle(document.getElementById('result')).color,lang:document.documentElement.lang,dir:document.documentElement.dir,body:document.body.id,initial:document.body.dataset.initial,sample:document.body.dataset.sample,head:document.head.dataset.head??'',loaded:document.body.dataset.loaded,headScript:String(window.headParent),metaParent:String(document.head.querySelector('meta[name=initial]').parentElement===document.head),directChild:String(document.getElementById('result').parentElement===document.body)};"
            let baseline = try await direct.callAsyncJavaScript(inspect, arguments: [:], in: nil, contentWorld: .page) as? [String: String]
            let renderer = RichChatRenderer()
            renderer.htmlLoader = { _, _ in Data(source.utf8) }
            renderer.update(messages: [.init(id: UUID(), text: "Whole document", answer: mode == "file" ? "<repo:page.html>" : "```html\n\(source)\n```")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview'")
            let frame = try #require(observer.frame)
            let actual = try await web.callAsyncJavaScript("for(let n=0;n<100 && document.body.dataset.loaded!=='yes';n++)await new Promise(resolve=>setTimeout(resolve,20));" + inspect, arguments: [:], in: frame, contentWorld: .page) as? [String: String]
            #expect(baseline?["value"] == "42" && baseline?["color"] == "rgb(12, 34, 56)")
            #expect(actual == baseline)
            #expect(actual?["headScript"] == "true" && actual?["metaParent"] == "true" && actual?["directChild"] == "true")
            #expect(try await bool(web, "document.querySelector('iframe').contentDocument===null && !document.querySelector('#result')"))
        }

        @Test(arguments: ["file", "fence"], [180, 600])
        func documentMarginsKeepBottomContentVisible(mode: String, height: Int) async throws {
            try await checkDocumentSize(mode: mode, height: height, width: 680, agentChat: false)
        }

        @Test(arguments: [390.0, 1_000.0], [180, 600, 900])
        func agentChatFitsShortDocumentsAndScrollsBeyondLargerLimit(width: Double, height: Int) async throws {
            try await checkDocumentSize(mode: width == 390 ? "file" : "fence", height: height, width: width, agentChat: true)
        }

        @Test
        func agentChatViewportHeightDoesNotDependOnLoadingPlaceholder() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            renderer.htmlLoader = { _, _ in
                Data("<!doctype html><style>body{margin:0}main{height:100vh}</style><main>Dashboard</main>".utf8)
            }
            renderer.update(messages: [.init(id: UUID(), text: "Dashboard", answer: "<repo:dashboard.html>")], title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview' && !document.querySelector('.widget').style.height")
            let height = try await web.evaluateJavaScript("document.querySelector('.widget').getBoundingClientRect().height") as? Int
            #expect(height == 480)
        }

        @Test(arguments: [24, 25])
        func eagerLayoutAppliesOnlyUpToTwentyFourMessages(count: Int) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = false
            renderer.mobileResources = true
            let messages = (0..<count).map { RichChatMessage(id: UUID(), text: "Q\($0)", answer: "A\($0)") }
            renderer.update(messages: messages, title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('article').length===\(count)")
            let classes = try #require(try await web.evaluateJavaScript("({eager: document.documentElement.classList.contains('eager-layout'), mobile: document.documentElement.classList.contains('mobile-chat'), plain: document.documentElement.classList.contains('agent-chat')})") as? [String: Bool])
            #expect(classes["eager"] == (count <= RichChatRenderer.eagerLayoutLimit))
            #expect(classes["mobile"] == true)
            #expect(classes["plain"] == false)
        }

        private func checkDocumentSize(mode: String, height: Int, width: Double, agentChat: Bool) async throws {
            _ = NSApplication.shared
            let limit = 720
            let source = """
            <!doctype html><html><head><style>body { margin:24px; } #total { height:\(height)px;display:flex;align-items:flex-end; }</style></head>
            <body><main id="total"><span id="bottom">Bottom content</span></main></body></html>
            """
            let renderer = RichChatRenderer()
            renderer.plainReplies = agentChat
            renderer.htmlLoader = { _, _ in Data(source.utf8) }
            renderer.update(messages: [.init(id: UUID(), text: "Document margins", answer: mode == "file" ? "<repo:page.html>" : "```html\n\(source)\n```")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            window.setContentSize(.init(width: width, height: 700))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview' && document.querySelector('iframe').getBoundingClientRect().height===\(min(height + 48, limit))")
            let frame = try #require(observer.frame)
            let inlineMetrics = try await web.callAsyncJavaScript("""
            const cs = getComputedStyle(document.documentElement);
            return {viewport:innerHeight,bottom:document.getElementById('bottom').getBoundingClientRect().bottom,overflowX:cs.overflowX,overflowY:cs.overflowY,scrollbarWidth:cs.scrollbarWidth,scrollY:window.scrollY};
            """, arguments: [:], in: frame, contentWorld: .page) as? [String: Any]
            #expect(inlineMetrics?["viewport"] as? Int == min(height + 48, limit))
            #expect(inlineMetrics?["overflowX"] as? String == "clip")
            #expect(inlineMetrics?["overflowY"] as? String == "clip")
            #expect(inlineMetrics?["scrollbarWidth"] as? String == "none")
            #expect(inlineMetrics?["scrollY"] as? Double == 0)
            #expect(try await bool(web, "document.querySelector('.widget').inert===true"))
            if height + 48 <= limit {
                #expect(try #require(inlineMetrics?["bottom"] as? Double) <= Double(try #require(inlineMetrics?["viewport"] as? Int)))
            } else {
                _ = try await web.evaluateJavaScript("document.querySelector('.open-webpage').click();true")
                try await wait(web, "!!document.querySelector('dialog.resource-modal')")
                var expandedOverflow: String?
                for _ in 0..<40 {
                    expandedOverflow = try await web.callAsyncJavaScript("return getComputedStyle(document.documentElement).overflowY;", arguments: [:], in: frame, contentWorld: .page) as? String
                    if expandedOverflow == "auto" {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                #expect(expandedOverflow == "auto")
                let expandedMetrics = try await web.callAsyncJavaScript("""
                window.scrollTo(0,document.documentElement.scrollHeight);
                return {viewport:innerHeight,bottom:document.getElementById('bottom').getBoundingClientRect().bottom,scrolled:scrollY>0};
                """, arguments: [:], in: frame, contentWorld: .page) as? [String: Any]
                #expect(expandedMetrics?["scrolled"] as? Bool == true)
                #expect(try #require(expandedMetrics?["bottom"] as? Double) <= Double(try #require(expandedMetrics?["viewport"] as? Int)) + 1)
                _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
                try await wait(web, "!document.querySelector('dialog.resource-modal')")
                var collapsedOverflow: String?
                for _ in 0..<40 {
                    collapsedOverflow = try await web.callAsyncJavaScript("return getComputedStyle(document.documentElement).overflowY;", arguments: [:], in: frame, contentWorld: .page) as? String
                    if collapsedOverflow == "clip" {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                #expect(collapsedOverflow == "clip")
            }
        }

        @Test
        func documentContentSizeCanShrinkWithoutViewportFloor() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "!!window.OrbieWidgets")
            _ = try await web.evaluateJavaScript("""
            const container=document.createElement('div');document.body.append(container);
            window.testEnded=false;
            window.testWidget=OrbieWidgets.createWidget({container,code:OrbieWidgets.prepareDocument('<html><head><style>body { margin:24px; }</style></head><body><div id="content" style="height:600px">Content</div></body></html>',true),opaqueOrigin:true,csp:{cdnOrigins:[]},animate:false,minHeight:60,maxHeight:480});
            testWidget.on('end',()=>window.testEnded=true);void 0;
            """)
            try await wait(web, "testEnded")
            let tall = try await web.callAsyncJavaScript("return (await testWidget.inspect()).size.height;", arguments: [:], in: nil, contentWorld: .page)
            #expect(tall as? Int == 648)
            let frame = try #require(observer.frame)
            _ = try await web.callAsyncJavaScript("document.getElementById('content').style.height='180px';", arguments: [:], in: frame, contentWorld: .page)
            let short = try await web.callAsyncJavaScript("return (await testWidget.inspect()).size.height;", arguments: [:], in: nil, contentWorld: .page)
            #expect(short as? Int == 228)
            try await wait(web, "testWidget.iframe.getBoundingClientRect().height===228")
            _ = try await web.callAsyncJavaScript("document.body.style.marginTop='48px';", arguments: [:], in: frame, contentWorld: .page)
            try await wait(web, "testWidget.iframe.getBoundingClientRect().height===252")
            _ = try await web.evaluateJavaScript("testWidget.dispose()")
        }

        @Test
        func completeDocumentKeepsRuntimeAndSizingAfterReplacingBodyContents() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.htmlLoader = { _, _ in Data(#"""
            <!doctype html><html><head><meta name="initial" content="41"><style>body { margin:0;padding:16px; }</style></head>
            <body><p>waiting</p><script>document.body.innerHTML='<div id="total" style="height:180px">'+(Number(document.head.querySelector('meta[name=initial]').content)+1)+'</div>';</script></body></html>
            """#.utf8) }
            renderer.update(messages: [.init(id: UUID(), text: "Body replacement", answer: "<repo:page.html>")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview' && document.querySelector('iframe').getBoundingClientRect().height>=212")
            for _ in 0..<40 where observer.frame == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            let frame = try #require(observer.frame)
            let value = try await web.callAsyncJavaScript("return document.querySelector('body > #total')?.textContent;", arguments: [:], in: frame, contentWorld: .page)
            #expect(value as? String == "42")
            #expect(try await bool(web, "[...document.querySelectorAll('.card-error')].every(e=>!e.textContent)"))
        }

        @Test
        func documentReplacementRemountsAndKeepsFragmentRenderingAndTheme() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "!!window.OrbieWidgets")
            _ = try await web.evaluateJavaScript("""
            const container=document.createElement('div');document.body.append(container);
            window.testEnded=false;
            window.testDocument='<html style="--document-value:42"><head><meta name="value" content="42"></head><body><p id="total">42</p></body></html>';
            window.testWidget=OrbieWidgets.createWidget({container,code:OrbieWidgets.prepareDocument(testDocument,true),opaqueOrigin:true,csp:{cdnOrigins:[]},animate:false,minHeight:60,tokens:OrbieWidgets.defaultThemeTokens('dark')});
            testWidget.on('end',()=>window.testEnded=true);void 0;
            """)
            try await wait(web, "testEnded")
            let initial = try #require(observer.frame)
            let initialTheme = try await web.callAsyncJavaScript("return genframe.theme==='dark' && document.documentElement.dataset.theme==='dark' && getComputedStyle(document.documentElement).colorScheme==='dark' && document.documentElement.style.getPropertyValue('--document-value')==='42';", arguments: [:], in: initial, contentWorld: .page)
            #expect(initialTheme as? Bool == true)
            _ = try await web.callAsyncJavaScript("window.oldDocument=testWidget.iframe;await testWidget.replace('<button id=fragment>Fragment</button>');", arguments: [:], in: nil, contentWorld: .page)
            #expect(try await bool(web, "oldDocument!==testWidget.iframe && !oldDocument.isConnected"))
            let fragment = try #require(observer.frame)
            let isFragment = try await web.callAsyncJavaScript("return document.querySelector('#gf-root > #fragment')?.textContent;", arguments: [:], in: fragment, contentWorld: .page)
            #expect(isFragment as? String == "Fragment")
            _ = try await web.callAsyncJavaScript("window.oldFragment=testWidget.iframe;await testWidget.replace(OrbieWidgets.prepareDocument(testDocument,true));testWidget.setTheme(OrbieWidgets.defaultThemeTokens('dark'));await testWidget.inspect();", arguments: [:], in: nil, contentWorld: .page)
            #expect(try await bool(web, "oldFragment!==testWidget.iframe && !oldFragment.isConnected"))
            let document = try #require(observer.frame)
            let themed = try await web.callAsyncJavaScript("return document.querySelector('body > #total')?.textContent==='42' && !!document.head.querySelector('meta[name=value]') && genframe.theme==='dark';", arguments: [:], in: document, contentWorld: .page)
            #expect(themed as? Bool == true)
            _ = try await web.callAsyncJavaScript("document.body.innerHTML='<div style=\"height:180px\">Updated</div>';", arguments: [:], in: document, contentWorld: .page)
            let height = try await web.callAsyncJavaScript("return (await testWidget.inspect()).size.height;", arguments: [:], in: nil, contentWorld: .page)
            #expect(height as? Int == 180)
            _ = try await web.evaluateJavaScript("testWidget.dispose()")
        }

        @Test
        func repoImageLinksPreviewWithoutDuplicatingMarkdownImages() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), png = try smallPNG()
            var requests: [String] = [], references: [String] = []
            renderer.imageLoader = { _, path in requests.append(path)
                return png
            }
            renderer.onReference = { _, path in references.append(path) }
            let answer = #"""
            四款商品图放在一起，方便比较：`<repo:outputs/背%20包.jpg>`。

            [再次打开](repo:outputs/背%20包.jpg)

            ![已有图片](outputs/direct.png)

            <repo:outputs/direct.png>

            转义 \<repo:outputs/example.png>。

            ```text
            <repo:outputs/code.png>
            ```
            """#
            renderer.update(messages: [.init(id: UUID(), text: "图片引用", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('img').length===2 && [...document.querySelectorAll('img')].every(i=>i.naturalWidth===16 && !i.classList.contains('image-placeholder'))")
            #expect(requests.sorted() == ["outputs/direct.png", "outputs/背 包.jpg"])
            #expect(try await bool(web, "document.querySelectorAll('a.repo').length===3 && document.querySelectorAll('.file-image').length===1 && !document.querySelector('pre img')"))
            _ = try await web.evaluateJavaScript("document.querySelector('a.repo').click()")
            try await Task.sleep(for: .milliseconds(50))
            #expect(references == ["outputs/背 包.jpg"])
        }

        @Test
        func repoHTMLFileRunsInIsolatedFrameAndSurvivesRefresh() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            var requests: [(UUID, String)] = []
            let png = try smallPNG().base64EncodedString()
            renderer.htmlLoader = { id, path in
                requests.append((id, path))
                return Data("<button id='counter' onclick='this.textContent=Number(this.textContent)+1'>0</button><img src='data:image/png;base64,\(png)'><script>window.fileScriptRan=true;</script>".utf8)
            }
            let answer = "已改成本地单文件网页：`<repo:outputs/图%2525表.html>`。\n\n[再次打开](repo:outputs/图%2525表.html)"
            renderer.update(messages: [.init(id: id, text: "直接写一个本地网页", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview'")
            let frame = try #require(observer.frame)
            let result = try await web.callAsyncJavaScript("await document.querySelector('img').decode();document.getElementById('counter').click();return {count:document.getElementById('counter').textContent,script:window.fileScriptRan,image:document.querySelector('img').naturalWidth};", arguments: [:], in: frame, contentWorld: .page) as? [String: Any]
            #expect(result?["count"] as? String == "1" && result?["script"] as? Bool == true && result?["image"] as? Int == 16)
            #expect(requests.count == 1 && requests.first?.0 == id && requests.first?.1 == "outputs/图%25表.html")
            #expect(try await bool(web, "!window.fileScriptRan && document.querySelector('iframe').contentDocument===null && document.querySelectorAll('a.repo').length===2"))
            let blocked = try await web.callAsyncJavaScript("try {await fetch('https://example.com');return false;}catch{return true;}", arguments: [:], in: frame, contentWorld: .page)
            #expect(blocked as? Bool == true)
            _ = try await web.evaluateJavaScript("window.savedFrame=document.querySelector('iframe');void 0;")
            renderer.update(messages: [.init(id: id, text: "直接写一个本地网页", answer: answer, activity: ["Refreshed"])], title: "Orbie", dark: true)
            try await wait(web, "document.documentElement.classList.contains('dark')")
            #expect(try await bool(web, "savedFrame===document.querySelector('iframe')"))
            #expect(requests.count == 1)
            let value = try await web.callAsyncJavaScript("return document.getElementById('counter').textContent;", arguments: [:], in: frame, contentWorld: .page)
            #expect(value as? String == "1")
        }

        @Test
        func HTMLFileLoadsRelativeStylesScriptsAndSharedImages() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID(), png = try smallPNG()
            let document = #"""
            <!doctype html><html lang="zh-CN"><head><link rel="stylesheet" href="styles/main.css"><script src="filters.js" defer></script></head>
            <body><h1>Styled page</h1><button id="filter">All</button><img src="assets/图%20片.png"><img src="assets/%E5%9B%BE%20%E7%89%87.png"></body></html>
            """#
            let files: [String: Data] = [
                "site/index.html": Data(document.utf8),
                "site/styles/main.css": Data(#"@import "../base.css"; body { padding:12px; } h1 { background-image:url('../assets/图 片.png'); }"#.utf8),
                "site/base.css": Data(":root { background:rgb(247,246,242); color:rgb(32,38,33); font-family:monospace; } h1 { color:rgb(12,34,56); }".utf8),
                "site/filters.js": Data("document.addEventListener('DOMContentLoaded',()=>{window.localScriptRan=true;document.getElementById('filter').onclick=()=>document.getElementById('filter').textContent='Two colours';});".utf8),
                "site/assets/图 片.png": png,
            ]
            var paths: [String] = []
            renderer.htmlLoader = { requested, path in
                #expect(requested == id)
                paths.append(path)
                return try #require(files[path])
            }
            let answer = "已做好网页：<repo:site/index.html>"
            renderer.update(messages: [.init(id: id, text: "Local webpage", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview'")
            let frame = try #require(observer.frame)
            let result = try await web.callAsyncJavaScript("await Promise.all([...document.images].map(i=>i.decode()));document.getElementById('filter').click();return {script:window.localScriptRan,button:document.getElementById('filter').textContent,color:getComputedStyle(document.querySelector('h1')).color,padding:getComputedStyle(document.body).padding,image:document.images[0].naturalWidth,background:getComputedStyle(document.querySelector('h1')).backgroundImage.includes('data:image/png'),page:getComputedStyle(document.documentElement).backgroundColor,ink:getComputedStyle(document.body).color,font:getComputedStyle(document.body).fontFamily};", arguments: [:], in: frame, contentWorld: .page) as? [String: Any]
            #expect(result?["script"] as? Bool == true && result?["button"] as? String == "Two colours")
            #expect(result?["color"] as? String == "rgb(12, 34, 56)" && result?["padding"] as? String == "12px")
            #expect(result?["image"] as? Int == 16 && result?["background"] as? Bool == true)
            #expect(result?["page"] as? String == "rgb(247, 246, 242)" && result?["ink"] as? String == "rgb(32, 38, 33)")
            #expect(result?["font"] as? String == "monospace")
            #expect(paths.sorted() == files.keys.sorted())
            #expect(try await bool(web, "document.querySelector('iframe').contentDocument===null && !window.localScriptRan && !document.body.textContent.includes('could not be loaded')"))
            let blocked = try await web.callAsyncJavaScript("try {await fetch('https://example.com');return false;}catch{return true;}", arguments: [:], in: frame, contentWorld: .page)
            #expect(blocked as? Bool == true)
            _ = try await web.evaluateJavaScript("window.savedFrame=document.querySelector('iframe');void 0;")
            renderer.update(messages: [.init(id: id, text: "Local webpage", answer: answer, activity: ["Refreshed"])], title: "Orbie", dark: true)
            try await wait(web, "document.documentElement.classList.contains('dark')")
            #expect(paths.count == files.count)
            #expect(try await bool(web, "savedFrame===document.querySelector('iframe')"))
        }

        @Test
        func HTMLResourcePathsAndTypesStayInsideTheWorkspace() throws {
            #expect(try RichChatHTMLResource.path(for: "../assets/图%20片.png?rev=1", relativeTo: "site/styles/main.css", kind: "asset") == "site/assets/图 片.png")
            #expect(try RichChatHTMLResource.path(for: "chart%5Cblue.svg", relativeTo: "site/index.html", kind: "asset") == "site/chart\\blue.svg")
            #expect(throws: FileBrowserError.self) { try TerminalArtifactPreview.workspacePath(for: "chart%5Cblue.svg") }
            for reference in ["../../secret.css", "/etc/style.css", "https://example.com/style.css", "//example.com/style.css", "file:///tmp/style.css"] {
                #expect(throws: FileBrowserError.self) { try RichChatHTMLResource.path(for: reference, relativeTo: "site/index.html", kind: "style") }
            }
            #expect(throws: FileBrowserError.self) { try RichChatHTMLResource.path(for: "secret.json", relativeTo: "site/index.html", kind: "script") }
            #expect(throws: FileBrowserError.self) { try RichChatHTMLResource.validate(Data([0xFF]), path: "style.css") }
            #expect(throws: FileBrowserError.self) { try RichChatHTMLResource.validate(Data(repeating: 65, count: 512 * 1_024 + 1), path: "script.js") }
        }

        @Test
        func HTMLResourceFailuresShowWarningsAndDoNotLeaveLoadingPlaceholders() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.htmlLoader = { _, path in
                paths.append(path)
                guard path == "site/index.html" else { throw FileBrowserError.message("Missing resource") }
                return Data(#"<link rel="stylesheet" href="../../secret.css"><script src="https://example.com/app.js"></script><img src="missing.png"><p>Body stays readable</p>"#.utf8)
            }
            renderer.update(messages: [.init(id: UUID(), text: "Broken resources", answer: "<repo:site/index.html>")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview' && document.body.textContent.includes('Some HTML resources could not be loaded')")
            #expect(paths == ["site/index.html", "site/missing.png"])
            #expect(try await bool(web, "!document.body.textContent.includes('Loading HTML preview')"))
            #expect(renderer.error == nil)
        }

        @Test
        func HTMLResourceBudgetsDeduplicateAliasesAndReportLimits() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.update(messages: [.init(id: UUID(), text: "Resources", answer: "Ready")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "!!window.OrbieHTMLResources")
            let result = try await web.callAsyncJavaScript(#"""
            let count=0;
            const source='<img src="./0.png"><img src="%30.png">'+Array.from({length:33},(_,i)=>`<img src="${i}.png">`).join('');
            const prepared=await OrbieHTMLResources.prepare(source,'site/index.html',async target=>{count++;return {base64:'AAAA',mime:'image/png',path:target};});
            let largeReads=0;
            const large=await OrbieHTMLResources.prepare('<img src="a.png"><img src="b.png"><img src="c.png">','site/index.html',async target=>{largeReads++;return {base64:'A'.repeat(6*1024*1024),mime:'image/png',path:target};});
            return {count,largeReads,limited:prepared.warnings.some(w=>w.includes('32 local resources')),bytes:large.warnings.some(w=>w.includes('8 MiB'))};
            """#, arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
            #expect(result?["count"] as? Int == 32)
            #expect(result?["largeReads"] as? Int == 2)
            #expect(result?["limited"] as? Bool == true && result?["bytes"] as? Bool == true)
        }

        @Test(arguments: ["images", "CSS", "nestedCSS", "scripts", "CSSImages", "styleAttributes"])
        func HTMLResourceExpansionCountsEveryCopy(kind: String) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.update(messages: [.init(id: UUID(), text: "Expansion", answer: "Ready")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "!!window.OrbieHTMLResources")
            let result = try await web.callAsyncJavaScript(#"""
            const repeat=value=>Array(kind==='images'?16:32).fill(value).join('');
            const leaf='p{color:blue}/*'+'蓝'.repeat(100*1024)+'*/';
            const files={'shared.js':'/*'+'蓝'.repeat(100*1024)+'*/','shared.css':leaf,'branch.css':'@import "shared.css";@import "shared.css";','root.css':'@import "branch.css";@import "branch.css";'};
            const sources={
              images:repeat('<img src="shared.png">'),
              CSS:'<style>'+repeat('@import "shared.css";')+'</style>',
              nestedCSS:'<style>'+repeat('@import "root.css";')+'</style>',
              scripts:repeat('<script src="shared.js"></script>'),
              CSSImages:'<style>'+repeat('p{background:url(shared.png)}')+'</style>',
              styleAttributes:repeat('<p style="background:url(shared.png)">Styled</p>'),
            };
            const source=sources[kind]+'<img src="after-budget.png"><p>After resources</p>';
            const reads=[];
            const prepared=await OrbieHTMLResources.prepare(source,'index.html',async target=>{
              reads.push(target);
              return {path:target,mime:target.endsWith('.png')?'image/png':'text/css',base64:target.endsWith('.png')?btoa('\0'.repeat(1024*1024)):btoa(unescape(encodeURIComponent(files[target])))};
            });
            return {bytes:new TextEncoder().encode(prepared.source).length,reads:reads.length,limited:prepared.warnings.some(w=>w.includes('8 MiB')),tail:prepared.source.includes('<p>After resources</p>')};
            """#, arguments: ["kind": kind], in: nil, contentWorld: .page) as? [String: Any]
            #expect(try #require(result?["bytes"] as? Int) <= 8 * 1_024 * 1_024)
            #expect(result?["reads"] as? Int == (kind == "nestedCSS" ? 3 : 1))
            #expect(result?["limited"] as? Bool == true && result?["tail"] as? Bool == true)
        }

        @Test(arguments: ["layer(theme)", "layer", "supports(display:grid)", "layer(theme) supports(display:grid) screen", "/* comment */ layer(theme)"])
        func unsupportedCSSImportConditionsShowWarnings(condition: String) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.htmlLoader = { _, path in
                paths.append(path)
                if path == "site/index.html" {
                    return Data("<style>@import 'unsupported.css' \(condition);@import 'screen.css' screen;@import 'print.css' print;</style><p>Media conditions</p>".utf8)
                }
                return Data("p{color:\(path == "site/screen.css" ? "rgb(12,34,56)" : "red")}".utf8)
            }
            renderer.update(messages: [.init(id: UUID(), text: "CSS conditions", answer: "<repo:site/index.html>")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview'")
            let frame = try #require(observer.frame)
            #expect(try await bool(web, "document.body.textContent.includes('CSS @import layer() and supports() conditions require the Browser')"))
            let color = try await web.callAsyncJavaScript("return getComputedStyle(document.querySelector('p')).color;", arguments: [:], in: frame, contentWorld: .page)
            #expect(color as? String == "rgb(12, 34, 56)")
            #expect(paths == ["site/index.html", "site/screen.css", "site/print.css"])
        }

        @Test
        func removedHTMLResourceCannotInstallAnOldDocument() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            var pending: CheckedContinuation<Data, Never>?
            renderer.htmlLoader = { _, path in
                if path == "site/index.html" {
                    return Data(#"<link rel="stylesheet" href="style.css"><h1>Old document</h1>"#.utf8)
                }
                return await withCheckedContinuation { pending = $0 }
            }
            renderer.update(messages: [.init(id: id, text: "Old", answer: "<repo:site/index.html>")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            for _ in 0..<100 where pending == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            let continuation = try #require(pending)
            renderer.update(messages: [.init(id: id, text: "New", answer: "Current reply")], title: "Orbie", dark: false)
            try await wait(web, "document.body.textContent.includes('Current reply')")
            continuation.resume(returning: Data("body { background:red; }".utf8))
            try await Task.sleep(for: .milliseconds(150))
            #expect(try await bool(web, "!document.querySelector('iframe') && !document.body.textContent.includes('Old document') && !document.body.textContent.includes('Loading HTML preview')"))
            #expect(renderer.error == nil)
        }

        @Test
        func HTMLFileFailuresAreLocalAndReadCountIsBounded() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.htmlLoader = { _, path in paths.append(path)
                return Data()
            }
            let answer = (0..<5).map { "`<repo:outputs/\($0).html>`" }.joined(separator: "\n\n") + "\n\n正文继续显示。"
            renderer.update(messages: [.init(id: UUID(), text: "HTML files", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "[...document.querySelectorAll('.markdown-body .issue')].filter(e=>e.textContent.includes('UTF-8')).length===4")
            #expect(paths.count == 4 && !paths.contains("outputs/4.html"))
            #expect(try await bool(web, "document.querySelectorAll('a.repo').length===5 && !document.querySelector('iframe') && document.body.innerText.includes('正文继续显示') && document.body.innerText.includes('at most four HTML files') && !document.body.innerText.includes('Loading HTML preview')"))
            #expect(renderer.error == nil)
        }

        @Test
        func removedHTMLFileCannotInstallLatePreview() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            var pending: CheckedContinuation<Data, Never>?
            renderer.htmlLoader = { _, _ in await withCheckedContinuation { pending = $0 } }
            renderer.update(messages: [.init(id: id, text: "Old file", answer: "`<repo:old.html>`")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.body.innerText.includes('Loading HTML preview')")
            for _ in 0..<50 where pending == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let continuation = try #require(pending)
            renderer.update(messages: [.init(id: id, text: "New reply", answer: "当前回复无需网页预览。")], title: "Orbie", dark: false)
            try await wait(web, "document.body.innerText.includes('当前回复无需网页预览')")
            continuation.resume(returning: Data("<button>Stale HTML</button>".utf8))
            try await Task.sleep(for: .milliseconds(150))
            #expect(try await bool(web, "!document.querySelector('iframe') && !document.querySelector('.card') && !document.body.innerText.includes('Stale HTML')"))
        }

        @Test
        func HTMLSourceRejectsInvalidEncodingAndSize() throws {
            for bytes in [Data(), Data([0xFF]), Data([0]), Data(repeating: 65, count: 512 * 1_024 + 1)] {
                #expect(throws: CocoaError.self) { try RichChatRenderer.htmlSource(bytes) }
            }
            #expect(try RichChatRenderer.htmlSource(Data("<h1>HTML</h1>".utf8)) == "<h1>HTML</h1>")
        }

        @Test
        func incompleteMarkersAndMarkdownLinkDefinitionsKeepValidTargets() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.onReference = { _, path in paths.append(path) }
            let answer = #"""
            <repo:unfinished

            <repo:docs/ok.md>

            [Titled](repo:docs/title.md "Title")

            [Reference][plan]

            [plan]: repo:docs/ref.md "Reference title"

            [Angle](<repo:docs/angle.md> "Angle title")

            转义 \<repo:docs/ok.md> 和 \<repo:docs/example.md>，普通 [URL](https://example.com/repo:docs/ok.md)。

            双反斜线 \\<repo:docs/slash.md>。

            ```text
            <repo:docs/ok.md>
            ```
            """#
            let message = RichChatMessage(id: UUID(), text: "File links", answer: answer)
            let expectedPaths = ["docs/ok.md", "docs/title.md", "docs/ref.md", "docs/angle.md", "docs/slash.md"]
            #expect(Set(message.references.map(\.path)).isSuperset(of: expectedPaths))
            #expect(!message.references.contains { $0.path == "unfinished" })
            renderer.update(messages: [message], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('a.repo').length===5")
            #expect(try await bool(web, "document.querySelectorAll('pre a').length===0 && document.body.textContent.includes('转义 <repo:docs/ok.md>')"))
            _ = try await web.evaluateJavaScript("document.querySelectorAll('a.repo').forEach(a=>a.click())")
            try await Task.sleep(for: .milliseconds(100))
            #expect(paths == expectedPaths)
        }

        @Test
        func svgDecoderUsesTheSameNormalizedPathAsTheLoader() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.imageLoader = { _, target in
                paths.append(target)
                return Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20" fill="blue"/></svg>"#.utf8)
            }
            renderer.update(messages: [.init(id: UUID(), text: "SVG", answer: "![control](images/图.svg) ![encoded](images/图%2Esvg)")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "[...document.querySelectorAll('img')].filter(i=>i.naturalWidth===40 && i.src.startsWith('data:image/svg+xml')).length===2")
            #expect(paths == ["images/图.svg"])
            #expect(try await bool(web, "document.querySelectorAll('small.issue,.image-placeholder').length===0"))
        }

        @Test
        func svgLocalReferencesRemainVisibleWithoutExternalContent() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            let uses = (0..<57).map { "<use xlink:href=\"#glyph\" x=\"\($0 * 2)\" y=\"10\"/>" }.joined()
            let source = """
            <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="128" height="32" onload="window.svgInjected=true">
            <script>window.svgInjected=true</script><foreignObject><div>Unsafe</div></foreignObject>
            <defs><rect id="glyph" width="2" height="10" fill="red"/></defs>
            \(uses)<use href="https://example.com/external.svg#glyph"/>
            </svg>
            """
            renderer.imageLoader = { _, _ in Data(source.utf8) }
            renderer.update(messages: [.init(id: UUID(), text: "SVG references", answer: "![Chart](chart.svg)")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('img')?.naturalWidth===128 && !document.querySelector('.image-placeholder')")
            let result = try await web.callAsyncJavaScript("""
            const image=document.querySelector('.markdown-body img');
            const xml=atob(image.src.split(',')[1]);
            const svg=new DOMParser().parseFromString(xml,'image/svg+xml');
            const local=[...svg.querySelectorAll('use')].filter(e=>[...e.attributes].some(a=>a.localName==='href' && a.value.startsWith('#'))).length;
            const canvas=document.createElement('canvas');canvas.width=128;canvas.height=32;
            const context=canvas.getContext('2d');context.drawImage(image,0,0);
            const pixel=Array.from(context.getImageData(1,12,1,1).data);
            return {local,pixel,safe:!xml.includes('example.com') && !xml.includes('<script') && !xml.includes('foreignObject'),isolated:!document.querySelector('.markdown-body svg') && !window.svgInjected};
            """, arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
            #expect(result?["local"] as? Int == 57)
            #expect(result?["pixel"] as? [Int] == [255, 0, 0, 255])
            #expect(result?["safe"] as? Bool == true && result?["isolated"] as? Bool == true)
        }

        @Test
        func repeatedImagesReadOncePerMessageAndKeepEveryDisplayPosition() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), firstID = UUID(), secondID = UUID()
            let png = try smallPNG()
            var requests: [(UUID, String)] = []
            renderer.imageLoader = { id, target in requests.append((id, target))
                return png
            }
            let answer = Array(repeating: "![same](images/plot.png)", count: 24).joined(separator: " ") + " ![legend](images/legend.png)"
            let messages = [RichChatMessage(id: firstID, text: "Repeated", answer: answer), .init(id: secondID, text: "Separate source", answer: "![separate](images/plot.png)")]
            renderer.update(messages: messages, title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "[...document.querySelectorAll('img')].filter(i=>i.naturalWidth===16).length===26 && !document.querySelector('.image-placeholder')")
            #expect(requests.filter { $0.0 == firstID }.map(\.1).sorted() == ["images/legend.png", "images/plot.png"])
            #expect(requests.filter { $0.0 == secondID }.map(\.1) == ["images/plot.png"])
            #expect(try await bool(web, "!document.querySelector('small.issue')"))
            _ = try await web.evaluateJavaScript("window.savedImage=document.querySelector('img');void 0;")
            renderer.update(messages: messages, title: "Orbie", dark: true)
            try await wait(web, "document.documentElement.classList.contains('dark')")
            #expect(requests.count == 3)
            #expect(try await bool(web, "savedImage===document.querySelector('img')"))
        }

        @Test
        func uniqueImageQuotaAllowsDuplicatesAndIsReleasedWithRemovedMessages() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            let png = try smallPNG()
            var requests: [String] = []
            renderer.imageLoader = { _, target in requests.append(target)
                return png
            }
            let unique = (0..<24).map { "![image](images/\($0).png)" }.joined(separator: " ")
            renderer.update(messages: [.init(id: UUID(), text: "Quota", answer: unique + " ![repeat](images/0.png) ![over](images/over.png)")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            window.setContentSize(.init(width: 900, height: 2_800))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "[...document.querySelectorAll('img')].filter(i=>i.naturalWidth===16).length===25 && document.querySelectorAll('small.issue').length===1")
            #expect(requests.count == 24 && requests.filter { $0 == "images/0.png" }.count == 1)
            #expect(!requests.contains("images/over.png"))
            renderer.update(messages: [.init(id: UUID(), text: "Fresh", answer: "![new](images/new.png)")], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('img').length===1 && document.querySelector('img').naturalWidth===16 && !document.querySelector('small.issue')")
            #expect(requests.last == "images/new.png" && requests.count == 25)
        }

        @Test
        func rollingPanelRetriesRetainedImagesWithoutResettingHTML() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), png = try smallPNG()
            var requests: [(UUID, String)] = []
            renderer.imageLoader = { id, target in requests.append((id, target))
                return png
            }
            let old = RichChatMessage(id: UUID(), text: "Old", answer: (0..<24).map { "![image](old/\($0).png)" }.joined(separator: " "))
            let middle = RichChatMessage(id: UUID(), text: "Middle", answer: "A short reply.")
            let retained = RichChatMessage(id: UUID(), text: "Retained", answer: "![first](retained.png) ![again](retained.png)\n\n```html\n<input id=\"draft\" value=\"initial\">\n```")
            let newest = RichChatMessage(id: UUID(), text: "Newest", answer: "Another reply.")
            renderer.update(messages: [old], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "[...document.querySelectorAll('img')].filter(i=>i.naturalWidth===16).length===24")
            renderer.update(messages: [old, middle, retained], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('small.issue').length===2 && document.querySelector('iframe')?.title==='Interactive HTML preview'")
            #expect(requests.count == 24 && !requests.contains { $0.0 == retained.id })
            let frame = try #require(observer.frame)
            _ = try await web.callAsyncJavaScript("document.getElementById('draft').value='Keep my edits';", arguments: [:], in: frame, contentWorld: .page)
            _ = try await web.evaluateJavaScript("window.savedFrame=document.querySelector('iframe');void 0;")
            renderer.update(messages: [middle, retained, newest], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('img').length===2 && [...document.querySelectorAll('img')].every(i=>i.naturalWidth===16 && !i.classList.contains('image-placeholder')) && !document.querySelector('small.issue')")
            #expect(requests.filter { $0.0 == retained.id }.map(\.1) == ["retained.png"])
            #expect(requests.count == 25)
            #expect(try await bool(web, "savedFrame===document.querySelector('iframe')"))
            let value = try await web.callAsyncJavaScript("return document.getElementById('draft').value;", arguments: [:], in: frame, contentWorld: .page)
            #expect(value as? String == "Keep my edits")
            let refreshed = RichChatMessage(id: retained.id, text: retained.text, answer: retained.answer, activity: ["Refreshed"])
            renderer.update(messages: [middle, refreshed, newest], title: "Orbie", dark: true)
            try await wait(web, "document.documentElement.classList.contains('dark') && document.querySelectorAll('.activity details p').length===1")
            #expect(requests.count == 25)
            #expect(try await bool(web, "savedFrame===document.querySelector('iframe')"))
        }

        @Test
        func quotaReleaseDiscardsRemovedAndChangedWaitingGroups() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), png = try smallPNG()
            var requests: [String] = []
            renderer.imageLoader = { _, target in requests.append(target)
                return png
            }
            let old = RichChatMessage(id: UUID(), text: "Quota", answer: (0..<24).map { "![image](old/\($0).png)" }.joined(separator: " "))
            let removed = RichChatMessage(id: UUID(), text: "Removed", answer: "![removed](removed.png)")
            let changed = RichChatMessage(id: UUID(), text: "Changed", answer: "![stale](stale.png)")
            renderer.update(messages: [old], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "[...document.querySelectorAll('img')].filter(i=>i.naturalWidth===16).length===24")
            renderer.update(messages: [old, removed, changed], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('small.issue').length===2")
            renderer.update(messages: [
                .init(id: old.id, text: old.text, answer: "Quota released by an answer change."),
                .init(id: changed.id, text: changed.text, answer: "![current](current.png) ![again](current.png)"),
            ], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('img').length===2 && [...document.querySelectorAll('img')].every(i=>i.naturalWidth===16) && !document.querySelector('small.issue')")
            #expect(!requests.contains("removed.png") && !requests.contains("stale.png"))
            #expect(requests.filter { $0 == "current.png" }.count == 1 && requests.count == 25)
        }

        @Test
        func quotaRetryReservesAvailableSlotsWithoutRetryingPermanentErrors() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), png = try smallPNG()
            var requests: [String] = []
            renderer.imageLoader = { _, target in
                requests.append(target)
                if target == "unavailable.png" {
                    throw FileBrowserError.message("Image unavailable")
                }
                return png
            }
            let one = RichChatMessage(id: UUID(), text: "One slot", answer: "![one](one.png)")
            let rest = RichChatMessage(id: UUID(), text: "Remaining slots", answer: (0..<22).map { "![image](rest/\($0).png)" }.joined(separator: " ") + " ![unavailable](unavailable.png)")
            let waiting = RichChatMessage(id: UUID(), text: "Waiting", answer: "![first](first.png) ![again](first.png) ![second](second.png)")
            renderer.update(messages: [one, rest], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('small.issue').length===1 && [...document.querySelectorAll('img')].filter(i=>i.naturalWidth===16).length===23")
            renderer.update(messages: [one, rest, waiting], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('small.issue').length===4")
            #expect(requests.count == 24)
            renderer.update(messages: [rest, waiting], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('small.issue').length===2 && [...document.querySelectorAll('img')].filter(i=>i.naturalWidth===16).length===24")
            #expect(requests.filter { $0 == "first.png" }.count == 1 && !requests.contains("second.png"))
            #expect(requests.count == 25 && requests.filter { $0 == "unavailable.png" }.count == 1)
            renderer.update(messages: [rest, waiting], title: "Orbie", dark: true)
            try await wait(web, "document.documentElement.classList.contains('dark')")
            #expect(requests.count == 25)
            renderer.update(messages: [waiting], title: "Orbie", dark: true)
            try await wait(web, "document.querySelectorAll('img').length===3 && [...document.querySelectorAll('img')].every(i=>i.naturalWidth===16) && !document.querySelector('small.issue')")
            #expect(requests.count == 26 && requests.filter { $0 == "first.png" }.count == 1 && requests.filter { $0 == "second.png" }.count == 1)
        }

        @Test
        func emptyAndTextSVGsShowLocalErrorsWhilePNGAndReplyRemainVisible() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), png = try smallPNG()
            var requests: [String] = []
            renderer.imageLoader = { _, target in
                requests.append(target)
                if target == "empty.svg" {
                    return Data()
                }
                if target == "text.svg" {
                    return Data("not an SVG".utf8)
                }
                return png
            }
            renderer.update(messages: [.init(id: UUID(), text: "Invalid images", answer: "![empty](empty.svg) ![empty again](empty.svg) ![text](text.svg) ![good](good.png)\n\nReply continues.")], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('small.issue').length===3 && document.querySelectorAll('img').length===1 && document.querySelector('img').naturalWidth===16")
            #expect(requests.count == 3 && requests.filter { $0 == "empty.svg" }.count == 1)
            #expect(try await bool(web, "!document.querySelector('.image-placeholder') && document.body.textContent.includes('Reply continues.') && [...document.querySelectorAll('small.issue')].every(e=>e.textContent==='This image cannot be decoded.')"))
            #expect(renderer.error == nil)
        }

        @Test
        func pendingDecodeKeepsPlaceholdersAndCannotModifyAReplacedReply() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), png = try smallPNG()
            renderer.imageLoader = { _, _ in png }
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "!!window.orbieChat")
            _ = try await web.evaluateJavaScript("""
            window.pendingDecodes=[];
            const originalDecode=HTMLImageElement.prototype.decode;
            HTMLImageElement.prototype.decode=function(){return new Promise(resolve=>pendingDecodes.push(resolve)).then(()=>originalDecode.call(this))};
            void 0;
            """)
            renderer.update(messages: [.init(id: UUID(), text: "Old", answer: "![first](old.png) ![second](old.png)")], title: "Orbie", dark: false)
            try await wait(web, "pendingDecodes.length===2")
            #expect(try await bool(web, "document.querySelectorAll('.image-placeholder').length===2"))
            renderer.update(messages: [.init(id: UUID(), text: "New", answer: "![current](current.png)")], title: "Orbie", dark: false)
            try await wait(web, "pendingDecodes.length===3")
            _ = try await web.evaluateJavaScript("pendingDecodes.forEach(resolve=>resolve());pendingDecodes=[];void 0;")
            try await wait(web, "document.querySelectorAll('img').length===1 && document.querySelector('img').naturalWidth===16 && !document.querySelector('.image-placeholder')")
            #expect(try await bool(web, "document.querySelector('img').alt==='current' && !document.querySelector('small.issue')"))
        }

        @Test
        func oversizedImageTargetsAndEventsShowErrorsBeforeTheBridge() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.imageLoader = { _, target in
                paths.append(target)
                throw FileBrowserError.message("Normal image requested")
            }
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "!!window.orbieChat")
            _ = try await web.evaluateJavaScript("window.imageEventSizes=[];document.addEventListener('orbie-native',e=>{if(JSON.parse(e.detail).kind==='image')imageEventSizes.push(new TextEncoder().encode(e.detail).length)});void 0;")
            let dataURL = "data:image/png;base64," + Data(repeating: 65, count: 20_000).base64EncodedString()
            let longPath = "images/" + String(repeating: "a", count: 4_096) + ".png"
            let escapedEventPath = String(repeating: "&#1;", count: 3_000) + ".png"
            let answer = "![data](\(dataURL)) ![long](\(longPath))\n\nInline <img data-image-key=\"event-limit\" data-image-reference=\"\(escapedEventPath)\">\n\n![normal](images/normal.png)"
            #expect(answer.utf8.count < 512 * 1_024)
            renderer.update(messages: [.init(id: UUID(), text: "Bounded images", answer: answer)], title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('small.issue').length===4")
            #expect(paths == ["images/normal.png"])
            #expect(try await bool(web, "document.querySelectorAll('.image-placeholder').length===0 && imageEventSizes.length===1 && imageEventSizes.every(n=>n<=16384)"))
            #expect(try await bool(web, "[...document.querySelectorAll('small.issue')].filter(e=>e.textContent==='Image address exceeds the preview limit.').length===3"))
        }

        @Test
        func mixedReplyKeepsHTMLStateAndRejectsFrameActions() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var references: [String] = [], actions: [String] = []
            renderer.onReference = { _, path in references.append(path) }
            renderer.onAction = { _, action in actions.append(action) }
            let id = UUID()
            let answer = """
            ## 混合回复

            文件 `<repo:docs/图%20片.md>`。

            | Name | Value |
            | --- | --- |
            | Result | 42 |

            ```json
            {"mixed":true}
            ```

            ```html
            <!doctype html><html><head><style>button { color: rgb(20, 80, 160); }</style></head><body>
            <button id="counter" onclick="this.textContent=Number(this.textContent)+1">0</button>
            <script>
            document.getElementById('counter').click();
            console.log('counter='+document.getElementById('counter').textContent);
            try { parent.document.body.textContent='ESCAPED'; } catch { console.log('ISOLATED'); }
            try { webkit.messageHandlers.orbie.postMessage(JSON.stringify({kind:'action',messageID:'\(id)',target:'copy'})); } catch { console.log('NO_BRIDGE'); }
            fetch('https://example.com').catch(()=>console.log('NETWORK_BLOCKED'));
            </script>
            </body></html>
            ```

            回复尾部完整保留。
            """
            let model = RichChatMessage(id: id, text: "Show a mixed reply", answer: answer, actions: [.init(id: "copy", title: "Copy Reply")])
            renderer.update(messages: [model], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('iframe').length===1 && window.orbieChat.activeWidgets()===1")
            try await Task.sleep(for: .seconds(1))
            #expect(try await bool(web, "document.querySelector('h2').textContent==='混合回复' && !!document.querySelector('table') && document.body.textContent.includes('回复尾部完整保留')"))
            #expect(try await bool(web, "document.querySelector('iframe').contentDocument===null"))
            #expect(try await bool(web, "getComputedStyle(document.querySelector('[data-generative-frame]')).opacity==='1' && document.querySelector('iframe').getBoundingClientRect().height>=60"))
            let frame = try #require(observer.frame)
            let count = try await web.callAsyncJavaScript("document.getElementById('counter').click();return document.getElementById('counter').textContent;", arguments: [:], in: frame, contentWorld: .page)
            #expect(count as? String == "2")
            let color = try await web.callAsyncJavaScript("return getComputedStyle(document.getElementById('counter')).color;", arguments: [:], in: frame, contentWorld: .page)
            #expect(color as? String == "rgb(20, 80, 160)")
            let isolated = try await web.callAsyncJavaScript("try {parent.document.body.textContent='escaped';return false;}catch{return true;}", arguments: [:], in: frame, contentWorld: .page)
            #expect(isolated as? Bool == true)
            let networkBlocked = try await web.callAsyncJavaScript("try {await fetch('https://example.com');return false;}catch{return true;}", arguments: [:], in: frame, contentWorld: .page)
            #expect(networkBlocked as? Bool == true)
            _ = try await web.evaluateJavaScript("window.savedFrame=document.querySelector('iframe');document.querySelector('a.repo').click()")
            try await Task.sleep(for: .milliseconds(100))
            #expect(references == ["docs/图 片.md"])
            #expect(actions.isEmpty)
            try await saveEvidence(web, name: "mixed-reply-light.png")
            renderer.update(messages: [model], title: "Orbie", dark: true)
            try await Task.sleep(for: .milliseconds(250))
            #expect(try await bool(web, "window.savedFrame===document.querySelector('iframe') && document.documentElement.classList.contains('dark')"))
            let preserved = try await web.callAsyncJavaScript("return document.getElementById('counter').textContent;", arguments: [:], in: frame, contentWorld: .page)
            #expect(preserved as? String == "2")
            try await saveEvidence(web, name: "mixed-reply-dark.png")
            _ = try await web.evaluateJavaScript("document.querySelector('.actions button').click()")
            try await Task.sleep(for: .milliseconds(100))
            #expect(actions == ["copy"])
            _ = try await web.evaluateJavaScript("document.querySelector('.html-card [data-expand]').click()")
            try await wait(web, "!!document.querySelector('dialog.resource-modal')")
            #expect(try await bool(web, "Math.abs(document.querySelector('dialog.resource-modal').getBoundingClientRect().height-innerHeight)<2 && !document.querySelector('.widget').inert"))
            try await Task.sleep(for: .milliseconds(50))
            #expect(renderer.isResourceExpanded)
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}))")
            try await wait(web, "document.querySelectorAll('dialog.resource-modal').length===0")
            #expect(try await bool(web, "document.querySelector('.widget').inert"))
            try await Task.sleep(for: .milliseconds(50))
            #expect(!renderer.isResourceExpanded)
            _ = try await web.evaluateJavaScript("const run=[...document.querySelectorAll('.card-header button')].find(button=>button.textContent==='Run again');run.click();run.click();")
            let deadline = ContinuousClock.now + .seconds(5)
            var restartedCount: String?
            while ContinuousClock.now < deadline {
                if let frame = observer.frame {
                    restartedCount = (try? await web.callAsyncJavaScript("return document.getElementById('counter')?.textContent;", arguments: [:], in: frame, contentWorld: .page)) as? String
                    if restartedCount == "1" {
                        break
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(restartedCount == "1")
            #expect(actions == ["copy"])
            renderer.stop()
            #expect(renderer.webView == nil)
        }

        final private class FrameObserver: NSObject, WKScriptMessageHandler {
            var frame: WKFrameInfo?
            func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
                if !message.frameInfo.isMainFrame {
                    frame = message.frameInfo
                }
            }
        }

        @Test
        func repoActionsFollowMarkdownTokensAndPreserveEscapedExamples() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.onReference = { _, path in paths.append(path) }
            let answer = #"""
            正文 <repo:docs/图%20片.md>。

            [文件](repo:docs/图%20片.md) 和 `<repo:docs/图%20片.md>`，兼容 (repo:docs/图%20片.md)。

            转义 \<repo:docs/图%20片.md> 与 \(repo:docs/图%20片.md)。

            ```text
            <repo:docs/图%20片.md>
            ```

            无效 <repo:../secret>，普通 [网页](https://example.com)。
            """#
            renderer.update(messages: [.init(id: UUID(), text: "References", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('a.repo').length===4")
            #expect(try await bool(web, "document.querySelectorAll('pre a').length===0 && document.querySelectorAll('iframe').length===0"))
            #expect(try await bool(web, "document.body.textContent.includes('转义 <repo:docs/图%20片.md> 与 (repo:docs/图%20片.md)')"))
            #expect(try await bool(web, "document.querySelector('a[href=\"https://example.com\"]').textContent==='网页'"))
            _ = try await web.evaluateJavaScript("document.querySelectorAll('a.repo').forEach(a=>a.click())")
            try await Task.sleep(for: .milliseconds(100))
            #expect(paths == Array(repeating: "docs/图 片.md", count: 4))
        }

        @Test
        func parsedImageTargetsReachLoaderAndFailuresReplacePlaceholder() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var paths: [String] = []
            renderer.imageLoader = { _, path in
                paths.append(path)
                throw FileBrowserError.message("Image unavailable: \(path)")
            }
            let answer = #"![escaped](a\(draft\).png) ![unicode](images/图%20片.png) ![relative](./images/plot.png)"#
            renderer.update(messages: [.init(id: UUID(), text: "Images", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('small.issue').length===3")
            #expect(Set(paths) == ["a(draft).png", "images/图 片.png", "images/plot.png"])
            #expect(try await bool(web, "document.querySelectorAll('.image-placeholder').length===0 && document.body.textContent.includes('Image unavailable: a(draft).png')"))
        }

        @Test
        func manualPauseSurvivesVisibilityAndActivityUpdatesUntilExplicitRun() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "!!window.orbieChat")
            _ = try await web.evaluateJavaScript("""
            window.cardObservers=[];
            const NativeObserver=IntersectionObserver;
            window.IntersectionObserver=class extends NativeObserver {
                constructor(callback, options){super(callback,options);this.callback=callback;cardObservers.push(this);}
                observe(target){this.target=target;super.observe(target);}
            };
            void 0;
            """)
            let id = UUID(), answer = "```html\n<button>Interactive</button>\n```"
            renderer.update(messages: [.init(id: id, text: "Pause", answer: answer)], title: "Orbie", dark: false)
            try await wait(web, "orbieChat.activeWidgets()===1")
            _ = try await web.evaluateJavaScript("[...document.querySelectorAll('button')].find(b=>b.textContent==='Pause').click()")
            #expect(try await bool(web, "orbieChat.activeWidgets()===0"))
            renderer.update(messages: [.init(id: id, text: "Pause", answer: answer, activity: ["Updated"])], title: "Orbie", dark: true)
            try await wait(web, "document.documentElement.classList.contains('dark')")
            let cycle = "const observer=cardObservers.find(o=>o.target?.classList.contains('card'));observer.callback([{isIntersecting:false,target:observer.target}]);observer.callback([{isIntersecting:true,target:observer.target}]);"
            _ = try await web.evaluateJavaScript("{\(cycle)}")
            #expect(try await bool(web, "orbieChat.activeWidgets()===0 && document.body.textContent.includes('Preview paused. Choose Run again')"))
            _ = try await web.evaluateJavaScript("[...document.querySelectorAll('button')].find(b=>b.textContent==='Run again').click()")
            try await wait(web, "orbieChat.activeWidgets()===1")
            _ = try await web.evaluateJavaScript("{\(cycle)}")
            try await wait(web, "orbieChat.activeWidgets()===1")
        }

        @Test(arguments: [390.0, 680.0, 1_000.0], [false, true])
        func pendingStatusUsesOneLineAndShowsStopWithoutAnEmptyReply(width: Double, dark: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            var actions: [String] = []
            renderer.onAction = { _, action in actions.append(action) }
            renderer.update(messages: [.init(id: id, text: "调研这三个项目，制作一个对比网页给我看", answer: nil, pending: true, actions: [.init(id: "stop", title: "Stop Waiting")])], title: "Orbie", dark: dark)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: width, height: 400))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.pending-status .activity-label')?.textContent==='Working…'")
            #expect(try await bool(web, "document.querySelector('.reply').hidden && document.querySelector('.actions').hidden && !document.querySelector('.pending-status').hidden && document.querySelectorAll('.status-dots span').length===3 && document.querySelectorAll('.pending-status details,.pending-status .chat-menu').length===0"))
            #expect(try await bool(web, "!document.body.textContent.includes('Waiting for a verified reply') && document.documentElement.scrollWidth<=innerWidth && (()=>{const r=document.querySelector('.pending-actions button').getBoundingClientRect();return r.width>=44 && r.height>=44 && r.right<=innerWidth})()"))
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.status-dots span')).animationName===(matchMedia('(prefers-reduced-motion:reduce)').matches?'none':'status-pulse')"))
            if width == 390 {
                try await saveEvidence(web, name: dark ? "pending-status-narrow-dark.png" : "pending-status-narrow-light.png")
            }
            renderer.update(messages: [.init(id: id, text: "调研这三个项目，制作一个对比网页给我看", answer: nil, activity: [String(repeating: "正在核对项目文档与功能差异，", count: 10)], pending: true, actions: [.init(id: "stop", title: "Stop Waiting")])], title: "Orbie", dark: dark)
            try await wait(web, "document.querySelector('.pending-status summary')?.textContent.includes('正在核对项目文档')")
            #expect(try await bool(web, "document.documentElement.scrollWidth<=innerWidth && (()=>{const label=document.querySelector('.activity-label').getBoundingClientRect(),stop=document.querySelector('.pending-actions button').getBoundingClientRect();return label.right<stop.left && label.height<30 && stop.width>=44})()"))
            if width == 390 {
                try await saveEvidence(web, name: dark ? "pending-progress-narrow-dark.png" : "pending-progress-narrow-light.png")
            }
            _ = try await web.evaluateJavaScript("document.querySelector('.pending-actions button').click()")
            for _ in 0..<50 where actions.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(actions == ["stop"])
        }

        @Test
        func pendingIssuesStopAnimatingAndCompletionRestoresReplyActions() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            var actions: [String] = []
            renderer.onAction = { _, action in actions.append(action) }
            renderer.update(messages: [.init(id: id, text: "Check this task", answer: nil, activity: ["Searching documentation"], pending: true, actions: [.init(id: "stop", title: "Stop Waiting"), .init(id: "attachments", title: "Saved Attachments…")])], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.pending-status summary')?.textContent==='Searching documentation'")
            _ = try await web.evaluateJavaScript("document.querySelector('.pending-actions summary').click();[...document.querySelectorAll('.pending-actions button')].find(b=>b.textContent==='Saved Attachments…').click()")
            for _ in 0..<50 where actions.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(actions == ["attachments"])
            renderer.update(messages: [.init(id: id, text: "Check this task", answer: nil, activity: ["Searching documentation"], pending: true, issue: "This message’s result is not confirmed.", actions: [.init(id: "stop", title: "Stop Waiting")])], title: "Orbie", dark: true)
            try await wait(web, "document.querySelector('.pending-status.has-issue .activity-label')?.textContent==='This message’s result is not confirmed.'")
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.status-dots')).display==='none' && getComputedStyle(document.querySelector('.status-dots span')).animationName==='none' && document.querySelector('.reply').hidden"))
            renderer.update(messages: [.init(id: id, text: "Check this task", answer: "Verified reply", activity: ["Searching documentation"], actions: [.init(id: "copy", title: "Copy Reply")])], title: "Orbie", dark: true)
            try await wait(web, "document.querySelector('.markdown-body').textContent.trim()==='Verified reply'")
            #expect(try await bool(web, "document.querySelector('.pending-status').hidden && !document.querySelector('.reply').hidden && !document.querySelector('.actions').hidden && !document.querySelector('.activity details').open && document.querySelector('.activity summary').textContent==='Agent activity' && !document.querySelector('.pending-actions button')"))
            _ = try await web.evaluateJavaScript("document.querySelector('.actions button').click()")
            for _ in 0..<50 where actions.count < 2 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(actions == ["attachments", "copy"])
            renderer.update(messages: [.init(id: id, text: "Check this task", answer: nil, issue: "The request failed.")], title: "Orbie", dark: false)
            try await wait(web, "document.querySelector('.reply .issue')?.textContent==='The request failed.'")
            #expect(try await bool(web, "document.querySelector('.pending-status').hidden && !document.querySelector('.reply').hidden"))
        }

        @MainActor @Observable
        final fileprivate class PendingContext {
            var connected = true
            var instance = AgentWorkflowInstance(hostID: UUID(), pluginID: "codex", processID: 42, processRuntimeID: "42:start", workspacePane: .init(serverID: "test", sessionID: UUID(), windowID: UUID(), paneID: UUID()), paneID: "%1", conversationID: "current", displayName: "Orbie", workingDirectory: "/repo", capabilities: .init(maximumInputBytes: 32_000), readiness: .busy)
        }

        private struct PendingContextView: View {
            let context: PendingContext
            let messages: [RichChatMessage]
            var body: some View {
                RichChatConversation(messages: messages, title: "Orbie", onAction: { _, _ in }, onReference: { _, _ in }, imageLoader: { _, _ in Data() }, htmlLoader: { _, _ in Data() }, pendingStatus: .init(isConnected: context.connected, instance: context.instance))
            }
        }

        @Test
        func nativeConnectionAndApprovalChangesRefreshUnchangedMessages() async throws {
            _ = NSApplication.shared
            let context = PendingContext()
            var earlier = context.instance
            earlier.workspacePane.paneID = UUID()
            earlier.conversationID = "previous"
            let messages: [RichChatMessage] = [.init(id: UUID(), text: "Work", answer: nil, pending: true, source: .init(context.instance)), .init(id: UUID(), text: "Other Agent", answer: nil, activity: ["Earlier Agent is working"], pending: true, source: .init(earlier)), .init(id: UUID(), text: "Legacy unknown source", answer: nil, pending: true), .init(id: UUID(), text: "Earlier", answer: "Completed reply")]
            let hosting = NSHostingView(rootView: PendingContextView(context: context, messages: messages))
            let window = mount(hosting)
            defer { window.contentView = nil
                window.close()
            }
            func renderer(in view: NSView) -> WKWebView? {
                if let web = view as? WKWebView {
                    return web
                }
                return view.subviews.compactMap { renderer(in: $0) }.first
            }
            for _ in 0..<250 where renderer(in: hosting) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let web = try #require(renderer(in: hosting))
            try await wait(web, "document.querySelector('.pending-status .activity-label')?.textContent==='Working…'")
            context.connected = false
            try await wait(web, "document.querySelector('.pending-status .activity-label')?.textContent==='Host is offline. Waiting to reconnect.'")
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.status-dots span')).animationName==='none'"))
            context.instance.readiness = .awaitingHuman
            context.connected = true
            try await wait(web, "document.querySelector('.pending-status .activity-label')?.textContent==='Your input is needed in the Agent tab.'")
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.status-dots span')).animationName==='none'"))
            #expect(try await bool(web, "document.querySelector('article:nth-child(2) .activity-label').textContent==='Earlier Agent is working' && document.querySelector('article:nth-child(3) .activity-label').textContent==='Waiting for an Agent update.'"))
            context.instance.readiness = .busy
            try await wait(web, "document.querySelector('.pending-status .activity-label')?.textContent==='Working…'")
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.status-dots span')).animationName===(matchMedia('(prefers-reduced-motion:reduce)').matches?'none':'status-pulse') && document.querySelector('article:last-child .markdown-body').textContent.includes('Completed reply') && document.querySelector('article:last-child .pending-status').hidden"))
        }

        @Test
        func connectionStateTakesPriorityOverApprovalUntilReconnected() {
            var instance = PendingContext().instance
            instance.readiness = .awaitingHuman
            #expect(RichChatPendingStatus(isConnected: false, instance: instance) == .offline)
            #expect(RichChatPendingStatus(instance: instance) == .awaitingHuman(.init(instance)))
            instance.readiness = .ready
            #expect(RichChatPendingStatus(instance: instance) == .working)
        }

        @Test(arguments: [false, true], [
            (pattern: "unique", updates: [19, 22, 24, 25]),
            (pattern: "sparse", updates: [19, 22, 24, 25]),
            (pattern: "sparse", updates: [25]),
            (pattern: "dense", updates: [22, 24, 25]),
        ])
        func cappedActivityAnchorsTheVisibleEntryRatherThanItsArrayIndex(withIDs: Bool, scenario: (pattern: String, updates: [Int])) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            func label(_ entry: Int) -> String {
                if scenario.pattern == "dense" {
                    return switch entry {
                    case 8: "Read settings.swift"
                    case 13,
                         18: "Listed files"
                    default: "Searched files"
                    }
                }
                return scenario.pattern == "sparse" && [1, 8, 12].contains(entry) ? "Searched files" : "Progress \(entry)"
            }
            func model(_ last: Int) -> RichChatMessage {
                let entries = Array(max(1, last - 17)...last)
                return .init(id: id, text: "Read activity", answer: nil, activity: entries.map(label), pending: true, activityIDs: withIDs ? entries.map(String.init) : nil)
            }
            renderer.update(messages: [model(18)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 390, height: 500))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.activity-log p').length===18")
            _ = try await web.evaluateJavaScript("document.querySelector('.activity details').open=true")
            try await wait(web, "document.querySelector('.activity-log').clientHeight===180")
            _ = try await web.evaluateJavaScript("window.log=document.querySelector('.activity-log');window.readingEntry=log.children[7];log.scrollTop+=readingEntry.getBoundingClientRect().top-log.getBoundingClientRect().top+7;window.readingOffset=readingEntry.getBoundingClientRect().top-log.getBoundingClientRect().top;void 0;")
            #expect(try await bool(web, "Math.abs(readingOffset+7)<=1"))
            for last in scenario.updates {
                _ = try await web.evaluateJavaScript("window.previousTail=log.lastElementChild;void 0;")
                renderer.update(messages: [model(last)], title: "Orbie", dark: false)
                try await wait(web, "log.lastElementChild!==previousTail && document.querySelector('.activity-summary').textContent==='\(label(last))'")
                let expectedIndex = 8 - max(1, last - 17)
                let state = try await web.evaluateJavaScript("JSON.stringify({key:readingEntry.dataset.activityKey,connected:readingEntry.isConnected,children:log.children.length,open:log.closest('details').open,top:readingEntry.getBoundingClientRect().top-log.getBoundingClientRect().top,saved:readingOffset,scroll:log.scrollTop,keys:[...log.children].map(p=>p.dataset.activityKey)})") as? String ?? "No reading state"
                #expect(try await bool(web, "log.children[\(expectedIndex)]===readingEntry && log.children.length===18 && log.closest('details').open && Math.abs(readingEntry.getBoundingClientRect().top-log.getBoundingClientRect().top-readingOffset)<=1"), Comment(rawValue: "last=\(last), \(state)"))
            }
            renderer.update(messages: [model(26)], title: "Orbie", dark: false)
            try await wait(web, "!readingEntry.isConnected")
            #expect(try await bool(web, "log.closest('details').open && log.scrollTop>=0 && log.scrollTop<=log.scrollHeight-log.clientHeight"))
        }

        @Test(arguments: [false, true], [15, 18])
        func backfilledActivityKeepsEveryOldEntryAndItsReadingPosition(withIDs: Bool, count: Int) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            func model(backfilled: Bool) -> RichChatMessage {
                var entries = Array(1...count)
                if backfilled {
                    entries.insert(0, at: 3)
                    entries = Array(entries.suffix(18))
                }
                let activity = entries.map { entry -> String in
                    if entry == 0 {
                        return "Recovered earlier activity"
                    }
                    if entry == 8 {
                        return "Read settings.swift"
                    }
                    if count == 18 {
                        return [13, 16].contains(entry) ? "Listed files" : "Searched files"
                    }
                    return [1, 15].contains(entry) ? "Searched files" : "Activity \(entry)"
                }
                return .init(id: id, text: "Read activity", answer: nil, activity: activity, pending: true, activityIDs: withIDs ? entries.map(String.init) : nil)
            }
            renderer.update(messages: [model(backfilled: false)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 390, height: 500))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.activity-log p').length===\(count)")
            _ = try await web.evaluateJavaScript("document.querySelector('.activity details').open=true")
            try await wait(web, "document.querySelector('.activity-log').clientHeight===180")
            _ = try await web.evaluateJavaScript("window.log=document.querySelector('.activity-log');window.previousRows=[...log.children];window.readingEntry=previousRows[7];log.scrollTop+=readingEntry.getBoundingClientRect().top-log.getBoundingClientRect().top+7;window.readingOffset=readingEntry.getBoundingClientRect().top-log.getBoundingClientRect().top;void 0;")
            #expect(try await bool(web, "Math.abs(readingOffset+7)<=1"))
            renderer.update(messages: [model(backfilled: true)], title: "Orbie", dark: false)
            try await wait(web, "log.children.length===\(min(18, count + 1)) && [...log.children].some(entry=>entry.textContent==='Recovered earlier activity')")
            let evicted = max(0, count + 1 - 18)
            #expect(try await bool(web, "previousRows.slice(\(evicted)).every((entry,index)=>log.children[index+(index+\(evicted)>=3?1:0)]===entry) && log.children[\(8 - evicted)]===readingEntry"))
            #expect(try await bool(web, "log.closest('details').open && Math.abs(readingEntry.getBoundingClientRect().top-log.getBoundingClientRect().top-readingOffset)<=1"))
        }

        @Test
        func expandedActivityKeepsItsScrollingElementAndReadingPosition() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID(), earlierID = UUID()
            func messages(_ count: Int, pending: Bool = true) -> [RichChatMessage] {
                [.init(id: earlierID, text: "Earlier", answer: String(repeating: "Earlier paragraph.\n\n", count: 25)), .init(id: id, text: "Activity", answer: pending ? nil : "Completed", activity: (1...count).map { "Progress \($0): inspect project files" }, pending: pending)]
            }
            renderer.update(messages: messages(15), title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 390, height: 500))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('article:last-child .activity-log p').length===15")
            _ = try await web.evaluateJavaScript("document.querySelector('article:last-child .activity details').open=true")
            try await wait(web, "document.querySelector('article:last-child .activity-log').clientHeight===180")
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-1}));window.scrollBy(0,-20);window.savedY=scrollY;window.savedLog=document.querySelector('article:last-child .activity-log');savedLog.scrollTop=165;void 0;")
            try #require(try await bool(web, "savedLog.scrollTop===165"))
            renderer.update(messages: messages(16), title: "Orbie", dark: false)
            try await wait(web, "document.querySelectorAll('article:last-child .activity-log p').length===16")
            #expect(try await bool(web, "document.querySelector('article:last-child .activity-log')===savedLog && savedLog.closest('details').open && Math.abs(savedLog.scrollTop-165)<=1 && Math.abs(scrollY-savedY)<=1"))
            renderer.update(messages: messages(16), title: "Orbie", dark: false, pendingStatus: .offline)
            try await wait(web, "document.querySelector('article:last-child .activity-label')?.textContent==='Host is offline. Waiting to reconnect.'")
            #expect(try await bool(web, "document.querySelector('article:last-child .activity-log')===savedLog && Math.abs(savedLog.scrollTop-165)<=1"))
            renderer.update(messages: messages(16, pending: false), title: "Orbie", dark: false)
            try await wait(web, "document.querySelector('article:last-child .activity summary')?.textContent==='Agent activity'")
            #expect(try await bool(web, "!document.querySelector('article:last-child .activity details').open"))
        }

        @Test
        func activityUsesOneLineAndKeepsTheUsersDisclosureChoice() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            func model(_ count: Int, pending: Bool) -> RichChatMessage {
                .init(id: id, text: "Activity", answer: pending ? nil : "Done", activity: (1...count).map { "Progress \($0)" }, pending: pending)
            }
            renderer.update(messages: [model(4, pending: true)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.activity details p').length===4")
            #expect(try await bool(web, "!document.querySelector('.activity details').open && document.querySelector('.activity summary').textContent==='Progress 4'"))
            _ = try await web.evaluateJavaScript("document.querySelector('.activity details').open=true")
            renderer.update(messages: [model(5, pending: true)], title: "Orbie", dark: false)
            try await wait(web, "document.querySelector('.activity summary').textContent==='Progress 5'")
            #expect(try await bool(web, "document.querySelector('.activity details').open"))
            _ = try await web.evaluateJavaScript("document.querySelector('.activity details').open=false")
            renderer.update(messages: [model(6, pending: true)], title: "Orbie", dark: false)
            try await wait(web, "document.querySelector('.activity summary').textContent==='Progress 6'")
            #expect(try await bool(web, "!document.querySelector('.activity details').open"))
            renderer.update(messages: [model(6, pending: false)], title: "Orbie", dark: false)
            try await wait(web, "document.querySelector('.activity summary').textContent==='Agent activity' && document.querySelectorAll('.activity details p').length===6")
            #expect(try await bool(web, "!document.querySelector('.activity details').open"))
        }

        @Test
        func largeHistoryPublishesLatestUpdateAndKeepsUnchangedFrame() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            let answer = String(repeating: "Paragraph ", count: 6_554)
            var history = (0..<99).map { RichChatMessage(id: UUID(), text: "History \($0)", answer: answer) }
            let id = UUID(), interactive = "```html\n<button>Keep this frame</button>\n```"
            history.append(.init(id: id, text: "Current", answer: interactive))
            renderer.update(messages: history, title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('article').length===100 && !!document.querySelector('iframe')")
            _ = try await web.evaluateJavaScript("window.savedFrame=document.querySelector('iframe');void 0;")
            for count in 1...12 {
                history[99] = .init(id: id, text: "Current", answer: interactive, activity: ["Update \(count)"])
                renderer.update(messages: history, title: "Orbie", dark: false)
                await Task.yield()
            }
            try await wait(web, "document.querySelector('article:last-child .activity').textContent.includes('Update 12')")
            #expect(try await bool(web, "savedFrame===document.querySelector('iframe')"))
            renderer.stop()
            renderer.update(messages: [.init(id: UUID(), text: "New conversation", answer: "Recovered")], title: "Orbie", dark: true)
            renderer.start()
            let replacement = try #require(renderer.webView)
            window.contentView = replacement
            try await wait(replacement, "document.querySelectorAll('article').length===1 && document.body.textContent.includes('Recovered')")
        }

        @Test
        func rendersDiagramAndWorkspaceImageInBothThemes() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            var imageRequests: [String] = []
            renderer.imageLoader = { _, path in
                imageRequests.append(path)
                let image = NSImage(size: .init(width: 120, height: 40))
                image.lockFocus()
                NSColor.systemBlue.setFill()
                NSBezierPath(roundedRect: .init(x: 0, y: 0, width: 120, height: 40), xRadius: 8, yRadius: 8).fill()
                image.unlockFocus()
                let tiff = try #require(image.tiffRepresentation)
                return try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            }
            let message = RichChatMessage(id: UUID(), text: "展示方案和可交互示例", answer: """
            ## 阅读与操作放在一起

            打开方案 `<repo:docs/rendering-plan.md>`，也可以直接调整下面的预算。

            | 内容 | 呈现方式 |
            | --- | --- |
            | Markdown / 代码 | 正文与代码卡片 |
            | HTML / JavaScript | 内联交互预览 |

            ```html
            <section style="padding:16px;font:14px -apple-system">
              <h3 style="margin:0 0 12px">调整预算，立即查看结果</h3>
              <div style="display:flex;justify-content:space-between"><span>月度预算</span><strong id="amount">¥ 2,400</strong></div>
              <input aria-label="月度预算" type="range" min="0" max="4000" value="2400" style="width:100%;margin:16px 0" oninput="document.getElementById('amount').textContent='¥ '+Number(this.value).toLocaleString()">
              <small>调整滑杆查看变化</small>
            </section>
            ```

            ```mermaid
            flowchart LR
              Input[请求] --> Render[混合渲染] --> Reply[继续对话]
            ```

            ![工作区图片](images/figure.png)
            """, actions: [.init(id: "copy", title: "Copy Reply")])
            renderer.update(messages: [message], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            window.setContentSize(.init(width: 680, height: 900))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "[...document.querySelectorAll('img')].filter(image=>image.complete && image.naturalWidth>0).length===2")
            try await wait(web, "document.querySelector('.widget iframe').getBoundingClientRect().height>120")
            #expect(imageRequests == ["images/figure.png"])
            _ = try await web.evaluateJavaScript("window.scrollTo(0,0)")
            try await saveEvidence(web, name: "rich-content-light.png")
            renderer.update(messages: [message], title: "Orbie", dark: true)
            try await Task.sleep(for: .milliseconds(250))
            try await saveEvidence(web, name: "rich-content-dark.png")
        }

        @Test
        func longRepliesRemainWholeAndCodeExamplesAreNotFileActions() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            let answer = "    <div>Indented HTML stays code</div>\n\n" + String(repeating: "这是完整段落。\n\n", count: 800) + """
            ```text
            <repo:example.swift>
            ```

            ```html
            <button>unfinished
            """
            renderer.update(messages: [.init(id: UUID(), text: "Long reply", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView)
            let window = mount(web)
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('pre').length===3")
            #expect(try await bool(web, "document.body.textContent.includes('unfinished') && document.querySelectorAll('a.repo').length===0 && document.querySelectorAll('iframe').length===0"))
        }

        @Test
        func pngFixtureContainsOpaqueDeviceBlue() throws {
            let image = try #require(NSBitmapImageRep(data: smallPNG()))
            #expect(image.pixelsWide == 16 && image.pixelsHigh == 16)
            var pixel = [Int](repeating: 0, count: image.samplesPerPixel)
            image.getPixel(&pixel, atX: 0, y: 0)
            #expect(pixel == [0, 0, 255, 255])
        }

        @Test(arguments: [320.0, 390.0, 900.0], [false, true])
        func mobileTablesKeepAllFieldsAndRestoreOriginal(width: Double, dark: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            renderer.mobileResources = true
            renderer.update(messages: [.init(id: UUID(), text: "Compare", answer: """
            Keep this explanation.

            | Train | Departs | Arrives | Fare | Notes |
            | --- | --- | --- | --- | --- |
            | Coastal | 16:10 | 17:05 | ¥58 | [Details](https://example.com/train) |
            | Evening | 17:10 | 18:02 | ¥50 | Transfer required |

            | Name | Value |
            | --- | --- |
            | Long value | a-long-value-that-must-wrap-on-small-screens-without-horizontal-scrolling |
            """)], title: "Agent", dark: dark)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: width, height: 650))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('.mobile-table').length===2")
            #expect(try await bool(web, "[...document.querySelectorAll('.bubble-prose')].every(element=>element.textContent.trim().length>0)"))
            #expect(try await bool(web, "document.documentElement.scrollWidth<=innerWidth+1"))
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.table-records')).display==='block'") == (width <= 600))
            if width > 600 {
                #expect(try await bool(web, "getComputedStyle(document.querySelector('.wide-table .table-original')).overflowX==='hidden' && getComputedStyle(document.querySelector('.wide-table .table-open')).display==='flex'"))
                _ = try await web.evaluateJavaScript("window.savedTable=document.querySelector('table');document.querySelector('.table-open').click();true")
                #expect(try await bool(web, "document.querySelector('.resource-modal table')===savedTable && getComputedStyle(document.querySelector('.resource-modal .table-original')).overflowX==='auto'"))
                _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click()")
                #expect(try await bool(web, "!document.querySelector('.resource-modal') && document.querySelector('table')===savedTable"))
                return
            }
            try await saveEvidence(web, name: "mobile-inline-\(Int(width))-\(dark ? "dark" : "light").png")
            #expect(try await bool(web, "document.querySelectorAll('.table-records details').length===2 && getComputedStyle(document.querySelector('.wide-table>.resource-shell')).display==='none'"))
            _ = try await web.evaluateJavaScript("document.querySelector('.table-records summary').click()")
            #expect(try await bool(web, "document.querySelector('.table-records details').open && document.querySelector('.table-fields').innerText.includes('¥58') && document.querySelector('.table-fields').innerText.includes('Details')"))
            _ = try await web.evaluateJavaScript("window.savedTable=document.querySelector('table');document.querySelector('.table-open').click();true")
            #expect(try await bool(web, "document.querySelector('.resource-modal table')===savedTable && savedTable.rows[1].cells.length===5 && document.querySelector('.resource-modal a').getAttribute('href')==='https://example.com/train'"))
            try await saveEvidence(web, name: "mobile-table-\(Int(width))-\(dark ? "dark" : "light").png")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click()")
            #expect(try await bool(web, "!document.querySelector('.resource-modal') && !document.querySelector('.resource-placeholder') && document.querySelector('table')===savedTable && document.querySelector('.table-records details').open"))
        }

        @Test(arguments: [false, true])
        func mobileWebpageExpansionKeepsItsRuntimeAndScroll(dark: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            renderer.plainReplies = true
            renderer.mobileResources = true
            renderer.htmlLoader = { _, _ in
                Data("<!doctype html><style>body{margin:0;width:850px;height:1100px}</style><button id='counter' onclick='this.textContent=++window.count'>0</button><script>window.count=0;window.identity=Math.random()</script>".utf8)
            }
            let message = RichChatMessage(id: id, text: "Webpage", answer: String(repeating: "Reading text.\n\n", count: 20) + "<repo:page.html>\n\nAfter the preview.")
            renderer.update(messages: [message], title: "Agent", dark: dark)
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            window.setContentSize(.init(width: 390, height: 650))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('iframe')?.title==='Interactive HTML preview'")
            let frame = try #require(observer.frame)
            _ = try await web.callAsyncJavaScript("document.getElementById('counter').click();window.savedIdentity=window.identity;", arguments: [:], in: frame, contentWorld: .page)
            #expect(try await bool(web, "document.querySelector('.widget').inert && document.querySelector('.widget').getBoundingClientRect().height<=240 && document.documentElement.scrollWidth<=innerWidth+1"))
            try await saveEvidence(web, name: "mobile-webpage-inline-\(dark ? "dark" : "light").png")
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-80}));window.scrollBy(0,-25);window.savedY=scrollY;window.savedFrame=document.querySelector('iframe');document.querySelector('.open-webpage').click();true")
            #expect(try await bool(web, "!!document.querySelector('dialog:modal') && !document.querySelector('.widget').inert && document.querySelector('iframe')===savedFrame"))
            let preserved = try await web.callAsyncJavaScript("return window.count===1 && window.identity===window.savedIdentity;", arguments: [:], in: frame, contentWorld: .page) as? Bool
            #expect(preserved == true)
            try await Task.sleep(for: .milliseconds(50))
            #expect(renderer.isResourceExpanded)
            try await saveEvidence(web, name: "mobile-webpage-\(dark ? "dark" : "light").png")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click()")
            try await Task.sleep(for: .milliseconds(150))
            #expect(try await bool(web, "document.querySelector('.widget').inert && Math.abs(scrollY-savedY)<2 && !document.querySelector('.resource-placeholder')"))
            #expect(!renderer.isResourceExpanded)
            window.setContentSize(.init(width: 900, height: 650))
            try await wait(web, "document.querySelector('.widget').getBoundingClientRect().height>240")
            #expect(try await bool(web, "document.querySelector('.widget').inert && document.querySelector('.widget').getBoundingClientRect().height<=480 && !document.querySelector('.open-webpage').hidden && getComputedStyle(document.querySelector('.open-webpage')).display==='flex'"))
            renderer.update(messages: [.init(id: id, text: "Webpage", answer: "Replaced")], title: "Agent", dark: dark)
            try await wait(web, "document.querySelector('.answer-bubble')?.innerText.trim()==='Replaced'")
            #expect(try await bool(web, "!document.querySelector('dialog:modal') && !document.documentElement.classList.contains('resource-open')"))
        }

        @Test(arguments: [false, true])
        func mobileLongCodeModalShowsOriginalAndRestoresInlineState(initiallyOpen: Bool) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            let source = (1...20).map { "code_line_\($0) = \($0)" }.joined(separator: "\n")
            renderer.plainReplies = true
            renderer.mobileResources = true
            renderer.update(messages: [.init(id: id, text: "Long code", answer: String(repeating: "Reading text.\n\n", count: 20) + "```text\n\(source)\n```")], title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 390, height: 650))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.long-code') != null")
            _ = try await web.evaluateJavaScript("window.codeDetails=document.querySelector('.long-code');true")
            #expect(try await bool(web, "!codeDetails.open && !codeDetails.querySelector('pre').checkVisibility()"))
            if initiallyOpen {
                _ = try await web.evaluateJavaScript("codeDetails.querySelector('summary').click()")
                #expect(try await bool(web, "codeDetails.open && codeDetails.querySelector('pre').checkVisibility()"))
            }
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-80}));window.scrollBy(0,-25);window.savedCodeY=scrollY;document.querySelector('.code-resource [data-expand]').click();true")
            try await wait(web, "document.querySelector('dialog:modal') != null")
            #expect(try await bool(web, "codeDetails.open && codeDetails.querySelector('pre').checkVisibility() && getComputedStyle(codeDetails.querySelector('pre')).whiteSpace==='pre'"))
            let original = try await web.evaluateJavaScript("document.querySelector('.resource-modal pre').textContent") as? String
            let copied = try await web.evaluateJavaScript("window.orbieChat.code('\(id.uuidString)',1)") as? String
            #expect(original == source && copied == source)
            #expect(try await bool(web, "document.querySelector('.resource-modal .card-header button[aria-label=\"Copy\"]').checkVisibility()"))
            try await saveEvidence(web, name: "long-code-modal-\(initiallyOpen ? "open" : "closed").png")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click()")
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await bool(web, "codeDetails.open===\(initiallyOpen) && codeDetails.querySelector('pre').checkVisibility()===\(initiallyOpen) && Math.abs(scrollY-savedCodeY)<2 && !document.querySelector('.resource-placeholder')"))
            window.setContentSize(.init(width: 900, height: 650))
            try await wait(web, "innerWidth>600")
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.code-resource [data-expand]')).display!=='none' && codeDetails.open===\(initiallyOpen)"))
        }

        @Test
        func mobileCodeAndImageResourcesKeepOriginalDataOnUpdate() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer(), id = UUID()
            let source = String(repeating: "very_long_original_identifier_", count: 12)
            let answer = "Explanation.\n\n```text\n\(source)\n```\n\n![Figure](figure.png)\n\n```mermaid\nflowchart LR\n  A-->B\n```\n\nTrailing explanation."
            renderer.plainReplies = true
            renderer.mobileResources = true
            renderer.imageLoader = { _, _ in try smallPNG() }
            renderer.update(messages: [.init(id: id, text: "Resources", answer: answer)], title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 390, height: 650))
            defer { renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('img')?.naturalWidth===16")
            #expect(try await bool(web, "document.querySelector('.code-resource pre').textContent===window.orbieChat.code('\(id.uuidString)',1) && getComputedStyle(document.querySelector('pre')).whiteSpace==='pre-wrap' && document.documentElement.scrollWidth<=innerWidth+1"))
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.answer-bubble')).paddingLeft==='0px' && document.querySelectorAll('.bubble-prose').length===2"))
            _ = try await web.evaluateJavaScript("document.querySelector('.code-resource [data-expand]').click()")
            #expect(try await bool(web, "getComputedStyle(document.querySelector('.resource-modal pre')).whiteSpace==='pre'"))
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-header button').click();document.querySelector('img').click();true")
            try await wait(web, "document.querySelector('.resource-modal img')?.naturalWidth===16")
            #expect(try await bool(web, "document.querySelector('.resource-modal img').naturalWidth===16"))
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click()")
            try await wait(web, "document.querySelector('.diagram img')?.naturalWidth>0")
            _ = try await web.evaluateJavaScript("document.querySelector('.diagram img').click()")
            try await wait(web, "document.querySelector('.resource-modal img')?.naturalWidth>0")
            renderer.update(messages: [.init(id: id, text: "Resources", answer: "Updated reply")], title: "Agent", dark: false)
            try await wait(web, "document.querySelector('.answer-bubble')?.innerText.trim()==='Updated reply'")
            #expect(try await bool(web, "!document.querySelector('dialog:modal') && !document.querySelector('.resource-placeholder') && !document.documentElement.classList.contains('resource-open')"))
        }

        @Test
        func reloadingWebViewRestoresSavedScrollAnchorAcrossDelayedMediaAndDoesNotFlipFollowOnShrink() async throws {
            _ = NSApplication.shared
            let preferences = PreferencesService.inMemory()
            let scrollKey = "remote:host:pane:agent-chat-draft:native:latest"
            let firstID = UUID(), secondID = UUID(), thirdID = UUID()
            let shortAnswer = "Short 4 KiB preview"
            let fullAnswer = String(repeating: "Detailed verified paragraph.\n\n", count: 3) + "<repo:hero.svg>\n\n" + String(repeating: "Tail section paragraph.\n\n", count: 45)
            let messages = [
                RichChatMessage(id: firstID, text: "First", answer: String(repeating: "First message paragraph.\n\n", count: 20)),
                RichChatMessage(id: secondID, text: "Second", answer: fullAnswer),
                RichChatMessage(id: thirdID, text: "Third", answer: String(repeating: "Latest reply paragraph.\n\n", count: 20)),
            ]
            let svgBytes = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="320" height="420"><rect width="320" height="420" fill="teal"/></svg>"#.utf8)

            let store1 = ChatScrollStateStore(preferences: preferences)
            let renderer1 = RichChatRenderer()
            renderer1.plainReplies = true
            renderer1.imageLoader = { _, _ in svgBytes }
            renderer1.onScrollPositionChanged = { position in
                store1.save(
                    ChatScrollPosition(
                        follow: position.follow,
                        anchorMessageID: position.anchorMessageID,
                        anchorOffsetTop: position.anchorOffsetTop,
                        scrollY: position.scrollY,
                        conversationID: "conv-1"
                    ),
                    for: scrollKey
                )
            }
            renderer1.update(messages: messages, title: "Agent", dark: false, scrollKey: scrollKey, initialScrollPosition: nil)
            renderer1.start()
            let web1 = try #require(renderer1.webView), window1 = mount(web1)
            defer {
                renderer1.stop()
                window1.close()
            }
            try await wait(web1, "document.querySelectorAll('article').length===3 && scrollY+innerHeight>=document.documentElement.scrollHeight-2")
            _ = try await web1.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-120}));const target=document.querySelectorAll('article')[1];window.scrollTo(0,Math.max(0,window.scrollY+target.getBoundingClientRect().top+160));void 0;")
            try await wait(web1, "!document.getElementById('latest').hidden")
            for _ in 0..<60 {
                if store1.position(for: scrollKey, conversationID: "conv-1")?.follow == false {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let saved = try #require(store1.position(for: scrollKey, conversationID: "conv-1"))
            #expect(!saved.follow && saved.anchorMessageID == secondID)
            let savedTopBeforeShrink = try #require(try await web1.evaluateJavaScript("document.querySelectorAll('article')[1].getBoundingClientRect().top") as? Double)

            // Shrinking content while follow == false must not flip follow back to true.
            let shrunken = [
                RichChatMessage(id: firstID, text: "First", answer: shortAnswer),
                RichChatMessage(id: secondID, text: "Second", answer: shortAnswer),
                RichChatMessage(id: thirdID, text: "Third", answer: shortAnswer),
            ]
            renderer1.update(messages: shrunken, title: "Agent", dark: false, scrollKey: scrollKey)
            try await wait(web1, "document.querySelectorAll('article')[1].textContent.includes('Short 4 KiB preview')")
            #expect(try await bool(web1, "!document.getElementById('latest').hidden"))
            renderer1.update(messages: messages, title: "Agent", dark: false, scrollKey: scrollKey)
            try await wait(web1, "document.querySelectorAll('article')[1].textContent.includes('Tail section paragraph.')")
            #expect(try await bool(web1, "!document.getElementById('latest').hidden && scrollY+innerHeight<document.documentElement.scrollHeight-50"))

            // Simulate app cold relaunch: fresh store and fresh WKWebView with delayed text + media expansion.
            renderer1.stop()
            window1.close()

            let store2 = ChatScrollStateStore(preferences: preferences)
            let restored = try #require(store2.position(for: scrollKey, conversationID: "conv-1"))
            #expect(restored == saved)
            #expect(store2.position(for: scrollKey, conversationID: "conv-other") == nil)

            let renderer2 = RichChatRenderer()
            renderer2.plainReplies = true
            renderer2.imageLoader = { _, _ in
                try await Task.sleep(for: .milliseconds(250))
                return svgBytes
            }
            renderer2.onScrollPositionChanged = { position in
                store2.save(
                    ChatScrollPosition(
                        follow: position.follow,
                        anchorMessageID: position.anchorMessageID,
                        anchorOffsetTop: position.anchorOffsetTop,
                        scrollY: position.scrollY,
                        conversationID: "conv-1"
                    ),
                    for: scrollKey
                )
            }
            // Start with 4 KiB previews (too short for saved offset), then expand full text + delayed SVG.
            renderer2.update(messages: shrunken, title: "Agent", dark: false, scrollKey: scrollKey, initialScrollPosition: restored)
            renderer2.start()
            let web2 = try #require(renderer2.webView), window2 = mount(web2)
            defer {
                renderer2.stop()
                window2.close()
            }
            try await wait(web2, "document.querySelectorAll('article').length===3")
            renderer2.update(messages: messages, title: "Agent", dark: false, scrollKey: scrollKey, initialScrollPosition: restored)
            try await wait(web2, "document.querySelector('img')?.naturalHeight===420")
            try await Task.sleep(for: .milliseconds(150))
            let restoredTop = try #require(try await web2.evaluateJavaScript("document.querySelectorAll('article')[1].getBoundingClientRect().top") as? Double)
            #expect(abs(restoredTop - savedTopBeforeShrink) < 3)
            #expect(try await bool(web2, "!document.getElementById('latest').hidden"))

            // Tapping Back to latest explicitly returns to bottom and persists follow == true.
            _ = try await web2.evaluateJavaScript("document.getElementById('latest').click()")
            try await wait(web2, "document.getElementById('latest').hidden && scrollY+innerHeight>=document.documentElement.scrollHeight-2")
            for _ in 0..<40 {
                if store2.position(for: scrollKey, conversationID: "conv-1")?.follow == true {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(store2.position(for: scrollKey, conversationID: "conv-1")?.follow == true)
        }

        @Test
        func markdownAndMermaidFileLinksRenderInlineWithParityToHTMLAndMobileModal() async throws {
            _ = NSApplication.shared
            let png = try smallPNG()
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            renderer.mobileResources = true
            var markdownRequests: [String] = []
            var mermaidRequests: [String] = []
            var imageRequests: [String] = []
            var openedLinks: [String] = []
            renderer.onReference = { _, path in openedLinks.append(path) }
            renderer.imageLoader = { _, path in
                imageRequests.append(path)
                return png
            }
            renderer.markdownLoader = { _, path in
                markdownRequests.append(path)
                if path == "outputs/oversized.md" {
                    return Data(repeating: 0x41, count: 512 * 1_024 + 1)
                }
                return Data("""
                # Chat Spec

                | Stage | Result |
                | --- | --- |
                | Sync | Verified |

                <details>
                <summary>折叠详情</summary>
                <p>展开后的详细说明。</p>
                </details>

                ```mermaid
                sequenceDiagram
                    Client->>Host: Snapshot
                    Host-->>Client: Page
                ```

                ![Sequence chart](images/seq.png)

                ![Blocked escape](../../../etc/passwd)

                ![Blocked external](https://example.com/pixel.png)

                [Related notes](notes.md)
                """.utf8)
            }
            renderer.mermaidLoader = { _, path in
                mermaidRequests.append(path)
                return Data("flowchart LR\nA[Open]-->B[Render]".utf8)
            }
            let id = UUID()
            let answer = """
            3. Markdown + Mermaid

            `<repo:outputs/chat-248b/chat.md>`

            4. Standalone Mermaid

            `<repo:outputs/chat-248b/flow.mmd>`

            Directory should not inline preview: `<repo:outputs/dir.md/>`

            Oversized fallback: `<repo:outputs/oversized.md>`
            """
            renderer.update(messages: [.init(id: id, text: "Show artifacts", answer: answer)], title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 390, height: 700))
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.markdown-card .markdown-preview details summary')?.textContent==='折叠详情'")
            try await wait(web, "document.querySelector('.markdown-card .markdown-diagram img')?.naturalWidth>0")
            try await wait(web, "document.querySelector('.markdown-card .markdown-preview img[alt=\"Sequence chart\"]')?.naturalWidth===16")
            try await wait(web, "document.querySelector('.card .diagram img')?.naturalWidth>0")
            try await wait(web, "[...document.querySelectorAll('.markdown-body .issue')].some(e=>e.textContent.includes('512 KiB'))")

            #expect(markdownRequests == ["outputs/chat-248b/chat.md", "outputs/oversized.md"])
            #expect(mermaidRequests == ["outputs/chat-248b/flow.mmd"])
            #expect(imageRequests == ["outputs/chat-248b/images/seq.png"])
            #expect(try await bool(web, "document.querySelector('.markdown-card .card-title').textContent==='chat.md'"))
            #expect(try await bool(web, "document.querySelector('.markdown-card .markdown-preview table td')?.textContent==='Sync'"))
            #expect(try await bool(web, "document.querySelector('.markdown-card .markdown-preview').inert===true"))
            #expect(try await bool(web, "document.querySelector('.markdown-card .open-document')!==null"))
            #expect(try await bool(web, "document.querySelector('.card:not(.markdown-card) .card-title').textContent==='flow.mmd'"))

            // Opening the mobile document modal makes content interactive and sets isResourceExpanded.
            _ = try await web.evaluateJavaScript("document.querySelector('.markdown-card .open-document').click();true")
            try await wait(web, "document.querySelector('dialog.resource-modal .markdown-preview')?.inert===false")
            #expect(renderer.isResourceExpanded)

            // Clicking a workspace-relative link inside chat.md resolves relative to outputs/chat-248b/.
            _ = try await web.evaluateJavaScript("document.querySelector('.markdown-card .markdown-preview a').click();true")
            try await Task.sleep(for: .milliseconds(100))
            #expect(openedLinks == ["outputs/chat-248b/notes.md"])

            // Closing the modal restores collapsed state and clears isResourceExpanded.
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal') && document.querySelector('.markdown-card .markdown-preview')?.inert===true")
            #expect(!renderer.isResourceExpanded)
        }

        @Test
        func scrollKeyUpdatesOnShowLatestAndDropsStaleScrollCallbacks() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            let body = (1...20).map { "Line \($0): repeated scrollable content for transition tests." }.joined(separator: "\n\n")
            let earlierMessages = (1...4).map { RichChatMessage(id: UUID(), text: "Earlier \($0)", answer: body) }
            let latestMessages = (1...4).map { RichChatMessage(id: UUID(), text: "Latest \($0)", answer: body) }

            let keyEarlier = "route:native:conv-1:earlier"
            let keyLatest = "route:native:conv-1:latest"
            var reported: [(String, ChatScrollPosition)] = []
            var activeKey = keyEarlier
            renderer.onScrollPositionChanged = { position in
                reported.append((activeKey, position))
            }

            renderer.update(messages: earlierMessages, title: "Agent", dark: false, scrollKey: keyEarlier, defaultFollow: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "document.body.textContent.includes('Earlier 1') && window.scrollY === 0")

            _ = try await web.evaluateJavaScript("window.scrollTo(0, 360); window.dispatchEvent(new Event('scroll')); true")
            try await wait(web, "Math.abs(window.scrollY - 360) < 4")
            for _ in 0..<40 {
                if reported.last?.1.follow == false {
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            let savedEarlier = try #require(reported.last(where: { $0.0 == keyEarlier && !$0.1.follow })?.1)
            #expect(abs(savedEarlier.scrollY - 360) < 4)

            // Transition to latest with showLatest == true in the same update: must update currentScrollKey to keyLatest.
            activeKey = keyLatest
            renderer.update(messages: latestMessages, title: "Agent", dark: false, showLatest: true, scrollKey: keyLatest, defaultFollow: true)
            try await wait(web, "document.body.textContent.includes('Latest 1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")

            // A stale scroll message tagged with keyEarlier must be dropped while currentScrollKey is keyLatest.
            let countBeforeStale = reported.count
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new CustomEvent('orbie-native', { detail: JSON.stringify({ kind: 'scroll', scrollKey: '\(keyEarlier)', follow: false, scrollY: 123 }) })); true")
            try await Task.sleep(for: .milliseconds(100))
            #expect(reported.count == countBeforeStale)

            // Returning to keyEarlier must see scrollKey != currentScrollKey and restore savedEarlier (~360px).
            activeKey = keyEarlier
            renderer.update(messages: earlierMessages, title: "Agent", dark: false, scrollKey: keyEarlier, initialScrollPosition: savedEarlier, defaultFollow: false)
            try await wait(web, "document.body.textContent.includes('Earlier 1') && Math.abs(window.scrollY - 360) < 4 && !document.getElementById('latest').hidden")
        }

        @Test
        func switchingScrollKeyClearsUnconsumedLatestRequestWhileSameKeyCompletesJump() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            let body = (1...24).map { "Line \($0): repeated scrollable content for rapid page switching." }.joined(separator: "\n\n")
            let earlierMessages = (1...6).map { RichChatMessage(id: UUID(), text: "EarlierRapid \($0)", answer: body) }
            let latestMessages = (1...6).map { RichChatMessage(id: UUID(), text: "LatestRapid \($0)", answer: body) }

            let keyEarlier = "route:native:conv-rapid:earlier"
            let keyLatest = "route:native:conv-rapid:latest"
            var reported: [(String, ChatScrollPosition)] = []
            var activeKey = keyEarlier
            renderer.onScrollPositionChanged = { position in
                reported.append((activeKey, position))
            }

            renderer.update(messages: earlierMessages, title: "Agent", dark: false, scrollKey: keyEarlier, defaultFollow: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "document.body.textContent.includes('EarlierRapid 1') && window.scrollY === 0")

            _ = try await web.evaluateJavaScript("window.scrollTo(0, 453); window.dispatchEvent(new Event('scroll')); true")
            try await wait(web, "Math.abs(window.scrollY - 453) < 4")
            for _ in 0..<40 {
                if reported.last?.1.follow == false {
                    break
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            let savedEarlier = try #require(reported.last(where: { $0.0 == keyEarlier && !$0.1.follow })?.1)
            #expect(abs(savedEarlier.scrollY - 453) < 4)

            // Trigger Latest (showLatest == true) and immediately switch back to Earlier before WebKit finishes publishing Latest.
            let reportsBeforeRapidSwitch = reported.count
            activeKey = keyLatest
            renderer.update(messages: latestMessages, title: "Agent", dark: false, showLatest: true, scrollKey: keyLatest, defaultFollow: true)
            activeKey = keyEarlier
            renderer.update(messages: earlierMessages, title: "Agent", dark: false, showLatest: false, scrollKey: keyEarlier, initialScrollPosition: savedEarlier, defaultFollow: false)

            try await wait(web, "document.body.textContent.includes('EarlierRapid 1') && Math.abs(window.scrollY - 453) < 4 && !document.getElementById('latest').hidden")
            try await Task.sleep(for: .milliseconds(200))
            let afterRapidScrollY = try #require(try await web.evaluateJavaScript("window.scrollY") as? Double)
            #expect(abs(afterRapidScrollY - 453) < 4)
            #expect(!reported.dropFirst(reportsBeforeRapidSwitch).contains(where: { $0.0 == keyEarlier && $0.1.follow }))

            // Control: an immediate follow-up refresh on the SAME keyLatest keeps latestRequest and completes scrolling to bottom.
            activeKey = keyLatest
            renderer.update(messages: latestMessages, title: "Agent", dark: false, showLatest: true, scrollKey: keyLatest, defaultFollow: true)
            renderer.update(messages: latestMessages, title: "Agent", dark: false, showLatest: false, scrollKey: keyLatest, defaultFollow: true)
            try await wait(web, "document.body.textContent.includes('LatestRapid 1') && scrollY + innerHeight >= document.documentElement.scrollHeight - 4 && document.getElementById('latest').hidden")
        }

        @Test
        func delegationReportsRenderStructuredCardsAndDirectActionButtons() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            let id = UUID()
            let runID = UUID().uuidString
            var triggered: [(UUID, String)] = []
            renderer.onAction = { messageID, actionID in
                triggered.append((messageID, actionID))
            }
            renderer.update(
                messages: [
                    .init(
                        id: id,
                        text: "Refactor and verify the parser",
                        answer: "Dispatched the development workflow.",
                        actions: [
                            .init(id: "copy", title: "Copy Reply"),
                            .init(id: "workflow-run:\(runID)", title: "Open Feature Workflow"),
                        ],
                        delegationReports: ["Feature workflow finished with 2 verified checks."]
                    ),
                ],
                title: "Orbie",
                dark: false
            )
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.delegation-card') != null")
            #expect(try await bool(web, "document.querySelectorAll('.delegation-card').length === 1"))
            #expect(try await bool(web, "document.querySelector('.delegation-actions button')?.textContent === 'Open Feature Workflow'"))
            #expect(try await bool(web, "document.querySelectorAll('.actions > button').length === 1"))
            _ = try await web.evaluateJavaScript("document.querySelector('.delegation-actions button').click(); true")
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, triggered.isEmpty {
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(triggered.first?.0 == id && triggered.first?.1 == "workflow-run:\(runID)")
        }

        @Test(arguments: [
            (width: 900, plain: true, mobile: false),
            (width: 480, plain: false, mobile: false),
            (width: 900, plain: true, mobile: true),
            (width: 390, plain: true, mobile: true),
        ])
        func inlineRichComponentsDisableInlineScrollbarsAndAllowModalScroll(config: (width: Int, plain: Bool, mobile: Bool)) async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = config.plain
            renderer.mobileResources = config.mobile
            var openedLinks: [String] = []
            renderer.onReference = { _, path in openedLinks.append(path) }
            let png = try smallPNG()
            let imageRelease = AsyncStream<Void>.makeStream()
            renderer.imageLoader = { _, _ in
                for await _ in imageRelease.stream {
                    break
                }
                return png
            }
            renderer.htmlLoader = { _, path in
                if path == "tall.html" {
                    return Data("""
                    <!doctype html>
                    <html><head><style>
                    body { margin:0; width:900px; height:1100px; }
                    .inner-scroll { height:120px; overflow:auto; }
                    </style></head>
                    <body>
                    <button id="counter" onclick="this.textContent=String(++window.count)">0</button>
                    <button id="grow" onclick="document.body.style.height='1300px'">Grow</button>
                    <div class="inner-scroll"><div style="height:400px">Inner scrollable pane</div></div>
                    <script>window.count=0;window.identity=Math.random();</script>
                    </body></html>
                    """.utf8)
                }
                return Data("""
                <!doctype html>
                <html><head><style>body { margin:0; width:900px; height:160px; }</style></head>
                <body><div id="short-box" style="height:160px">Short wide preview</div></body></html>
                """.utf8)
            }
            renderer.markdownLoader = { _, _ in
                let paragraphs = (1...14).map { "Markdown preview section \($0) with enough body text to exceed the inline preview clamp." }.joined(separator: "\n\n")
                let longCode = String(repeating: "markdown_long_identifier_", count: 14)
                return Data("""
                # Full Report

                \(paragraphs)

                | Metric | Alpha | Beta | Gamma | Delta | Epsilon |
                | --- | --- | --- | --- | --- | --- |
                | Latency | 12ms | 18ms | 24ms | 31ms | 45ms |

                ```swift
                let veryLongMarkdownLine = "\(longCode)"
                ```

                ```mermaid
                flowchart LR
                    A[Draft] --> B[Verified]
                ```

                ![Delayed chart](images/delayed.png)

                [Related spec](spec.md)
                """.utf8)
            }
            let longCode = String(repeating: "unbroken_code_segment_", count: 16)
            let answer = """
            Inline rich stream test.

            <repo:tall.html>

            <repo:short.html>

            <repo:docs/report.md>

            | Name | Value |
            | --- | --- |
            | Short | Small table wraps cleanly |

            | Train | Departs | Arrives | Fare | Platform | Notes |
            | --- | --- | --- | --- | --- | --- |
            | Coastal | 16:10 | 17:05 | ¥58 | Track 12 | [Spec](repo:docs/train.md) |
            | Evening | 17:10 | 18:02 | ¥50 | Track 4 | Express service |

            ```swift
            let inlineWrappedLine = "\(longCode)"
            ```

            ```mermaid
            flowchart LR
                Start --> Finish
            ```
            """
            let id = UUID()
            renderer.update(messages: [.init(id: id, text: "Render all rich components", answer: answer)], title: config.plain ? "Agent" : "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), observer = MultiFrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: """
            if (window.parent !== window) {
              window.addEventListener('load', () => {
                const id = document.getElementById('short-box') ? 'short' : (document.getElementById('counter') ? 'tall' : 'other');
                window.webkit.messageHandlers.chatTest.postMessage(id);
              });
            }
            """, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            window.setContentSize(.init(width: Double(config.width), height: 2_600))
            defer {
                imageRelease.continuation.finish()
                renderer.stop()
                window.close()
            }

            // Load all lazy cards in view first, then resize to normal viewport height for hit-testing & modal checks.
            try await wait(web, "document.querySelectorAll('.html-card iframe[title=\"Interactive HTML preview\"]').length===2 && document.querySelector('.markdown-card .markdown-preview-content')!==null && document.querySelector('.card:not(.html-card):not(.markdown-card) .diagram img')?.naturalWidth>0")
            try await wait(web, "document.querySelectorAll('.html-card')[0].querySelector('.preview-frame')?.classList.contains('is-clipped')===true")
            try await wait(web, "document.querySelector('.markdown-card .preview-frame')?.classList.contains('is-clipped')===true")

            // AC1 & AC2: Zero inline scrollbars, bounded heights, no horizontal page overflow.
            let expectedMaxPreviewHeight: Double = (config.mobile && config.width <= 600) ? 240 : 480
            let inlineChecks = try #require(try await web.evaluateJavaScript("""
            (() => {
              const scrollValues = new Set(['auto', 'scroll']);
              const selectors = ['.html-card .widget', '.markdown-card .markdown-preview', '.markdown-table-scroll', '.mobile-table .table-original', '.markdown-body table', '.markdown-body pre', '.diagram', '.markdown-diagram'];
              const scrollableInline = [];
              for (const sel of selectors) {
                for (const el of document.querySelectorAll(sel)) {
                  if (el.closest('.resource-modal')) continue;
                  const cs = getComputedStyle(el);
                  if (scrollValues.has(cs.overflowX) || scrollValues.has(cs.overflowY)) {
                    scrollableInline.push(sel + ':' + cs.overflowX + '/' + cs.overflowY);
                  }
                }
              }
              const htmlCards = [...document.querySelectorAll('.html-card')];
              const tallWidget = htmlCards[0].querySelector('.widget');
              const tallFrame = htmlCards[0].querySelector('iframe');
              const shortWidget = htmlCards[1].querySelector('.widget');
              const shortFrameEl = htmlCards[1].querySelector('.preview-frame');
              const mdPreview = document.querySelector('.markdown-card .markdown-preview');
              const codePre = document.querySelector('.code-resource pre');
              const codeInner = codePre.querySelector('code');
              return {
                scrollableInline,
                pageOverflow: document.documentElement.scrollWidth > innerWidth + 1,
                tallWidgetHeight: tallWidget.getBoundingClientRect().height,
                tallIframeHeight: tallFrame.getBoundingClientRect().height,
                tallInert: tallWidget.inert,
                shortWidgetHeight: shortWidget.getBoundingClientRect().height,
                shortClipped: shortFrameEl.classList.contains('is-clipped'),
                shortInert: shortWidget.inert,
                mdPreviewHeight: mdPreview.getBoundingClientRect().height,
                mdInert: mdPreview.inert,
                preWhiteSpace: getComputedStyle(codePre).whiteSpace,
                codeWhiteSpace: getComputedStyle(codeInner).whiteSpace,
                codeOverflows: codePre.scrollWidth > codePre.clientWidth + 2,
                hasCodeExpand: getComputedStyle(document.querySelector('.code-resource [data-expand]')).display !== 'none',
                tableOpenCount: [...document.querySelectorAll('.table-open')].filter(b => getComputedStyle(b).display !== 'none').length,
              };
            })()
            """) as? [String: Any])
            #expect((inlineChecks["scrollableInline"] as? [String])?.isEmpty == true, Comment(rawValue: "Unexpected inline scroll containers: \(String(describing: inlineChecks["scrollableInline"]))"))
            #expect(inlineChecks["pageOverflow"] as? Bool == false)
            #expect(try #require(inlineChecks["tallWidgetHeight"] as? Double) <= expectedMaxPreviewHeight + 1)
            #expect(try #require(inlineChecks["tallIframeHeight"] as? Double) <= 720.5)
            #expect(inlineChecks["tallInert"] as? Bool == true)
            #expect(try #require(inlineChecks["shortWidgetHeight"] as? Double) <= 200)
            #expect(inlineChecks["shortClipped"] as? Bool == false)
            #expect(inlineChecks["shortInert"] as? Bool == true)
            #expect(try #require(inlineChecks["mdPreviewHeight"] as? Double) <= expectedMaxPreviewHeight + 1)
            #expect(inlineChecks["mdInert"] as? Bool == true)
            #expect(inlineChecks["preWhiteSpace"] as? String == "pre-wrap")
            #expect(inlineChecks["codeWhiteSpace"] as? String == "pre-wrap")
            #expect(inlineChecks["codeOverflows"] as? Bool == false)
            #expect(inlineChecks["hasCodeExpand"] as? Bool == true)
            #expect(inlineChecks["tableOpenCount"] as? Int == 2)

            // F01: Inside BOTH tall+wide and short+wide HTML iframes, root overflow is hidden inline.
            for _ in 0..<40 where observer.frames["tall"] == nil || observer.frames["short"] == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            let tallFrameInfo = try #require(observer.frames["tall"])
            let shortFrameInfo = try #require(observer.frames["short"])
            let tallInlineOverflow = try #require(try await web.callAsyncJavaScript("return {x:getComputedStyle(document.documentElement).overflowX,y:getComputedStyle(document.documentElement).overflowY};", arguments: [:], in: tallFrameInfo, contentWorld: .page) as? [String: Any])
            let shortInlineOverflow = try #require(try await web.callAsyncJavaScript("return {x:getComputedStyle(document.documentElement).overflowX,y:getComputedStyle(document.documentElement).overflowY};", arguments: [:], in: shortFrameInfo, contentWorld: .page) as? [String: Any])
            #expect(tallInlineOverflow["x"] as? String == "clip" && tallInlineOverflow["y"] as? String == "clip")
            #expect(shortInlineOverflow["x"] as? String == "clip" && shortInlineOverflow["y"] as? String == "clip")

            // F05: Hit-testing over HTML & Markdown previews hits the overlay button (not iframe/preview),
            // while header expand buttons remain unobstructed. Resize to normal reading viewport first.
            window.setContentSize(.init(width: Double(config.width), height: 700))
            try await wait(web, "innerHeight===700")
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-120}));document.querySelectorAll('.html-card')[0].scrollIntoView({block:'center'});true")
            try await wait(web, "document.querySelectorAll('.html-card')[0].querySelector('iframe[title=\"Interactive HTML preview\"]')!==null")
            let hitTests = try #require(try await web.evaluateJavaScript("""
            (() => {
              const hit = el => {
                el.scrollIntoView({block:'center'});
                const r = el.getBoundingClientRect();
                return document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
              };
              const htmlCard = document.querySelectorAll('.html-card')[0];
              const htmlPreviewHit = hit(htmlCard.querySelector('.preview-frame'));
              const htmlExpand = htmlCard.querySelector('[data-expand]');
              const htmlExpandHit = hit(htmlExpand);
              const mdCard = document.querySelector('.markdown-card');
              const mdPreviewHit = hit(mdCard.querySelector('.preview-frame'));
              return {
                htmlHitsOverlay: !!htmlPreviewHit?.closest('.open-webpage'),
                htmlExpandClickable: htmlExpandHit === htmlExpand || htmlExpand.contains(htmlExpandHit),
                mdHitsOverlay: !!mdPreviewHit?.closest('.open-document'),
              };
            })()
            """) as? [String: Any])
            #expect(hitTests["htmlHitsOverlay"] as? Bool == true)
            #expect(hitTests["htmlExpandClickable"] as? Bool == true)
            #expect(hitTests["mdHitsOverlay"] as? Bool == true)

            // F04: Switching HTML to Source hides overlay cleanly; dynamic resize of short HTML updates is-clipped.
            _ = try await web.evaluateJavaScript("(()=>{const c=document.querySelectorAll('.html-card')[0];c.scrollIntoView({block:'center'});c.querySelector('.card-header summary').click();[...c.querySelectorAll('.card-header button')].find(b=>b.textContent==='Source').click();})()")
            #expect(try await bool(web, "document.querySelectorAll('.html-card')[0].querySelector('.open-webpage').hidden===true && !document.querySelectorAll('.html-card')[0].querySelector('.preview-frame').classList.contains('is-clipped')"))
            _ = try await web.evaluateJavaScript("(()=>{const c=document.querySelectorAll('.html-card')[0];c.querySelector('.card-header summary').click();[...c.querySelectorAll('.card-header button')].find(b=>b.textContent==='Preview').click();})()")
            try await wait(web, "document.querySelectorAll('.html-card')[0].querySelector('.open-webpage').hidden===false && document.querySelectorAll('.html-card')[0].querySelector('.preview-frame').classList.contains('is-clipped')===true")

            _ = try await web.evaluateJavaScript("document.querySelectorAll('.html-card')[1].scrollIntoView({block:'center'});true")
            try await wait(web, "document.querySelectorAll('.html-card')[1].querySelector('iframe[title=\"Interactive HTML preview\"]')!==null")
            let liveShortFrame = try #require(observer.frames["short"])
            _ = try await web.callAsyncJavaScript("document.getElementById('short-box').style.height='600px';document.body.style.height='600px';", arguments: [:], in: liveShortFrame, contentWorld: .page)
            try await wait(web, "document.querySelectorAll('.html-card')[1].querySelector('.preview-frame').classList.contains('is-clipped')===true")

            // AC3 & F01: Expand tall HTML card -> preserves iframe & runtime state, re-enables root scroll & interaction.
            _ = try await web.evaluateJavaScript("document.querySelectorAll('.html-card')[0].scrollIntoView({block:'center'});true")
            try await wait(web, "document.querySelectorAll('.html-card')[0].querySelector('iframe[title=\"Interactive HTML preview\"]')!==null")
            let liveTallFrame = try #require(observer.frames["tall"])
            _ = try await web.callAsyncJavaScript("document.getElementById('counter').click();window.savedIdentity=window.identity;", arguments: [:], in: liveTallFrame, contentWorld: .page)
            _ = try await web.evaluateJavaScript("window.savedTallFrame=document.querySelectorAll('.html-card')[0].querySelector('iframe');document.querySelectorAll('.html-card')[0].querySelector('.open-webpage').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal') && !document.querySelectorAll('.html-card')[0].querySelector('.widget').inert")
            #expect(try await bool(web, "document.querySelector('dialog.resource-modal iframe')===window.savedTallFrame"))
            try await Task.sleep(for: .milliseconds(80))
            let expandedTallState = try #require(try await web.callAsyncJavaScript("""
            document.getElementById('counter').click();
            window.scrollTo(120, 200);
            return {
              count: window.count,
              sameIdentity: window.identity === window.savedIdentity,
              overflowX: getComputedStyle(document.documentElement).overflowX,
              overflowY: getComputedStyle(document.documentElement).overflowY,
              scrollX: window.scrollX,
              scrollY: window.scrollY
            };
            """, arguments: [:], in: liveTallFrame, contentWorld: .page) as? [String: Any])
            #expect(expandedTallState["count"] as? Int == 2)
            #expect(expandedTallState["sameIdentity"] as? Bool == true)
            #expect(expandedTallState["overflowX"] as? String == "auto" && expandedTallState["overflowY"] as? String == "auto")
            #expect(try #require(expandedTallState["scrollY"] as? Double) > 0)
            if config.width < 880 {
                #expect(try #require(expandedTallState["scrollX"] as? Double) > 0)
            }
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal') && document.querySelectorAll('.html-card')[0].querySelector('.widget').inert===true")
            try await Task.sleep(for: .milliseconds(80))
            let collapsedAgainOverflow = try #require(try await web.callAsyncJavaScript("return {x:getComputedStyle(document.documentElement).overflowX,y:getComputedStyle(document.documentElement).overflowY};", arguments: [:], in: liveTallFrame, contentWorld: .page) as? [String: Any])
            #expect(collapsedAgainOverflow["x"] as? String == "clip" && collapsedAgainOverflow["y"] as? String == "clip")

            // Release delayed Markdown image and verify F03: expanded Markdown modal has independent scroll strips
            // for wide tables and code blocks without horizontally overflowing the modal or Done header.
            imageRelease.continuation.yield(())
            try await wait(web, "document.querySelector('.markdown-card img[alt=\"Delayed chart\"]')?.naturalWidth===16")
            _ = try await web.evaluateJavaScript("document.querySelector('.markdown-card .open-document').click();true")
            try await wait(web, "document.querySelector('dialog.resource-modal .markdown-preview')?.inert===false")
            let mdModalChecks = try #require(try await web.evaluateJavaScript("""
            (() => {
              const modal = document.querySelector('dialog.resource-modal');
              const tableScroll = modal.querySelector('.markdown-table-scroll');
              const codePre = modal.querySelector('.markdown-preview pre');
              modal.scrollTop = 120;
              codePre.scrollLeft = 80;
              tableScroll.scrollLeft = 40;
              return {
                modalOverflowX: modal.scrollWidth > modal.clientWidth + 1,
                modalScrolledY: modal.scrollTop > 0,
                tableOverflowStyle: getComputedStyle(tableScroll).overflowX,
                codeWhiteSpace: getComputedStyle(codePre).whiteSpace,
                codeOverflowStyle: getComputedStyle(codePre).overflowX,
                codeScrolledX: codePre.scrollLeft > 0,
                doneInView: modal.querySelector('.resource-header button').getBoundingClientRect().right <= innerWidth + 1,
              };
            })()
            """) as? [String: Any])
            #expect(mdModalChecks["modalOverflowX"] as? Bool == false)
            #expect(mdModalChecks["modalScrolledY"] as? Bool == true)
            #expect(mdModalChecks["tableOverflowStyle"] as? String == "auto")
            #expect(mdModalChecks["codeWhiteSpace"] as? String == "pre")
            #expect(mdModalChecks["codeOverflowStyle"] as? String == "auto")
            #expect(mdModalChecks["codeScrolledX"] as? Bool == true)
            #expect(mdModalChecks["doneInView"] as? Bool == true)
            _ = try await web.evaluateJavaScript("document.querySelector('.markdown-card .markdown-preview a').click();true")
            try await Task.sleep(for: .milliseconds(80))
            #expect(openedLinks.contains("docs/spec.md"))
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")

            // Wide-screen inline table link stays clickable directly; expanding table restores horizontal scroll + sticky first column.
            if !(config.mobile && config.width <= 600) {
                _ = try await web.evaluateJavaScript("document.querySelector('.wide-table .table-original a.repo').click();true")
                try await Task.sleep(for: .milliseconds(80))
                #expect(openedLinks.contains("docs/train.md"))
            }
            _ = try await web.evaluateJavaScript("document.querySelector('.wide-table .table-open').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .table-original')")
            let tableModalChecks = try #require(try await web.evaluateJavaScript("""
            (() => {
              const container = document.querySelector('dialog.resource-modal .table-original');
              const firstCell = container.querySelector('th:first-child');
              return {
                overflowX: getComputedStyle(container).overflowX,
                stickyFirst: getComputedStyle(firstCell).position === 'sticky',
                cellWrap: getComputedStyle(firstCell).whiteSpace,
              };
            })()
            """) as? [String: Any])
            #expect(tableModalChecks["overflowX"] as? String == "auto")
            #expect(tableModalChecks["stickyFirst"] as? Bool == true)
            #expect(tableModalChecks["cellWrap"] as? String == "nowrap")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")

            // F08: Desktop regular wide table must not build hidden mobile .table-records DOM;
            // mobile narrow/wide retains .table-records for compact accordion view.
            let tableRecordsCount = try #require(try await web.evaluateJavaScript("document.querySelectorAll('.table-records').length") as? Int)
            #expect(tableRecordsCount == (config.mobile ? 1 : 0))

            // Expanding code block restores white-space: pre horizontal scroll and exact Copy source.
            _ = try await web.evaluateJavaScript("document.querySelector('.code-resource [data-expand]').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal.code-resource')")
            let codeModalChecks = try #require(try await web.evaluateJavaScript("""
            (() => {
              const pre = document.querySelector('dialog.resource-modal.code-resource pre');
              const code = pre.querySelector('code');
              pre.scrollLeft = 60;
              return {
                preWhiteSpace: getComputedStyle(pre).whiteSpace,
                codeWhiteSpace: getComputedStyle(code).whiteSpace,
                overflowX: getComputedStyle(pre).overflowX,
                scrolledX: pre.scrollLeft > 0,
              };
            })()
            """) as? [String: Any])
            #expect(codeModalChecks["preWhiteSpace"] as? String == "pre")
            #expect(codeModalChecks["codeWhiteSpace"] as? String == "pre")
            #expect(codeModalChecks["overflowX"] as? String == "auto")
            #expect(codeModalChecks["scrolledX"] as? Bool == true)
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
        }

        @Test
        func htmlPauseFailureAndBudgetKeepErrorAndRetryAccessible() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            let answer = (1...5).map { "```html\n<div style='height:600px'>Widget \($0)</div>\n```" }.joined(separator: "\n\n")
            renderer.update(messages: [.init(id: UUID(), text: "Five HTML cards", answer: answer)], title: "Orbie", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 720, height: 1_800))
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "window.orbieChat.activeWidgets()===4 && document.querySelectorAll('.html-card')[4].querySelector('.card-error').textContent.includes('Four interactive previews')")
            // Budget-exceeded 5th card hides overlay and keeps its error message unobstructed.
            let fifthAccessible = try await bool(web, """
            (() => {
              const card = document.querySelectorAll('.html-card')[4];
              const err = card.querySelector('.card-error');
              err.scrollIntoView({block:'center'});
              const r = err.getBoundingClientRect();
              const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
              return card.querySelector('.open-webpage').hidden === true && (hit === err || err.contains(hit));
            })()
            """)
            #expect(fifthAccessible)
            // Pausing card 0 hides its overlay, shows paused error unobstructed, and allows Run again recovery.
            _ = try await web.evaluateJavaScript("(()=>{const c=document.querySelectorAll('.html-card')[0];c.querySelector('.card-header summary').click();[...c.querySelectorAll('.card-header button')].find(b=>b.textContent==='Pause').click();})()")
            try await wait(web, "window.orbieChat.activeWidgets()===3 && document.querySelectorAll('.html-card')[0].querySelector('.open-webpage').hidden===true")
            let pausedErrorHit = try await bool(web, """
            (() => {
              const err = document.querySelectorAll('.html-card')[0].querySelector('.card-error');
              err.scrollIntoView({block:'center'});
              const r = err.getBoundingClientRect();
              const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
              return err.textContent.includes('Preview paused') && (hit === err || err.contains(hit));
            })()
            """)
            #expect(pausedErrorHit)
            _ = try await web.evaluateJavaScript("(()=>{const c=document.querySelectorAll('.html-card')[0];c.querySelector('.card-header summary').click();[...c.querySelectorAll('.card-header button')].find(b=>b.textContent==='Run again').click();})()")
            try await wait(web, "window.orbieChat.activeWidgets()===4 && document.querySelectorAll('.html-card')[0].querySelector('.open-webpage').hidden===false")
        }

        @Test
        func modalOpenClosePreservesFollowHistoryAnchorsLayeredEscapeAndResize() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            let id1 = UUID(), id2 = UUID(), id3 = UUID()
            let filler = String(repeating: "Conversation paragraph to ensure vertical scroll range.\n\n", count: 16)
            let tableAnswer = filler + """
            | Col1 | Col2 | Col3 | Col4 |
            | --- | --- | --- | --- |
            | A1 | B1 | C1 | D1 |
            | A2 | B2 | C2 | D2 |
            """
            let mdAnswer = filler + "<repo:notes.md>"
            renderer.markdownLoader = { _, _ in
                Data(("# Notes\n\n![Chart](chart.png)\n\n" + String(repeating: "Body line.\n\n", count: 20)).utf8)
            }
            renderer.imageLoader = { _, _ in try smallPNG() }
            let htmlAnswer = filler + "```html\n<div style='height:900px'>Tall HTML<script>window.modalIdentity=Math.random()</script></div>\n```"

            let keyA = "conv:A"
            let keyB = "conv:B"
            renderer.update(
                messages: [
                    .init(id: id1, text: "First", answer: tableAnswer),
                    .init(id: id2, text: "Second", answer: mdAnswer),
                    .init(id: id3, text: "Third", answer: htmlAnswer),
                ],
                title: "Agent",
                dark: false,
                scrollKey: keyA,
                defaultFollow: true
            )
            renderer.start()
            let web = try #require(renderer.webView), observer = FrameObserver()
            web.configuration.userContentController.add(observer, name: "chatTest")
            web.configuration.userContentController.addUserScript(WKUserScript(source: "if(window.parent!==window)window.webkit.messageHandlers.chatTest.postMessage('frame');", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
            let window = mount(web)
            window.setContentSize(.init(width: 720, height: 650))
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelectorAll('article').length===3 && document.querySelector('iframe')?.title==='Interactive HTML preview' && scrollY+innerHeight>=document.documentElement.scrollHeight-4")

            // F02 (1): Opening table modal while follow===true, firing wheel/keydown inside modal, and receiving a new reply
            // must preserve follow===true on close.
            _ = try await web.evaluateJavaScript("document.querySelector('.table-open').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .table-original')")
            _ = try await web.evaluateJavaScript("""
            window.dispatchEvent(new WheelEvent('wheel', {deltaY: -120}));
            window.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowUp', bubbles: true}));
            true
            """)
            let id4 = UUID()
            renderer.update(
                messages: [
                    .init(id: id1, text: "First", answer: tableAnswer),
                    .init(id: id2, text: "Second", answer: mdAnswer),
                    .init(id: id3, text: "Third", answer: htmlAnswer),
                    .init(id: id4, text: "Fourth", answer: "Fresh bottom reply while modal was open."),
                ],
                title: "Agent",
                dark: false,
                scrollKey: keyA,
                defaultFollow: true
            )
            try await wait(web, "document.querySelectorAll('article').length===4")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal') && document.getElementById('latest').hidden && scrollY+innerHeight>=document.documentElement.scrollHeight-4")

            // F05 (0): Real AppKit scrollWheel dispatched over an inline tall HTML card scrolls the main stream
            // while keeping the iframe's own scrollY at 0.
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-120}));document.querySelector('.html-card').scrollIntoView({block:'center'});true")
            try await Task.sleep(for: .milliseconds(80))
            let beforeWheelY = try #require(try await web.evaluateJavaScript("window.scrollY") as? Double)
            let cardCenter = try #require(try await web.evaluateJavaScript("(()=>{const r=document.querySelector('.html-card .preview-frame').getBoundingClientRect();return {x:r.left+r.width/2,y:r.top+r.height/2};})()") as? [String: Any])
            let cx = try #require(cardCenter["x"] as? Double)
            let cy = try #require(cardCenter["y"] as? Double)
            if let cgWheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 140, wheel2: 0, wheel3: 0) {
                let cocoaPoint = window.convertPoint(toScreen: NSPoint(x: cx, y: web.bounds.height - cy))
                let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
                cgWheel.location = CGPoint(x: cocoaPoint.x, y: primaryHeight - cocoaPoint.y)
                if let event = NSEvent(cgEvent: cgWheel) {
                    web.scrollWheel(with: event)
                }
            }
            try await wait(web, "window.scrollY < \(beforeWheelY) - 20")
            let htmlFrameForWheel = try #require(observer.frame)
            let iframeWheelY = try await web.callAsyncJavaScript("return window.scrollY;", arguments: [:], in: htmlFrameForWheel, contentWorld: .page) as? Double
            #expect((iframeWheelY ?? -1) == 0)

            // F05 (1): Layered Escape inside Markdown modal: 1st Escape closes menu, 2nd closes zoomed image, 3rd closes modal.
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-120}));document.querySelector('.markdown-card').scrollIntoView({block:'center'});true")
            try await wait(web, "document.querySelector('.markdown-card img')?.naturalWidth===16")
            _ = try await web.evaluateJavaScript("document.querySelector('.markdown-card .open-document').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .markdown-preview')")
            _ = try await web.evaluateJavaScript("document.querySelector('dialog.resource-modal .markdown-preview img').click();document.querySelector('dialog.resource-modal .card-header summary').click();true")
            try await wait(web, "document.querySelector('dialog.resource-modal .chat-menu').open && document.querySelector('dialog.resource-modal img.expanded-image')!==null")
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));true")
            #expect(try await bool(web, "!document.querySelector('dialog.resource-modal .chat-menu').open && document.querySelector('dialog.resource-modal img.expanded-image')!==null && !!document.querySelector('dialog.resource-modal')"))
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));true")
            #expect(try await bool(web, "document.querySelector('dialog.resource-modal img.expanded-image')===null && !!document.querySelector('dialog.resource-modal')"))
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")

            // F05 (2): Resizing across 600px while HTML modal is open keeps the modal open & preserves iframe runtime.
            observer.frame = nil
            _ = try await web.evaluateJavaScript("document.querySelector('.html-card').scrollIntoView({block:'center'});true")
            try await wait(web, "document.querySelector('.html-card iframe[title=\"Interactive HTML preview\"]')!==null")
            for _ in 0..<40 where observer.frame == nil {
                try await Task.sleep(for: .milliseconds(25))
            }
            let htmlFrame = try #require(observer.frame)
            _ = try await web.callAsyncJavaScript("window.savedModalIdentity=window.modalIdentity;", arguments: [:], in: htmlFrame, contentWorld: .page)
            _ = try await web.evaluateJavaScript("window.savedModalFrame=document.querySelector('.html-card iframe');document.querySelector('.html-card .open-webpage').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .html-card')")
            window.setContentSize(.init(width: 390, height: 650))
            try await wait(web, "innerWidth<=600")
            window.setContentSize(.init(width: 900, height: 650))
            try await wait(web, "innerWidth>600")
            #expect(try await bool(web, "!!document.querySelector('dialog.resource-modal .html-card') && document.querySelector('dialog.resource-modal iframe')===window.savedModalFrame"))
            let sameModalIdentity = try await web.callAsyncJavaScript("return window.modalIdentity===window.savedModalIdentity;", arguments: [:], in: htmlFrame, contentWorld: .page) as? Bool
            #expect(sameModalIdentity == true)

            // F02 (2): Prepending earlier history followed by a SECOND ordinary update while modal is open
            // must preserve the original pre-prepend anchor on close.
            let id0 = UUID()
            _ = try await web.evaluateJavaScript("window.beforePrependTop=document.querySelectorAll('article')[0].getBoundingClientRect().top;true")
            renderer.update(
                messages: [
                    .init(id: id0, text: "Earlier prepended", answer: String(repeating: "Prepended earlier history paragraph.\n\n", count: 25)),
                    .init(id: id1, text: "First", answer: tableAnswer),
                    .init(id: id2, text: "Second", answer: mdAnswer),
                    .init(id: id3, text: "Third", answer: htmlAnswer),
                    .init(id: id4, text: "Fourth", answer: "Fresh bottom reply while modal was open."),
                ],
                title: "Agent",
                dark: false,
                scrollKey: keyA,
                defaultFollow: true
            )
            try await wait(web, "document.querySelectorAll('article').length===5")
            renderer.update(
                messages: [
                    .init(id: id0, text: "Earlier prepended", answer: String(repeating: "Prepended earlier history paragraph.\n\n", count: 25)),
                    .init(id: id1, text: "First", answer: tableAnswer),
                    .init(id: id2, text: "Second", answer: mdAnswer),
                    .init(id: id3, text: "Third", answer: htmlAnswer),
                    .init(id: id4, text: "Fourth", answer: "Fresh bottom reply while modal was open.", activity: ["Second update while modal open"]),
                ],
                title: "Agent",
                dark: false,
                scrollKey: keyA,
                defaultFollow: true
            )
            try await wait(web, "document.querySelectorAll('article')[4].textContent.includes('Second update while modal open')")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await bool(web, "Math.abs(document.querySelectorAll('article')[1].getBoundingClientRect().top-window.beforePrependTop)<4 && !document.getElementById('latest').hidden"))

            // F02 (2b): Async content growth above the viewport (without prepend) plus another update while modal is open
            // must also keep the visible article anchored on close.
            _ = try await web.evaluateJavaScript("window.dispatchEvent(new WheelEvent('wheel',{deltaY:-120}));document.querySelectorAll('article')[2].scrollIntoView({block:'start'});true")
            try await Task.sleep(for: .milliseconds(80))
            _ = try await web.evaluateJavaScript("window.beforeGrowthTop=document.querySelectorAll('article')[2].getBoundingClientRect().top;document.querySelector('.table-open').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .table-original')")
            let grownAnswer = String(repeating: "Prepended earlier history paragraph.\n\n", count: 45)
            renderer.update(
                messages: [
                    .init(id: id0, text: "Earlier prepended", answer: grownAnswer),
                    .init(id: id1, text: "First", answer: tableAnswer),
                    .init(id: id2, text: "Second", answer: mdAnswer),
                    .init(id: id3, text: "Third", answer: htmlAnswer),
                    .init(id: id4, text: "Fourth", answer: "Fresh bottom reply while modal was open.", activity: ["Second update while modal open"]),
                ],
                title: "Agent",
                dark: false,
                scrollKey: keyA,
                defaultFollow: true
            )
            try await Task.sleep(for: .milliseconds(100))
            renderer.update(
                messages: [
                    .init(id: id0, text: "Earlier prepended", answer: grownAnswer),
                    .init(id: id1, text: "First", answer: tableAnswer),
                    .init(id: id2, text: "Second", answer: mdAnswer),
                    .init(id: id3, text: "Third", answer: htmlAnswer),
                    .init(id: id4, text: "Fourth", answer: "Fresh bottom reply while modal was open.", activity: ["Third update after growth"]),
                ],
                title: "Agent",
                dark: false,
                scrollKey: keyA,
                defaultFollow: true
            )
            try await wait(web, "document.querySelectorAll('article')[4].textContent.includes('Third update after growth')")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await bool(web, "Math.abs(document.querySelectorAll('article')[2].getBoundingClientRect().top-window.beforeGrowthTop)<4"))

            // F02 (3): Switching conversation (scrollKey change + restore) while modal is open must NOT overwrite the new session's scroll position.
            _ = try await web.evaluateJavaScript("document.querySelector('.table-open').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .table-original')")
            let convBMessages = (1...6).map { RichChatMessage(id: UUID(), text: "ConvB \($0)", answer: String(repeating: "Conversation B content line.\n\n", count: 14)) }
            renderer.update(
                messages: convBMessages,
                title: "Agent B",
                dark: false,
                scrollKey: keyB,
                initialScrollPosition: ChatScrollPosition(follow: false, anchorMessageID: nil, anchorOffsetTop: 0, scrollY: 320),
                defaultFollow: false
            )
            try await wait(web, "document.body.textContent.includes('ConvB 1') && !document.querySelector('dialog.resource-modal')")
            try await Task.sleep(for: .milliseconds(120))
            let convBScrollY = try #require(try await web.evaluateJavaScript("window.scrollY") as? Double)
            #expect(abs(convBScrollY - 320) < 6)
            #expect(try await bool(web, "!document.getElementById('latest').hidden"))
        }

        @Test
        func reviewRound1FixesFocusStickyTableAndWideMermaidScroll() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            let longFirstCol = String(repeating: "very_long_file_path_segment_", count: 6)
            let wideMermaid = """
            flowchart LR
              N1[Alpha Service Gateway] --> N2[Beta Router Layer] --> N3[Gamma Auth Validator] --> N4[Delta Session Store] --> N5[Epsilon Stream Relay] --> N6[Zeta Persistence Engine] --> N7[Eta Telemetry Sink] --> N8[Theta Delivery Endpoint]
            """
            renderer.htmlLoader = { _, _ in
                Data("<div style='height:700px'>HTML focus test</div>".utf8)
            }
            renderer.markdownLoader = { _, _ in
                Data("""
                # Wide Diagram Document

                ```mermaid
                \(wideMermaid)
                ```

                Trailing document paragraph.
                """.utf8)
            }
            let answer = """
            <repo:focus.html>

            <repo:diagram-doc.md>

            | Path | Status |
            | --- | --- |
            | \(longFirstCol) | RightColumnReadable |

            | Key | Col2 | Col3 | Col4 | Col5 |
            | --- | --- | --- | --- | --- |
            | Short | ValueA | ValueB | ValueC | ValueD |

            ```mermaid
            \(wideMermaid)
            ```
            """
            renderer.update(messages: [.init(id: UUID(), text: "Verify F05, F06, F07, F08", answer: answer)], title: "Agent", dark: false)
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 480, height: 2_400))
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.html-card iframe[title=\"Interactive HTML preview\"]')!==null && document.querySelector('.markdown-card .markdown-diagram img')?.naturalWidth>400 && document.querySelector('.card:not(.html-card):not(.markdown-card) .diagram img')?.naturalWidth>400")
            window.setContentSize(.init(width: 480, height: 700))
            try await wait(web, "innerWidth===480 && innerHeight===700")

            // F08: Desktop regular 5-column table builds zero hidden .table-records nodes.
            #expect(try await bool(web, "document.querySelectorAll('.table-records').length===0"))

            // F05: Keyboard focus on HTML .open-webpage and Markdown .open-document restores after closing modal.
            _ = try await web.evaluateJavaScript("""
            (() => {
              const btn = document.querySelector('.html-card .open-webpage');
              btn.scrollIntoView({block:'center'});
              btn.focus();
              window.htmlOrigin = btn;
              btn.click();
            })()
            """)
            try await wait(web, "!!document.querySelector('dialog.resource-modal .html-card')")
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
            #expect(try await bool(web, "document.activeElement===window.htmlOrigin && !window.htmlOrigin.hidden"))

            // F05 sibling: switching to Source inside HTML modal hides overlay, so close falls back to [data-expand].
            _ = try await web.evaluateJavaScript("""
            (() => {
              const btn = document.querySelector('.html-card .open-webpage');
              btn.focus();
              btn.click();
            })()
            """)
            try await wait(web, "!!document.querySelector('dialog.resource-modal .html-card')")
            _ = try await web.evaluateJavaScript("(()=>{const c=document.querySelector('dialog.resource-modal .html-card');c.querySelector('.card-header summary').click();[...c.querySelectorAll('.card-header button')].find(b=>b.textContent==='Source').click();})()")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
            #expect(try await bool(web, "document.activeElement===document.querySelector('.html-card [data-expand]')"))

            // F05 Markdown overlay focus restoration via Done button.
            _ = try await web.evaluateJavaScript("""
            (() => {
              const btn = document.querySelector('.markdown-card .open-document');
              btn.scrollIntoView({block:'center'});
              btn.focus();
              window.mdOrigin = btn;
              btn.click();
            })()
            """)
            try await wait(web, "!!document.querySelector('dialog.resource-modal .markdown-card')")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
            #expect(try await bool(web, "document.activeElement===window.mdOrigin && !window.mdOrigin.hidden"))

            // F06: Overlong first column disables sticky positioning in 480px modal so the trailing column is actually visible and hit-testable.
            _ = try await web.evaluateJavaScript("document.querySelectorAll('.table-open')[0].click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .table-original')")
            let longFirstColResult = try #require(try await web.evaluateJavaScript("""
            (() => {
              const container = document.querySelector('dialog.resource-modal .table-original');
              container.scrollLeft = container.scrollWidth - container.clientWidth;
              const firstCell = container.querySelector('tbody td:first-child');
              const lastCell = container.querySelector('tbody td:last-child');
              const rect = lastCell.getBoundingClientRect();
              const hit = document.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
              return {
                noStickyClass: container.classList.contains('no-sticky-first'),
                firstPosition: getComputedStyle(firstCell).position,
                scrolledRight: container.scrollLeft > 100,
                lastCellVisible: rect.left >= 0 && rect.right <= innerWidth + 1,
                lastCellHit: hit === lastCell || lastCell.contains(hit),
              };
            })()
            """) as? [String: Any])
            #expect(longFirstColResult["noStickyClass"] as? Bool == true)
            #expect(longFirstColResult["firstPosition"] as? String != "sticky")
            #expect(longFirstColResult["scrolledRight"] as? Bool == true)
            #expect(longFirstColResult["lastCellVisible"] as? Bool == true)
            #expect(longFirstColResult["lastCellHit"] as? Bool == true)
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")

            // F06 preserved path: short first column table keeps position: sticky.
            _ = try await web.evaluateJavaScript("document.querySelectorAll('.table-open')[1].click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .table-original')")
            #expect(try await bool(web, "!document.querySelector('dialog.resource-modal .table-original').classList.contains('no-sticky-first') && getComputedStyle(document.querySelector('dialog.resource-modal .table-original th:first-child')).position==='sticky'"))
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")

            // F07: Wide standalone Mermaid diagram renders at full readable width & scrolls horizontally when expanded.
            _ = try await web.evaluateJavaScript("document.querySelector('.card:not(.html-card):not(.markdown-card) [data-expand]').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .diagram')")
            let standaloneDiagram = try #require(try await web.evaluateJavaScript("""
            (() => {
              const modal = document.querySelector('dialog.resource-modal');
              const box = modal.querySelector('.diagram');
              const img = box.querySelector('img');
              box.scrollLeft = 220;
              return {
                modalOverflowX: modal.scrollWidth > modal.clientWidth + 1,
                scrollW: box.scrollWidth,
                clientW: box.clientWidth,
                imgW: img.getBoundingClientRect().width,
                scrolledX: box.scrollLeft,
              };
            })()
            """) as? [String: Any])
            #expect(standaloneDiagram["modalOverflowX"] as? Bool == false)
            #expect(try #require(standaloneDiagram["scrollW"] as? Double) > (try #require(standaloneDiagram["clientW"] as? Double)) + 50)
            #expect(try #require(standaloneDiagram["imgW"] as? Double) > (try #require(standaloneDiagram["clientW"] as? Double)) + 50)
            #expect(try #require(standaloneDiagram["scrolledX"] as? Double) >= 150)
            // F07 preserved path: clicking diagram image still activates .expanded-image lightbox fitted to viewport.
            _ = try await web.evaluateJavaScript("document.querySelector('dialog.resource-modal .diagram img').click();true")
            #expect(try await bool(web, "document.querySelector('dialog.resource-modal .diagram img').classList.contains('expanded-image') && document.querySelector('dialog.resource-modal .diagram img').getBoundingClientRect().width<=innerWidth"))
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));true")
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")

            // F07 sibling: Wide Mermaid diagram inside expanded Markdown preview also scrolls horizontally without overflowing modal.
            _ = try await web.evaluateJavaScript("document.querySelector('.markdown-card .open-document').click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .markdown-diagram')")
            let mdDiagram = try #require(try await web.evaluateJavaScript("""
            (() => {
              const modal = document.querySelector('dialog.resource-modal');
              const box = modal.querySelector('.markdown-diagram');
              const img = box.querySelector('img');
              box.scrollLeft = 220;
              return {
                modalOverflowX: modal.scrollWidth > modal.clientWidth + 1,
                scrollW: box.scrollWidth,
                clientW: box.clientWidth,
                imgW: img.getBoundingClientRect().width,
                scrolledX: box.scrollLeft,
              };
            })()
            """) as? [String: Any])
            #expect(mdDiagram["modalOverflowX"] as? Bool == false)
            #expect(try #require(mdDiagram["scrollW"] as? Double) > (try #require(mdDiagram["clientW"] as? Double)) + 50)
            #expect(try #require(mdDiagram["imgW"] as? Double) > (try #require(mdDiagram["clientW"] as? Double)) + 50)
            #expect(try #require(mdDiagram["scrolledX"] as? Double) >= 150)
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
        }

        @Test
        func restoredHistoryPositionKeepsKeyboardFocusAfterEnterOpenAndClose() async throws {
            _ = NSApplication.shared
            let renderer = RichChatRenderer()
            renderer.plainReplies = true
            let msg1 = UUID(), msg2 = UUID(), msg3 = UUID()
            renderer.htmlLoader = { _, _ in
                Data("<div style='height:700px'>Restored HTML preview</div>".utf8)
            }
            renderer.markdownLoader = { _, _ in
                Data(("# Restored Markdown\n\n" + String(repeating: "Markdown body paragraph.\n\n", count: 14)).utf8)
            }
            let filler = String(repeating: "Earlier history paragraph to give scrollable height.\n\n", count: 18)
            let messages: [RichChatMessage] = [
                .init(id: msg1, text: "Earlier", answer: filler),
                .init(id: msg2, text: "Restored target", answer: "<repo:restored.html>\n\n<repo:restored.md>"),
                .init(id: msg3, text: "Later", answer: filler),
            ]
            renderer.update(
                messages: messages,
                title: "Agent",
                dark: false,
                scrollKey: "conv:restored",
                initialScrollPosition: ChatScrollPosition(follow: false, anchorMessageID: msg2, anchorOffsetTop: 0, scrollY: 400),
                defaultFollow: false
            )
            renderer.start()
            let web = try #require(renderer.webView), window = mount(web)
            window.setContentSize(.init(width: 680, height: 700))
            defer {
                renderer.stop()
                window.close()
            }
            try await wait(web, "document.querySelector('.html-card iframe[title=\"Interactive HTML preview\"]')!==null && document.querySelector('.markdown-card .open-document')!==null && Math.abs(document.querySelectorAll('article')[1].getBoundingClientRect().top)<8")
            #expect(try await bool(web, "!document.getElementById('latest').hidden"))

            // Without scrolling (so pendingRestore remains active), focus HTML overlay, activate with Enter, and close with Escape.
            _ = try await web.evaluateJavaScript("""
            (() => {
              const btn = document.querySelector('.html-card .open-webpage');
              btn.focus({preventScroll:true});
              window.restoredHtmlOrigin = btn;
              btn.dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', bubbles:true, cancelable:true}));
              btn.click();
            })()
            """)
            try await wait(web, "!!document.querySelector('dialog.resource-modal .html-card')")
            _ = try await web.evaluateJavaScript("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
            #expect(try await bool(web, "document.activeElement===window.restoredHtmlOrigin && !window.restoredHtmlOrigin.hidden && Math.abs(document.querySelectorAll('article')[1].getBoundingClientRect().top)<8 && !document.getElementById('latest').hidden"))

            // Same under active pendingRestore for Markdown overlay, closing via Done button.
            _ = try await web.evaluateJavaScript("""
            (() => {
              const btn = document.querySelector('.markdown-card .open-document');
              btn.focus({preventScroll:true});
              window.restoredMdOrigin = btn;
              btn.dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', bubbles:true, cancelable:true}));
              btn.click();
            })()
            """)
            try await wait(web, "!!document.querySelector('dialog.resource-modal .markdown-card')")
            _ = try await web.evaluateJavaScript("document.querySelector('.resource-modal .resource-header button').click();true")
            try await wait(web, "!document.querySelector('dialog.resource-modal')")
            #expect(try await bool(web, "document.activeElement===window.restoredMdOrigin && !window.restoredMdOrigin.hidden && Math.abs(document.querySelectorAll('article')[1].getBoundingClientRect().top)<8 && !document.getElementById('latest').hidden"))

            // Cross-session switch while modal is open still blocks stale focus restoration and honors new session scroll restore.
            _ = try await web.evaluateJavaScript("window.restoredHtmlOrigin.focus({preventScroll:true});window.restoredHtmlOrigin.click();true")
            try await wait(web, "!!document.querySelector('dialog.resource-modal .html-card')")
            let otherMessages = (1...5).map { RichChatMessage(id: UUID(), text: "Other \($0)", answer: filler) }
            renderer.update(
                messages: otherMessages,
                title: "Agent Other",
                dark: false,
                scrollKey: "conv:other",
                initialScrollPosition: ChatScrollPosition(follow: false, anchorMessageID: nil, anchorOffsetTop: 0, scrollY: 220),
                defaultFollow: false
            )
            try await wait(web, "document.body.textContent.includes('Other 1') && !document.querySelector('dialog.resource-modal')")
            try await Task.sleep(for: .milliseconds(100))
            let otherScrollY = try #require(try await web.evaluateJavaScript("window.scrollY") as? Double)
            #expect(abs(otherScrollY - 220) < 6)
            #expect(try await bool(web, "document.activeElement!==window.restoredHtmlOrigin && !document.getElementById('latest').hidden"))
        }

        final private class MultiFrameObserver: NSObject, WKScriptMessageHandler {
            var frames: [String: WKFrameInfo] = [:]
            func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
                if !message.frameInfo.isMainFrame, let id = message.body as? String {
                    frames[id] = message.frameInfo
                }
            }
        }

        private func smallPNG() throws -> Data {
            let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let blue = NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1)
            for y in 0..<16 {
                for x in 0..<16 {
                    image.setColor(blue, atX: x, y: y)
                }
            }
            return try #require(image.representation(using: .png, properties: [:]))
        }

        private func mount(_ web: NSView) -> NSWindow {
            let window = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 680, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = web
            window.orderBack(nil)
            return window
        }

        private func saveEvidence(_ web: WKWebView, name: String) async throws {
            guard let path = ProcessInfo.processInfo.environment["CTRLX_ORBIE_RENDER_EVIDENCE_DIR"] else { return }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try await Task.sleep(for: .milliseconds(100))
            let image = try await web.takeSnapshot(configuration: nil)
            let tiff = try #require(image.tiffRepresentation)
            let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
            try png.write(to: url.appendingPathComponent(name))
        }

        private func bool(_ web: WKWebView, _ expression: String) async throws -> Bool {
            try await web.evaluateJavaScript(expression) as? Bool == true
        }

        private func wait(_ web: WKWebView, _ expression: String) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline {
                if (try? await bool(web, expression)) == true {
                    return
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            Issue.record("Conversation did not render: \(expression)")
        }
    }
#endif
