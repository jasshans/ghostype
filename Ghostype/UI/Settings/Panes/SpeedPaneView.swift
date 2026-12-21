import SwiftUI

/// File overview:
/// "Speed" detail pane: the switches that trade context for latency. The two prompt toggles are
/// stored in `UserDefaults` under `SpeedSettings` keys and read by the coordinator per request, so
/// `@AppStorage` is the whole binding. Predict Ahead is the existing General setting, repeated here
/// because it is the third speed lever and users look for it next to the other two.
struct SpeedPaneView: View {
    @ObservedObject var suggestionSettings: SuggestionSettingsModel

    @AppStorage(SpeedSettings.stablePrefixWindowKey) private var stablePrefixWindow = true
    @AppStorage(SpeedSettings.shortContextKey) private var shortContext = false
    @AppStorage(SpeedSettings.rememberRecentFieldsKey) private var rememberRecentFields = false
    @AppStorage(SpeedSettings.autoTuneKey) private var autoTune = true
    @AppStorage(SpeedSettings.lightFocusChecksKey) private var lightFocusChecks = true
    @AppStorage(SpeedSettings.lightScreenReadingKey) private var lightScreenReading = false
    @AppStorage(SpeedSettings.hostTextCheckIntervalKey)
    private var hostTextCheckInterval = SpeedSettings.defaultHostTextCheckIntervalMilliseconds
    @AppStorage(AppAcceptanceLearning.enabledKey) private var learnAppAcceptance = true
    @AppStorage(SpeedSettings.screenCharactersKey) private var screenCharacters = SpeedSettings.defaultScreenCharacters
    @AppStorage(SuggestionSpeedStats.lastLatencyKey) private var lastLatencyMs = 0
    @AppStorage(SpeedSettings.promptTokensKey) private var promptTokens = SpeedSettings.promptTokensRange.upperBound
    @AppStorage(SpeedSettings.modelLoadingModeKey) private var modelLoadingMode = LlamaModelLoadingMode.mmapAndMlock.rawValue
    @AppStorage(SpeedSettings.quantizedKVCacheKey) private var quantizedKVCache = false

