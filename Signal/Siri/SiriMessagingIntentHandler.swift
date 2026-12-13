//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import Intents
import SignalServiceKit

/// In-app SiriKit handler for the messaging domain. These three intents are
/// what Siri, "Announce Notifications" and CarPlay use for third-party
/// messengers:
///
/// - `INSendMessageIntent`: dictate a new message or reply to a read-out one
/// - `INSearchForMessagesIntent`: "Read my new Signal messages"
/// - `INSetMessageAttributeIntent`: mark read-out messages as read
///
/// Handled in the main app (`application(_:handlerFor:)`, iOS 14+) rather than
/// in an Intents extension, so no second process has to open the database.
/// Trade-off: iOS launches the full app in the background for each request.
final class SiriMessagingIntentHandler: NSObject {

    /// Siri reads messages one after another; keep the batch reasonable.
    private static let maxMessagesPerSearch = 20

    /// Time spent pulling new messages from the server before reading.
    /// Siri gives up on slow handlers after a few seconds.
    private static let fetchTimeoutSeconds: TimeInterval = 5

    /// Suffixes Signal appends to `conversationIdentifier` for notifications
    /// that do not map to a normal chat (see ThreadUtil / NotificationPresenterImpl).
    private static let unsupportedConversationSuffixes = ["_groupStory", "_failedStorySend"]

    private let appReadiness: any AppReadiness

    private init(appReadiness: any AppReadiness) {
        self.appReadiness = appReadiness
    }

    static func handler(for intent: INIntent, appReadiness: any AppReadiness) -> Any? {
        switch intent {
        case is INSendMessageIntent, is INSearchForMessagesIntent, is INSetMessageAttributeIntent:
            return SiriMessagingIntentHandler(appReadiness: appReadiness)
        default:
            return nil
        }
    }

    /// Asks for Siri access once. Must run while the app is in the foreground.
    @MainActor
    static func requestSiriAuthorizationIfNeeded() {
        guard
            INPreferences.siriAuthorizationStatus() == .notDetermined,
            SiriMessagingStore.isRegistered()
        else {
            return
        }
        INPreferences.requestSiriAuthorization { status in
            Logger.info("Siri authorization status: \(status.rawValue)")
        }
    }

    // MARK: - Helpers

    /// Waits until the database and app environment are up.
    /// Returns `false` if the app is not usable for Siri (not registered, cancelled).
    private func prepare() async -> Bool {
        do {
            try await appReadiness.waitForAppReady()
        } catch {
            return false
        }
        return SiriMessagingStore.isRegistered()
    }

    private static func isSupportedConversationIdentifier(_ identifier: String) -> Bool {
        !unsupportedConversationSuffixes.contains { identifier.hasSuffix($0) }
    }

    private static func person(for conversation: SiriMessagingStore.Conversation) -> INPerson {
        INPerson(
            personHandle: INPersonHandle(value: conversation.threadUniqueId, type: .unknown),
            nameComponents: nil,
            displayName: conversation.displayName,
            image: nil,
            contactIdentifier: nil,
            customIdentifier: conversation.threadUniqueId,
        )
    }

    private static func speakableGroupName(for conversation: SiriMessagingStore.Conversation) -> INSpeakableString {
        INSpeakableString(
            vocabularyIdentifier: conversation.threadUniqueId,
            spokenPhrase: conversation.displayName,
            pronunciationHint: nil,
        )
    }

    /// Resolves the chat an `INSendMessageIntent` targets, after Siri finished
    /// resolution. Priority: reply context → group → single recipient.
    private func targetConversation(for intent: INSendMessageIntent) -> SiriMessagingStore.Conversation? {
        if let conversationIdentifier = intent.conversationIdentifier {
            guard Self.isSupportedConversationIdentifier(conversationIdentifier) else { return nil }
            return SiriMessagingStore.conversation(threadUniqueId: conversationIdentifier)
        }
        if let groupId = intent.speakableGroupName?.vocabularyIdentifier {
            return SiriMessagingStore.conversation(threadUniqueId: groupId)
        }
        guard let recipients = intent.recipients, recipients.count == 1, let recipient = recipients.first else {
            return nil
        }
        let matches = SiriMessagingStore.findConversations(
            customIdentifier: recipient.customIdentifier,
            handle: recipient.personHandle?.value,
            displayName: recipient.displayName,
        )
        return matches.count == 1 ? matches.first : nil
    }
}

