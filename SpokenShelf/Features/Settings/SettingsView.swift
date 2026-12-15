import ShelfCore
import SwiftUI
import ShelfPhoneCore

/// An overview of six groups. Each row opens a page holding one group's
/// settings and shows the page's value where one value stands for it; the
/// two lone switches stay on the overview.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss
    /// Redraws the switches whose values live outside SettingsStore.
    @State private var syncToggled = false

    var body: some View {
        @Bindable var settings = settings
        NavigationStack {
            ThemedForm {
                Section("Look") {
                    NavigationLink {
                        AppearanceView(device: model.device)
                    } label: {
                        AppearanceSummary()
                    }
                    .accessibilityIdentifier("settings.appearance")
                    NavigationLink("Home Screen") { HomeLayoutView() }
                        .accessibilityIdentifier("settings.homeLayout")
                }

                Section("Listening") {
                    NavigationLink("Playback") {
                        ThemedForm {
                            Picker("Skip Back", selection: $settings.skipBackInterval) {
                                ForEach(SettingsStore.skipIntervalOptions, id: \.self) { Text("\($0) seconds").tag($0) }
                            }
                            Picker("Skip Forward", selection: $settings.skipForwardInterval) {
                                ForEach(SettingsStore.skipIntervalOptions, id: \.self) { Text("\($0) seconds").tag($0) }
                            }
                            Toggle("Smart Rewind After Pause", isOn: $settings.smartRewind)
                            Toggle("Remember Speed per Book", isOn: $settings.rememberSpeedPerBook)
                            Picker("Default Speed", selection: $settings.defaultSpeed) {
                                ForEach([0.75, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0], id: \.self) { Text(TimeFormat.speed(Float($0))).tag($0) }
                            }
                            Picker("Progress Bar Shows", selection: $settings.scrubberScope) {
                                ForEach(SettingsStore.ScrubberScope.allCases) { Text($0.label).tag($0) }
                            }
                            Toggle("Show Time at Playback Speed", isOn: $settings.speedAdjustedTime)
                            Toggle("Continue to Next Book in Series", isOn: $settings.continueToNextInSeries)
                            if model.device.supportsCarPlay {
                                Toggle("Resume When CarPlay Connects", isOn: $settings.resumeOnCarPlay)
                            }
                        }
                        .navigationTitle("Playback")
                        .keepsNavigationBar()
                    }
                    .accessibilityIdentifier("settings.playback")

                    NavigationLink {
                        ThemedForm {
                            Stepper(value: $settings.sleepTimerMinutes, in: 5...120, step: 5) {
                                LabeledContent("Default Duration", value: "\(settings.sleepTimerMinutes) min")
                            }
                            Toggle("Fade Out", isOn: $settings.sleepTimerFade)
                            if model.sleepTimer.supportsShake {
                                Toggle("Shake to Extend", isOn: $settings.shakeToExtend)
                            }
                            Toggle("Chime When It Stops", isOn: $settings.sleepChime)
                            Picker("Rewind After Sleep", selection: $settings.sleepRewind) {
                                ForEach(SettingsStore.sleepRewindOptions, id: \.self) { seconds in
                                    Text(seconds == 0 ? "None" : "\(seconds / 60) min").tag(seconds)
                                }
                            }
                            Toggle("Start Automatically", isOn: $settings.autoSleepTimer)
                            if settings.autoSleepTimer {
                                DatePicker("From", selection: minuteBinding($settings.autoSleepStart), displayedComponents: .hourAndMinute)
                                DatePicker("Until", selection: minuteBinding($settings.autoSleepEnd), displayedComponents: .hourAndMinute)
                            }
                        }
                        .navigationTitle("Sleep Timer")
                        .keepsNavigationBar()
                    } label: {
                        LabeledContent("Sleep Timer", value: "\(settings.sleepTimerMinutes) min")
                    }
                    .accessibilityIdentifier("settings.sleepTimer")

                    NavigationLink {
                        ThemedForm {
                            Section {
                                Toggle("Lock Screen Controls", isOn: Binding(get: { !settings.limitLockScreenControls },
                                                                             set: { settings.limitLockScreenControls = !$0 }))
                                    .accessibilityIdentifier("settings.lockScreenControls")
                                if !settings.limitLockScreenControls {
                                    Toggle("Lock Screen Scrubbing", isOn: $settings.lockScreenScrubbing)
                                        .accessibilityIdentifier("settings.lockScreenScrubbing")
                                    Picker("Lock Screen Buttons", selection: $settings.lockScreenButtons) {
                                        ForEach(SettingsStore.LockScreenButtons.allCases) { Text($0.label).tag($0) }
                                    }
                                    // Presses arrive as next and previous: in Chapters
                                    // they are the chapter buttons, in None not offered.
                                    if settings.lockScreenButtons == .skip {
                                        Picker("Headphone Double and Triple Press", selection: $settings.headphonePresses) {
                                            ForEach(SettingsStore.HeadphonePresses.allCases) { Text($0.label).tag($0) }
                                        }
                                    }
                                }
                            } footer: {
                                Text(Self.lockScreenFooter(limitControls: settings.limitLockScreenControls, device: model.device))
                            }
                        }
                        .navigationTitle("Lock Screen & Remotes")
                        .keepsNavigationBar()
                    } label: {
                        // An empty LabeledContent reads as a row with no name,
                        // here and on the Apple Watch row.
                        if settings.limitLockScreenControls {
                            LabeledContent("Lock Screen & Remotes", value: "Play and Pause Only")
                        } else {
                            Text("Lock Screen & Remotes")
                        }
                    }
                    .accessibilityIdentifier("settings.lockScreen")
                }

                Section("Downloads") {
                    NavigationLink {
                        ThemedForm {
                            Section {
                                Toggle("Download Books When I Start Them", isOn: $settings.autoDownload)
                                Picker("Download the Next in Series", selection: $settings.nextInSeriesDownload) {
                                    ForEach(SettingsStore.NextInSeriesDownload.allCases) { Text($0.label).tag($0) }
                                }
                                .accessibilityIdentifier("settings.nextInSeries")
                                Toggle("Download over Cellular", isOn: $settings.downloadOverCellular)
                                Picker("Remove Finished Downloads", selection: $settings.removeFinished) {
                                    ForEach(RemoveFinished.allCases) { Text($0.label).tag($0) }
                                }
                                NavigationLink("Storage") { StorageView() }
                                    .accessibilityIdentifier("settings.storage")
                            } footer: {
                                if let footer = Self.nextInSeriesFooter(settings.nextInSeriesDownload, device: model.device) {
                                    Text(footer)
                                }
                            }
                        }
                        .navigationTitle("Downloads")
                        .keepsNavigationBar()
                    } label: {
                        LabeledContent("Downloads", value: StorageView.bytes(model.downloads.totalBytesOnDisk))
                    }
                    .accessibilityIdentifier("settings.downloads")
                    // With a paired watch that has the app, or one heard from.
                    let watch = model.watchStorage
                    if watch.hasWatchApp || watch.report != nil || watch.hasPairedWatch {
                        NavigationLink { WatchStorageSettingsView() } label: {
                            if watch.needsWatchApp {
                                LabeledContent("Apple Watch", value: "Not installed")
                            } else if watch.report != nil {
                                LabeledContent("Apple Watch") { Text("^[\(watch.books.filter { watch.state(of: $0.id) == .onWatch }.count) book](inflect: true)") }
                            } else {
                                Text("Apple Watch")
                            }
                        }
                        .accessibilityIdentifier("settings.watch")
                    }
                }

                Section {
                    Toggle("Show Books in Spotlight", isOn: Binding(get: { model.systemSearch.isEnabled }, set: {
                        model.systemSearch.setEnabled($0, books: model.cache.books)
                        syncToggled.toggle()
                    }))
                    .id(syncToggled)
                    .accessibilityIdentifier("settings.spotlight")
                } header: {
                    Text("System")
                } footer: {
                    Text("Off, nothing about your library is shared with Spotlight or Siri. The app adds no Siri phrases of its own: to use your voice, make a shortcut from its actions in the Shortcuts app.")
                }

                if let sync = model.settingsSync {
                    Section {
                        Toggle("Sync Settings with iCloud", isOn: Binding(get: { sync.isEnabled }, set: { sync.isEnabled = $0; syncToggled.toggle() }))
                            .id(syncToggled)
                    } footer: {
                        Text("Keeps these settings, your themes and each book's speed the same on your devices. Sign-in details and downloads stay on this device.")
                    }
                }

                Section("Account") {
                    NavigationLink {
                        ThemedForm { ServerSection() }
                            .navigationTitle("Server")
                            .keepsNavigationBar()
                    } label: {
                        LabeledContent("Server", value: model.isDemo ? "Demo library" : model.auth.serverStore.config.shownHost)
                    }
                    .accessibilityIdentifier("settings.server")
                }

                Section("About") {
                    NavigationLink {
                        ThemedForm {
                            LabeledContent("Version", value: Self.version)
                            NavigationLink("Licences") { LicencesView() }
                            ShareLink(item: DiagnosticsExport.write(model: model), preview: SharePreview("SpokenShelf Diagnostics")) {
                                Text("Export Diagnostics")
                            }
                        }
                        .navigationTitle("About")
                        .keepsNavigationBar()
                    } label: {
                        LabeledContent("About", value: Self.version)
                    }
                    .accessibilityIdentifier("settings.about")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .keepsNavigationBar()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("settings.done")
                }
            }
        }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    static func lockScreenFooter(limitControls: Bool, device: AppDevice) -> String {
        guard limitControls else {
            return "With scrubbing off, the lock screen's progress bar can't be dragged, so a stray touch can't move you hours."
        }
        return device.supportsCarPlay
            ? "The lock screen, Control Center, CarPlay and headphones offer play and pause only."
            : "The lock screen, Control Center and headphones offer play and pause only."
    }

    static func nextInSeriesFooter(_ choice: SettingsStore.NextInSeriesDownload, device: AppDevice) -> String? {
        switch choice {
        case .off:
            return nil
        case .atStart:
            return "When you start a book in a series, the book after it downloads too."
        case .atHalf, .atEighty:
            return "The next book in a series downloads once you are that far through the one you're listening to, so it is ready when you finish without filling your \(device.name) early."
        }
    }

    private func minuteBinding(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(
            get: { Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: Date()) ?? Date() },
            set: {
                let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
                minutes.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            }
        )
    }
}

