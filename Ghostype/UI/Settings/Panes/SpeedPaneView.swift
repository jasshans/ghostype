import SwiftUI

/// File overview:
/// "Speed" detail pane, grouped by what a setting changes: when a suggestion arrives, how much the
/// model reads, how the screen is read, memory, and battery. Each row says what the setting does and,
/// on its last line, what it costs. The values live in `UserDefaults` under `SpeedSettings` keys and
/// are read where they are used, so `@AppStorage` is the whole binding. Predict Ahead is the existing
/// General setting, repeated here because users look for it next to the other speed settings.
struct SpeedPaneView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel

    @AppStorage(SpeedSettings.stablePrefixWindowKey) private var stablePrefixWindow = true
    @AppStorage(SpeedSettings.shortContextKey) private var shortContext = false
    @AppStorage(SpeedSettings.rememberRecentFieldsKey) private var rememberRecentFields = false
    @AppStorage(SpeedSettings.autoTuneKey) private var autoTune = true
    @AppStorage(SpeedSettings.lightFocusChecksKey) private var lightFocusChecks = true
    @AppStorage(SpeedSettings.lightScreenReadingKey) private var lightScreenReading = false
    @AppStorage(SpeedSettings.readAppTextKey) private var readAppText = true
    @AppStorage(SpeedSettings.recentWindowKey) private var recentWindow = true
    @AppStorage(SpeedSettings.hostTextCheckIntervalKey)
    private var hostTextCheckInterval = SpeedSettings.defaultHostTextCheckIntervalMilliseconds
    @AppStorage(SpeedSettings.screenCharactersKey) private var screenCharacters = SpeedSettings.defaultScreenCharacters
    @AppStorage(SuggestionSpeedStats.lastLatencyKey) private var lastLatencyMs = 0
    @AppStorage(SpeedSettings.promptTokensKey) private var promptTokens = SpeedSettings.promptTokensRange.upperBound
    @AppStorage(SpeedSettings.modelLoadingModeKey) private var modelLoadingMode = LlamaModelLoadingMode.mmapAndMlock.rawValue
    @AppStorage(SpeedSettings.quantizedKVCacheKey) private var quantizedKVCache = false

    var body: some View {
        SettingsPaneScaffold {
            measuredSection
            fasterSection
            readingSection
            screenSection
            memorySection
            batterySection
        }
    }

    // MARK: - Your speed now

    private var measuredSection: some View {
        Section {
            HStack(alignment: .firstTextBaseline) {
                SettingsRowLabel(
                    title: "Time to suggestion",
                    description: SuggestionSpeedStats.summary(SuggestionSpeedStats.recentLatencies(.standard)),
                    systemImage: "stopwatch"
                )
                Spacer()
                Button("Reset") { SuggestionSpeedStats.reset(.standard) }
            }
            // Re-render whenever a new measurement lands.
            .id(lastLatencyMs)
        } header: {
            Text("Your speed now")
        } footer: {
            note("How long the model takes to finish a suggestion. Around 100 ms feels instant. After changing a " +
                "setting, press Reset, type for a minute and compare.")
        }
    }

    // MARK: - Faster suggestions

    private var fasterSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { suggestionSettings.predictAheadWhileTyping },
                set: { suggestionSettings.setPredictAheadWhileTyping($0) }
            )) {
                SettingsRowLabel(
                    title: "Predict ahead while typing",
                    description: "Starts on the next suggestion while you are still typing, and keeps it as long as " +
                        "your letters match. It is often ready the moment you pause. Also in General.",
                    tradeoff: "Uses more battery.",
                    systemImage: "bolt.horizontal.circle"
                )
            }

            Toggle(isOn: $stablePrefixWindow) {
                SettingsRowLabel(
                    title: "Reuse context between keystrokes",
                    description: "The model remembers the text it has read and only reads your new letters, instead of " +
                        "starting over on every key. Matters most in long documents.",
                    tradeoff: "In very long drafts the model may read a little less of what you wrote earlier.",
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }
            .settingsItem(.reuseContextBetweenKeystrokes)

            Toggle(isOn: $rememberRecentFields) {
                SettingsRowLabel(
                    title: "Remember recent fields",
                    description: "Go back to a chat, email or document you were just in and suggestions start at once, " +
                        "because the model does not have to read it again.",
                    tradeoff: "Uses up to \(ParkedPromptStore.defaultByteBudget / 1_048_576) MB of memory.",
                    systemImage: "rectangle.stack"
                )
            }
            .settingsItem(.rememberRecentFields)
        } header: {
            Text("Faster suggestions")
        } footer: {
            note("These are about when a suggestion arrives. Remember recent fields applies to Open Source models only.")
        }
    }

    // MARK: - How much the model reads

    private var readingSection: some View {
        Section {
            capRow(
                label: SettingsRowLabel(
                    title: "Prompt size",
                    description: "The most the model reads before each suggestion: your draft, the screen, your notes and " +
                        "past writing. Your draft and the screen each get about a third, the rest is for the others. " +
                        "One token is about four letters.",
                    tradeoff: "Higher: better guesses. Lower: quicker when you enter a field or the screen changes.",
                    systemImage: "ruler"
                ),
                value: $promptTokens,
                range: SpeedSettings.promptTokensRange,
                unit: "tokens",
                hint: SpeedSettings.promptTokensHint(SpeedSettings.promptTokens(.standard))
            )

            capRow(
                label: SettingsRowLabel(
                    title: "Screen text",
                    description: "The most text the model gets from the window around you, such as the messages you are " +
                        "answering. The text closest to your cursor is kept. 0 turns it off.",
                    tradeoff: "Higher: understands the conversation better. Lower: quicker when a new message arrives.",
                    systemImage: "text.viewfinder"
                ),
                value: $screenCharacters,
                range: SpeedSettings.screenCharactersRange,
                unit: "chars",
                hint: SpeedSettings.screenCharactersHint(SpeedSettings.screenCharacters(.standard))
            )

            Toggle(isOn: $recentWindow) {
                SettingsRowLabel(
                    title: "Remember the window you just left",
                    description: "Read an email or a web page, then type in another app, tab or chat, and suggestions can " +
                        "still use what you were looking at, words inside pictures included. Kept in memory for ten " +
                        "minutes, never saved. Skips password managers, private browser windows, browsers that do not mark " +
                        "those clearly (such as Firefox and Arc), terminals, code editors, and apps where Ghostype is off.",
                    tradeoff: "Used only when there is room left in the prompt.",
                    systemImage: "macwindow.on.rectangle"
                )
            }
            .settingsItem(.recentWindow)

            Toggle(isOn: $autoTune) {
                SettingsRowLabel(
                    title: "Adapt speed to your Mac",
                    description: "Measures your suggestions and turns Shorter context on when they are slow, off when " +
                        "they are fast.",
                    tradeoff: "Turn it off to choose Shorter context yourself.",
                    systemImage: "gauge.with.dots.needle.33percent"
                )
            }
            .settingsItem(.adaptSpeedToMac)

            Toggle(isOn: $shortContext) {
                SettingsRowLabel(
                    title: "Shorter context",
                    description: "Reads at most the last \(SpeedSettings.shortPrefixCharacters) characters of your own draft, " +
                        "about a paragraph.",
                    tradeoff: autoTune
                        ? "Adapt speed is choosing this for you."
                        : "Quicker in long drafts, but suggestions may miss what you wrote earlier.",
                    systemImage: "text.badge.minus"
                )
            }
            .settingsItem(.shorterContext)
            .disabled(autoTune)
        } header: {
            Text("How much the model reads")
        } footer: {
            note("Screen text and the window you just left never leave your Mac. Prompt size, the window you just left " +
                "and Shorter context apply to Open Source models only.")
        }
    }

    // MARK: - Reading the screen

    private var screenSection: some View {
        Section("Reading the screen") {
            Toggle(isOn: $readAppText) {
                SettingsRowLabel(
                    title: "Read text directly from apps",
                    description: "Asks the app for its text instead of reading a screenshot. Quicker, and no misread words. " +
                        "Ghostype still takes a screenshot for pictures near your cursor, or if an app shares too little.",
                    tradeoff: "Turn it off if suggestions ignore what is on screen in an app you use a lot.",
                    systemImage: "text.alignleft"
                )
            }
            .settingsItem(.readAppText)

            Toggle(isOn: $lightScreenReading) {
                SettingsRowLabel(
                    title: "Lighter screen reading",
                    description: "When a screenshot is needed, reads it with macOS's quick text recognition instead of " +
                        "the accurate one.",
                    tradeoff: "Uses less battery, but misreads more words.",
                    systemImage: "camera.viewfinder"
                )
            }
            .settingsItem(.lightScreenReading)
        }
    }

    // MARK: - Memory

    private var memorySection: some View {
        Section {
            Picker(selection: $modelLoadingMode) {
                ForEach(LlamaModelLoadingMode.allCases) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            } label: {
                SettingsRowLabel(
                    title: "Model memory",
                    description: "Keep in memory holds the whole model ready. Let macOS decide frees that memory when other " +
                        "apps need it.",
                    tradeoff: "If macOS frees it, the next suggestion can take a second or more.",
                    systemImage: "memorychip"
                )
            }

            Toggle(isOn: $quantizedKVCache) {
                SettingsRowLabel(
                    title: "Compress the model's working memory (8-bit)",
                    description: "Stores what the model has read in about half the space.",
                    tradeoff: "Saves memory, not time: some models, Gemma among them, get slower.",
                    systemImage: "arrow.down.right.and.arrow.up.left"
                )
            }
        } header: {
            Text("Memory")
        } footer: {
            note("For Open Source models. Restart Ghostype to apply a change here.")
        }
    }

    // MARK: - Battery

    private var batterySection: some View {
        Section("Battery") {
            Toggle(isOn: $lightFocusChecks) {
                SettingsRowLabel(
                    title: "Light focus checks",
                    description: "Looks less often at which field you are in while no suggestion is showing. Typing still " +
                        "triggers a check at once, so suggestions are just as quick.",
                    tradeoff: "Saves battery. A click into a new field is noticed slightly later.",
                    systemImage: "battery.75percent"
                )
            }
            .settingsItem(.lightFocusChecks)

            capRow(
                label: SettingsRowLabel(
                    title: "Typing check interval",
                    description: "After each key, Ghostype checks until the letter shows up in the app. This is the wait " +
                        "between checks.",
                    tradeoff: "Lower: suggestions can appear a little sooner. Higher: less work for your Mac.",
                    systemImage: "keyboard"
                ),
                value: $hostTextCheckInterval,
                range: SpeedSettings.hostTextCheckIntervalRange,
                unit: "ms",
                hint: SpeedSettings.hostTextCheckIntervalHint(
                    SpeedSettings.hostTextCheckIntervalMilliseconds(.standard)
                )
            )
            .settingsItem(.hostTextCheckInterval)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A number box with its unit and a live hint ("High", "Medium", ...) for the value it holds.
    /// Out-of-range entries are clamped where they are read (`SpeedSettings`), and the hint shows
    /// the clamped value, so what the hint says is what the model gets.
    private func capRow(
        label: SettingsRowLabel,
        value: Binding<Int>,
        range: ClosedRange<Int>,
        unit: String,
        hint: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline) {
            label
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 4) {
                    TextField("", value: value, format: .number.grouping(.never))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                    Text(unit).foregroundStyle(.secondary)
                }
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(range.lowerBound)–\(range.upperBound)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}
