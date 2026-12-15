import SwiftUI

/// The Appearance row in Settings: what is in effect now, with its swatch.
struct AppearanceSummary: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let theme = settings.theme(dark: dark)
        HStack(spacing: Spacing.m) {
            ThemeSwatch(theme: theme, dark: dark, font: settings.fontChoice)
                .frame(width: 56, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(theme?.name ?? "System")
                Text("\(settings.appearance.label) appearance · \(settings.fontChoice.label) font")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Theme, appearance and font")
        .accessibilityValue("\(theme?.name ?? "System") theme, \(settings.appearance.label) appearance, \(settings.fontChoice.label) font")
    }
}

/// Light or dark, a theme for each, and the typeface. Every choice applies
/// as it is tapped, to this screen too.
struct AppearanceView: View {
    @Environment(SettingsStore.self) private var settings
    var device: AppDevice = .current

    var body: some View {
        @Bindable var settings = settings
        ThemedForm {
            Section {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(AppearanceMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("appearance.mode")
            } footer: {
                Text(Self.modeFooter(device: device))
            }

            if settings.appearance != .dark {
                Section("Light Theme") {
                    ThemeGrid(themes: Theme.light, dark: false, selection: $settings.lightThemeID)
                }
            }
            if settings.appearance != .light {
                Section("Dark Theme") {
                    ThemeGrid(themes: Theme.dark, dark: true, selection: $settings.darkThemeID)
                }
            }

            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: Spacing.s)], spacing: Spacing.s) {
                    ForEach(FontChoice.allCases) { choice in
                        FontTile(choice: choice, isSelected: settings.fontChoice == choice) {
                            settings.fontChoice = choice
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: Spacing.m, leading: Spacing.m, bottom: Spacing.m, trailing: Spacing.m))
            } header: {
                Text("Font")
            } footer: {
                Text(Self.fontFooter(device: device))
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .keepsNavigationBar()
        .onAppear { OnDemandFonts.shared.registerCachedFamilies() }
    }

    static func modeFooter(device: AppDevice) -> String {
        "System follows your \(device.name)'s light and dark setting and switches between the two themes below."
    }

    static func fontFooter(device: AppDevice) -> String {
        "Text size follows your \(device.name)'s Text Size setting."
    }
}

/// Swatches for the system look and each theme, in a grid.
private struct ThemeGrid: View {
    let themes: [Theme]
    let dark: Bool
    @Binding var selection: String

    var body: some View {
        // An id that no longer names a theme draws as the system look, so
        // it is shown as selected.
        let selected = Theme.named(selection, dark: dark)?.id ?? Theme.systemID
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: Spacing.m, alignment: .top)], spacing: Spacing.l) {
            ThemeTile(theme: nil, dark: dark, isSelected: selected == Theme.systemID) { selection = Theme.systemID }
            ForEach(themes) { theme in
                ThemeTile(theme: theme, dark: dark, isSelected: selected == theme.id) { selection = theme.id }
            }
        }
        .listRowInsets(EdgeInsets(top: Spacing.l, leading: Spacing.m, bottom: Spacing.l, trailing: Spacing.m))
    }
}

private struct ThemeTile: View {
    let theme: Theme?
    let dark: Bool
    let isSelected: Bool
    let action: () -> Void
    /// Reserves two lines at the tallest font's line height so switching to an
    /// on-demand typeface does not shift the Font section below under the thumb.
    @ScaledMetric(relativeTo: .caption) private var labelHeight: CGFloat = 36

    var body: some View {
        Button(action: action) {
            VStack(spacing: Spacing.xs + 2) {
                ThemeSwatch(theme: theme, dark: dark, font: nil)
                    .aspectRatio(1.4, contentMode: .fit)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.tint, lineWidth: isSelected ? 3 : 0)
                    }
                Text(theme?.name ?? "System")
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: labelHeight, alignment: .top)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme?.name ?? "System")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("theme.\(dark ? "dark" : "light").\(theme?.id ?? Theme.systemID)")
    }
}

/// A theme in miniature: its background, a line of text, a line of
/// secondary text and its accent. `nil` draws the system look for the
/// given appearance.
struct ThemeSwatch: View {
    let theme: Theme?
    let dark: Bool
    /// The typeface for the sample letters; nil keeps the app's.
    let font: FontChoice?