private extension ServerConfig {
    var shownHost: String { primaryURL?.host() ?? url }
}

/// Address, optional local address, custom headers, signed-in user, Sign
/// Out. Changing the address goes through sign-in again.
private struct ServerSection: View {
    @Environment(AppModel.self) private var model
    @Environment(AuthStore.self) private var auth
    @Environment(\.leaveDemo) private var leaveDemo
    @State private var confirmSignOut = false
    @State private var changeAddress = false

    var body: some View {
        Section {
            if model.isDemo {
                LabeledContent("Server", value: "Demo library")
            } else {
                LabeledContent("Address", value: auth.serverStore.config.shownHost)
                // Each confirmation hangs off the button that asks for it:
                // iOS 26 shows it as a popover pointing at whatever it is
                // attached to, and on the section that is the wrong place.
                Button("Change Address…") { changeAddress = true }
                    .confirmationDialog("Change the server address?", isPresented: $changeAddress, titleVisibility: .visible) {
                        Button("Sign Out and Change", role: .destructive) { model.signOut() }
                    } message: {
                        Text("You'll sign in again on the new server.")
                    }
                NavigationLink("Local Address") { LocalAddressView() }
                CustomHeadersLink()
                NavigationLink("Accounts") { AccountsView() }
                    .accessibilityIdentifier("settings.accounts")
            }
            if auth.sessionEnded {
                NavigationLink {
                    SignInAgainForm(isModal: false)
                } label: {
                    SignInAgainNoticeLabel()
                }
                .accessibilityIdentifier("signInAgain.notice")
            } else if case .signedIn(let user) = auth.state {
                LabeledContent("Signed In As", value: user.username)
            }
            Button(model.isDemo ? "Leave Demo" : "Sign Out", role: .destructive) { confirmSignOut = true }
                .accessibilityIdentifier("settings.signOut")
                .confirmationDialog(model.isDemo ? "Leave the demo library?" : "Sign out?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                    Button(model.isDemo ? "Leave Demo" : "Sign Out", role: .destructive) {
                        model.signOut()
                        if model.isDemo { leaveDemo() }
                    }
                } message: {
                    Text("Downloads stay on this device. Listening not yet synced is kept and sent when you sign in again.")
                }
        } footer: {
            if model.isDemo { Text("The demo library is built in and works without a server.") }
        }
    }
}

