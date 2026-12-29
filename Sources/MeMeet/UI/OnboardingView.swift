import SwiftUI
import AppKit
import MeMeetCore

struct OnboardingView: View {
    @ObservedObject var appState: AppState
    var initialStep: Int = 0
    var onFinish: (() -> Void)? = nil

    @State private var currentStep: Int
    @State private var sandboxText: String = ""
    @State private var quickTestRemainingSeconds: Int?
    @State private var quickTestTask: Task<Void, Never>?

    private let totalSteps = 4

    init(
        appState: AppState,
        initialStep: Int = 0,
        onFinish: (() -> Void)? = nil
    ) {
        self.appState = appState
        self.initialStep = initialStep
        self.onFinish = onFinish
        let clamped = max(0, min(3, initialStep))
        _currentStep = State(initialValue: clamped)
    }

    var body: some View {
        VStack(spacing: 0) {
            topStepBar
                .padding(.horizontal, 24)
                .padding(.top, 18)
                .padding(.bottom, 12)

            Divider().overlay(MeMeetTheme.border)

            Group {
                switch currentStep {
                case 0:
                    welcomeStep
                case 1:
                    permissionsStep
                case 2:
                    audioAndEarconsStep
                default:
                    readyToDictateStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 26)
            .padding(.vertical, 18)

            Divider().overlay(MeMeetTheme.border)

            bottomNavigationBar
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
        .frame(width: 580, height: 470)
        .background(MeMeetTheme.detailBg)
        .preferredColorScheme(.dark)
        .onDisappear {
            cancelQuickTest(stopDictationIfRunning: false)
        }
        .onChange(of: currentStep) { _, _ in
            cancelQuickTest(stopDictationIfRunning: true)
        }
    }

    // MARK: - Top Step Indicator

    private var topStepBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                ForEach(0..<totalSteps, id: \.self) { idx in
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            currentStep = idx
                        }
                    } label: {
                        Capsule()
                            .fill(stepPillColor(for: idx))
                            .frame(width: idx == currentStep ? 26 : 9, height: 7)
                    }
                    .buttonStyle(.plain)
                    .help(stepTitle(for: idx))
                }
            }

            Text(stepCounterLabel)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MeMeetTheme.textSecondary)

            Spacer()

            Text(stepTitle(for: currentStep))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.85))
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.06))
                        .overlay(Capsule().stroke(MeMeetTheme.border, lineWidth: 1))
                )
        }
    }

    private func stepPillColor(for idx: Int) -> Color {
        if idx == currentStep { return MeMeetTheme.accentBlue }
        if idx < currentStep { return MeMeetTheme.recordGreen.opacity(0.85) }
        return Color.white.opacity(0.18)
    }

    private var stepCounterLabel: String {
        appState.tr(
            "Step \(currentStep + 1) of \(totalSteps)",
            ru: "Шаг \(currentStep + 1) из \(totalSteps)"
        )
    }

    private func stepTitle(for idx: Int) -> String {
        switch idx {
        case 0: return appState.tr("Welcome", ru: "Добро пожаловать")
        case 1: return appState.tr("Permissions", ru: "Разрешения")
        case 2: return appState.tr("Audio & Clicks", ru: "Звук и отклик")
        default: return appState.tr("Ready to Dictate", ru: "Готово к диктовке")
        }
    }

    // MARK: - Step 0: Welcome

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                appIconBadge(size: 54)

                VStack(alignment: .leading, spacing: 3) {
                    Text(appState.tr("Welcome to MeMeet", ru: "Добро пожаловать в MeMeet"))
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(MeMeetTheme.textPrimary)

                    Text(appState.tr(
                        "Fast on-device dictation, dual-channel meeting notes, and hands-free Live Action Mode.",
                        ru: "Быстрая локальная диктовка, двухканальная запись созвонов и Live-режим голосовых команд."
                    ))
                    .font(.system(size: 12.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(spacing: 8) {
                welcomeFeatureRow(
                    icon: "waveform.badge.mic",
                    accent: MeMeetTheme.recordGreen,
                    title: appState.tr(
                        "Instant Local Dictation + Tactile Clicks",
                        ru: "Мгновенная локальная диктовка + тактильные клики"
                    ),
                    subtitle: appState.tr(
                        "Dictate anywhere with ultra-light micro-clicks on start and insert — 100% private on Apple Silicon.",
                        ru: "Диктуйте в любом приложении с лёгкими тактильными кликами — всё работает локально на Mac."
                    )
                )

                welcomeFeatureRow(
                    icon: "person.2.wave.2.fill",
                    accent: MeMeetTheme.accentBlue,
                    title: appState.tr(
                        "Dual-Channel Meeting Transcription + Audio Playback",
                        ru: "Двухканальная запись созвонов + аудиоплеер"
                    ),
                    subtitle: appState.tr(
                        "Record your mic and remote speakers with speaker labels, inline .m4a playback, and AI summaries.",
                        ru: "Запись микрофона и собеседников с диаризацией, плеером .m4a и AI-итогами созвона."
                    )
                )

                welcomeFeatureRow(
                    icon: "bolt.circle.fill",
                    accent: MeMeetTheme.warningAmber,
                    title: appState.tr(
                        "Live Action Mode",
                        ru: "Live-режим голосовых команд"
                    ),
                    subtitle: appState.tr(
                        "Speak natural commands hands-free to switch apps, manage windows, or run shortcuts and tools.",
                        ru: "Управляйте окнами, приложениями и инструментами голосом без лишних кликов."
                    )
                )
            }

            // Quick preferences strip: Language (EN/RU) + Launch at Login
            HStack(spacing: 14) {
                HStack(spacing: 8) {
                    Text(appState.tr("Language", ru: "Язык"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textSecondary)

                    HStack(spacing: 3) {
                        languageToggleButton(.english, shortTitle: "EN")
                        languageToggleButton(.russian, shortTitle: "RU")
                    }
                    .padding(3)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(MeMeetTheme.border, lineWidth: 1)
                            )
                    )
                }

                Divider()
                    .frame(height: 18)
                    .overlay(MeMeetTheme.border)

                Toggle(isOn: launchAtLoginBinding) {
                    Text(appState.tr("Launch at Login", ru: "Запускать при входе"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                }
                .toggleStyle(.checkbox)
                .disabled(!appState.modelAndUpdateStore.launchAtLoginSupported)
                .help(appState.modelAndUpdateStore.launchAtLoginStatusText)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(MeMeetTheme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(MeMeetTheme.border, lineWidth: 1)
                    )
            )
        }
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { appState.modelAndUpdateStore.launchAtLoginEnabled },
            set: { appState.modelAndUpdateStore.setLaunchAtLogin($0) }
        )
    }

    private func languageToggleButton(_ lang: AppLanguage, shortTitle: String) -> some View {
        let isSelected = appState.appLanguage == lang
        return Button {
            appState.appLanguage = lang
        } label: {
            Text(shortTitle)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isSelected ? .white : MeMeetTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? MeMeetTheme.accentBlue : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func welcomeFeatureRow(
        icon: String,
        accent: Color,
        title: String,
        subtitle: String
    ) -> some View {
        HStack(alignment: .top, spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(0.16))
                    .frame(width: 32, height: 32)
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MeMeetTheme.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(MeMeetTheme.border, lineWidth: 1)
                )
        )
    }

    // MARK: - Step 1: Permissions

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(appState.tr("macOS Permissions", ru: "Разрешения macOS"))
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                    Text(appState.tr(
                        "Grant access so MeMeet can capture speech, record remote meeting audio, and paste globally.",
                        ru: "Выдайте доступы для захвата речи, записи собеседников на созвонах и автовставки текста."
                    ))
                    .font(.system(size: 12))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                }

                Spacer(minLength: 8)

                Button {
                    appState.refreshPermissions()
                } label: {
                    Label(appState.tr("Refresh", ru: "Обновить"), systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.white.opacity(0.06))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(MeMeetTheme.border, lineWidth: 1)
                                )
                        )
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 10) {
                permissionCard(
                    icon: "mic.fill",
                    title: appState.tr("Microphone", ru: "Микрофон"),
                    tag: appState.tr("Required", ru: "Обязательно"),
                    tagTint: MeMeetTheme.recordRed,
                    subtitle: appState.tr(
                        "Voice dictation and your channel on meetings.",
                        ru: "Голосовая диктовка и ваш канал на созвонах."
                    ),
                    isGranted: appState.hasMicPermission,
                    grantedText: appState.tr("Granted", ru: "Разрешено"),
                    pendingText: appState.tr("Needed", ru: "Требуется"),
                    actionTitle: appState.hasMicPermission
                        ? appState.tr("Settings", ru: "Настройки")
                        : appState.tr("Grant", ru: "Разрешить"),
                    isPrimaryAction: !appState.hasMicPermission
                ) {
                    if appState.hasMicPermission {
                        appState.openSystemSettings(pane: "Privacy_Microphone")
                    } else {
                        appState.requestMicPermission()
                    }
                }

                permissionCard(
                    icon: "speaker.wave.2.fill",
                    title: appState.tr("System Audio Recording", ru: "Запись системного звука"),
                    tag: appState.tr("For Meetings", ru: "Для созвонов"),
                    tagTint: MeMeetTheme.accentBlue,
                    subtitle: appState.tr(
                        "Captures remote speakers via native Core Audio Process Tap (no BlackHole needed).",
                        ru: "Захватывает голос собеседников через Core Audio Process Tap без BlackHole."
                    ),
                    isGranted: appState.systemAudioActive,
                    grantedText: appState.tr("Active", ru: "Активно"),
                    pendingText: appState.tr("On First Call", ru: "При первом созвоне"),
                    actionTitle: appState.tr("Open Settings", ru: "Открыть настройки"),
                    isPrimaryAction: false
                ) {
                    appState.openSystemSettings(pane: "Privacy_AudioCapture")
                }

                permissionCard(
                    icon: "hand.raised.fill",
                    title: appState.tr("Accessibility", ru: "Универсальный доступ"),
                    tag: appState.tr("For Global Hotkeys & Auto-Paste", ru: "Хоткеи и автовставка"),
                    tagTint: MeMeetTheme.warningAmber,
                    subtitle: appState.tr(
                        "Enables global dictation hotkeys, auto-paste into any app, and Live Action Mode.",
                        ru: "Нужен для глобальных хоткеев, автовставки текста и Live-режима команд."
                    ),
                    isGranted: appState.hasAccessibilityPermission,
                    grantedText: appState.tr("Granted", ru: "Разрешено"),
                    pendingText: appState.tr("Not granted", ru: "Не выдано"),
                    actionTitle: appState.hasAccessibilityPermission
                        ? appState.tr("Settings", ru: "Настройки")
                        : appState.tr("Open Settings", ru: "Открыть настройки"),
                    isPrimaryAction: !appState.hasAccessibilityPermission
                ) {
                    appState.requestAccessibilityPermission()
                }
            }

            Spacer(minLength: 0)
        }
        .onAppear {
            if !appState.isPreviewMode {
                appState.refreshPermissions()
            }
        }
    }

    private func permissionCard(
        icon: String,
        title: String,
        tag: String,
        tagTint: Color,
        subtitle: String,
        isGranted: Bool,
        grantedText: String,
        pendingText: String,
        actionTitle: String,
        isPrimaryAction: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill((isGranted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber).opacity(0.14))
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isGranted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)

                    Text(tag)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tagTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(tagTint.opacity(0.14)))
                }

                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(isGranted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
                        .frame(width: 6.5, height: 6.5)
                    Text(isGranted ? grantedText : pendingText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isGranted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill((isGranted ? MeMeetTheme.recordGreen : MeMeetTheme.warningAmber).opacity(0.14))
                )

                Button(action: action) {
                    Text(actionTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isPrimaryAction ? .white : MeMeetTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isPrimaryAction ? MeMeetTheme.accentBlue : Color.white.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MeMeetTheme.cardBg)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(MeMeetTheme.border, lineWidth: 1)
                )
        )
    }

    // MARK: - Step 2: Audio & Tactile Sound Check

    private var audioAndEarconsStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(appState.tr("Audio & Tactile Sound Check", ru: "Проверка звука и отклика"))
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Text(appState.tr(
                    "Choose your microphone, test MeMeet's subtle tactile click feedback, and verify your dictation shortcut.",
                    ru: "Выберите микрофон, проверьте лёгкие тактильные клики и посмотрите хоткей диктовки."
                ))
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textSecondary)
            }

            // Card 1: Microphone Picker
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        appState.tr("Microphone Input", ru: "Входной микрофон"),
                        systemImage: "mic.fill"
                    )
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.textPrimary)

                    Spacer()

                    Button {
                        appState.refreshAudioDevicesAndApps()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MeMeetTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help(appState.tr("Refresh audio devices", ru: "Обновить список микрофонов"))
                }

                Picker("", selection: $appState.selectedMicUID) {
                    Text(appState.tr("System Default", ru: "Системный по умолчанию"))
                        .tag("")
                    ForEach(appState.availableInputDevices) { device in
                        Text(device.isDefault
                            ? "\(device.name) (\(appState.tr("Default", ru: "По умолчанию")))"
                            : device.name
                        )
                        .tag(device.uid)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(13)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(MeMeetTheme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(MeMeetTheme.border, lineWidth: 1)
                    )
            )

            // Card 2: Tactile Earcons
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(appState.tr("Sound Feedback (Earcons)", ru: "Звуковой отклик (клики)"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                    Text(appState.tr(
                        "Crisp, subtle tactile clicks when dictation starts or inserts text — no spoken voice.",
                        ru: "Лёгкие тактильные микро-клики при старте и вставке диктовки — без озвучки голосом."
                    ))
                    .font(.system(size: 11.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                }

                Spacer(minLength: 10)

                Button {
                    appState.previewEarcon(.dictationInsert)
                } label: {
                    Label(appState.tr("Test Click", ru: "Тест клика"), systemImage: "speaker.wave.2.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(MeMeetTheme.border, lineWidth: 1)
                                )
                        )
                }
                .buttonStyle(.plain)

                Toggle("", isOn: $appState.earconsEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(13)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(MeMeetTheme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(MeMeetTheme.border, lineWidth: 1)
                    )
            )

            // Card 3: Dictation Shortcut Preview
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(MeMeetTheme.accentBlue.opacity(0.16))
                        .frame(width: 34, height: 34)
                    Image(systemName: "keyboard")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.accentBlue)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.tr("Dictation Shortcut", ru: "Хоткей диктовки"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                    Text(appState.tr(
                        "You can customize Push-to-Talk, Hands-Free, and Live Action hotkeys anytime in Settings.",
                        ru: "Хоткеи для удержания, переключения и Live-режима можно изменить в Настройках."
                    ))
                    .font(.system(size: 11.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                }

                Spacer(minLength: 8)

                Text(appState.primaryHotkeySummary)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(MeMeetTheme.elevatedBg)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(MeMeetTheme.strongBorder, lineWidth: 1)
                            )
                    )
            }
            .padding(13)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(MeMeetTheme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(MeMeetTheme.border, lineWidth: 1)
                    )
            )

            Spacer(minLength: 0)
        }
        .onAppear {
            if !appState.isPreviewMode {
                appState.refreshAudioDevicesAndApps()
            }
        }
    }

    // MARK: - Step 3: Ready to Dictate

    private var readyToDictateStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(appState.tr("Ready to Dictate", ru: "Всё готово к диктовке"))
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                Text(appState.tr(
                    "Click inside the sandbox below and press \(appState.primaryHotkeySummary), or tap Try 5s Dictation.",
                    ru: "Поставьте курсор в поле ниже и нажмите \(appState.primaryHotkeySummary), или нажмите «Тест диктовки 5с»."
                ))
                .font(.system(size: 12))
                .foregroundStyle(MeMeetTheme.textSecondary)
            }

            // Sandbox text box
            ZStack(alignment: .topLeading) {
                TextEditor(text: $sandboxText)
                    .font(.system(size: 13.5))
                    .foregroundStyle(MeMeetTheme.textPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(10)

                if sandboxText.isEmpty {
                    Text(appState.tr(
                        "Click here and dictate a quick sentence… e.g. \"Send the Q3 roadmap summary to Alex.\"",
                        ru: "Кликните сюда и продиктуйте фразу… например: «Отправь итоги созвона команде в 18:00»."
                    ))
                    .font(.system(size: 13))
                    .foregroundStyle(MeMeetTheme.textMuted)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 14)
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 148)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(MeMeetTheme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(
                                appState.dictationPhase == .recording ? MeMeetTheme.recordGreen : MeMeetTheme.border,
                                lineWidth: appState.dictationPhase == .recording ? 1.5 : 1
                            )
                    )
            )

            // Live dictation indicator + Try 5s Dictation button
            HStack(spacing: 10) {
                Button {
                    triggerQuickDictationTest()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: appState.dictationPhase == .recording ? "stop.circle.fill" : "mic.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text(quickTestButtonTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(appState.dictationPhase == .recording ? MeMeetTheme.recordRed : MeMeetTheme.accentBlue)
                    )
                }
                .buttonStyle(.plain)
                .disabled(appState.dictationPhase == .finalizing)

                if appState.dictationPhase == .recording {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(MeMeetTheme.recordGreen)
                            .frame(width: 7, height: 7)
                        Text(appState.liveDisplayText.isEmpty
                            ? appState.tr("Listening…", ru: "Слушаю…")
                            : appState.liveDisplayText
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(appState.tr("Hotkey:", ru: "Хоткей:"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(MeMeetTheme.textMuted)
                        Text(appState.primaryHotkeySummary)
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MeMeetTheme.textPrimary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .stroke(MeMeetTheme.border, lineWidth: 1)
                                    )
                            )
                    }
                }

                Spacer(minLength: 0)
            }

            if !sandboxText.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(MeMeetTheme.recordGreen)
                    Text(appState.tr(
                        "Nice! You're ready to dictate across any macOS app.",
                        ru: "Отлично! Теперь вы можете диктовать в любом приложении на Mac."
                    ))
                    .font(.system(size: 11.5))
                    .foregroundStyle(MeMeetTheme.textSecondary)
                }
            }

            Spacer(minLength: 0)
        }
    }

    private var quickTestButtonTitle: String {
        if appState.dictationPhase == .recording {
            if let remaining = quickTestRemainingSeconds {
                return appState.tr("Stop (\(remaining)s)", ru: "Стоп (\(remaining)с)")
            }
            return appState.tr("Stop Dictation", ru: "Остановить диктовку")
        }
        return appState.tr("Try 5s Dictation", ru: "Тест диктовки 5с")
    }

    private func triggerQuickDictationTest() {
        if appState.dictationPhase == .recording {
            cancelQuickTest(stopDictationIfRunning: true)
            return
        }
        cancelQuickTest(stopDictationIfRunning: false)
        appState.toggleDictation()
        quickTestRemainingSeconds = 5

        quickTestTask = Task { @MainActor in
            for remaining in stride(from: 4, through: 0, by: -1) {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                guard appState.dictationPhase == .recording else {
                    quickTestRemainingSeconds = nil
                    quickTestTask = nil
                    return
                }
                if remaining == 0 {
                    quickTestRemainingSeconds = nil
                    quickTestTask = nil
                    appState.toggleDictation()
                } else {
                    quickTestRemainingSeconds = remaining
                }
            }
        }
    }

    private func cancelQuickTest(stopDictationIfRunning: Bool) {
        quickTestTask?.cancel()
        quickTestTask = nil
        quickTestRemainingSeconds = nil
        if stopDictationIfRunning && appState.dictationPhase == .recording {
            appState.toggleDictation()
        }
    }

    // MARK: - Bottom Navigation Bar

    private var bottomNavigationBar: some View {
        HStack(spacing: 10) {
            Button(appState.tr("Skip", ru: "Пропустить")) {
                cancelQuickTest(stopDictationIfRunning: true)
                appState.completeOnboarding()
                onFinish?()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(MeMeetTheme.textMuted)

            Spacer()

            if currentStep > 0 {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        currentStep = max(0, currentStep - 1)
                    }
                } label: {
                    Text(appState.tr("Back", ru: "Назад"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.07))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(MeMeetTheme.border, lineWidth: 1)
                                )
                        )
                }
                .buttonStyle(.plain)
            }

            if currentStep < totalSteps - 1 {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        currentStep = min(totalSteps - 1, currentStep + 1)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(appState.tr("Continue", ru: "Далее"))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(MeMeetTheme.accentBlue)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    cancelQuickTest(stopDictationIfRunning: true)
                    appState.completeOnboarding()
                    onFinish?()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(appState.tr("Finish Setup", ru: "Завершить настройку"))
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(MeMeetTheme.recordGreen)
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - App Icon Helper

    @ViewBuilder
    private func appIconBadge(size: CGFloat) -> some View {
        if let icon = MeMeetApp.loadAppIconImage() {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [MeMeetTheme.accentBlue, MeMeetTheme.recordGreen],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: size, height: size)
                Image(systemName: "waveform")
                    .font(.system(size: size * 0.48, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
    }
}

// MARK: - Update Available Sheet

struct UpdateAvailableSheet: View {
    @ObservedObject var appState: AppState
    let release: AppReleaseInfo
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 14) {
                updateIconBadge

                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.tr("Update Available", ru: "Доступно обновление"))
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(MeMeetTheme.textPrimary)

                    HStack(spacing: 7) {
                        Text("v\(appState.modelAndUpdateStore.currentVersion)")
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(MeMeetTheme.textSecondary)

                        Image(systemName: "arrow.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MeMeetTheme.textMuted)

                        Text(release.tagName)
                            .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(MeMeetTheme.recordGreen)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule()
                                    .fill(MeMeetTheme.recordGreen.opacity(0.16))
                                    .overlay(
                                        Capsule().stroke(MeMeetTheme.recordGreen.opacity(0.35), lineWidth: 1)
                                    )
                            )

                        if let publishedAt = release.publishedAt {
                            Text("· \(publishedAt.formatted(date: .abbreviated, time: .omitted))")
                                .font(.system(size: 11))
                                .foregroundStyle(MeMeetTheme.textMuted)
                        }
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider().overlay(MeMeetTheme.border)

            // Release Title + Notes
            VStack(alignment: .leading, spacing: 10) {
                if !release.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(release.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                }

                ScrollView {
                    Text(formattedNotes)
                        .font(.system(size: 12.5))
                        .foregroundStyle(MeMeetTheme.textPrimary.opacity(0.88))
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, minHeight: 165, maxHeight: 240)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(MeMeetTheme.cardBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(MeMeetTheme.border, lineWidth: 1)
                        )
                )
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)

            Divider().overlay(MeMeetTheme.border)

            // Footer Actions
            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Image(systemName: release.dmgDownloadURL != nil ? "opticaldiscdrive" : "safari")
                        .font(.system(size: 11))
                        .foregroundStyle(MeMeetTheme.textMuted)
                    Text(release.dmgDownloadURL != nil
                        ? appState.tr("Opens direct .dmg download", ru: "Откроет загрузку .dmg")
                        : appState.tr("Opens GitHub Release page", ru: "Откроет страницу релиза GitHub")
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(MeMeetTheme.textMuted)
                }

                Spacer()

                Button {
                    onDismiss()
                } label: {
                    Text(appState.tr("Later", ru: "Позже"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MeMeetTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.07))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(MeMeetTheme.border, lineWidth: 1)
                                )
                        )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)

                Button {
                    appState.modelAndUpdateStore.openReleasePage()
                    onDismiss()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(appState.tr("Download Update", ru: "Скачать обновление"))
                    }
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(MeMeetTheme.accentBlue)
                    )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .frame(width: 480)
        .background(MeMeetTheme.detailBg)
        .preferredColorScheme(.dark)
    }

    private var formattedNotes: String {
        let trimmed = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return appState.tr(
                "Bug fixes, reliability improvements, and performance optimizations.",
                ru: "Исправления ошибок, повышение стабильности и оптимизация производительности."
            )
        }
        return trimmed
    }

    @ViewBuilder
    private var updateIconBadge: some View {
        if let icon = MeMeetApp.loadAppIconImage() {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 46, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(MeMeetTheme.recordGreen.opacity(0.18))
                    .frame(width: 46, height: 46)
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(MeMeetTheme.recordGreen)
            }
        }
    }
}
