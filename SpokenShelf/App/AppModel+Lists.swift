import ShelfCore
import SwiftUI

/// Playlists and collections as the app acts on them: play, queue,
/// download.
extension AppModel {

    /// The books of a list this device has and that are not finished, in
    /// the list's order.
    func unfinishedBooks(of list: BookList) -> [LibraryItem] {
        list.bookIDs.compactMap(knownBook).filter { cache.progress(for: $0.id)?.isFinished != true }
    }

    /// Plays a list: its first unfinished book now, the rest next in Up
    /// Next, in order. Up Next already carries on from one book to the
    /// next, so a list needs no queue of its own.
    func play(list: BookList) {
        let books = unfinishedBooks(of: list)
        guard let first = books.first else {
            showToast("Every book in this list is finished")
            return
        }
        for book in books.dropFirst().reversed() { queue.playNext(book.id) }
        queue.remove(first.id)
        play(first)
    }

    func addToUpNext(list: BookList) {
        let books = unfinishedBooks(of: list).filter { $0.id != player.loadedItem?.id }
        for book in books { queue.append(book.id) }
        showToast(books.isEmpty ? "Nothing to add" : (books.count == 1 ? "1 book added to Up Next" : "\(books.count) books added to Up Next"))
    }

    func download(list: BookList) {
        for book in list.bookIDs.compactMap(knownBook) where downloads.record(for: book.id) == nil { download(book) }
    }

    // MARK: Lists kept on the watch

    func isKeptOnWatch(_ list: BookList) -> Bool { watchLists.listIDs.contains(list.id) }

    func keepOnWatch(_ list: BookList, _ keep: Bool) {
        var next = watchLists
        next.listIDs.removeAll { $0 == list.id }
        if keep { next.listIDs.append(list.id) }
        watchLists = next
        if keep {
            let count = min(1 + next.extra, unfinishedBooks(of: list).count)
            showToast(count == 0 ? "Nothing unfinished in “\(list.name)” to keep on your watch yet"
                      : (count == 1 ? "The next book of “\(list.name)” will be kept on your watch" : "The next \(count) books of “\(list.name)” will be kept on your watch"))
        } else {
            showToast("“\(list.name)” is no longer kept on your watch")
        }
    }

    /// Tells the watch what the synced lists now call for: after a sync,
    /// when a list changes, when a book is finished, when the setting
    /// changes. Cheap when nothing differs.
    func refreshWatchLists() {
        guard !watchLists.listIDs.isEmpty || !watchStorage.fromLists.isEmpty else { return }
        // A list deleted since is no longer kept. Only once the library
        // has been read: before that, a list not found is not yet gone.
        if cache.lastSyncAt != nil, watchLists.listIDs.contains(where: { bookLists.list(id: $0) == nil }) {
            watchLists.listIDs.removeAll { bookLists.list(id: $0) == nil }
            return                                   // the change runs this again
        }
        let lists: (String) -> [String]? = { [bookLists] in bookLists.list(id: $0)?.bookIDs }
        let isFinished: (String) -> Bool = { [cache] in cache.progress(for: $0)?.isFinished == true }
        let skipped = watchStorage.skipped
        let ids = watchLists.books(in: lists, isFinished: isFinished, isPassedOver: { [self] in skipped.contains($0) || knownBook(id: $0) == nil })
        watchStorage.setListBooks(ids.compactMap { knownBook(id: $0) },
                                  stillInLists: watchLists.everyUnfinishedBook(in: lists, isFinished: isFinished))
    }

    /// Re-resolves whenever a list changes, here or from the server.
    func followListsForTheWatch() {
        withObservationTracking { _ = bookLists.revision } onChange: { [weak self] in
            Task { @MainActor in
                self?.refreshWatchLists()
                self?.followListsForTheWatch()
            }
        }
    }

    /// Every unfinished book of a series, in order, to the watch.
    func sendToWatch(series books: [LibraryItem]) {
        let unfinished = books.filter { cache.progress(for: $0.id)?.isFinished != true }
        let toSend = unfinished.filter { watchStorage.state(of: $0.id) == .notOnWatch }
        toSend.forEach(watchStorage.send)
        if unfinished.isEmpty {
            showToast("Every book in it is finished")
        } else if toSend.isEmpty {
            showToast("Its unplayed books are already on your watch or on their way")
        } else {
            showToast(toSend.count == 1 ? "1 book will download to your watch" : "\(toSend.count) books will download to your watch")
        }
    }
}