/// The accounts saved on this device: switch to one, add one, remove one.
private struct AccountsView: View {
    @Environment(AppModel.self) private var model
    @Environment(Accounts.self) private var accounts
    @Environment(\.accountActions) private var actions
    @State private var removing: Accounts.Saved?

    var body: some View {
        ThemedList {
            Section {
                ForEach(accounts.saved) { account in
                    let isActive = account.id == accounts.activeID
                    Button {
                        if !isActive { actions.switchTo(account.id) }
                    } label: {
                        HStack {
                            Text(account.label.isEmpty ? "Not signed in" : account.label)
                            Spacer()
                            if isActive { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
                        }
                        .contentShape(Rectangle())
                    }
                    .foregroundStyle(.primary)
                    .accessibilityValue(isActive ? "In use" : "")
                    .accessibilityHint(isActive ? "" : "Switches to this account")
                    .accessibilityIdentifier("accounts.row")
                    .swipeActions {
                        if accounts.saved.count > 1 {
                            Button("Remove", role: .destructive) { removing = account }
                        }
                    }
                    .contextMenu {
                        if accounts.saved.count > 1 {
                            Button("Remove Account", systemImage: "trash", role: .destructive) { removing = account }
                        }
                    }
                    .confirmationDialog(
                        "Remove this account?",
                        isPresented: Binding(
                            get: { removing?.id == account.id },
                            set: { if !$0, removing?.id == account.id { removing = nil } }
                        ),
                        titleVisibility: .visible
                    ) {
                        Button("Remove Account and Its Downloads", role: .destructive) { actions.remove(account.id) }
                    } message: {
                        Text("\(account.label.isEmpty ? "This account" : account.label) is signed out on this device, and its downloads, library cache and unsent listening are deleted. Nothing changes on the server.")
                    }
                }
                // Edit shows a delete control on each row, so removing an
                // account needs neither a swipe nor a long press.
                .onDelete { offsets in
                    if let index = offsets.first, accounts.saved.indices.contains(index) { removing = accounts.saved[index] }
                }
                .deleteDisabled(accounts.saved.count < 2)
            } footer: {
                Text("Each account has its own library, downloads, bookmarks and place in every book. Settings are shared.")
            }
            Section {
                if accounts.saved.count > 1 {
                    // Also in the Library's title menu.
                    Button("Browse All Accounts", systemImage: "person.2") { model.showAllAccounts() }
                        .accessibilityIdentifier("accounts.browseAll")
                }
                Button("Add Account", systemImage: "plus") { actions.add() }
                    .accessibilityIdentifier("accounts.add")
            }
        }
        .navigationTitle("Accounts")
        .keepsNavigationBar()
        .toolbar {
            if accounts.saved.count > 1 { ToolbarItem(placement: .topBarTrailing) { EditButton() } }
        }
    }
}

private struct LocalAddressView: View {
    @Environment(AppModel.self) private var model
    @Environment(AuthStore.self) private var auth
    @State private var address = ""

