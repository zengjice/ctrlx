import CtrlxServerCore
import CtrlxServerWorkflows
import CtrlxCommon
import SwiftUI

/// App and terminal appearance share one preset; font settings remain independent.
struct AppearanceSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings

        Form {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Appearance").font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 80, maximum: 100))], alignment: .leading, spacing: 12) {
                        ForEach(AppearancePreset.allCases) { preset in
                            AppearanceTile(
                                preset: preset,
                                isSelected: settings.appearancePreset == preset
                            ) {
                                settings.appearancePreset = preset
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .settingsAnchor(.appAppearance)

                Picker("Font", selection: $settings.fontName) {
                    ForEach(availableFonts, id: \.self) { font in
                        Text(font).tag(font)
                    }
                }
                .settingsAnchor(.terminalAppearance)

                HStack {
                    Text("Size")
                    Slider(value: $settings.fontSize, in: AppSettings.minFontSize...AppSettings.maxFontSize, step: 1)
                        .accessibilityLabel("Font size")
                        .accessibilityIdentifier("settings-font-size")
                    Text("\(Int(settings.fontSize)) pt")
                        .monospacedDigit()
                        .frame(width: 40)
                }

                TerminalAppearancePreview(fontName: settings.fontName, fontSize: settings.fontSize, theme: settings.theme)

                Toggle("Highlight selected room in sidebar", isOn: $settings.highlightSelectedSidebarSession)
                    .help("Use a subtle theme-matched background behind the selected local or remote room")
            }
            Section {
                Toggle("Agent Chat (Experimental)", isOn: $settings.experimentalAgentChatEnabled)
                    .accessibilityIdentifier("settings-experimental-agent-chat")
                    .settingsAnchor(.agentChat)
            } header: {
                Text("Experimental")
            } footer: {
                Text("Enable Chat/Terminal switching in Agent tabs on this device. Off by default. When enabled, Agent tabs stay in Terminal by default and can switch to Chat unless a display mode was saved. Turning it off returns tabs to Terminal and keeps chat drafts and display preferences.")
            }
        }
        .formStyle(.grouped)
    }
}

/// One selectable appearance preview tile. Shows a stylised mini-window in
/// the appearance's representative colours, the mode's display name, and a
/// blue rounded border when selected.
private struct AppearanceTile: View {
    let preset: AppearancePreset
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                AppearancePreview(preset: preset)
                    .frame(width: 80, height: 54)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(
                                isSelected ? Color.accentColor : Color(nsColor: .separatorColor),
                                lineWidth: isSelected ? 3 : 1
                            )
                    )

                Text(preset.displayName)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .frame(height: 30)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preset.displayName)
        .accessibilityIdentifier("appearance-preset-\(preset.rawValue)")
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}

/// Stylised preview of a tiny app window in the given appearance.
///
/// `system` is rendered as a diagonal split between the light and dark
/// previews so the picker hints at "follows the system" without committing
/// to either side.
private struct AppearancePreview: View {
    let preset: AppearancePreset

    var body: some View {
        switch preset {
        case .system:
            ZStack {
                MiniWindow(theme: .codexLight)
                MiniWindow(theme: .anysphereDark)
                    .mask {
                        GeometryReader { proxy in
                            Path { path in
                                path.move(to: .zero)
                                path.addLine(to: CGPoint(x: proxy.size.width, y: 0))
                                path.addLine(to: CGPoint(x: 0, y: proxy.size.height))
                                path.closeSubpath()
                            }
                        }
                    }
            }
        default:
            MiniWindow(theme: preset.terminalTheme(for: .light))
        }
    }
}

private struct MiniWindow: View {
    let theme: TerminalTheme

    private var background: Color {
        theme.workspaceColorScheme == .dark ? Color(white: 0.12) : Color(white: 0.96)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            background

            HStack(spacing: 4) {
                Circle().fill(Color(red: 0.99, green: 0.37, blue: 0.33)).frame(width: 6, height: 6)
                Circle().fill(Color(red: 0.99, green: 0.74, blue: 0.18)).frame(width: 6, height: 6)
                Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25)).frame(width: 6, height: 6)
                Spacer()
            }
            .padding(6)

            VStack(spacing: 4) {
                Spacer().frame(height: 18)
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(nsColor: theme.palette.background.nativeColor))
                    .overlay(
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(0..<3, id: \.self) { index in
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(Color(nsColor: theme.palette.ansiColors[index + 2].nativeColor))
                                    .frame(height: 2)
                            }
                        }
                        .padding(6)
                    )
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
            }
        }
    }
}

#Preview("Light") {
    let settings = AppSettings()
    settings.appearancePreset = .light
    return AppearanceSettingsView()
        .environment(settings)
        .frame(width: 600, height: 300)
}

#Preview("Dark") {
    let settings = AppSettings()
    settings.appearancePreset = .dark
    return AppearanceSettingsView()
        .environment(settings)
        .frame(width: 600, height: 300)
}

#Preview("System") {
    AppearanceSettingsView()
        .environment(AppSettings())
        .frame(width: 600, height: 300)
}

private var availableFonts: [String] {
    [
        "SF Mono",
        "Menlo",
        "Monaco",
        "Courier New",
        "Andale Mono",
        "Source Code Pro",
        "Fira Code",
        "JetBrains Mono",
    ]
}
