// swift-tools-version: 6.2
import PackageDescription

// The platform-neutral core of SpokenShelf, split into what both apps share
// (`ShelfCore`), what only the iPhone app links (`ShelfPhoneCore`), and what
// only the Apple Watch app links (`ShelfWatchCore`). Nothing in here may import
// UIKit or WatchKit; anything that needs the platform comes in through an
// interface the app implements.
let releaseFlags: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    // For size, as the app's own targets are (project.yml). The package does
    // not take the project's setting, and stripping reflection field names in
    // Release saves metadata across phone and watch while leaving Debug
    // Mirror(reflecting:) tests intact.
    .unsafeFlags(["-Osize", "-Xfrontend", "-disable-reflection-names"], .when(configuration: .release)),
]

let package = Package(
    name: "ShelfCore",
    platforms: [
        .iOS("26.1"),
        .watchOS("26.1"),
    ],
    products: [
        .library(name: "ShelfCore", targets: ["ShelfCore"]),
        .library(name: "ShelfPhoneCore", targets: ["ShelfPhoneCore"]),
        .library(name: "ShelfWatchCore", targets: ["ShelfWatchCore"]),
    ],
    targets: [
        .target(
            name: "ShelfCore",
            swiftSettings: releaseFlags
        ),
        .target(
            name: "ShelfPhoneCore",
            dependencies: ["ShelfCore"],
            swiftSettings: releaseFlags
        ),
        .target(
            name: "ShelfWatchCore",
            dependencies: ["ShelfCore"],
            swiftSettings: releaseFlags
        ),
    ]
)
