import AppKit
import SwiftUI

enum LaunchStatus {
    case ready, setup

    var title: String { self == .ready ? "Bereit" : "Einrichtung erforderlich" }

    var tint: Color {
        switch self {
        case .ready: Color(red: 0.60, green: 0.88, blue: 0.77)
        case .setup: Color(red: 1, green: 0.82, blue: 0.62)
        }
    }
}

struct LaunchHome<ModeControl: View, SessionActions: View>: View {
    let status: LaunchStatus?
    let description: String
    let displaySummary: String?
    let memorySummary: String?
    let settings: () -> Void
    let inputHelp: () -> Void
    let controllerHub: () -> Void
    var wallpaper = Bundle.main.image(forResource: "LaunchBackground")
    @ViewBuilder let modeControl: ModeControl
    @ViewBuilder let sessionActions: SessionActions

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let background = Color(red: 0.035, green: 0.064, blue: 0.105)
    private let accent = Color(red: 0.67, green: 0.84, blue: 1)

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 630
            VStack(spacing: 0) {
                hero(compact: compact)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                controlBar(compact: compact)
            }
        }
        .background { artwork }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func hero(compact: Bool) -> some View {
        let inset: CGFloat = compact ? 22 : 36
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Spacer()
                if let status {
                    Label(status.title,
                          systemImage: status == .ready ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(status.tint)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(background.opacity(0.82), in: .capsule)
                }
            }
            Spacer(minLength: 4)
            ViewThatFits(in: .vertical) {
                heroActions(compact: compact)
                ScrollView { heroActions(compact: true) }
                    .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxWidth: 430, alignment: .leading)
        }
        .padding(.horizontal, inset)
        .padding(.top, compact ? 18 : 24)
        .padding(.bottom, compact ? 21 : 31)
    }

    private func heroActions(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("SteamOS")
                .font(.system(size: compact ? 43 : 58, weight: .semibold)).tracking(compact ? -1.6 : -2.5)
                .accessibilityAddTraits(.isHeader)
            Text(description)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.84))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 5)
            modeControl.padding(.top, 20)
            sessionActions.frame(minHeight: 43, alignment: .leading).padding(.top, 13)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var artwork: some View {
        GeometryReader { geometry in
            ZStack {
                background
                if let wallpaper {
                    Image(nsImage: wallpaper).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .trailing)
                        .clipped()
                }
                LinearGradient(stops: [
                    .init(color: background.opacity(0.87), location: 0),
                    .init(color: background.opacity(0.43), location: 0.49),
                    .init(color: background.opacity(0.06), location: 1)
                ], startPoint: .leading, endPoint: .trailing)
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.34),
                    .init(color: background.opacity(0.53), location: 0.68),
                    .init(color: background.opacity(0.92), location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func controlBar(compact: Bool) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(.white.opacity(0.13)).frame(height: 1)
            if compact {
                VStack(spacing: 5) {
                    if displaySummary != nil || memorySummary != nil {
                        configuration
                    }
                    navigation
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 12) {
                    configuration
                    Spacer(minLength: 0)
                    navigation
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 9)
            }
        }
        .background {
            if reduceTransparency {
                background
            } else {
                Rectangle().fill(.regularMaterial)
            }
        }
    }

    private var navigation: some View {
        HStack(spacing: 3) {
            LaunchNavigationAction(title: "Tastatur & Maus", symbol: "keyboard", action: inputHelp)
            LaunchNavigationAction(title: "Controller", symbol: "gamecontroller", action: controllerHub)
            LaunchNavigationAction(title: "Einstellungen", symbol: "slider.horizontal.3", action: settings)
        }
    }

    private var configuration: some View {
        HStack(spacing: 13) {
            if let displaySummary {
                configurationValue("Anzeige", icon: "display", value: displaySummary)
            }
            if let memorySummary {
                configurationValue("Arbeitsspeicher", icon: "memorychip", value: memorySummary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private func configurationValue(_ name: String, icon: String, value: String) -> some View {
        Label(value, systemImage: icon)
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(accent)
            .accessibilityLabel(name)
            .accessibilityValue(value)
    }
}

struct LaunchButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let blue = Color(red: 0.64, green: 0.85, blue: 1)
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(enabled ? Color(red: 0.05, green: 0.15, blue: 0.24) : .white.opacity(0.58))
            .padding(.horizontal, 19)
            .frame(minHeight: 43)
            .background(enabled ? blue.opacity(configuration.isPressed ? 0.76 : 1) : .white.opacity(0.13),
                        in: .rect(cornerRadius: 8))
            .contentShape(.rect(cornerRadius: 8))
    }
}

struct LaunchModePicker: View {
    @Binding var selection: SteamStartupView
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 3) {
            entry(.gaming, icon: "gamecontroller")
            entry(.desktop, icon: "display")
        }
        .padding(3)
        .background(.black.opacity(0.28), in: .rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.14)).allowsHitTesting(false)
        }
        .opacity(enabled ? 1 : 0.60)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Startansicht")
    }

    private func entry(_ mode: SteamStartupView, icon: String) -> some View {
        let selected = mode == selection
        return Button {
            selection = mode
        } label: {
            Label(mode == .gaming ? "Spielmodus" : "Desktop", systemImage: icon)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 10)
                .frame(minHeight: 28)
                .foregroundStyle(.white.opacity(selected ? 1 : 0.74))
                .background(selected ? .white.opacity(0.18) : .clear, in: .rect(cornerRadius: 6))
                .contentShape(.rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct LaunchNavigationAction: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(minHeight: 34)
                .background(hovered ? .white.opacity(0.12) : .clear, in: .rect(cornerRadius: 8))
                .contentShape(.rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

struct HostControlGroup<Content: View>: View {
    @ViewBuilder let content: Content

    private var cluster: some View { HStack(spacing: 1) { content }.padding(3) }

    var body: some View {
        if #available(macOS 26, *) {
            cluster.glassEffect(.regular, in: .capsule)
        } else {
            cluster.background(.regularMaterial, in: .capsule)
                .overlay { Capsule().strokeBorder(.primary.opacity(0.09)).allowsHitTesting(false) }
        }
    }
}

struct HostControlButton: View {
    let title: String
    let symbol: String
    var selected = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(enabled ? 0.86 : 0.35))
                .frame(width: 31, height: 27)
                .background(selected || (hovered && enabled) ? Color.primary.opacity(0.09) : Color.clear, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct HostSheet<Content: View>: View {
    let title: String
    let symbol: String
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor.opacity(0.13), in: .rect(cornerRadius: 9))
                    .accessibilityHidden(true)
                Text(title).font(.system(size: 21, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 10)
                Button("Schließen", action: close)
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background {
                LinearGradient(colors: [Color(red: 0.095, green: 0.159, blue: 0.24), .clear],
                               startPoint: .topLeading, endPoint: .trailing)
            }
            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
            content
        }
        .frame(width: 430)
        .foregroundStyle(.white)
        .background(Color(red: 0.059, green: 0.09, blue: 0.14))
        .tint(Color(red: 0.42, green: 0.72, blue: 0.99))
        .environment(\.colorScheme, .dark)
    }
}

struct InputHelp: View {
    let accelerated: Bool
    var focusGuest: (() -> Void)?
    var releaseGuest: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                detail("Maus & Trackpad", symbol: "cursorarrow",
                       text: "Klicke auf das SteamOS-Bild, um Maus und Tastatur an SteamOS zu übergeben.")
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Label("Tastaturkürzel", systemImage: "keyboard")
                        .font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    VStack(spacing: 0) {
                        shortcut("In SteamOS kopieren", keys: "⌃ C", spokenKeys: "Control und C")
                        Divider().padding(.horizontal, 11)
                        shortcut("In SteamOS einfügen", keys: "⌃ V", spokenKeys: "Control und V")
                        if accelerated {
                            Divider().padding(.horizontal, 11)
                            shortcut("Mac-App wechseln", keys: "⌘ ⇥", spokenKeys: "Command und Tabulator")
                        }
                    }
                    .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 9))
                    Text("Das Tastaturlayout änderst du in SteamOS unter Systemeinstellungen › Tastatur.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
            if let focusGuest, let releaseGuest {
                Divider()
                HStack(spacing: 10) {
                    Spacer(minLength: 0)
                    Button("Am Mac bleiben", systemImage: "macbook", action: releaseGuest)
                    Button("SteamOS steuern", systemImage: "cursorarrow", action: focusGuest)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(.bar)
            }
        }
    }

    private func shortcut(_ title: String, keys: String, spokenKeys: String) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.callout)
            Spacer(minLength: 0)
            Text(keys)
                .font(.system(.caption, design: .monospaced).weight(.medium))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.primary.opacity(0.08), in: .rect(cornerRadius: 5))
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(spokenKeys))
    }

    private func detail(_ title: String, symbol: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(Color.accentColor).frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.semibold))
                Text(text).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
