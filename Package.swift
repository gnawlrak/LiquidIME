// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "LiquidIME",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "CRime", path: "Sources/CRime", publicHeadersPath: "include"),
        .target(name: "CRimeStd", path: "Sources/CRimeStd", publicHeadersPath: "include"),
        .target(name: "RimeKit", dependencies: ["CRime"], path: "Sources/RimeKit"),
        .target(name: "IMECore", path: "Sources/IMECore"),
        .executableTarget(name: "dictcompiler", dependencies: ["IMECore"], path: "Sources/DictCompiler"),
        .executableTarget(name: "dictbench", dependencies: ["IMECore"], path: "Sources/DictBench"),
        .executableTarget(name: "fmstructbench", path: "Sources/FMStructBench"),
        .executableTarget(name: "cloudmodelbench", path: "Sources/CloudModelBench"),
        .executableTarget(name: "providerbench", path: "Sources/ProviderBench"),
        .executableTarget(name: "dbg", dependencies: ["IMECore"], path: "Sources/Debug"),
        .executableTarget(name: "afm-input", dependencies: ["IMECore", "RimeKit", "CRimeStd"], path: "Sources/AFMInput"),
    ],
    swiftLanguageModes: [.v5]
)
