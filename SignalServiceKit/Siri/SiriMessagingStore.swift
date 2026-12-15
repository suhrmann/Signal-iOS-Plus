//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Data access for the Siri / CarPlay messaging intents.
///
/// Lives in SignalServiceKit so it can use module-internal helpers
/// (`notificationPreviewText`, `hasPendingMessageRequest`, …). The public
/// surface deliberately uses only plain value types, no Intents types, so
/// SignalServiceKit does not need to re-export the Intents framework.
public enum SiriMessagingStore {

    // MARK: - Types

    public struct Conversation: Sendable, Equatable {
        public let threadUniqueId: String
        public let displayName: String
        public let isGroup: Bool
    }

    public struct UnreadMessage: Sendable {
        public let messageUniqueId: String
        public let conversation: Conversation
        /// Sender's display name, or `nil` if the user's notification
        /// settings hide sender names.
        public let senderName: String?
        /// Stable handle for the sender (ACI/PNI string or E164), if known.
        public let senderHandle: String?
        public let senderHandleIsPhoneNumber: Bool
        public let text: String
        public let dateSent: Date
    }

    public enum SendError: Error {
        case notRegistered
        case conversationNotFound
        case cannotSendToConversation
        case emptyText
    }

    /// Upper bound for name matching, so a huge chat list cannot stall Siri.
    private static let maxThreadsToScanForNames = 1000

    // MARK: - State

    public static func isRegistered() -> Bool {
        DependenciesBridge.shared.tsAccountManager.registrationStateWithMaybeSneakyTransaction.isRegistered
    }

    // MARK: - Conversation lookup

    public static func conversation(threadUniqueId: String) -> Conversation? {
        SSKEnvironment.shared.databaseStorageRef.read { tx -> Conversation? in
            guard let thread = TSThread.fetchViaCache(uniqueId: threadUniqueId, transaction: tx) else {
                return nil
            }
            return makeConversation(thread: thread, tx: tx)
        }
    }

