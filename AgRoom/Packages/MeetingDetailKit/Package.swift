// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MeetingDetailKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "MeetingDetailKit", targets: ["MeetingDetailKit"])],
    targets: [.target(name: "MeetingDetailKit")]
)
