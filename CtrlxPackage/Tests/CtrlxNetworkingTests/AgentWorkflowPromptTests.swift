import CtrlxNetworking
import Foundation
import Testing

struct AgentWorkflowPromptTests {
    private func definition() -> AgentWorkflowDefinition {
        let nodes = ["Developer", "Review A", "Review B", "Summary"].map {
            AgentWorkflowNode(name: $0, agentInstanceID: UUID(), input: .init(text: "$review-changes\nKeep the skill and these instructions."), allowsFinish: $0 == "Summary")
        }
        return .init(
            name: "Review", hostID: UUID(), nodes: nodes,
            edges: [
                .init(source: nodes[0].id, target: nodes[1].id),
                .init(source: nodes[0].id, target: nodes[2].id),
                .init(source: nodes[2].id, target: nodes[3].id),
                .init(source: nodes[1].id, target: nodes[3].id),
            ],
            entryNodeID: nodes[0].id, initialInput: .init(text: "Fix this issue."), loop: .init(finalNodeID: nodes[3].id)
        )
    }

    @Test
    func executionTextKeepsExactSkillAndCompleteAnswers() {
        let definition = definition()
        let longAnswer = String(repeating: "中文🙂\n", count: 20_000)
        let input = AgentWorkflowPrompt.compose(
            definition: definition, node: definition.nodes[3],
            answers: [.init(role: "Review A", round: 2, text: longAnswer), .init(role: "Review B", round: 2, text: "B's final answer.")],
            invocationReference: "invocation-1"
        )
        #expect(input.text == """
        $review-changes
        Keep the skill and these instructions.

        Initial task:
        Fix this issue.

        Answer from Review A (round 2):
        \(longAnswer)

        Answer from Review B (round 2):
        B's final answer.

        [CtrlX workflow invocation: invocation-1]
        May end workflow: ctrlx workflow finish --invocation invocation-1 --reason "<reason>"
        """)
    }

    @Test
    func previewsUseNodeOrderAndShowOnlyDirectOrPreviousRoundInputs() throws {
        let definition = definition()
        let summary = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[3], round: 1).text
        #expect(try #require(summary.range(of: "Answer from Review A")).lowerBound < #require(summary.range(of: "Answer from Review B")).lowerBound)
        #expect(!summary.contains("Answer from Developer"))
        #expect(summary.contains("<Full output and attachments"))
        #expect(summary.contains("<assigned when this task is created>"))
        let first = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[0], round: 1).text
        let second = AgentWorkflowPrompt.preview(definition: definition, node: definition.nodes[0], round: 2).text
        #expect(!first.contains("Answer from"))
        #expect(second.contains("Answer from Summary (round 1):"))
        #expect(!second.contains("Answer from Review A"))
        #expect(!first.contains("workflow finish"))
        #expect(!first.contains("workflow share"))
        #expect(!first.contains("workflow attachments"))
    }

    @Test
    func onlyEntryReceivesInitialAttachmentsAndSourcesRemainScoped() {
        var definition = definition()
        let initial = UUID(), preset = UUID(), result = UUID()
        definition.initialInput.attachmentIDs = [initial]
        definition.nodes[0].input.attachmentIDs = [preset, initial]
        definition.nodes[3].input.attachmentIDs = [preset]
        let answers: [AgentWorkflowPrompt.Answer] = [.init(role: "Reviewer", round: 1, text: "Done", attachmentIDs: [result, preset])]
        let entry = AgentWorkflowPrompt.compose(definition: definition, node: definition.nodes[0], answers: answers, invocationReference: "id")
        let summary = AgentWorkflowPrompt.compose(definition: definition, node: definition.nodes[3], answers: answers, invocationReference: "id")
        #expect(entry.attachmentIDs == [preset, initial, result])
        #expect(summary.attachmentIDs == [preset, result])
        #expect(!entry.text.contains("ctrlx workflow attachments"))
        #expect(!summary.text.contains("ctrlx workflow attachments"))
    }

    @Test
    func oldInFlightImageCallsKeepTheirOriginalReceiptTextAfterDecoding() throws {
        let input = AgentWorkflowInput(text: "Legacy task\n[CtrlX workflow invocation: id]", attachmentIDs: [UUID()])
        let invocationID = UUID()
        let delivery = AgentWorkflowDelivery(runID: UUID(), round: 1, invocationID: invocationID, toAgentID: UUID(), sources: [], input: input)
        var invocation = AgentWorkflowInvocation(id: invocationID, nodeID: UUID(), round: 1, delivery: delivery, createdAt: Date())
        let legacy = try JSONDecoder().decode(AgentWorkflowInvocation.self, from: JSONEncoder().encode(invocation))
        #expect(legacy.submissionText(pluginID: "codex") == input.text)
        invocation.nativeImageNumbers = [3]
        let native = try JSONDecoder().decode(AgentWorkflowInvocation.self, from: JSONEncoder().encode(invocation))
        #expect(native.submissionText(pluginID: "codex") == "[Image #3] " + input.text)
    }

    @Test(arguments: ["codex", "claude-code"])
    func nativeImagesHaveExactProviderReceiptText(plugin: String) {
        let text = "$skill\nTask\n[CtrlX workflow invocation: exact-id]"
        let input = AgentWorkflowInput(text: text, attachmentIDs: [UUID(), UUID()])
        #expect(AgentWorkflowPrompt.submittedText(input, pluginID: plugin, imageNumbers: [3, 5]) == "[Image #3] [Image #5]" + (plugin == "codex" ? " " : "") + text)
        #expect(AgentWorkflowPrompt.submittedText(.init(text: text), pluginID: plugin, imageNumbers: []) == text)
    }

    @Test
    func contentCombinesExactMaterialWithoutInjectingAgentCommands() {
        let initial = UUID(), preset = UUID(), shared = UUID()
        let node = AgentWorkflowNode(name: "Brief", content: .init(text: "$review-changes\nKeep this exact.\n", attachmentIDs: [preset]))
        let definition = AgentWorkflowDefinition(
            name: "Content",
            hostID: UUID(),
            nodes: [node],
            edges: [],
            entryNodeID: node.id,
            initialInput: .init(text: "Original task", attachmentIDs: [initial])
        )
        let input = AgentWorkflowPrompt.compose(
            definition: definition,
            node: node,
            answers: [.init(role: "Review", round: 1, text: "中文🙂\nFull answer", attachmentIDs: [shared, preset])],
            invocationReference: "must-not-be-injected"
        )
        #expect(input.text == "$review-changes\nKeep this exact.\n\n\nInitial task:\nOriginal task\n\nOutput from Review (round 1):\n中文🙂\nFull answer")
        #expect(input.attachmentIDs == [preset, initial, shared])
        #expect(!input.text.contains("ctrlx workflow"))
        #expect(!input.text.contains("must-not-be-injected"))
        let preview = AgentWorkflowPrompt.preview(definition: definition, node: node, round: 1)
        #expect(preview.attachmentIDs == [preset, initial])
        #expect(!preview.text.contains("assigned when"))
    }

    @Test
    func firstRoundOnlyScopeIncludesInitialTaskAndImagesOnlyOnRoundOne() {
        let image = UUID()
        let dev = AgentWorkflowNode(name: "Fix", agentInstanceID: UUID(), input: .init(text: "Fix bug"), initialTask: .textAndAttachments)
        let review = AgentWorkflowNode(name: "Review", agentInstanceID: UUID(), input: .init(text: "Review fix"), initialTask: .textAndAttachments, initialTaskScope: .firstRoundOnly)
        let definition = AgentWorkflowDefinition(
            name: "Scoped", hostID: UUID(), nodes: [dev, review],
            edges: [.init(source: dev.id, target: review.id)],
            entryNodeID: dev.id, initialInput: .init(text: "Bug details", attachmentIDs: [image]),
            loop: .init(finalNodeID: review.id, maximumRounds: 3, entryNodeID: review.id)
        )
        let r1 = AgentWorkflowPrompt.preview(definition: definition, node: review, round: 1)
        let r2 = AgentWorkflowPrompt.preview(definition: definition, node: review, round: 2)
        #expect(r1.text.contains("Initial task:\nBug details") && r1.attachmentIDs == [image])
        #expect(!r2.text.contains("Initial task:") && r2.attachmentIDs.isEmpty)
    }

    @Test
    func candidateParserAcceptsRawOrSingleFencedJsonAndRejectsAmbiguousProse() throws {
        let hash = String(repeating: "a", count: 64)
        let commit = String(repeating: "b", count: 40)
        let json = """
        {"target":"prod","commit":"\(commit)","artifacts":[{"path":"dist/app.zip","sha256":"\(hash)"}],"evidence":"tested","risk":"low","rollback":"revert"}
        """
        let raw = try AgentWorkflowCandidate.parse(from: json)
        let fenced = try AgentWorkflowCandidate.parse(from: "```json\n\(json)\n```")
        let bareFenced = try AgentWorkflowCandidate.parse(from: "```\n\(json)\n```")
        #expect(raw == fenced && raw == bareFenced)
        #expect(throws: AgentWorkflowError.self) {
            try AgentWorkflowCandidate.parse(from: "Here is the manifest:\n```json\n\(json)\n```")
        }
        let proposal = "Action: Publish once\nPublish.\n\nAuthorize.\n\nOutput from Verify candidate (round 1):\n```json\n\(json)\n```\n\nInitial task:\nRelease 1.0"
        #expect(AgentWorkflowCandidate.extract(fromProposal: proposal) == raw)
        let sections = try #require(AgentWorkflowCandidate.extractProposal(from: proposal))
        #expect(sections.action == "Action: Publish once\nPublish.\n\nAuthorize.")
        #expect(sections.candidate == raw)
        #expect(sections.initialTask == "Release 1.0")
    }

    @Test
    func togglingApprovalArtifactVerificationAlignsTemplatesAndInjectsSchemaForCustomPrompts() throws {
        var draft = try AgentWorkflowScenario.release.definition(hostID: UUID(), publish: true, requiresArtifacts: false)
        let verifyID = draft.nodes[2].id
        let gateID = draft.nodes[3].id
        #expect(draft.approvalArtifactPromptNotice(for: gateID) == nil)
        #expect(!draft.nodes[2].input.text.contains("\"artifacts\""))

        // Toggling ON updates unmodified Release template prompts.
        draft.setRequiresArtifacts(true, for: gateID)
        #expect(draft.nodes[3].requiresArtifacts == true)
        #expect(draft.nodes[2].input.text == AgentWorkflowScenario.releaseVerifyPrompt(requiresArtifacts: true))
        #expect(draft.nodes[3].input.text == AgentWorkflowScenario.releaseApprovalPrompt(requiresArtifacts: true))
        #expect(draft.nodes[4].input.text == AgentWorkflowScenario.releasePublishPrompt(requiresArtifacts: true))
        #expect(draft.approvalArtifactPromptNotice(for: gateID) == nil)

        // Built-in Release template does not duplicate the JSON schema when composed.
        draft.setRequiresArtifacts(true, for: gateID)
        let defaultVerifyNode = try #require(draft.nodes.first { $0.id == verifyID })
        let defaultComposed = AgentWorkflowPrompt.compose(
            definition: draft,
            node: defaultVerifyNode,
            answers: [],
            invocationReference: "inv-default",
            publisherWorkingDirectory: "/work/repo"
        )
        #expect(defaultComposed.text.contains("Publisher working directory (for relative artifact paths and Git HEAD): /work/repo"))
        #expect(!defaultComposed.text.contains("Host artifact verification is enabled."))

        // Toggling OFF restores non-artifact template prompts.
        draft.setRequiresArtifacts(false, for: gateID)
        #expect(draft.nodes[3].requiresArtifacts == false)
        #expect(draft.nodes[2].input.text == AgentWorkflowScenario.releaseVerifyPrompt(requiresArtifacts: false))
        #expect(draft.nodes[3].input.text == AgentWorkflowScenario.releaseApprovalPrompt(requiresArtifacts: false))
        #expect(draft.nodes[4].input.text == AgentWorkflowScenario.releasePublishPrompt(requiresArtifacts: false))
        #expect(draft.approvalArtifactPromptNotice(for: gateID) == nil)

        // Custom upstream prompts are never overwritten, and turning verification ON always injects
        // the authoritative schema — even if the custom text already mentions `"artifacts"`.
        draft.nodes[2].input.text = "Return sha256 digests and \"artifacts\" JSON."
        let warningNotice = try #require(draft.approvalArtifactPromptNotice(for: gateID))
        #expect(warningNotice.isWarning)
        let nonArtifactVerify = try #require(draft.nodes.first { $0.id == verifyID })
        let nonArtifactComposed = AgentWorkflowPrompt.compose(
            definition: draft,
            node: nonArtifactVerify,
            answers: [],
            invocationReference: "inv-off",
            publisherWorkingDirectory: nil
        )
        #expect(!nonArtifactComposed.text.contains("Host artifact verification is enabled."))

        draft.setRequiresArtifacts(true, for: gateID)
        #expect(draft.nodes[2].input.text == "Return sha256 digests and \"artifacts\" JSON.")
        let infoNotice = try #require(draft.approvalArtifactPromptNotice(for: gateID))
        #expect(!infoNotice.isWarning)
        let partialCustomVerify = try #require(draft.nodes.first { $0.id == verifyID })
        let composed = AgentWorkflowPrompt.compose(
            definition: draft,
            node: partialCustomVerify,
            answers: [],
            invocationReference: "inv-on",
            publisherWorkingDirectory: "/work/repo"
        )
        #expect(composed.text.contains("Host artifact verification is enabled."))
        #expect(composed.text.contains("when exiting the loop for approval"))
        #expect(composed.text.contains("\"target\"") && composed.text.contains("\"commit\"") && composed.text.contains("\"rollback\""))
    }

    @Test
    func chainedApprovalPreviewIncludesDownstreamManifestContract() throws {
        let signer = UUID(), publisher = UUID()
        let prepare = AgentWorkflowNode(name: "Prepare", agentInstanceID: signer, input: .init(text: "Build binary"))
        let sign = AgentWorkflowNode(name: "Sign", agentInstanceID: signer, input: .init(text: "Sign binary and record sha256"))
        let publish = AgentWorkflowNode(name: "Publish", agentInstanceID: publisher, input: .init(text: "Publish binary once"))
        var definition = AgentWorkflowDefinition(
            name: "Chained approvals",
            hostID: UUID(),
            nodes: [prepare, sign, publish],
            edges: [
                .init(source: prepare.id, target: sign.id),
                .init(source: sign.id, target: publish.id),
            ],
            entryNodeID: prepare.id
        )
        try definition.insertApproval(before: sign.id)
        try definition.insertApproval(before: publish.id)
        let publishGate = try #require(definition.nodes.first { $0.kind == .approval && definition.approvalAction(for: $0.id)?.id == publish.id })
        definition.setRequiresArtifacts(true, for: publishGate.id)
        try AgentWorkflowWire.validate(definition)

        let signGate = try #require(definition.nodes.first { $0.kind == .approval && definition.approvalAction(for: $0.id)?.id == sign.id })
        let preview = AgentWorkflowPrompt.preview(definition: definition, node: signGate, round: 1)
        #expect(preview.text.contains("Action: Sign"))
        #expect(preview.text.contains("Publisher working directory (for relative artifact paths and Git HEAD): <publisher Agent's working directory>"))
        #expect(preview.text.contains("Host artifact verification is enabled."))
        #expect(preview.text.contains("\"rollback\""))
    }

    @Test
    func workingDirectoryIsInjectedIntoEveryAgentStepWithoutAlteringInitialTaskOrApprovedActions() {
        let devRole = UUID(), reviewerRole = UUID()
        let develop = AgentWorkflowNode(name: "Develop", agentInstanceID: devRole, input: .init(text: "Implement feature"), initialTask: .textAndAttachments)
        let repair = AgentWorkflowNode(name: "Repair", agentInstanceID: devRole, input: .init(text: "Fix findings"), initialTask: .omit)
        let review = AgentWorkflowNode(name: "Review", agentInstanceID: reviewerRole, input: .init(text: "Inspect diff"), initialTask: .omit)
        var definition = AgentWorkflowDefinition(
            name: "Worktree check",
            hostID: UUID(),
            nodes: [develop, review, repair],
            edges: [
                .init(source: develop.id, target: review.id),
                .init(source: review.id, target: repair.id),
            ],
            entryNodeID: develop.id,
            initialInput: .init(text: "Add workspace emphasis"),
            loop: .init(finalNodeID: repair.id, maximumRounds: 3, entryNodeID: review.id)
        )
        definition.participants = [
            .init(agentInstanceID: devRole, name: "Developer"),
            .init(agentInstanceID: reviewerRole, name: "Reviewer"),
        ]
        definition.usesRoles = true
        definition.setLaunchSpec(
            .init(pluginID: "codex", destination: .newRoom, workingDirectory: "/work/reviewer-wt"),
            for: reviewerRole
        )

        // Entry step keeps exact "Initial task:\n" header AND includes Working directory right above invocation footer.
        let entryComposed = AgentWorkflowPrompt.compose(
            definition: definition,
            node: develop,
            answers: [],
            invocationReference: "inv-entry",
            workingDirectory: "/work/dev-wt"
        )
        #expect(entryComposed.text.contains("Initial task:\nAdd workspace emphasis"))
        #expect(entryComposed.text.contains("""
        Working directory (work within this workspace unless explicitly instructed otherwise): /work/dev-wt
        [CtrlX workflow invocation: inv-entry]
        """))

        // Step with initialTask == .omit still includes Working directory on later rounds.
        let repairComposed = AgentWorkflowPrompt.compose(
            definition: definition,
            node: repair,
            answers: [.init(role: "Review", round: 2, text: "Fix P2")],
            invocationReference: "inv-repair",
            round: 2,
            workingDirectory: "/work/dev-wt"
        )
        #expect(!repairComposed.text.contains("Initial task:"))
        #expect(repairComposed.text.contains("Working directory (work within this workspace unless explicitly instructed otherwise): /work/dev-wt"))

        // Nil workingDirectory preserves legacy output without an empty Working directory line.
        let withoutDir = AgentWorkflowPrompt.compose(
            definition: definition,
            node: repair,
            answers: [],
            invocationReference: "inv-nil",
            workingDirectory: nil
        )
        #expect(!withoutDir.text.contains("Working directory"))

        // Preview reflects explicit auto-create working directory or falls back to placeholder.
        let reviewerPreview = AgentWorkflowPrompt.preview(definition: definition, node: review, round: 1)
        #expect(reviewerPreview.text.contains("Working directory (work within this workspace unless explicitly instructed otherwise): /work/reviewer-wt"))
        let devPreview = AgentWorkflowPrompt.preview(definition: definition, node: develop, round: 1)
        #expect(devPreview.text.contains("Working directory (work within this workspace unless explicitly instructed otherwise): <Agent's working directory>"))

        // Approved action exact text must remain byte-for-byte identical whether or not workingDirectory is supplied.
        let approvedText = "Action: Publish\nPublish once."
        let approvedWithDir = AgentWorkflowPrompt.compose(
            definition: definition,
            node: develop,
            answers: [.init(role: "", round: 1, text: approvedText, kind: .approval)],
            invocationReference: "inv-approved",
            workingDirectory: "/work/dev-wt"
        )
        let approvedWithoutDir = AgentWorkflowPrompt.compose(
            definition: definition,
            node: develop,
            answers: [.init(role: "", round: 1, text: approvedText, kind: .approval)],
            invocationReference: "inv-approved",
            workingDirectory: nil
        )
        #expect(approvedWithDir == approvedWithoutDir)
        #expect(!approvedWithDir.text.contains("Working directory"))
    }
}