    var body: some View {
        SettingsPaneScaffold {
            Section("Speed") {
                HStack(alignment: .firstTextBaseline) {
                    SettingsRowLabel(
                        title: "Model memory",
                        description: "mmap + mlock asks macOS to keep model weights in RAM, which can avoid " +
                            "reload delays but uses more memory. mmap only lets macOS evict those pages under " +
                            "memory pressure; a later suggestion may take longer.",
                        systemImage: "memorychip"
                    )
                    Spacer()
                    Picker("Model memory", selection: $modelLoadingMode) {
                        ForEach(LlamaModelLoadingMode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
                Toggle(isOn: $quantizedKVCache) {
                    SettingsRowLabel(
                        title: "8-bit KV cache",
                        description: "Use less memory for the local model's working cache. It may also " +
                            "improve generation speed on some Macs, with a small possible change in prediction " +
                            "quality. Open Source models only.",
                        systemImage: "memorychip"
                    )
                }
                Text("Restart Ghostype to apply this setting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(isOn: $stablePrefixWindow) {
                    SettingsRowLabel(
                        title: "Reuse context between keystrokes",
                        description: "Keep the start of the text the model reads steady while you type, so it only " +
                            "processes your new letters instead of re-reading the whole passage. Biggest win in long " +
                            "documents. Applies to Open Source models.",
                        systemImage: "memorychip"
                    )
                }
                .settingsItem(.reuseContextBetweenKeystrokes)

                Toggle(isOn: $rememberRecentFields) {
                    SettingsRowLabel(
                        title: "Remember recent fields",
                        description: "Keep what the model already read in your last few fields, so switching back " +
                            "to a chat, email or document suggests at once instead of re-reading it. Uses up to " +
                            "\(ParkedPromptStore.defaultByteBudget / 1_048_576) MB of memory. Applies to Open " +
                            "Source models.",
                        systemImage: "rectangle.stack"
                    )
                }
                .settingsItem(.rememberRecentFields)

                Toggle(isOn: $autoTune) {
                    SettingsRowLabel(
                        title: "Adapt speed to your Mac",
                        description: "Ghostype measures how fast suggestions arrive and switches shorter context " +
                            "on when it's slow, off when it's fast — so you get full context on a fast machine " +
                            "and snappy suggestions on a slow one, without flipping toggles. Turn off to use " +
                            "the Shorter context toggle manually.",
                        systemImage: "gauge.with.dots.needle.33percent"
                    )
                }
                .settingsItem(.adaptSpeedToMac)

                Toggle(isOn: $shortContext) {
                    SettingsRowLabel(
                        title: "Shorter context",
                        description: "Read about \(SpeedSettings.shortPrefixCharacters) characters before the caret " +
                            "instead of the full window. Faster first suggestion in a new field or after an edit, " +
                            "at some cost to how well suggestions follow the earlier text." +
                            (autoTune ? " Ignored while Adapt speed is on." : ""),
                        systemImage: "text.badge.minus"
                    )
                }
                .settingsItem(.shorterContext)
                .disabled(autoTune)

                capRow(
                    label: SettingsRowLabel(
                        title: "Screen text",
                        description: "Most characters of on-screen text the model reads (0 turns it off). Less is " +
                            "faster whenever the screen changes. Open Source models only.",
                        systemImage: "text.viewfinder"
                    ),
                    value: $screenCharacters,
                    range: SpeedSettings.screenCharactersRange,
                    unit: "chars",
                    hint: SpeedSettings.screenCharactersHint(SpeedSettings.screenCharacters(.standard))
                )

                capRow(
                    label: SettingsRowLabel(
                        title: "Prompt size",
                        description: "Most tokens the whole prompt may use: screen text, history and what you've " +
                            "typed together. Lower is faster when the prompt is re-read, with less context.",
                        systemImage: "ruler"
                    ),
                    value: $promptTokens,
                    range: SpeedSettings.promptTokensRange,
                    unit: "tokens",
                    hint: SpeedSettings.promptTokensHint(SpeedSettings.promptTokens(.standard))
                )

                Toggle(isOn: Binding(
                    get: { suggestionSettings.predictAheadWhileTyping },
                    set: { suggestionSettings.setPredictAheadWhileTyping($0) }
                )) {
                    SettingsRowLabel(
                        title: "Predict Ahead While Typing",
                        description: "Keep the running prediction alive while your typed letters match it, so a " +
                            "suggestion is ready the moment you pause. Same setting as in General.",
                        systemImage: "bolt.horizontal.circle"
                    )
                }
            }

            Section("Measured speed") {
                HStack(alignment: .firstTextBaseline) {
                    SettingsRowLabel(
                        title: "Time to suggestion",
                        description: SuggestionSpeedStats.summary(
                            SuggestionSpeedStats.recentLatencies(.standard)
                        ),
                        systemImage: "stopwatch"
                    )
                    Spacer()
                    Button("Reset") { SuggestionSpeedStats.reset(.standard) }
                }
                // Re-render whenever a new measurement lands.
                .id(lastLatencyMs)
            }

            Section("Battery") {
                Toggle(isOn: $lightFocusChecks) {
                    SettingsRowLabel(
                        title: "Light focus checks",
                        description: "Check the field you're typing in quickly only while a suggestion is showing. " +
                            "Your keystrokes still trigger an instant check, so suggestions arrive just as fast; " +
                            "clicks into a new field are noticed a little later.",
                        systemImage: "battery.75percent"
                    )
                }
                .settingsItem(.lightFocusChecks)

                capRow(
                    label: SettingsRowLabel(
                        title: "Typing check interval",
                        description: "How often Ghostype checks that your latest keystroke appeared in the app. " +
                            "Higher values reduce checks and system load; lower values can confirm text sooner.",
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

                Toggle(isOn: $lightScreenReading) {
                    SettingsRowLabel(
                        title: "Lighter screen reading",
                        description: "Read the text on screen with macOS's fast recognizer instead of the most " +
                            "accurate one. Uses less CPU per read; the screen context the model sees may have " +
                            "more misread words.",
                        systemImage: "text.viewfinder"
                    )
                }
                .settingsItem(.lightScreenReading)

                Toggle(isOn: $learnAppAcceptance) {
                    SettingsRowLabel(
                        title: "Learn from your apps",
                        description: "Ghostype counts where you accept suggestions. In apps where you've seen " +
                            "\(AppAcceptanceLearning.minimumShown)+ suggestions and accepted almost none, it waits " +
                            "for a slightly longer pause before suggesting, so it does less work you'd ignore.",
                        systemImage: "app.badge.checkmark"
                    )
                }
                .settingsItem(.learnAppAcceptance)
            }
        }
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
