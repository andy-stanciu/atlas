import Foundation

extension VoiceAssistant {

    func beginConversation() {
        LLMPrefixStability.reset()
        lock.withLock {
            shouldEndConversationAfterSpeech = false
            conversationActive = true
            conversationTimeoutWorkItem?.cancel()
            conversationTimeoutWorkItem = nil

            history = [
                Message(role: "system", content: SystemPrompts.mainSystemPrompt)
            ]
        }
        PersistentLog.beginConversation()
        Task { await prefetchTools() }
        soundEffects.play("startup")
        Log.blank()
        Log.system("Atlas is listening.")
    }

    func beginReminderConversation() {
        LLMPrefixStability.reset()
        lock.withLock {
            shouldEndConversationAfterSpeech = false
            conversationActive = true
            speakerSessionID = UUID().uuidString
            conversationTimeoutWorkItem?.cancel()
            conversationTimeoutWorkItem = nil

            history = [
                Message(role: "system", content: SystemPrompts.mainSystemPrompt)
            ]
        }
        PersistentLog.beginConversation()
        Task { await prefetchTools() }
        Log.blank()
        Log.system("Atlas is listening for your reminder response.")
    }

    func scheduleConversationEndAfterSpeech() {
        lock.withLock {
            shouldEndConversationAfterSpeech = true
            conversationTimeoutWorkItem?.cancel()
            conversationTimeoutWorkItem = nil
        }
    }

    func resetConversationTimeout(after delay: TimeInterval = Config.conversationTimeoutSeconds) {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.lock.withLock({ self.state == .listening }) else {
                self.resetConversationTimeout(after: Config.conversationRetrySeconds)
                return
            }
            self.endConversation()
        }

        lock.withLock {
            conversationTimeoutWorkItem?.cancel()
            conversationTimeoutWorkItem = workItem
        }

        lifecycleQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func armConversationTimeoutIfNeeded() {
        guard lock.withLock({ conversationActive && conversationTimeoutWorkItem == nil }) else {
            return
        }
        resetConversationTimeout()
    }

    func endConversation() {
        var endedSpeakerSession: String?
        let didEnd = lock.withLock { () -> Bool in
            guard conversationActive else {
                return false
            }

            shouldEndConversationAfterSpeech = false
            conversationActive = false
            conversationTimeoutWorkItem?.cancel()
            conversationTimeoutWorkItem = nil

            history = [
                Message(role: "system", content: SystemPrompts.mainSystemPrompt)
            ]

            abandonTurns()
            pendingInterruptionNote = nil
            pendingNameQuestion = nil
            endedSpeakerSession = speakerSessionID
            speakerSessionID = UUID().uuidString

            return true
        }

        if didEnd {
            LLMPrefixStability.reset()
            if let endedSpeakerSession {
                endSpeakerSession(endedSpeakerSession)
            }
            PersistentLog.endConversation()
            clearTools()
            soundEffects.play("shutdown")
            Log.blank()
            Log.system("Atlas conversation ended. Say “Hey Atlas” to start again.")
        }
    }

    /// The server learns voices from the finished conversation.
    private func endSpeakerSession(_ sessionID: String) {
        let folder = PersistentLog.conversationFolder
        Task { [speakerClient] in
            do {
                let report = try await speakerClient.endSession(sessionID)
                if let folder {
                    PersistentLog.saveSpeakerLearning(report, in: folder)
                }
            } catch {
                Log.speaker("ending the session failed: \(error.localizedDescription)")
            }
        }
    }

    func prefetchTools() async {
        if lock.withLock({ cachedTools != nil }) { return }
        if let tools = try? await toolServer.availableTools() {
            lock.withLock { cachedTools = tools }
        }
    }

    func clearTools() {
        lock.withLock { cachedTools = nil }
    }

    func toolsForTurn() async throws -> [ToolDefinition] {
        if let tools = lock.withLock({ cachedTools }) { return tools }
        let tools = try await toolServer.availableTools()
        lock.withLock { cachedTools = tools }
        return tools
    }

    func cancelConversationTimeout() {
        lock.withLock {
            conversationTimeoutWorkItem?.cancel()
            conversationTimeoutWorkItem = nil
        }
    }

    /// Drops whatever turn is in flight and returns to listening (after an
    /// error). Doesn't touch audio that's already playing.
    func transitionToListening() {
        lock.withLock {
            abandonTurns()
            shouldEndConversationAfterSpeech = false
            recording = Data()
            recordingVAD = Data()
            speechFrames = 0
            silenceFrames = 0
            clearPreRoll()
            if state != .speaking {
                state = .listening
            }
        }
        if lock.withLock({ conversationActive }) {
            armConversationTimeoutIfNeeded()
        }
    }

    func isWakeGreeting(_ transcript: String) -> Bool {
        normalizedText(transcript)
            .split(separator: " ")
            .contains { Config.wakeWords.contains(String($0)) }
    }

    func normalizedText(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "‘", with: "")
            .replacingOccurrences(of: "ʼ", with: "")
            .replacingOccurrences(of: "＇", with: "")
            .replacingOccurrences(
                of: #"[^a-z\s]"#,
                with: " ",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