    var body: some View {
        ThemedForm {
            Section {
                TextField("http://192.168.1.10:13378", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(save)
                ConnectionTest(address: address, headers: auth.serverStore.customHeaders, identifier: "settings.localURL")
            } footer: {
                Text("Tried first, on each launch and network change. Used only when it answers as the same server; otherwise the main address is used.")
            }
            if auth.serverStore.config.useLocal {
                Label("Using the local address now", systemImage: "house")
            }
        }
        .navigationTitle("Local Address")
        .keepsNavigationBar()
        .onAppear { address = auth.serverStore.config.localURL }
        .onDisappear(perform: save)
    }

    private func save() {
        auth.serverStore.setLocalURL(address)
        Task { await model.resolveServerAddress() }
    }
}

private struct LicencesView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                Text("""
                SpokenShelf uses no third-party code.

                The colour themes use the palettes of these open-source projects, each under its own licence: Solarized (Ethan Schoonover), GitHub Primer, One Dark and One Light (Atom), Gruvbox (Pavel Pertsev), Catppuccin, Tokyo Night (enkia), Rosé Pine, Everforest (sainnhe), Night Owl and Light Owl (Sarah Drasner), Nord (Sven Greb), Dracula (Zeno Rocha), Monokai (Wimer Hazenberg), Flexoki (Steph Ango, stephango.com/flexoki), Kanagawa (Tommaso Laurenzi), Selenized (Jan Warchoł), Melange (Sergio Vargas) and Dayfox (EdenEast, from Nightfox).

                The fonts Literata (Copyright 2017 The Literata Project Authors), Atkinson Hyperlegible Next (Copyright 2020-2024 The Atkinson Hyperlegible Next Project Authors), Manrope (Copyright 2018 The Manrope Project Authors), JetBrains Mono (Copyright 2020 The JetBrains Mono Project Authors) and Iosevka Term (Copyright 2015-2026 Renzhi Li) are included under the SIL Open Font License 1.1, as subsets of the original files.
                """)
                ForEach(FontLicence.allCases) { licence in
                    NavigationLink(licence.title) { FontLicenceView(licence: licence) }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("licence.\(licence.rawValue)")
                }
                Text("""
                The demo library's recordings are public-domain LibriVox recordings; its covers are generated. See Demo/SOURCES.md in the source repository.

                Audiobookshelf is a separate open-source project; SpokenShelf is an independent client.
                """)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .themedScreen()
        .navigationTitle("Licences")
    }
}

