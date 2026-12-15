import CarPlay
import ShelfCore
import UIKit
import ShelfPhoneCore

/// CarPlay: a tab bar of Continue, Downloaded and Library (series and
/// authors as shallow drill-downs), and the shared Now Playing template
/// with speed, a bookmark button and the chapter list as Up Next.
///
/// Every list reads the local cache, so it works with the phone offline;
/// books that aren't downloaded are marked and disabled then. Lock-screen
/// control settings apply here too, because CarPlay's transport uses the
/// same remote commands. Signed out, it shows and plays nothing.
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPNowPlayingTemplateObserver {
    private var interfaceController: CPInterfaceController?
    private var observation: Task<Void, Never>?

    private var model: AppModel? { AppModel.current.flatMap { $0.isSignedIn ? $0 : nil } }

    nonisolated func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        MainActor.assumeIsolated {
            self.interfaceController = interfaceController
            CPNowPlayingTemplate.shared.add(self)
            rebuild()
            observeChanges()
            Task { [weak self] in
                if await self?.model?.resumeForCarPlay() == true { self?.showNowPlaying() }
            }
        }
    }

    nonisolated func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        MainActor.assumeIsolated {
            observation?.cancel()
            observation = nil
            self.interfaceController = nil
            CPNowPlayingTemplate.shared.remove(self)
        }
    }

    // MARK: Templates

    /// Starts over from the account as it now is: setting the root drops
    /// every list pushed before.
    private func rebuild() {
        interfaceController?.setRootTemplate(makeRoot(), animated: false, completion: nil)
        configureNowPlaying()
    }

    private func makeRoot() -> CPTabBarTemplate {
        let continueTab = CPListTemplate(title: "Continue", sections: [CPListSection(items: continueItems())])
        continueTab.tabImage = UIImage(systemName: "play.circle")
        continueTab.emptyViewTitleVariants = ["Nothing in progress"]
        let downloadedTab = CPListTemplate(title: "Downloaded", sections: [CPListSection(items: downloadedItems())])
        downloadedTab.tabImage = UIImage(systemName: "arrow.down.circle")
        downloadedTab.emptyViewTitleVariants = ["No downloads"]
        let libraryTab = CPListTemplate(title: "Library", sections: libraryRootSections())
        libraryTab.tabImage = UIImage(systemName: "books.vertical")
        return CPTabBarTemplate(templates: [continueTab, downloadedTab, libraryTab])
    }

    /// Remakes Continue and Downloaded; the books in pushed lists keep
    /// their rows and take the new state.
    private func refreshRoot() {
        guard let interfaceController, let tabBar = interfaceController.rootTemplate as? CPTabBarTemplate,
              let lists = tabBar.templates as? [CPListTemplate], lists.count == 3 else { return }
        lists[0].updateSections([CPListSection(items: continueItems())])
        lists[1].updateSections([CPListSection(items: downloadedItems())])
        for case let list as CPListTemplate in interfaceController.templates {
            for case let row as CPListItem in list.sections.flatMap(\.items) {
                if let book = row.userInfo as? LibraryItem { show(book, in: row) }
            }
        }
    }

    private func continueItems() -> [CPListItem] {
        guard let model else { return [] }
        let sections = model.homeSections()
        let books = sections.continueListening.prefix(CPListTemplate.maximumItemCount)
        return books.map(item(for:))
    }

    private func downloadedItems() -> [CPListItem] {
        guard let model else { return [] }
        return model.downloads.completed
            .compactMap { model.cache.book(id: $0.id) ?? $0.cachedItem }
            .prefix(CPListTemplate.maximumItemCount)
            .map(item(for:))
    }

    private func libraryRootSections() -> [CPListSection] {
        let series = CPListItem(text: "Series", detailText: nil, image: UIImage(systemName: "square.stack"))
        series.accessoryType = .disclosureIndicator
        series.handler = { [weak self] _, done in
            self?.pushSeriesList()
            done()
        }
        let authors = CPListItem(text: "Authors", detailText: nil, image: UIImage(systemName: "person.2"))
        authors.accessoryType = .disclosureIndicator
        authors.handler = { [weak self] _, done in
            self?.pushAuthorList()
            done()
        }
        let lists = CPListItem(text: "Lists", detailText: nil, image: UIImage(systemName: "rectangle.stack"))
        lists.accessoryType = .disclosureIndicator
        lists.handler = { [weak self] _, done in
            self?.pushLists()
            done()
        }
        return [CPListSection(items: [series, authors, lists])]
    }

    /// Playlists, then collections. Choosing one shows a Play row above
    /// its books; Play plays the list through Up Next, as on the phone.
    /// Lists are not edited from the car.
    private func pushLists() {
        guard let model else { return }
        let all = model.bookLists.lists(libraryID: model.cache.selectedLibraryID)
        func rows(_ kind: BookList.Kind) -> [CPListItem] {
            all.filter { $0.kind == kind }.prefix(CPListTemplate.maximumItemCount / 2).map { list -> CPListItem in
                let row = CPListItem(text: list.name, detailText: list.bookIDs.count == 1 ? "1 book" : "\(list.bookIDs.count) books")
                row.accessoryType = .disclosureIndicator
                row.handler = { [weak self] _, done in
                    self?.push(list: list)
                    done()
                }
                return row
            }
        }
        var sections: [CPListSection] = []
        let playlists = rows(.playlist), collections = rows(.collection)
        if !playlists.isEmpty { sections.append(CPListSection(items: playlists, header: "Playlists", sectionIndexTitle: nil)) }
        if !collections.isEmpty { sections.append(CPListSection(items: collections, header: "Collections", sectionIndexTitle: nil)) }
        let template = CPListTemplate(title: "Lists", sections: sections)
        template.emptyViewTitleVariants = ["No lists"]
        template.emptyViewSubtitleVariants = ["Make a playlist on your iPhone."]
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func push(list: BookList) {
        guard let model else { return }
        let play = CPListItem(text: "Play", detailText: "From the first unfinished book", image: UIImage(systemName: "play.fill"))
        play.handler = { [weak self] _, done in
            model.play(list: list)
            self?.showNowPlaying()
            done()
        }
        let books = list.bookIDs.compactMap { model.knownBook(id: $0) }.prefix(CPListTemplate.maximumItemCount - 1).map(item(for:))
        let template = CPListTemplate(title: list.name, sections: [CPListSection(items: [play]), CPListSection(items: Array(books))])
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func pushSeriesList() {
        guard let model else { return }
        let items = model.cache.series.prefix(CPListTemplate.maximumItemCount).map { series -> CPListItem in
            let row = CPListItem(text: series.name, detailText: "\(series.books.count) books")
            row.accessoryType = .disclosureIndicator
            row.handler = { [weak self] _, done in
                let books = series.books.compactMap { model.cache.book(id: $0.bookID) }
                self?.pushBooks(title: series.name, books: books)
                done()
            }
            return row
        }
        let template = CPListTemplate(title: "Series", sections: [CPListSection(items: Array(items))])
        template.emptyViewTitleVariants = ["No series"]
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func pushAuthorList() {
        guard let model else { return }
        let items = model.cache.authors.prefix(CPListTemplate.maximumItemCount).map { author -> CPListItem in
            let row = CPListItem(text: author.name, detailText: author.numBooks == 1 ? "1 book" : "\(author.numBooks) books")
            row.accessoryType = .disclosureIndicator
            row.handler = { [weak self] _, done in
                let key = author.name.lowercased()
                let books = model.cache.books.filter { $0.authorName.lowercased().components(separatedBy: ", ").contains(key) }
                self?.pushBooks(title: author.name, books: LibraryQuery.sorted(books, by: .title, progress: model.cache.progress))
                done()
            }
            return row
        }
        let template = CPListTemplate(title: "Authors", sections: [CPListSection(items: Array(items))])
        template.emptyViewTitleVariants = ["No authors"]
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func pushBooks(title: String, books: [LibraryItem]) {
        let list = CPListTemplate(title: title, sections: [CPListSection(items: books.prefix(CPListTemplate.maximumItemCount).map(item(for:)))])
        interfaceController?.pushTemplate(list, animated: true, completion: nil)
    }

    private func item(for book: LibraryItem) -> CPListItem {
        let coverURL = CoverURL.url(base: LibraryService.coverURL(for: book), width: 120, scale: 2)
        let cover = coverURL.flatMap { CoverImageCache.shared.cached($0, maxPixel: 200) }
        let row = CPListItem(text: book.title, detailText: nil, image: cover ?? UIImage(systemName: "book.closed"))
        row.userInfo = book
        show(book, in: row)
        row.handler = { [weak self] _, done in
            // Now Playing only for a book that will play: model.play
            // refuses one that isn't downloaded while offline.
            if let model = self?.model, model.isPlayable(book) {
                model.play(book)
                self?.showNowPlaying()
            }
            done()
        }
        if cover == nil, let url = coverURL {
            Task { if let image = await CoverImageCache.shared.load(url, maxPixel: 200) { row.setImage(image) } }
        }
        return row
    }

    /// Author or time left, and progress; disabled with a reason when
    /// offline and not downloaded.
    private func show(_ book: LibraryItem, in row: CPListItem) {
        guard let model else { return }
        let progress = model.cache.progress(for: book.id)
        let playable = model.isPlayable(book)
        row.setDetailText(playable ? [book.authorName, BookAccessibility.status(book, progress: progress, time: model.listeningTime)].filter { !$0.isEmpty }.joined(separator: " · ")
            : (book.isUnavailable ? "Unavailable on server" : "Not downloaded"))
        row.playbackProgress = progress?.isFinished == true ? 1 : CGFloat(progress?.effectiveProgress ?? 0)
        row.isPlaying = model.player.loadedItem?.id == book.id && model.player.isPlaying
        row.isEnabled = playable
    }

    // MARK: Now Playing

    /// With Lock Screen Controls off or Player Lock on, CarPlay offers
    /// play and pause only, as the lock screen does.
    private var isLimited: Bool {
        model.map { $0.isPlayerLocked || $0.settings.limitLockScreenControls } ?? true
    }

    private func configureNowPlaying() {
        let template = CPNowPlayingTemplate.shared
        template.isUpNextButtonEnabled = !isLimited
        template.upNextTitle = "Chapters"
        template.isAlbumArtistButtonEnabled = false
        guard !isLimited else { return template.updateNowPlayingButtons([]) }
        let rate = CPNowPlayingPlaybackRateButton { [weak self] _ in
            MainActor.assumeIsolated { self?.cycleRate() }
        }
        let bookmark = CPNowPlayingImageButton(image: UIImage(systemName: "bookmark") ?? UIImage()) { [weak self] _ in
            MainActor.assumeIsolated { self?.addBookmark() }
        }
        template.updateNowPlayingButtons([rate, bookmark])
    }

    private func showNowPlaying() {
        guard let interfaceController, interfaceController.topTemplate !== CPNowPlayingTemplate.shared else { return }
        interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }

    private func cycleRate() {
        guard let model, !isLimited else { return }
        model.player.cycleRate()
    }

    private func addBookmark() {
        guard let model, !isLimited else { return }
        model.addBookmarkHere()
    }

    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        MainActor.assumeIsolated { pushChapters() }
    }

    nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {}

    private func pushChapters() {
        guard let model else { return }
        let current = model.player.currentChapterIndex
        let items = model.player.chapters.prefix(CPListTemplate.maximumItemCount).enumerated().map { index, chapter -> CPListItem in
            let row = CPListItem(text: chapter.title, detailText: TimeFormat.clock(chapter.duration))
            row.isPlaying = index == current
            row.handler = { [weak self] _, done in
                if self?.isLimited == false {
                    model.player.seekToChapter(chapter)
                }
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
                done()
            }
            return row
        }
        interfaceController?.pushTemplate(CPListTemplate(title: "Chapters", sections: [CPListSection(items: Array(items))]), animated: true, completion: nil)
    }

    // MARK: Updates

    /// Starts over when the account changes or signs in or out. Anything
    /// else only refreshes, so the lists and Now Playing stay open.
    private func observeChanges() {
        observation?.cancel()
        observation = Task { [weak self] in
            while !Task.isCancelled, let model = AppModel.current {
                let shown = self?.model, wasLimited = self?.isLimited
                let box = ContinuationBox()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        box.store(continuation)
                        guard !Task.isCancelled else {
                            box.resume()
                            return
                        }
                        withObservationTracking {
                            _ = model.auth.state
                            _ = model.isReplaced
                            _ = model.cache.books
                            _ = model.cache.progress
                            _ = model.downloads.records.count
                            _ = model.player.loadedItem?.id
                            _ = model.player.isPlaying
                            _ = model.cache.isOffline
                            _ = model.isPlayerLocked
                            _ = model.settings.limitLockScreenControls
                        } onChange: {
                            box.resume()
                        }
                    }
                } onCancel: {
                    box.resume()
                }
                guard !Task.isCancelled else { break }
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { break }
                if self?.model !== shown {
                    self?.rebuild()
                } else {
                    self?.refreshRoot()
                    if self?.isLimited != wasLimited { self?.configureNowPlaying() }
                }
            }
        }
    }
}

private final class ContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false

    func store(_ continuation: CheckedContinuation<Void, Never>) {
        let shouldResumeNow: Bool = lock.withLock {
            if resumed { return true }
            self.continuation = continuation
            return false
        }
        if shouldResumeNow { continuation.resume() }
    }

    func resume() {
        let pending: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !resumed else { return nil }
            resumed = true
            let c = continuation
            continuation = nil
            return c
        }
        pending?.resume()
    }
}
