// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SWizardNeo",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "SWizardNeo", targets: ["SWizardNeo"])
    ],
    targets: [
        // 多语言文案表（简体为源语言，其余 13 种语言）
        .target(
            name: "Localization"
        ),

        // C Bridge — wraps libusb for Swift import
        .systemLibrary(
            name: "CLibUSB",
            pkgConfig: "libusb-1.0",
            providers: [.brew(["libusb"])]
        ),

        // Infrastructure — USB device communication
        .target(
            name: "USBTransport",
            dependencies: ["CLibUSB", "DBIProtocol", "Localization"]
        ),

        // C Bridge — wraps libmtp for Swift import
        .systemLibrary(
            name: "CLibMTP",
            pkgConfig: "libmtp",
            providers: [.brew(["libmtp"])]
        ),

        // Domain — DBI protocol encode/decode and command handling
        .target(
            name: "DBIProtocol",
            dependencies: ["Localization"]
        ),

        // Infrastructure — MTP device communication
        .target(
            name: "MTPTransport",
            dependencies: ["CLibMTP", "DBIProtocol", "Localization"]
        ),

        // Infrastructure — Native MTP via IOUSBHost (replaces libmtp)
        .target(
            name: "NativeMTPTransport",
            dependencies: ["DBIProtocol", "MTPTransport", "Localization"]
        ),

        // Infrastructure — HTTP network file server
        .target(
            name: "NetworkTransport",
            dependencies: ["DBIProtocol", "Localization"]
        ),

        // Orchestration — wires protocol + USB + MTP + Network + file serving
        .target(
            name: "Installer",
            dependencies: ["USBTransport", "DBIProtocol", "MTPTransport", "NativeMTPTransport", "NetworkTransport", "Localization"]
        ),

        // Presentation — SwiftUI app
        .executableTarget(
            name: "SWizardNeo",
            dependencies: ["Installer", "Localization"]
        ),

        // Tests
        .testTarget(
            name: "LocalizationTests",
            dependencies: ["Localization"]
        ),
        .testTarget(
            name: "USBTransportTests",
            dependencies: ["USBTransport", "DBIProtocol"]
        ),
        .testTarget(
            name: "DBIProtocolTests",
            dependencies: ["DBIProtocol"]
        ),
        .testTarget(
            name: "InstallerTests",
            dependencies: ["Installer", "Localization"]
        ),
        .testTarget(
            name: "MTPTransportTests",
            dependencies: ["MTPTransport", "DBIProtocol"]
        ),
        .testTarget(
            name: "NativeMTPTransportTests",
            dependencies: ["NativeMTPTransport", "MTPTransport"]
        ),
        .testTarget(
            name: "NetworkTransportTests",
            dependencies: ["NetworkTransport"]
        ),
        .testTarget(
            name: "SWizardNeoTests",
            dependencies: ["SWizardNeo", "NativeMTPTransport"]
        ),
    ]
)
