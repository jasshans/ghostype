import Foundation

/// Adapts pure word/presentation policies to the app's spell checker, local dictionary, and live
/// work identity. Keeping this at the orchestration boundary avoids giving pure rules access to
/// AppKit or user settings, and keeps the prediction lifecycle readable.
extension SuggestionCoordinator {
    /// Keeps prediction separate from its first visible offer. An uncertain word ending can be
    /// shown conservatively while its following words stay buffered. Validate their first word
    /// independently: the seam check that approved a name ending did not approve `teh` after it.
    func bufferedCompletionText(_ prediction: String, visibleText: String,
                                context: FocusedInputContext, isFinal: Bool) -> String {
        var buffered = visibleText
        if prediction.hasPrefix(visibleText), prediction.count > visibleText.count {
            let following = String(prediction.dropFirst(visibleText.count))
            if case .show = CompletionSeamGuard.presentation(
                precedingText: context.precedingText + visibleText + " ", completion: following,
                isFinal: isFinal, seenText: latestRequestPrompt, spellingAssessment: { self.completionSpellingAssessment(for: $0) }
            ) { buffered = prediction }
        }
        if !isFinal {
            let visibleCount = settingsSnapshot.showFollowingWords ? visibleText.count
                : SuggestionSessionReconciler.nextAcceptanceChunk(from: visibleText).count
            buffered = StreamedGhostTextPolicy.completedBufferedPrediction(buffered, visibleCharacterCount: visibleCount)
        }
        return buffered
    }

    func startCompletionSession(prediction: String, visibleText: String, context: FocusedInputContext,
                                latency: TimeInterval, isFinal: Bool, wordEndingOnly: Bool = false,
                                alternatives: [String] = []) -> ActiveSuggestionSession {
        let fullText = bufferedCompletionText(prediction, visibleText: visibleText, context: context, isFinal: isFinal)
        return interactionState.startSession(fullText: fullText,
            initialVisibleCharacterCount: wordEndingOnly || fullText != visibleText ? visibleText.count : nil,
            showFollowingWords: settingsSnapshot.showFollowingWords, liveContext: context, latency: latency,
            alternatives: alternatives)
    }

    func completionPresentation(
        text: String, context: FocusedInputContext, isFinal: Bool
    ) -> CompletionSeamGuard.PresentationDecision {
        let knownReferences = knownReferenceWords(context: context)
        return CompletionSeamGuard.presentation(
            precedingText: context.precedingText, completion: text, isFinal: isFinal,
            repairsMissingSpace: settingsSnapshot.selectedEngine != .llamaOpenSource, seenText: latestRequestPrompt,
            spellingAssessment: { word in
                if knownReferences.contains(word.lowercased()) { return .known }
                if let cached = self.suggestionStreamingState.spellingAssessments[word] { return cached }
                let assessment = self.completionSpellingAssessment(for: word)
                self.suggestionStreamingState.spellingAssessments[word] = assessment
                return assessment
            }
        )
    }

    /// `completionReferenceWords` lowercased, memoized for the current generation's field text.
    private func knownReferenceWords(context: FocusedInputContext) -> Set<String> {
        if let cached = suggestionStreamingState.referenceWords,
           cached.precedingText == context.precedingText, cached.trailingText == context.trailingText {
            return cached.words
        }
        let words = Set(completionReferenceWords(context: context).map { $0.lowercased() })
        suggestionStreamingState.referenceWords = .init(
            precedingText: context.precedingText, trailingText: context.trailingText, words: words
        )
        return words
    }

    func completionReferenceWords(context: FocusedInputContext) -> Set<String> {
        WordCompletionFallback.referenceWords(precedingText: context.precedingText,
                                             trailingText: context.trailingText,
                                             glossary: PersonalDictionary.terms(userDefaults).joined(separator: " ")
                                                 + " " + settingsSnapshot.extendedContext)
    }

    /// A final unusable model result may fall back to a single exact-prefix word ending. This
    /// remains entirely local even for the endpoint backend and never invokes another generation.
    func localWordCompletion(context: FocusedInputContext) -> String? {
        guard context.trailingText.first?.isLetter != true,
              let prefix = CaretWordContext.unfinishedWord(in: context.precedingText) else { return nil }
        let languages = SpellingDictionaryCatalog.languages(for: settingsSnapshot.enabledSpellingDictionaryCodes)
        let language = spellingLanguageResolver.resolve(precedingText: context.precedingText,
                                                       currentWord: prefix, enabledLanguages: languages)
        let isUnsupported = isWritingWithoutDictionary(context.precedingText)
        let candidates = isUnsupported ? [] : language.map { symSpellCorrector.completionCandidates(for: prefix, language: $0) } ?? []
        return WordCompletionFallback.suffix(for: prefix, references: completionReferenceWords(context: context),
                                             dictionaryCandidates: candidates)
    }

    /// True when the text is in a language none of the enabled dictionaries cover, where their verdicts
    /// are wrong: Romanian typed without diacritics got "stiu" corrected to "stir".
    func isWritingWithoutDictionary(_ precedingText: String) -> Bool {
        let sample = SpellingLanguageResolver.completedText(precedingText)
        if let memo = unsupportedLanguageMemo, memo.sample == sample { return memo.isUnsupported }
        let isUnsupported = SpellingLanguageResolver.isUnsupported(
            sample,
            enabledLanguages: SpellingDictionaryCatalog.languages(for: settingsSnapshot.enabledSpellingDictionaryCodes),
            userLanguages: settingsSnapshot.responseLanguages)
        unsupportedLanguageMemo = (sample, isUnsupported)
        return isUnsupported
    }

    func wasDismissed(_ text: String, context: FocusedInputContext) -> Bool {
        dismissalMemory.suppresses(identityKey: context.suggestionSessionIdentityKey,
                                  precedingText: context.precedingText, trailingText: context.trailingText,
                                  completion: text, at: ProcessInfo.processInfo.systemUptime)
    }

    func presentationDelay(context: FocusedInputContext) -> TimeInterval {
        // Cotypist-style continuous suggestions: when "Suggest while typing a word" is on,
        // the user wants the ghost to follow every keystroke without hesitation. The
        // TypingCadence pause (20-50ms mid-word) defeats that — it forces the stop-and-wait
        // rhythm. Bypass it; the 20ms debounce plus generation latency is pause enough.
        if settingsSnapshot.suggestWithinWords { return 0 }
        return typingCadence.remainingDelay(identityKey: context.focusedInputIdentityKey,
                                     precedingText: context.precedingText, at: ProcessInfo.processInfo.systemUptime)
    }

    /// Await inside the existing generation task so cancellation remains owned by the work
    /// controller. The caller must re-read focus and validate again after this suspension.
    func waitForTypingPause(workID: UInt64) async -> Bool {
        if let raw = focusModel.snapshot.context {
            let context = interactionState.materializeContext(from: raw)
            let delay = presentationDelay(context: context)
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return false }
            }
        }
        return !Task.isCancelled && workController.isCurrent(workID)
    }
}
