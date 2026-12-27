// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ToccataCore",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "ToccataCore", targets: ["ToccataCore"])],
    targets: [
        .target(name: "ToccataCore"),
        .testTarget(
            name: "ToccataCoreTests",
            dependencies: ["ToccataCore"],
            resources: [.process("Support/SampleLibrary.json")]
        )
    ]
)