    var body: some View {
        let background = theme?.background.color ?? Color(.systemBackground)
        let surface = theme?.surface.color ?? Color(.secondarySystemBackground)
        let text = theme?.text.color ?? Color(.label)
        let muted = theme?.muted.color ?? Color(.secondaryLabel)
        // The asset by name: `Color.accentColor` follows the active theme's tint.
        let accent = theme?.accent.color ?? Color("AccentColor")
        GeometryReader { geo in
            let unit = geo.size.height / 10
            VStack(alignment: .leading, spacing: unit) {
                HStack(spacing: unit) {
                    Text("Aa")
                        .font((font ?? .standard).sample(size: unit * 3.6, weight: .semibold))
                        .foregroundStyle(text)
                    Spacer(minLength: 0)
                    Circle().fill(accent).frame(width: unit * 2.2, height: unit * 2.2)
                }
                Capsule().fill(muted).frame(width: geo.size.width * 0.5, height: unit)
                Capsule().fill(surface).frame(height: unit * 1.6)
            }
            .padding(unit * 1.4)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .background(background)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
        }
        // The system swatch shows the appearance it is offered for, not
        // the one currently on screen.
        .environment(\.colorScheme, dark ? .dark : .light)
        .accessibilityHidden(true)
    }
}

private struct FontTile: View {
    let choice: FontChoice
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let status = OnDemandFonts.shared.status(for: choice)
        let showsCustomFace = choice.isDownloadable && status == .installed && OnDemandFonts.shared.isRegistered(choice)
        Button(action: action) {
            VStack(spacing: Spacing.xs) {
                Text("Aa")
                    .font(choice.sample(size: 28, weight: .semibold))
                Text(choice.label)
                    .font(choice.sample(size: 12))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            // Each tile shows its own typeface, whatever the app is set to:
            // the environment's design would otherwise restyle them all.
            .fontDesign(showsCustomFace ? nil : choice.fallbackDesign)
            .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64)
            .padding(.vertical, Spacing.s)
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.15)), lineWidth: isSelected ? 3 : 0.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(choice.label) font")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("font.\(choice.rawValue)")
        .overlay(alignment: .topTrailing) {
            if choice.isDownloadable {
                statusBadge(status)
                    .padding(6)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func statusBadge(_ status: OnDemandFonts.Status) -> some View {
        switch status {
        case .installed:
            EmptyView()
        case .downloading:
            ProgressView()
                .controlSize(.mini)
        case .notDownloaded:
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.icloud")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }
}

/// Which Home sections show, and their order: a switch and a drag handle
/// on each.
struct HomeLayoutView: View {
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        ThemedList {
            Section {
                ForEach(settings.homeLayout.order) { section in
                    Toggle(section.label, isOn: Binding(
                        get: { settings.homeLayout.isShown(section) },
                        set: { settings.homeLayout.setShown(section, $0) }
                    ))
                    .accessibilityIdentifier("homeLayout.\(section.rawValue)")
                }
                .onMove { settings.homeLayout.move(fromOffsets: $0, toOffset: $1) }
            } footer: {
                Text("Drag to reorder. A section with nothing in it is left out, and Downloaded always shows when you're offline.")
            }
            Section {
                Picker("Books", selection: $settings.homeShowsList) {
                    Text("Covers").tag(false)
                    Text("List").tag(true)
                }
                .accessibilityIdentifier("homeLayout.books")
            } footer: {
                Text("Also the button at the top of Home.")
            }
            Section {
                Toggle("Show Finished Books", isOn: $settings.homeShowsFinished)
                    .accessibilityIdentifier("homeLayout.showsFinished")
            } footer: {
                Text("Off, Recently Added and Downloaded leave out books you've finished. Up Next always shows what you queued.")
            }
            Section {
                Button("Reset to Default") {
                    settings.homeLayout = .standard
                    settings.homeShowsFinished = false
                }
                .disabled(settings.homeLayout == .standard && !settings.homeShowsFinished)
                    .accessibilityIdentifier("homeLayout.reset")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Home Screen")
        .navigationBarTitleDisplayMode(.inline)
        .keepsNavigationBar()
    }
}
