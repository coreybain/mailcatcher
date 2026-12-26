// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MailcatcherCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    targets: [
        .target(name: "MailcatcherCore", path: "Mailcatcher",
                exclude: ["Assets.xcassets", "PrivacyInfo.xcprivacy", "MailcatcherApp.swift"]),
        .testTarget(name: "MailcatcherTests", dependencies: ["MailcatcherCore"], path: "Tests")
    ]
)