// MARK: - INSendMessageIntentHandling

extension SiriMessagingIntentHandler: INSendMessageIntentHandling {

    // Completion-handler form on purpose: the SDK has a deprecated overload
    // with the same Swift name returning [INPersonResolutionResult], so the
    // generated `async` variants would be ambiguous.
    func resolveRecipients(
        for intent: INSendMessageIntent,
        with completion: @escaping ([INSendMessageRecipientResolutionResult]) -> Void,
    ) {
        Task {
            completion(await self.recipientResolution(for: intent))
        }
    }

    private func recipientResolution(for intent: INSendMessageIntent) async -> [INSendMessageRecipientResolutionResult] {
        guard await prepare() else {
            return [.unsupported(forReason: .noAccount)]
        }

        // Reply to a message Siri just read out: the chat is already known.
        if let conversationIdentifier = intent.conversationIdentifier {
            guard
                Self.isSupportedConversationIdentifier(conversationIdentifier),
                SiriMessagingStore.conversation(threadUniqueId: conversationIdentifier) != nil
            else {
                return [.unsupported()]
            }
            let recipients = intent.recipients ?? []
            return recipients.isEmpty ? [.notRequired()] : recipients.map { .success(with: $0) }
        }

        // Addressed to a group by name: recipients come from the group.
        if intent.speakableGroupName != nil, (intent.recipients ?? []).isEmpty {
            return [.notRequired()]
        }

        guard let recipients = intent.recipients, !recipients.isEmpty else {
            return [.needsValue()]
        }
        // Signal has no ad-hoc multi-recipient messages; use a group instead.
        guard recipients.count == 1, let recipient = recipients.first else {
            return recipients.map { _ in .unsupported() }
        }

        let matches = SiriMessagingStore.findConversations(
            customIdentifier: recipient.customIdentifier,
            handle: recipient.personHandle?.value,
            displayName: recipient.displayName,
        )
        switch matches.count {
        case 0:
            return [.unsupported(forReason: .noAccount)]
        case 1:
            return [.success(with: Self.person(for: matches[0]))]
        default:
            return [.disambiguation(with: matches.map(Self.person(for:)))]
        }
    }

    func resolveSpeakableGroupName(for intent: INSendMessageIntent) async -> INSpeakableStringResolutionResult {
        guard let groupName = intent.speakableGroupName else {
            return .notRequired()
        }
        // Reply context or a group we resolved before.
        if intent.conversationIdentifier != nil {
            return .success(with: groupName)
        }
        if let groupId = groupName.vocabularyIdentifier, SiriMessagingStore.conversation(threadUniqueId: groupId) != nil {
            return .success(with: groupName)
        }

        guard await prepare() else {
            return .unsupported()
        }
        let matches = SiriMessagingStore.findGroupConversations(named: groupName.spokenPhrase)
        switch matches.count {
        case 0:
            return .unsupported()
        case 1:
            return .success(with: Self.speakableGroupName(for: matches[0]))
        default:
            return .disambiguation(with: matches.map(Self.speakableGroupName(for:)))
        }
    }

    func resolveContent(for intent: INSendMessageIntent) async -> INStringResolutionResult {
        guard let content = intent.content?.trimmingCharacters(in: .whitespacesAndNewlines), !content.isEmpty else {
            return .needsValue()
        }
        return .success(with: content)
    }

    func handle(intent: INSendMessageIntent) async -> INSendMessageIntentResponse {
        guard await prepare() else {
            return INSendMessageIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
        }
        guard
            let content = intent.content,
            let conversation = targetConversation(for: intent)
        else {
            return INSendMessageIntentResponse(code: .failure, userActivity: nil)
        }

        do {
            try await SiriMessagingStore.sendText(content, threadUniqueId: conversation.threadUniqueId)
        } catch {
            Logger.warn("Siri: send failed: \(error)")
            return INSendMessageIntentResponse(code: .failure, userActivity: nil)
        }

        // Replying implies the user heard the chat; clear it like the
        // notification "Reply" action does.
        let unread = SiriMessagingStore.unreadMessages(
            threadUniqueIds: [conversation.threadUniqueId],
            limit: Int.max,
        )
        if !unread.isEmpty {
            await SiriMessagingStore.markAsRead(messageUniqueIds: unread.map(\.messageUniqueId))
        }

        return INSendMessageIntentResponse(code: .success, userActivity: nil)
    }
}