/// The licence texts shipped with the bundled fonts, as the Open Font
/// License requires.
enum FontLicence: String, CaseIterable, Identifiable {
    case literata = "OFL-Literata"
    case atkinson = "OFL-AtkinsonHyperlegibleNext"
    case manrope = "OFL-Manrope"
    case jetBrainsMono = "OFL-JetBrainsMono"
    case iosevkaTerm = "OFL-IosevkaTerm"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .literata: "Literata Licence"
        case .atkinson: "Atkinson Hyperlegible Next Licence"
        case .manrope: "Manrope Licence"
        case .jetBrainsMono: "JetBrains Mono Licence"
        case .iosevkaTerm: "Iosevka Term Licence"
        }
    }

    private var header: String {
        switch self {
        case .literata:
            """
            Copyright 2017 The Literata Project Authors (https://github.com/googlefonts/literata)

            This Font Software is licensed under the SIL Open Font License, Version 1.1.
            This license is copied below, and is also available with a FAQ at:
            http://scripts.sil.org/OFL
            """
        case .atkinson:
            """
            Copyright 2020-2024 The Atkinson Hyperlegible Next Project Authors (https://github.com/googlefonts/atkinson-hyperlegible-next)

            This Font Software is licensed under the SIL Open Font License, Version 1.1.
            This license is copied below, and is also available with a FAQ at:
            https://openfontlicense.org
            """
        case .manrope:
            """
            Copyright 2018 The Manrope Project Authors (https://github.com/googlefonts/manrope)

            This Font Software is licensed under the SIL Open Font License, Version 1.1.
            This license is copied below, and is also available with a FAQ at:
            http://scripts.sil.org/OFL
            """
        case .jetBrainsMono:
            """
            Copyright 2020 The JetBrains Mono Project Authors (https://github.com/JetBrains/JetBrainsMono)

            This Font Software is licensed under the SIL Open Font License, Version 1.1.
            This license is copied below, and is also available with a FAQ at:
            https://scripts.sil.org/OFL
            """
        case .iosevkaTerm:
            """
            Copyright (c) 2015-2026, Renzhi Li (aka. Belleve Invis, belleve@typeof.net)

            This Font Software is licensed under the SIL Open Font License, Version 1.1.

            This license is copied below, and is also available with a FAQ at:
            http://scripts.sil.org/OFL
            """
        }
    }

    private static let sharedBody: String? = Bundle.main
        .url(forResource: "OFL-1.1", withExtension: "txt")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    /// The licence's text assembled from this family's copyright notice and
    /// the shared SIL OFL 1.1 body; nil if `OFL-1.1.txt` is missing.
    var text: String? {
        Self.sharedBody.map { "\(header)\n\n\n\($0)" }
    }
}

private struct FontLicenceView: View {
    let licence: FontLicence

