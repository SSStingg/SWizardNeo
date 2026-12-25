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

        // Domain — DBI protocol encode/decode and command handling
        .target(
            name: "DBIProtocol",
            dependencies: ["Localization"]
        ),

        // Infrastructure — MTP via privileged helpers (libmtp in Helpers/*.c)
        .target(
            name: "NativeMTPTransport",
            dependencies: ["DBIProtocol", "Localization"]
        ),

        // Infrastructure — FTP network transfer
        .target(
            name: "NetworkTransport",
            dependencies: ["DBIProtocol", "Localization"]
        ),

        // Orchestration — wires protocol + USB + MTP + Network + file serving
        .target(
            name: "Installer",
            dependencies: ["USBTransport", "DBIProtocol", "NativeMTPTransport", "NetworkTransport", "Localization"]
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
            name: "NativeMTPTransportTests",
            dependencies: ["NativeMTPTransport"]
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
