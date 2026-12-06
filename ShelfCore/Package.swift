// swift-tools-version: 6.2
import PackageDescription

// The platform-neutral core of SpokenShelf: what the iPhone app and the
// watch app share. Nothing in here may import UIKit or WatchKit; anything
// that needs the platform comes in through an interface the app implements.
let package = Package(
    name: "ShelfCore",
    platforms: [
        .iOS("26.1"),
        .watchOS("26.1"),
    ],
    products: [
        .library(name: "ShelfCore", targets: ["ShelfCore"]),
    ],
    targets: [
        .target(
            name: "ShelfCore",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                // For size, as the app's own targets are (project.yml).
                // The package does not take the project's setting, and
                // its code is in the phone app and the watch app both.
                .unsafeFlags(["-Osize"], .when(configuration: .release)),
            ]
        ),
    ]
)