// MARK: - INSearchForMessagesIntentHandling

extension SiriMessagingIntentHandler: INSearchForMessagesIntentHandling {

    func handle(intent: INSearchForMessagesIntent) async -> INSearchForMessagesIntentResponse {
        guard await prepare() else {
            return INSearchForMessagesIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
        }

        await SiriMessagingStore.fetchPendingMessages(timeoutSeconds: Self.fetchTimeoutSeconds)

        // Only unread messages are supported; that is what Siri and CarPlay ask for.
        var threadUniqueIds: [String]?
        if let conversationIdentifiers = intent.conversationIdentifiers, !conversationIdentifiers.isEmpty {
            threadUniqueIds = conversationIdentifiers.filter(Self.isSupportedConversationIdentifier)
        } else if let senders = intent.senders, !senders.isEmpty {
            var ids = [String]()
            for sender in senders {
                let matches = SiriMessagingStore.findConversations(
                    customIdentifier: sender.customIdentifier,
                    handle: sender.personHandle?.value,
                    displayName: sender.displayName,
                )
                ids.append(contentsOf: matches.map(\.threadUniqueId).filter { !ids.contains($0) })
            }
            threadUniqueIds = ids
        } else if let groupNames = intent.speakableGroupNames, !groupNames.isEmpty {
            var ids = [String]()
            for groupName in groupNames {
                if let groupId = groupName.vocabularyIdentifier {
                    ids.append(groupId)
                } else {
                    let matches = SiriMessagingStore.findGroupConversations(named: groupName.spokenPhrase)
                    ids.append(contentsOf: matches.map(\.threadUniqueId))
                }
            }
            threadUniqueIds = ids
        }

        var messages = SiriMessagingStore.unreadMessages(
            threadUniqueIds: threadUniqueIds,
            limit: Self.maxMessagesPerSearch,
        )
        if let identifiers = intent.identifiers, !identifiers.isEmpty {
            let wanted = Set(identifiers)
            messages = messages.filter { wanted.contains($0.messageUniqueId) }
        }

        let response = INSearchForMessagesIntentResponse(code: .success, userActivity: nil)
        response.messages = messages.map(Self.inMessage(for:))
        return response
    }

    private static func inMessage(for message: SiriMessagingStore.UnreadMessage) -> INMessage {
        let senderHandle = message.senderHandle.map {
            INPersonHandle(value: $0, type: message.senderHandleIsPhoneNumber ? .phoneNumber : .unknown)
        }
        let sender = INPerson(
            personHandle: senderHandle ?? INPersonHandle(value: nil, type: .unknown),
            nameComponents: nil,
            displayName: message.senderName ?? NotificationStrings.genericIncomingMessageNotification,
            image: nil,
            contactIdentifier: nil,
            customIdentifier: message.conversation.isGroup ? nil : message.conversation.threadUniqueId,
        )
        return INMessage(
            identifier: message.messageUniqueId,
            conversationIdentifier: message.conversation.threadUniqueId,
            content: message.text,
            dateSent: message.dateSent,
            sender: sender,
            recipients: nil,
            groupName: message.conversation.isGroup ? speakableGroupName(for: message.conversation) : nil,
            messageType: .text,
        )
    }
}

// MARK: - INSetMessageAttributeIntentHandling

extension SiriMessagingIntentHandler: INSetMessageAttributeIntentHandling {

    func resolveAttribute(for intent: INSetMessageAttributeIntent) async -> INMessageAttributeResolutionResult {
        switch intent.attribute {
        case .read:
            return .success(with: .read)
        case .unknown:
            return .needsValue()
        default:
            return .unsupported()
        }
    }

    func handle(intent: INSetMessageAttributeIntent) async -> INSetMessageAttributeIntentResponse {
        guard await prepare() else {
            return INSetMessageAttributeIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
        }
        guard intent.attribute == .read else {
            return INSetMessageAttributeIntentResponse(code: .failure, userActivity: nil)
        }
        guard let identifiers = intent.identifiers, !identifiers.isEmpty else {
            return INSetMessageAttributeIntentResponse(code: .failureMessageNotFound, userActivity: nil)
        }
        let resolved = await SiriMessagingStore.markAsRead(messageUniqueIds: identifiers)
        return INSetMessageAttributeIntentResponse(
            code: resolved > 0 ? .success : .failureMessageNotFound,
            userActivity: nil,
        )
    }
}