    var body: some View {
        ScrollView {
            Text(licence.text ?? "The licence text is missing from this build. It is at scripts.sil.org/OFL.")
                .font(.footnote)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .themedScreen()
        .navigationTitle(licence.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Storage: space used, free space, per-book rows with size and last
/// played, swipe to delete, Select to delete several, Remove All.
struct StorageView: View {
    @Environment(AppModel.self) private var model
    @Environment(DownloadStore.self) private var downloads
    @Environment(LibraryCache.self) private var cache
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirmRemoveAll = false
    @State private var editMode = EditMode.inactive
    @State private var selection = Set<String>()
    @State private var confirmDelete = false

    var body: some View {
        let summary = downloads.storageSummary()
        let reclaimable = model.automaticDownloads.reclaimableBytes(loadedItemID: model.player.loadedItem?.id)
        let playing = model.playingFromFiles
        let deletable = summary.books.filter { $0.id != playing }
        let chosen = deletable.filter { selection.contains($0.id) }
        let chosenBytes = Self.bytes(chosen.reduce(0) { $0 + $1.bytes })
        List(selection: editMode.isEditing ? $selection : nil) { Group {
            Section {
                LabeledContent("Used by Downloads", value: Self.bytes(summary.totalBytes))
                if let free = summary.freeBytes { LabeledContent(Self.freeSpaceLabel(device: model.device), value: Self.bytes(free)) }
                if reclaimable > 0 {
                    Button("Remove Finished Books (\(Self.bytes(reclaimable)))") {
                        model.automaticDownloads.removeAllFinished(loadedItemID: model.player.loadedItem?.id)
                    }
                }
            }
            Section("Books") {
                ForEach(summary.books) { entry in
                    let item = cache.book(id: entry.id) ?? downloads.cachedItem(for: entry.id)
                    // At the accessibility sizes, beside the selection circle,
                    // the title needs the row's whole width: the size goes beneath.
                    let large = typeSize.isAccessibilitySize
                    (large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout())) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item?.title ?? entry.title).lineLimit(large ? 3 : 2)
                            Text(entry.id == playing ? "Playing, pause to delete" : entry.lastPlayedAt.map { "Played \(TimeFormat.relative($0))" } ?? "Not played yet")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(Self.bytes(entry.bytes)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("storage.book")
                    .selectionDisabled(entry.id == playing)
                    .swipeActions {
                        if entry.id != playing {
                            Button("Delete", role: .destructive) { model.removeDownloads([entry.id]) }
                        }
                    }
                }
            }
            if !summary.books.isEmpty {
                Section {
                    Button("Remove All Downloads", role: .destructive) { confirmRemoveAll = true }
                        .confirmationDialog("Remove all downloads?", isPresented: $confirmRemoveAll, titleVisibility: .visible) {
                            Button("Remove All", role: .destructive) {
                                if model.player.isPlaying && !model.player.isStreaming { model.player.pause() }
                                model.downloadManager.removeAll()
                            }
                        } message: {
                            Text("Frees \(Self.bytes(summary.totalBytes)). Your progress and library stay.")
                        }
                }
            }
        }.themedGroupedRows() }
        .themedScreen()
        .environment(\.editMode, $editMode)
        .navigationTitle("Storage")
        .keepsNavigationBar()
        .toolbar {
            if !deletable.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editMode.isEditing ? "Done" : "Select") { setEditing(!editMode.isEditing) }
                        .accessibilityIdentifier("storage.select")
                }
            }
            if editMode.isEditing {
                ToolbarItem(placement: .bottomBar) {
                    let all = !chosen.isEmpty && chosen.count == deletable.count
                    Button(all ? "Deselect All" : "Select All") {
                        selection = all ? [] : Set(deletable.map(\.id))
                    }
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Text(chosen.isEmpty ? LocalizedStringKey("Select Books") : "^[\(chosen.count) book](inflect: true), \(chosenBytes)")
                        .font(.footnote.monospacedDigit())
                        // The bar does not grow with the text: shrink rather than cut off.
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .accessibilityShowsLargeContentViewer()
                        .accessibilityIdentifier("storage.selected")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                        .disabled(chosen.isEmpty)
                        .accessibilityIdentifier("storage.delete")
                        .confirmationDialog("Delete Downloads", isPresented: $confirmDelete) {
                            Button("^[Delete \(chosen.count) Download](inflect: true)", role: .destructive) {
                                model.removeDownloads(Set(chosen.map(\.id)))
                                setEditing(false)
                            }
                        } message: {
                            Text("Frees \(chosenBytes). Your progress and library stay.")
                        }
                }
            }
        }
        .onChange(of: deletable.isEmpty) { _, empty in if empty { setEditing(false) } }
        // A chosen book that starts playing leaves the selection for good,
        // and a confirmation that counted it closes.
        .onChange(of: playing) { _, id in
            if let id, selection.remove(id) != nil { confirmDelete = false }
        }
    }

    private func setEditing(_ on: Bool) {
        selection = []
        withAnimation { editMode = on ? .active : .inactive }
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func freeSpaceLabel(device: AppDevice) -> String {
        "Free on \(device.name)"
    }
}

/// The diagnostics file: app and OS version, server version, settings,
/// recent errors and MetricKit summaries. No token, password, header
/// value, server address or user name ever goes in.
enum DiagnosticsExport {
    @MainActor
    static func text(
        model: AppModel,
        systemName: String = UIDevice.current.systemName,
        systemVersion: String = UIDevice.current.systemVersion,
        deviceModel: String = UIDevice.current.model
    ) -> String {
        var lines = [
            "SpokenShelf diagnostics",
            "App: \(SettingsView.version)",
            "\(systemName): \(systemVersion) (\(deviceModel))",
            "Server version: \(model.player.session?.serverVersion ?? "unknown")",
            "Demo: \(model.isDemo)",
            "Library: \(model.cache.books.count) books, \(model.cache.series.count) series, offline=\(model.cache.isOffline)",
            "Downloads: \(model.downloads.completed.count) complete, \(model.downloads.active.count) active",
            "Pending operations: \(model.outbox.waitingCount)",
            "Unsynced journal entries: \(model.journal.unsynced().count)",
            "Custom headers: \(model.auth.serverStore.customHeaders.count)",
            "Local address configured: \(!model.auth.serverStore.config.localURL.isEmpty)",
            "",
            "Settings:",
        ]
        lines += model.settings.diagnosticsSummary.map { "  \($0)" }
        lines.append("")
        lines.append("Recent errors:")
        let formatter = ISO8601DateFormatter()
        lines += DiagnosticsLog.shared.recentEntries.map { "  \(formatter.string(from: $0.0)) \($0.1)" }
        lines.append("")
        lines.append("MetricKit:")
        lines += DiagnosticsLog.shared.metrics.map { "  \($0)" }
        return scrub(lines.joined(separator: "\n"), model: model)
    }

