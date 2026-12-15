import ShelfCore
import ShelfPhoneCore

// SwiftUI also exports a `LibraryItem` (for Xcode's library of views), so
// the bare name is ambiguous in any file that imports both. A declaration
// in the app's own module wins over imported ones.
typealias LibraryItem = ShelfCore.LibraryItem
