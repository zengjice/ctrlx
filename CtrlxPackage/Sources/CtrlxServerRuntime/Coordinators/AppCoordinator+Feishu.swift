#if os(macOS)
    import CtrlxServerCore
    import CtrlxServerWorkflows
    import CtrlxNetworking
    import Foundation

    extension AppCoordinator {
        package func setupFeishu(hostID: UUID, paths: CtrlxPaths) async {
            await feishu?.shutdown()
            let client = FeishuOrbieClient(snapshot: { [weak self] in
                guard let self, let snapshot = try await handleOrbieChat(.init(.snapshot(conversationID: OrbieChatWire.mainConversation, endingAt: nil), expectedHostID: hostID)).snapshot else { throw FeishuError.invalidState }
                return snapshot
            }, send: { [weak self] request in
                guard let self else { throw FeishuError.invalidState }
                return try await handleOrbieChat(request)
            }, read: { [weak self] request in
                guard let self else { throw FeishuError.invalidState }
                return try await feishuReply(request)
            }, stop: { [weak self] request in
                guard let self else { throw FeishuError.invalidState }
                try await stopFeishuRequest(request)
            }, changes: { [weak self] in
                guard let store = self?.agentMessages?.store else { return AsyncStream { $0.finish() } }
                return await store.changes()
            })
            let service = FeishuService(hostID: hostID, file: paths.orbieStateRoot.appendingPathComponent("feishu.json"), orbie: client)
            feishu = service
            await service.start()
        }

        package func stopFeishuRequest(_ request: FeishuRequest) async throws {
            _ = try await feishuReply(request)
            guard
                let store = agentMessages?.store, let record = orbie?.record,
                let live = orbie?.instance,
                let original = try await store.message(request.id) else { throw FeishuError.invalidState }
            let chain = try await store.verifiedRetryChain(of: original)
            guard !chain.failedLink else { throw FeishuError.invalidState }
            let target = chain.latest
            if target.id != original.id {
                guard record.messageIDs.contains(target.id) else { throw FeishuError.invalidState }
            }
            guard
                record.creation?.id == request.creationID,
                orbie?.record?.creation?.id == request.creationID,
                live.workingDirectory == target.instance.workingDirectory else { throw FeishuError.invalidState }
            let authorizedTarget: Bool
            if target.isPending {
                authorizedTarget = live.matchesBinding(target.instance)
            } else if [.failed, .succeeded].contains(target.status), let recovery = target.recovery, recovery.phase == .resending {
                if live.matchesBinding(target.instance) {
                    authorizedTarget = true
                } else if live.matchesConversation(target.instance) {
                    if let retry = try await store.message(recovery.retryMessageID) {
                        authorizedTarget = retry.retryOf == target.id
                            && live.matchesBinding(retry.instance)
                            && live.workingDirectory == retry.instance.workingDirectory
                    } else {
                        authorizedTarget = true
                    }
                } else {
                    authorizedTarget = false
                }
            } else {
                authorizedTarget = false
            }
            guard authorizedTarget else { throw FeishuError.invalidState }
            _ = try await handleOrbieChat(.init(.stop(conversationID: OrbieChatWire.mainConversation, messageID: target.id), expectedHostID: record.hostID, expectedCreationID: request.creationID, expectedInstance: live))
        }

        package func feishuReply(_ request: FeishuRequest) async throws -> FeishuReply {
            guard
                let record = orbie?.record, let store = agentMessages?.store,
                record.hostID == request.instance?.hostID, record.creation?.id == request.creationID,
                record.messageIDs.contains(request.id), let expected = request.instance else { throw FeishuError.invalidState }
            let snapshot = try await store.feishuSnapshot(request.id, ids: record.messageIDs, expected: expected)
            let message = snapshot.message, reports = snapshot.reports
            let summaryPending = snapshot.summaryPending, summaryIssue = snapshot.summaryFailed
            // Recheck after the store awaits. A reset must never route a cached answer to a new binding.
            guard orbie?.record?.creation?.id == request.creationID, orbie?.record?.messageIDs.contains(request.id) == true else { throw FeishuError.invalidState }
            guard orbie?.record?.messageIDs == record.messageIDs else {
                return .init(text: "正在核对原请求及关联汇总，请稍候。", terminal: false)
            }
            var terminal = !message.isPending && !snapshot.recoveryPending && !summaryPending && reports.allSatisfy(\.finished)
            let title: String
            if snapshot.recoveryPending {
                title = "CtrlX 正在核对或恢复原请求，请稍候。"
            } else if snapshot.recoveryFailed {
                title = "自动恢复未完成，请在 CtrlX 检查原请求。"
            } else {
                switch message.status {
                case .pending,
                     .writing,
                     .awaitingAcceptance: title = "CtrlX 已接收，等待 Agent 确认"
                case .running:
                    title = orbie?.instance?.readiness == .awaitingHuman ? "需要你在 CtrlX 中回答或审批" : "Orbie 处理中"
                case .uncertain: title = "结果未确认，请在 CtrlX 查看"
                case .succeeded: title = message.authenticationFailed ? "Agent 需要登录，请在 CtrlX 处理" : message.answer == nil ? "未取得可验证的答复，请在 CtrlX 查看" : "Orbie 已回复"
                case .failed: title = message.authenticationFailed ? "Agent 需要登录，请在 CtrlX 处理" : "执行失败，请在 CtrlX 查看"
                case .cancelled:
                    terminal = true
                    title = "已停止等待，Agent 和委派任务可能仍在运行"
                }
            }
            var text = title
            if !snapshot.recoveryPending, !snapshot.recoveryFailed, !message.authenticationFailed, let answer = message.answer, message.status == .succeeded {
                text += "\n\n" + OrbieAgentCatalog.displayAnswer(answer)
            }
            if !reports.isEmpty {
                let finished = reports.filter(\.finished).count, attention = reports.filter(\.attention).count
                text += "\n\n已委派 \(reports.count) 项，\(finished) 项已结束，\(reports.count - finished) 项进行中，\(attention) 项需要处理。"
                if
                    reports.contains(where: { report in
                        report.waitingOn.map { target in orbiters?.instances.contains(where: { $0.readiness == .awaitingHuman && $0.matchesBinding(target) }) == true } == true
                    }) {
                    text += "\n请在 CtrlX 的对应 Agent 中回答或审批。"
                }
            }
            if summaryPending {
                text += "\n正在等待 Orbie 汇总。"
            }
            if summaryIssue {
                text += "\n汇总未确认，请在 CtrlX 查看委派结果。"
            }
            return .init(text: text, terminal: terminal)
        }
    }
#endif