    /// Finds 1:1 conversations for a person handed to us by Siri.
    ///
    /// Order of attempts:
    /// 1. `customIdentifier` set by us earlier (= thread unique id).
    /// 2. Handle that is a Signal service id (we donate those for
    ///    phone-number-less contacts).
    /// 3. Handle that parses as a phone number (from the system Contacts).
    /// 4. Display name match against existing chats.
    public static func findConversations(
        customIdentifier: String?,
        handle: String?,
        displayName: String?,
    ) -> [Conversation] {
        SSKEnvironment.shared.databaseStorageRef.read { tx -> [Conversation] in
            if
                let customIdentifier,
                let thread = TSThread.fetchViaCache(uniqueId: customIdentifier, transaction: tx),
                let conversation = makeConversation(thread: thread, tx: tx)
            {
                return [conversation]
            }

            if let handle = handle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
                let serviceIdAddress = SignalServiceAddress.legacyAddress(serviceIdString: handle, phoneNumber: nil)
                if
                    serviceIdAddress.isValid,
                    let thread = ContactThreadFinder().contactThread(for: serviceIdAddress, tx: tx),
                    let conversation = makeConversation(thread: thread, tx: tx)
                {
                    return [conversation]
                }

                if let phoneNumber = SSKEnvironment.shared.phoneNumberUtilRef.parsePhoneNumber(userSpecifiedText: handle) {
                    let phoneAddress = SignalServiceAddress.legacyAddress(serviceIdString: nil, phoneNumber: phoneNumber.e164)
                    if
                        let thread = ContactThreadFinder().contactThread(for: phoneAddress, tx: tx),
                        let conversation = makeConversation(thread: thread, tx: tx)
                    {
                        return [conversation]
                    }
                }
            }

            guard let displayName = displayName?.nilIfEmpty else {
                return []
            }
            return matchConversations(byName: displayName, groupsOnly: false, tx: tx)
        }
    }

    public static func findGroupConversations(named name: String) -> [Conversation] {
        SSKEnvironment.shared.databaseStorageRef.read { tx -> [Conversation] in
            matchConversations(byName: name, groupsOnly: true, tx: tx)
        }
    }

    // MARK: - Fetching

    /// Pulls pending messages from the server before Siri reads them.
    ///
    /// Third-party builds receive no APNs pushes from Signal's servers (pushes
    /// only work with Signal's own signing certificate), so without this the
    /// local database is only as fresh as the last time the app ran.
    /// Same sequence as `MessageFetchBGRefreshTask`, with a shorter timeout
    /// because Siri does not wait long.
    public static func fetchPendingMessages(timeoutSeconds: TimeInterval) async {
        let fetcher = DependenciesBridge.shared.backgroundMessageFetcherFactory.buildFetcher()
        do {
            try await withCooperativeTimeout(seconds: timeoutSeconds) {
                await fetcher.start()
                try await fetcher.waitForFetchingProcessingAndSideEffects()
            }
        } catch {
            Logger.warn("Siri: message fetch incomplete: \(error)")
        }
        await fetcher.stopAndWaitBeforeSuspending()
    }

    // MARK: - Reading

    /// Unread incoming messages, oldest first within each chat, most recently
    /// active chats first.
    ///
    /// - Parameter threadUniqueIds: Restrict to these chats. `nil` means all
    ///   unread, non-muted chats.
    public static func unreadMessages(threadUniqueIds: [String]?, limit: Int) -> [UnreadMessage] {
        SSKEnvironment.shared.databaseStorageRef.read { tx -> [UnreadMessage] in
            let explicitlyRequested = threadUniqueIds != nil
            let candidateIds = threadUniqueIds ?? ThreadFinder().visibleInboxThreadUniqueIds(
                filteredBy: .unread,
                transaction: tx,
            )

            let previewType = DependenciesBridge.shared.notificationPreferencesManager.previewType(tx: tx)
            let contactManager = SSKEnvironment.shared.contactManagerRef

            var result = [UnreadMessage]()
            for threadUniqueId in candidateIds {
                guard result.count < limit else { break }
                guard
                    let thread = TSThread.fetchViaCache(uniqueId: threadUniqueId, transaction: tx),
                    let conversation = makeConversation(thread: thread, tx: tx)
                else {
                    continue
                }
                // Muted chats are only read when the user asks for them by name.
                if thread.isMuted, !explicitlyRequested { continue }
                if thread.hasPendingMessageRequest(transaction: tx) { continue }

                var cursor = InteractionFinder(threadUniqueId: threadUniqueId).fetchAllUnreadMessages(transaction: tx)
                do {
                    while result.count < limit, let readTracking = try cursor.next() {
                        guard let message = readTracking as? TSIncomingMessage else { continue }
                        // Group story replies belong to a story, not to the chat.
                        if message.isGroupStoryReply { continue }

                        let senderAddress = message.authorAddress
                        let senderName: String?
                        let text: String
                        switch previewType {
                        case .namePreview:
                            senderName = contactManager.displayName(for: senderAddress, tx: tx).resolvedValue()
                            text = message.notificationPreviewText(tx)
                        case .nameNoPreview:
                            senderName = contactManager.displayName(for: senderAddress, tx: tx).resolvedValue()
                            text = NotificationStrings.genericIncomingMessageNotification
                        case .noNameNoPreview:
                            senderName = nil
                            text = NotificationStrings.genericIncomingMessageNotification
                        }
                        guard !text.isEmpty else { continue }

                        let senderHandle: String?
                        let senderHandleIsPhoneNumber: Bool
                        if let phoneNumber = senderAddress.phoneNumber {
                            senderHandle = phoneNumber
                            senderHandleIsPhoneNumber = true
                        } else {
                            senderHandle = senderAddress.serviceIdUppercaseString
                            senderHandleIsPhoneNumber = false
                        }

                        result.append(UnreadMessage(
                            messageUniqueId: message.uniqueId,
                            conversation: conversation,
                            senderName: senderName,
                            senderHandle: previewType == .noNameNoPreview ? nil : senderHandle,
                            senderHandleIsPhoneNumber: senderHandleIsPhoneNumber,
                            text: text,
                            dateSent: Date(millisecondsSince1970: message.timestamp),
                        ))
                    }
                } catch {
                    Logger.warn("Siri: failed to enumerate unread messages: \(error)")
                }
            }
            return result
        }
    }

    /// Marks the given messages, and everything older in the same chats, as
    /// read. Sends read receipts like reading in the app does.
    ///
    /// - Returns: Number of message ids that could be resolved.
    @discardableResult
    public static func markAsRead(messageUniqueIds: [String]) async -> Int {
        struct Target {
            let thread: TSThread
            var maxSortId: UInt64
            let hasPendingMessageRequest: Bool
        }

        let targets = SSKEnvironment.shared.databaseStorageRef.read { tx -> [String: Target] in
            var targets = [String: Target]()
            for messageUniqueId in messageUniqueIds {
                guard
                    let interaction = TSInteraction.fetchViaCache(uniqueId: messageUniqueId, transaction: tx),
                    let thread = TSThread.fetchViaCache(uniqueId: interaction.uniqueThreadId, transaction: tx)
                else {
                    continue
                }
                if var existing = targets[thread.uniqueId] {
                    existing.maxSortId = max(existing.maxSortId, interaction.sortId)
                    targets[thread.uniqueId] = existing
                } else {
                    targets[thread.uniqueId] = Target(
                        thread: thread,
                        maxSortId: interaction.sortId,
                        hasPendingMessageRequest: thread.hasPendingMessageRequest(transaction: tx),
                    )
                }
            }
            return targets
        }

        let receiptManager = SSKEnvironment.shared.receiptManagerRef
        for target in targets.values {
            await receiptManager.markAsReadLocally(
                beforeSortId: target.maxSortId,
                thread: target.thread,
                hasPendingMessageRequest: target.hasPendingMessageRequest,
            )
        }
        return targets.count
    }

    // MARK: - Sending

    /// Sends a plain text message. Same pipeline as "Reply" on a notification
    /// (`NotificationActionHandler.reply`), minus the quote. In an extension,
    /// call it inside `withServerConnection`.
    public static func sendText(_ text: String, threadUniqueId: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SendError.emptyText }
        guard isRegistered() else { throw SendError.notRegistered }

        let databaseStorage = SSKEnvironment.shared.databaseStorageRef
        let thread = try databaseStorage.read { tx throws -> TSThread in
            guard let thread = TSThread.fetchViaCache(uniqueId: threadUniqueId, transaction: tx) else {
                throw SendError.conversationNotFound
            }
            guard
                thread is TSContactThread || thread is TSGroupThread,
                thread.canSendChatMessagesToThread(),
                !SSKEnvironment.shared.blockingManagerRef.isThreadBlocked(thread, transaction: tx),
                // Replying would implicitly accept a message request.
                !thread.hasPendingMessageRequest(transaction: tx)
            else {
                throw SendError.cannotSendToConversation
            }
            return thread
        }

        let messageBody = try await DependenciesBridge.shared.attachmentContentValidator
            .prepareOversizeTextIfNeeded(MessageBody(text: trimmed, ranges: .empty))

        do {
            try await databaseStorage.awaitableWrite { tx in
                let builder: TSOutgoingMessageBuilder = .withDefaultValues(thread: thread)
                builder.setMessageBody(messageBody)

                let dmConfigurationStore = DependenciesBridge.shared.disappearingMessagesConfigurationStore
                let dmConfig = dmConfigurationStore.fetchOrBuildDefault(for: .thread(thread), tx: tx)
                builder.expiresInSeconds = dmConfig.durationSeconds
                builder.expireTimerVersion = NSNumber(value: dmConfig.timerVersion)

                let unpreparedMessage = UnpreparedOutgoingMessage.forMessage(
                    TSOutgoingMessage(
                        outgoingMessageWith: builder,
                        additionalRecipients: [],
                        explicitRecipients: [],
                        skippedRecipients: [],
                        transaction: tx,
                    ),
                    body: messageBody,
                )
                let preparedMessage = try unpreparedMessage.prepare(tx: tx)
                return ThreadUtil.enqueueMessagePromise(message: preparedMessage, transaction: tx)
            }.awaitableWithUncooperativeCancellationHandling()
        } catch {
            Logger.warn("Siri: failed to send message: \(error)")
            SSKEnvironment.shared.notificationPresenterRef.notifyUserOfFailedSend(inThread: thread)
            throw error
        }
    }

    // MARK: - Server connection

    /// Runs `body` with the server connection held open, then closes it and
    /// **waits** until it is closed.
    ///
    /// Extensions don't keep a connection open: without one, a send waits for
    /// a socket that never opens and lands in the retry loop (the share
    /// extension requests one for the same reason). Waiting for the disconnect
    /// matters just as much: iOS suspends the extension as soon as Siri has its
    /// answer, and a suspended process still holding the connection lock
    /// blocks the main app's connection until iOS kills it (slow app launch).
    /// The NSE does the same in `BackgroundMessageFetcher.stopAndWaitBeforeSuspending`.
    public static func withServerConnection<T>(_ body: () async throws -> T) async throws -> T {
        let chatConnectionManager = DependenciesBridge.shared.chatConnectionManager
        let connectionTokens = chatConnectionManager.requestConnections()
        let result: Result<T, Error>
        do {
            result = .success(try await body())
        } catch {
            result = .failure(error)
        }
        connectionTokens.forEach { $0.releaseConnection() }
        await chatConnectionManager.waitForDisconnectIfClosed()
        return try result.get()
    }

    // MARK: - Helpers

    private static func makeConversation(thread: TSThread, tx: DBReadTransaction) -> Conversation? {
        switch thread {
        case let groupThread as TSGroupThread:
            return Conversation(
                threadUniqueId: groupThread.uniqueId,
                displayName: groupThread.groupNameOrDefault,
                isGroup: true,
            )
        case let contactThread as TSContactThread:
            let name = SSKEnvironment.shared.contactManagerRef
                .displayName(for: contactThread.contactAddress, tx: tx)
                .resolvedValue()
            return Conversation(threadUniqueId: contactThread.uniqueId, displayName: name, isGroup: false)
        default:
            // Story threads, release notes, …
            return nil
        }
    }

    private static func normalize(_ string: String) -> String {
        string
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Exact (normalized) name matches win; otherwise every word of the query
    /// must be a prefix of some word of the chat name ("max" → "Max Mustermann").
    private static func matchConversations(byName query: String, groupsOnly: Bool, tx: DBReadTransaction) -> [Conversation] {
        let normalizedQuery = normalize(query)
        guard !normalizedQuery.isEmpty else { return [] }
        let queryWords = normalizedQuery.split(whereSeparator: \.isWhitespace)

        var exact = [Conversation]()
        var partial = [Conversation]()
        let threadIds = ThreadFinder().visibleInboxThreadUniqueIds(transaction: tx).prefix(maxThreadsToScanForNames)
        for threadUniqueId in threadIds {
            guard
                let thread = TSThread.fetchViaCache(uniqueId: threadUniqueId, transaction: tx),
                let conversation = makeConversation(thread: thread, tx: tx),
                !groupsOnly || conversation.isGroup
            else {
                continue
            }
            let normalizedName = normalize(conversation.displayName)
            if normalizedName == normalizedQuery {
                exact.append(conversation)
                continue
            }
            let nameWords = normalizedName.split(whereSeparator: \.isWhitespace)
            let allWordsMatch = queryWords.allSatisfy { queryWord in
                nameWords.contains { $0.hasPrefix(queryWord) }
            }
            if allWordsMatch {
                partial.append(conversation)
            }
        }
        return exact.isEmpty ? partial : exact
    }
}
