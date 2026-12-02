import ConferenceCore
import Foundation

@MainActor final class JitsiChatService: MeetingChatService {
    private weak var adapter: JitsiAdapter?
    let store: ChatStore
    private var approvedChatID: String?
    private var approvedChatTasks: [String: Task<Void, Never>] = [:]
    var onApprovedChatOutcome: ((String, MeetingWorkspaceEvent.Status) -> Void)?

    init(adapter: JitsiAdapter, store: ChatStore) {
        self.adapter = adapter
        self.store = store
    }

    var canRead: Bool { true }
    var canSend: Bool { store.canSend }
    var supportsSending: Bool { true }
    var managesChatStoreSendCallbacks: Bool { true }
    var isReadyToSend: Bool { canSend }
    var observesStoreCaptures: Bool { true }
    var supportsApprovedCorrelation: Bool { true }
    var unavailableReason: String? { store.unavailableReason }

    func setApprovedWorkspaceChatID(_ id: String?) {
        approvedChatID = id
    }

    func send(_ text: String) async throws {
        guard let adapter, adapter.snapshot.phase == .connected else {
            throw MeetingSessionError.unavailable(L("Chat is unavailable before connecting."))
        }
        let id = UUID().uuidString
        store.append(.init(id: id, sender: L("You"), text: text, sentAt: Date(), isOwn: true, delivery: .pending))
        do {
            try await adapter.sendGroupChat(text, stanzaID: id)
            store.setDelivery(.sent, for: id)
        } catch {
            store.setDelivery(.failed, for: id)
            throw error
        }
    }

    func retry(entry: ChatEntry) async throws {
        guard let adapter, adapter.snapshot.phase == .connected else {
            throw MeetingSessionError.notConnected
        }
        do {
            try await adapter.sendGroupChat(entry.text, stanzaID: entry.id)
            store.setDelivery(.sent, for: entry.id)
        } catch {
            store.setDelivery(.failed, for: entry.id)
            throw error
        }
    }

    func sendApproved(_ text: String, id: String, permit: GuestChatDispatchPermit?) async -> MeetingWorkspaceEvent.Status {
        _ = permit
        guard let adapter, adapter.snapshot.phase == .connected else {
            onApprovedChatOutcome?(id, .failed)
            return .failed
        }
        let attempt = adapter.supervisor.generation
        var outcome: MeetingWorkspaceEvent.Status = .cancelled
        let task = Task { @MainActor [weak self, weak adapter] in
            guard let self, let adapter else { return }
            defer { approvedChatTasks[id] = nil }
            guard !Task.isCancelled, adapter.supervisor.generation == attempt, adapter.snapshot.phase == .connected else {
                onApprovedChatOutcome?(id, .cancelled)
                outcome = .cancelled
                return
            }
            do {
                try await adapter.sendGroupChat(text, stanzaID: id)
                onApprovedChatOutcome?(id, .submitted)
                if adapter.supervisor.generation == attempt {
                    store.append(.init(id: id, sender: L("You"), text: text, sentAt: .now, isOwn: true))
                }
                outcome = .submitted
            } catch {
                onApprovedChatOutcome?(id, .unknown)
                outcome = .unknown
            }
        }
        approvedChatTasks[id] = task
        await task.value
        return outcome
    }

    func cancelApprovedOutputs() {
        for task in approvedChatTasks.values { task.cancel() }
    }

    func dispatchFromChatStore(_ text: String) {
        if let id = approvedChatID {
            Task { @MainActor [weak self] in
                _ = await self?.sendApproved(text, id: id, permit: nil)
            }
            return
        }
        guard let adapter, adapter.snapshot.phase == .connected else { return }
        let id = UUID().uuidString
        store.append(.init(id: id, sender: L("You"), text: text, sentAt: Date(), isOwn: true, delivery: .pending))
        retryFromChatStore(id: id, text: text)
    }

    func retryFromChatStore(id: String, text: String) {
        guard let adapter, adapter.snapshot.phase == .connected else { return }
        let attempt = adapter.supervisor.generation
        Task { @MainActor [weak self, weak adapter] in
            do {
                try await adapter?.sendGroupChat(text, stanzaID: id)
                guard let self, let adapter, adapter.supervisor.generation == attempt else { return }
                store.setDelivery(.sent, for: id)
            } catch {
                guard let self, let adapter, adapter.supervisor.generation == attempt else { return }
                store.setDelivery(.failed, for: id)
            }
        }
    }
}

@MainActor final class JitsiReactionService: MeetingReactionService {
    private weak var adapter: JitsiAdapter?

    init(adapter: JitsiAdapter) {
        self.adapter = adapter
    }

    var canSendReactions: Bool {
        adapter?.snapshot.phase == .connected
    }

    var supportsApprovedCorrelation: Bool { true }

    func sendReaction(_ kind: MeetingReaction, approvedID: String?) async throws {
        _ = approvedID
        guard let adapter, adapter.snapshot.phase == .connected else {
            throw MeetingSessionError.unavailable(L("Reactions are unavailable before connecting."))
        }
        try await adapter.sendReaction(kind)
    }
}
