import CtrlxNetworking
import Foundation

/// File I/O is bounded but must not hold up the WebSocket's next keyboard frame.
@MainActor
final package class FileBrowserCommandQueue {
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private let limit: Int
    package init(limit: Int = FileBrowserLimits.maximumConcurrentRequests) {
        self.limit = limit
    }

    @discardableResult
    package func enqueue(
        _ command: CommandMessage,
        execute: @escaping @MainActor (CommandMessage) async -> CommandResponseMessage?,
        reply: @escaping @MainActor (CommandResponseMessage) async -> Void
    ) -> Bool {
        guard tasks.count < limit, tasks[command.id] == nil else { return false }
        tasks[command.id] = Task { [weak self] in
            let response = await execute(command)
            self?.tasks.removeValue(forKey: command.id)
            guard !Task.isCancelled, let response else { return }
            await reply(response)
        }
        return true
    }

    package func cancelAll() {
        for task in tasks.values {
            task.cancel()
        }
        tasks.removeAll()
    }
}

/// Isolated, bounded queue for read-only `.listSessionDirectories` lookups.
/// Coalesces duplicate in-flight queries for the same path and cancels expired
/// waits on `deadline` so hung mounts cannot exhaust shared `fileRequests` slots.
@MainActor
final package class DirectoryListingCommandQueue {
    private struct Key: Hashable {
        package let path: String
        package let includeHidden: Bool
    }

    private struct Waiter {
        package let commandID: UUID
        package let reply: @MainActor (CommandResponseMessage) async -> Void
        package var deadlineTask: Task<Void, Never>?
    }

    private struct Entry {
        package let token: UUID
        package var workTask: Task<Void, Never>?
        package var waiters: [Waiter]
    }

    private var entries: [Key: Entry] = [:]
    private let limit: Int
    private let maxWaitersPerKey: Int

    package init(limit: Int = 4, maxWaitersPerKey: Int = 8) {
        self.limit = max(1, limit)
        self.maxWaitersPerKey = max(1, maxWaitersPerKey)
    }

    package var activeSlotCount: Int {
        entries.count
    }

    @discardableResult
    package func enqueue(
        _ command: CommandMessage,
        spec: ListRoomDirectories,
        deadline: ContinuousClock.Instant?,
        execute: @escaping @MainActor (CommandMessage) async -> CommandResponseMessage?,
        reply: @escaping @MainActor (CommandResponseMessage) async -> Void
    ) -> Bool {
        if let deadline, ContinuousClock.now >= deadline {
            return true
        }
        let key = Key(path: spec.path, includeHidden: spec.includeHidden)
        if var existing = entries[key] {
            guard
                !existing.waiters.contains(where: { $0.commandID == command.id }),
                existing.waiters.count < maxWaitersPerKey
            else {
                return false
            }
            let waiter = makeWaiter(
                commandID: command.id,
                key: key,
                token: existing.token,
                deadline: deadline,
                reply: reply
            )
            existing.waiters.append(waiter)
            entries[key] = existing
            return true
        }
        guard entries.count < limit else {
            return false
        }
        let token = UUID()
        let waiter = makeWaiter(
            commandID: command.id,
            key: key,
            token: token,
            deadline: deadline,
            reply: reply
        )
        var entry = Entry(token: token, workTask: nil, waiters: [waiter])
        entry.workTask = Task { [weak self] in
            let response = await execute(command)
            await self?.finish(key: key, token: token, response: response)
        }
        entries[key] = entry
        return true
    }

    package func cancelAll() {
        for entry in entries.values {
            entry.workTask?.cancel()
            for waiter in entry.waiters {
                waiter.deadlineTask?.cancel()
            }
        }
        entries.removeAll()
    }

    private func makeWaiter(
        commandID: UUID,
        key: Key,
        token: UUID,
        deadline: ContinuousClock.Instant?,
        reply: @escaping @MainActor (CommandResponseMessage) async -> Void
    ) -> Waiter {
        let deadlineTask: Task<Void, Never>? = deadline.map { deadline in
            Task { [weak self] in
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining > .zero {
                    try? await Task.sleep(for: remaining)
                }
                guard !Task.isCancelled else { return }
                self?.expireWaiter(commandID: commandID, key: key, token: token)
            }
        }
        return Waiter(commandID: commandID, reply: reply, deadlineTask: deadlineTask)
    }

    private func expireWaiter(commandID: UUID, key: Key, token: UUID) {
        guard var entry = entries[key], entry.token == token else { return }
        guard let index = entry.waiters.firstIndex(where: { $0.commandID == commandID }) else { return }
        entry.waiters.remove(at: index).deadlineTask?.cancel()
        if entry.waiters.isEmpty {
            entries.removeValue(forKey: key)
            entry.workTask?.cancel()
        } else {
            entries[key] = entry
        }
    }

    private func finish(key: Key, token: UUID, response: CommandResponseMessage?) async {
        guard let completed = entries[key], completed.token == token else { return }
        entries.removeValue(forKey: key)
        for waiter in completed.waiters {
            waiter.deadlineTask?.cancel()
        }
        guard !Task.isCancelled, let response else { return }
        for waiter in completed.waiters {
            let targeted = CommandResponseMessage(
                commandId: waiter.commandID,
                success: response.success,
                error: response.error,
                directoryListing: response.directoryListing
            )
            await waiter.reply(targeted)
        }
    }
}