    /// Belt and braces: remove any secret that slipped into a message.
    @MainActor
    static func scrub(_ text: String, model: AppModel) -> String {
        var secrets = [model.auth.token, model.auth.serverStore.storedPassword(), model.auth.serverStore.config.username,
                       model.auth.serverStore.config.url, model.auth.serverStore.config.localURL,
                       model.auth.serverStore.config.primaryURL?.host(), model.auth.serverStore.config.localBaseURL?.host()]
        secrets += model.auth.serverStore.customHeaders.values.map(Optional.some)
        if case .signedIn(let user) = model.auth.state { secrets.append(user.username) }
        var result = DiagnosticsLog.redact(text)
        for secret in secrets.compactMap({ $0 }) where secret.count >= 3 {
            result = result.replacingOccurrences(of: secret, with: "<redacted>")
        }
        return result
    }

    @MainActor
    static func write(model: AppModel) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SpokenShelf-Diagnostics.txt")
        try? text(model: model).write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

/// Everything about the Apple Watch's books, from the phone: what is on
/// it or on its way, adding books and lists, the room it may take and
/// what happens to finished books. The watch does the work when its app
/// next runs; this page says what it last reported and what is still
/// waiting.
private struct WatchStorageSettingsView: View {
    @Environment(AppModel.self) private var model
    /// When the watch was last asked how far it has got: a figure older
    /// than ten seconds by this is no longer shown.
    @State private var now = Date()

    var body: some View {
        let storage = model.watchStorage
        let report = storage.report
        let policy = storage.policy
        let books = storage.books
        let kept = model.watchLists.listIDs.compactMap { model.bookLists.list(id: $0) }
        ThemedForm {
            if storage.needsWatchApp {
                Section {
                    Text(WatchStorageOnPhone.installSteps)
                        .accessibilityIdentifier("watch.settings.install")
                } header: {
                    Text(WatchStorageOnPhone.installTitle)
                } footer: {
                    Text("What you choose below is kept, and the watch acts on it once the app is there.")
                }
            }
            Section("On Apple Watch") {
                if books.isEmpty {
                    Text("No books on your Apple Watch.").foregroundStyle(.secondary)
                }
                ForEach(books) { book in
                    LabeledContent {
                        switch storage.state(of: book.id) {
                        case .refused(let reason): Text(reason).foregroundStyle(.orange)
                        case .onWatch: Text(WatchStorageReport.size(book.bytes))
                        case .downloading: Text(storage.progress(of: book.id, now: now).map { "Downloading \(Int($0 * 100))%" } ?? "Downloading")
                        default: Text("Waiting")
                        }
                    } label: {
                        Text(book.title)
                        // Why it is there, when the listener did not
                        // send it themselves.
                        if storage.fromLists.contains(book.id) { Text("From a kept list") }
                    }
                    .accessibilityIdentifier("watch.settings.held")
                }
                // Swipe, or Edit: removing is never only a swipe.
                .onDelete { offsets in offsets.map { books[$0].id }.forEach(storage.remove) }
                NavigationLink("Add Books…") { WatchBookPicker() }
                    .accessibilityIdentifier("watch.settings.addBooks")
            }
            Section {
                ForEach(kept) { list in
                    LabeledContent(list.name, value: list.kind == .playlist ? "Playlist" : "Collection")
                        .accessibilityIdentifier("watch.settings.list")
                }
                .onDelete { offsets in offsets.map { kept[$0] }.forEach { model.keepOnWatch($0, false) } }
                NavigationLink("Add List…") { WatchListPicker() }
                    .accessibilityIdentifier("watch.settings.addList")
                Picker("Keep from Each", selection: Binding(get: { model.watchLists.extra }, set: { model.watchLists.extra = $0 })) {
                    ForEach(WatchListSync.extraChoices, id: \.self) { Text(WatchListSync.name(extra: $0)).tag($0) }
                }
                .accessibilityIdentifier("watch.settings.listDepth")
            } header: {
                Text("Lists Kept on Apple Watch")
            } footer: {
                Text(model.watchLists.explanation)
            }
            Section {
                if let report { LabeledContent("Used", value: WatchStorageReport.size(report.usedBytes)) }
                Picker("Limit", selection: Binding(get: { policy.limitBytes }, set: { limit in
                    storage.setPolicy(WatchStoragePolicy(limitBytes: limit, removesFinished: policy.removesFinished))
                })) {
                    ForEach(WatchStoragePolicy.limitChoices, id: \.self) { choice in
                        Text(WatchStorageReport.limitName(choice)).tag(choice)
                    }
                }
                .accessibilityIdentifier("watch.settings.limit")
                Toggle("Remove Finished Books", isOn: Binding(get: { policy.removesFinished }, set: { on in
                    storage.setPolicy(WatchStoragePolicy(limitBytes: policy.limitBytes, removesFinished: on))
                }))
                .accessibilityIdentifier("watch.settings.removeFinished")
            } header: {
                Text("Storage")
            } footer: {
                Text(storage.isUpToDate
                     ? "Your watch downloads books itself, over its own connection."
                     : "Your watch has not acted on your latest changes yet. It does when SpokenShelf is next open on it.")
            }
        }
        .navigationTitle("Apple Watch")
        .navigationBarTitleDisplayMode(.inline)
        .keepsNavigationBar()
        .toolbar {
            if !books.isEmpty || !kept.isEmpty { EditButton() }
        }
        .onAppear { storage.refresh() }
        .asksWatchForProgress(while: books.contains { storage.state(of: $0.id) == .downloading }, now: $now)
    }
}

/// Add Books: the selected library, in progress and Up Next first, to
/// put on the watch a tap at a time. The page stays open, so several can
/// be added.
private struct WatchBookPicker: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        let cache = model.cache
        ThemedForm {
            if query.isEmpty {
                // Not while searching: the matches start at the top, where
                // the largest text sizes leave room for little else above
                // the keyboard.
                if let room = model.watchStorage.room {
                    Text(room).foregroundStyle(.secondary).accessibilityIdentifier("watch.add.room")
                }
                let home = model.homeSections()
                let inProgress = home.continueListening
                let upNext = home.upNext.filter { book in !inProgress.contains { $0.id == book.id } }
                let shown = Set((inProgress + upNext).map(\.id))
                section("In Progress", inProgress)
                section("Up Next", upNext)
                section("All Books", LibraryQuery.sorted(cache.books.filter { !shown.contains($0.id) }, by: .title))
            } else {
                section(nil, cache.searchIndex.search(query).bookIDs.compactMap { cache.book(id: $0) })
            }
        }
        .searchable(text: $query, prompt: "Books")
        .navigationTitle("Add Books")
        .navigationBarTitleDisplayMode(.inline)
        .keepsNavigationBar()
    }

    @ViewBuilder private func section(_ title: String?, _ books: [LibraryItem]) -> some View {
        if !books.isEmpty {
            Section {
                ForEach(books) { item in
                    let state = model.watchStorage.state(of: item.id)
                    let fetched = state == .onWatch || state == .downloading
                    // Turned down: the watch's reason, as the page beneath shows it.
                    let detail: Text = if case .refused(let reason) = state {
                        Text(reason).foregroundStyle(.orange)
                    } else {
                        Text(fetched ? "On Apple Watch" : [item.authorName, item.size.map(WatchStorageReport.size) ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    }
                    ChoiceRow(title: item.title, detail: detail, checked: state != .notOnWatch) { model.watchStorage.toggle(item) }
                        .accessibilityIdentifier("watch.add.book")
                }
            } header: {
                if let title { Text(title) }
            }
        }
    }
}

/// Add List: the selected library's playlists and collections; a tap
/// keeps one on the watch or stops keeping it, as its own menu does.
private struct WatchListPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let all = model.bookLists.lists(libraryID: model.cache.selectedLibraryID)
        ThemedForm {
            if all.isEmpty {
                Text("No playlists or collections.").foregroundStyle(.secondary)
            }
            ForEach([BookList.Kind.playlist, .collection], id: \.self) { kind in
                let lists = all.filter { $0.kind == kind }
                if !lists.isEmpty {
                    Section(kind == .playlist ? "Playlists" : "Collections") {
                        ForEach(lists) { list in
                            let kept = model.isKeptOnWatch(list)
                            ChoiceRow(title: list.name, detail: Text(list.bookIDs.count == 1 ? "1 book" : "\(list.bookIDs.count) books"),
                                      checked: kept) { model.keepOnWatch(list, !kept) }
                                .accessibilityIdentifier("watch.add.list")
                        }
                    }
                }
            }
        }
        .navigationTitle("Add List")
        .navigationBarTitleDisplayMode(.inline)
        .keepsNavigationBar()
    }
}

/// A row of Add Books or Add List: a tap chooses or unchooses, and a
/// checkmark shows what is chosen.
private struct ChoiceRow: View {
    let title: String
    let detail: Text
    let checked: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    detail.font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                if checked { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}
