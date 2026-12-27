// swift-tools-version:6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import CompilerPluginSupport
import Foundation
import PackageDescription

let EnableASAN = false
var ASANCFlags: [String] = []
var ASANSwiftFlags: [String] = []
var ASANLinkerSettings: [LinkerSetting] = []

if EnableASAN {
  ASANCFlags.append("-fsanitize=address")
  ASANSwiftFlags.append("-sanitize=address")
  ASANLinkerSettings.append(LinkerSetting.linkedLibrary("asan"))
}

var PlatformPackageDependencies: [Package.Dependency] = []
// the executor OCADevice selects, on the platform that has it
var OCADevicePlatformDependencies: [Target.Dependency] = []
var PlatformTargetDependencies: [Target.Dependency] = []

// Android NSD support, gated on SWIFTOCA_ANDROID_NSD.
//
// NB: an environment variable rather than a manifest `#if os(Android)`, because
// a manifest's `#if os(...)` describes the *build host*, not the build target --
// Android is cross-compiled from macOS or Linux, so `os(Android)` is never true
// here. This matches FlutterSwift's FLUTTER_SWIFT_JVM gate; the Android gradle
// build sets it.
//
// A trait would be the tidier switch, but cannot work alone: the swift-java
// plugin usage below takes no condition (PluginUsage has no `condition:`), so
// pruning swift-java via a trait leaves the plugin product dangling and breaks
// every non-Android build.
//
// When JAVA_HOME is absent the jni.h flags are simply omitted; the target is
// unreachable in that case anyway.
var AndroidNSDSwiftSettings: [SwiftSetting] = []

if let javaHome = ProcessInfo.processInfo.environment["JAVA_HOME"] {
  let javaIncludePath = ProcessInfo.processInfo
    .environment["JAVA_INCLUDE_PATH"] ?? "\(javaHome)/include"
  #if os(Linux)
  let javaPlatformIncludePath = "\(javaIncludePath)/linux"
  #else
  let javaPlatformIncludePath = "\(javaIncludePath)/darwin"
  #endif

  AndroidNSDSwiftSettings = [
    .unsafeFlags([
      "-I\(javaIncludePath)",
      "-I\(javaPlatformIncludePath)",
    ]),
  ]
}

let AndroidNSDBuild = (ProcessInfo.processInfo.environment["SWIFTOCA_ANDROID_NSD"]
  .flatMap(Bool.init)) ?? false

var AndroidTargets: [Target] = []

if AndroidNSDBuild {
  AndroidTargets += [
    .target(
      name: "AndroidNetworkServiceDiscovery",
      dependencies: [
        .product(name: "SwiftJava", package: "swift-java"),
      ],
      swiftSettings: AndroidNSDSwiftSettings,
      plugins: [
        .plugin(name: "JavaCompilerPlugin", package: "swift-java"),
        .plugin(name: "SwiftJavaPlugin", package: "swift-java"),
      ]
    ),
  ]

  PlatformPackageDependencies += [
    .package(url: "https://github.com/swiftlang/swift-java", branch: "main"),
  ]

  PlatformTargetDependencies += [
    .target(
      name: "AndroidNetworkServiceDiscovery",
      condition: .when(platforms: [.android])
    ),
  ]
}
// Linux-only OpenSSL + IORing deps for SwiftOCASecure / SwiftOCASecureDevice.
// Populated inside #if os(Linux) below; empty on Apple platforms, where these
// packages are not declared as package dependencies (the secure targets are
// compiled with the Linux OpenSSL/IORing code paths #if'd out).
var SecureLinuxTargetDependencies: [Target.Dependency] = []
let PlatformProducts: [Product]
let PlatformTargets: [Target]

PlatformPackageDependencies += [
  // HTTPServer.Configuration.configureListeningSocket (swhitty/FlyingFox#277), on main until it
  // is released: then from that release
  .package(url: "https://github.com/swhitty/FlyingFox", branch: "main"),
]

PlatformTargetDependencies += [
  .product(
    name: "FlyingSocks",
    package: "FlyingFox"
  ),
  .product(
    name: "FlyingFox",
    package: "FlyingFox",
    condition: .when(traits: ["NonEmbeddedBuild"])
  ),
]

#if os(Linux)
PlatformPackageDependencies += [.package(url: "https://github.com/PADL/IORingSwift", from: "2.3.0")]
OCADevicePlatformDependencies += [.product(name: "IORing", package: "IORingSwift")]

PlatformTargetDependencies += [
  .target(
    name: "dnssd",
    condition: .when(platforms: [.linux])
  ),
  .target(
    name: "COpenSSL",
    condition: .when(platforms: [.linux], traits: ["NonEmbeddedBuild"])
  ),
  .product(
    name: "IORing",
    package: "IORingSwift",
    condition: .when(platforms: [.linux], traits: ["NonEmbeddedBuild"])
  ),
  .product(
    name: "IORingUtils",
    package: "IORingSwift",
    condition: .when(platforms: [.linux], traits: ["NonEmbeddedBuild"])
  ),
  .product(
    name: "IORingFoundation",
    package: "IORingSwift",
    condition: .when(platforms: [.linux], traits: ["NonEmbeddedBuild"])
  ),
  // FlyingFox/FlyingSocks are common to all platforms and added at the top.
]

SecureLinuxTargetDependencies = [
  .target(
    name: "COpenSSL",
    condition: .when(platforms: [.linux], traits: ["NonEmbeddedBuild"])
  ),
  .product(
    name: "IORing",
    package: "IORingSwift",
    condition: .when(platforms: [.linux], traits: ["NonEmbeddedBuild"])
  ),
  .product(
    name: "IORingUtils",
    package: "IORingSwift",
    condition: .when(platforms: [.linux], traits: ["NonEmbeddedBuild"])
  ),
]

PlatformProducts = []
PlatformTargets = []
#elseif os(macOS) || os(iOS)
PlatformPackageDependencies += [
  .package(
    url: "https://github.com/spacenation/swiftui-sliders",
    from: "2.1.0"
  ),
]

PlatformProducts = [
  .library(
    name: "SwiftOCAUI",
    targets: ["SwiftOCAUI"]
  ),
]

PlatformTargets = [
  .target(
    name: "SwiftOCAUI",
    dependencies: [
      "SwiftOCA",
      .product(
        name: "Sliders",
        package: "swiftui-sliders",
        condition: .when(platforms: [.macOS, .iOS])
      ),
    ]
  ),
  .executableTarget(
    name: "OCABrowser",
    dependencies: [
      "SwiftOCAUI",
    ],
    path: "Examples/OCABrowser",
    resources: [
      .process("Assets.xcassets"),
      .process("Preview Content/Preview Assets.xcassets"),
      .process("OCABrowser.entitlements"),
    ],
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings
  ),
]
#else
// Other platforms (e.g. Windows): keep the common FlyingFox/FlyingSocks
// baseline appended above — FlyingSocks is the socket transport, since
// CoreFoundation/Network.framework is not available here. No extra
// platform packages, products, or targets.
PlatformProducts = []
PlatformTargets = []
#endif

let CommonPackageDependencies: [Package.Dependency] = [
  .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.0.0"),
  .package(url: "https://github.com/apple/swift-binary-parsing", from: "0.0.2"),
  .package(url: "https://github.com/apple/swift-collections", from: "1.1.0"),
  .package(url: "https://github.com/apple/swift-asn1", from: "1.7.0"),
  .package(url: "https://github.com/apple/swift-log", from: "1.6.2"),
  .package(url: "https://github.com/apple/swift-system", from: "1.6.4"),
  .package(url: "https://github.com/apple/swift-atomics", from: "1.2.0"),
  .package(url: "https://github.com/PADL/SocketAddress", from: "0.5.1"),
  .package(url: "https://github.com/sideeffect-io/AsyncExtensions", from: "0.7.0"),
  .package(url: "https://github.com/Flight-School/AnyCodable", from: "0.6.7"),
  .package(url: "https://github.com/1024jp/GzipSwift", from: "6.1.0"),
  .package(url: "https://github.com/stephencelis/SQLite.swift.git", from: "0.17.0"),
  // 602 is what swift-binary-parsing pins; the range lets a newer graph take a newer one
  .package(url: "https://github.com/swiftlang/swift-syntax.git", "602.0.0"..<"605.0.0"),
]

let CommonProducts: [Product] = [
  .library(
    name: "SwiftOCA",
    targets: ["SwiftOCA"]
  ),
  .library(
    name: "SwiftOCASecure",
    targets: ["SwiftOCASecure"]
  ),
  .library(
    name: "SwiftOCADevice",
    targets: ["SwiftOCADevice"]
  ),
  .library(
    name: "SwiftOCASecureDevice",
    targets: ["SwiftOCASecureDevice"]
  ),
  .library(
    name: "SwiftOCAXMI",
    targets: ["SwiftOCAXMI"]
  ),
  .library(
    name: "SwiftOCAXMIDevice",
    targets: ["SwiftOCAXMIDevice"]
  ),
]

let CommonTargets: [Target] = [
  .systemLibrary(
    name: "dnssd",
    providers: [.apt(["libavahi-compat-libdnssd-dev"])]
  ),
  .systemLibrary(
    name: "COpenSSL",
    pkgConfig: "openssl",
    providers: [
      .apt(["libssl-dev"]),
      .yum(["openssl-devel"]),
    ]
  ),
  .target(
    name: "SwiftOCA",
    dependencies: [
      "AsyncExtensions",
      .product(
        name: "AnyCodable",
        package: "AnyCodable",
        condition: .when(traits: ["NonEmbeddedBuild"])
      ),
      "SocketAddress",
      .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
      .product(name: "BinaryParsing", package: "swift-binary-parsing"),
      .product(name: "SystemPackage", package: "swift-system"),
      .product(name: "DequeModule", package: "swift-collections"),
      .product(name: "Logging", package: "swift-log"),
      .product(name: "Atomics", package: "swift-atomics"),
      "SwiftOCAMacros",
    ] + PlatformTargetDependencies,
    swiftSettings: [
      .enableExperimentalFeature("StrictConcurrency"),
      .enableExperimentalFeature("Extern"),
      // lifetime annotations on OutputRawSpan's mutating methods
      .enableExperimentalFeature("Lifetimes"),
    ]
  ),
  .target(
    name: "SwiftOCASecure",
    dependencies: [
      "SwiftOCA",
      "SocketAddress",
      .product(name: "Logging", package: "swift-log"),
      // locates the SubjectPublicKeyInfo for public key pins
      .product(
        name: "SwiftASN1",
        package: "swift-asn1",
        condition: .when(traits: ["NonEmbeddedBuild"])
      ),
    ] + SecureLinuxTargetDependencies,
    swiftSettings: [
      .enableExperimentalFeature("StrictConcurrency"),
    ]
  ),
  // the compiler plugin behind @OcaMethod and @OcaDeviceMethod; built for the build host
  .macro(
    name: "SwiftOCAMacros",
    dependencies: [
      .product(name: "SwiftSyntax", package: "swift-syntax"),
      .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
      .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
    ]
  ),
  .target(
    name: "SwiftOCADevice",
    dependencies: [
      "SwiftOCA",
      "SwiftOCAMacros",
      .product(name: "DequeModule", package: "swift-collections"),
      .product(name: "Logging", package: "swift-log"),
      .product(
        name: "Gzip",
        package: "GzipSwift",
        // GzipSwift relies on a system `zlib` module, which is unavailable on
        // Windows. Dataset compression in this target is already guarded by
        // `#if canImport(Gzip)`, so it degrades gracefully when absent.
        condition: .when(
          platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS, .linux, .android]
        )
      ),
      .product(
        name: "SQLite",
        package: "SQLite.swift",
        condition: .when(
          platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS, .linux],
          traits: ["NonEmbeddedBuild"]
        )
      )
    ] + PlatformTargetDependencies,
    swiftSettings: [
      .enableExperimentalFeature("StrictConcurrency"),
    ]
  ),
  .target(
    name: "SwiftOCASecureDevice",
    dependencies: [
      "SwiftOCA",
      "SwiftOCASecure",
      "SwiftOCADevice",
      "SocketAddress",
      .product(name: "Logging", package: "swift-log"),
      .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
      "AsyncExtensions",
    ] + SecureLinuxTargetDependencies,
    swiftSettings: [
      .enableExperimentalFeature("StrictConcurrency"),
    ]
  ),
  .target(
    name: "SwiftOCAProxy",
    dependencies: [
      "SwiftOCA",
      "SwiftOCADevice",
    ],
    swiftSettings: [
      .enableExperimentalFeature("StrictConcurrency"),
    ]
  ),
  .executableTarget(
    name: "OCADevice",
    dependencies: [
      "SwiftOCADevice",
      .target(name: "SwiftOCASecure", condition: .when(traits: ["NonEmbeddedBuild"])),
      .target(name: "SwiftOCASecureDevice", condition: .when(traits: ["NonEmbeddedBuild"])),
      .target(name: "SwiftOCAXMIDevice", condition: .when(traits: ["NonEmbeddedBuild"])),
    ] + OCADevicePlatformDependencies,
    path: "Examples/OCADevice",
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings

  ),
  .executableTarget(
    name: "OCAEventBenchmark",
    dependencies: [
      "SwiftOCA",
    ],
    path: "Examples/OCAEventBenchmark",
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings
  ),
  .executableTarget(
    name: "OCABrokerTest",
    dependencies: [
      "SwiftOCA",
    ],
    path: "Examples/OCABrokerTest",
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings

  ),
  .testTarget(
    name: "SwiftOCATests",
    dependencies: [
      .target(name: "SwiftOCADevice"),
    ],
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings
  ),
  .target(
    name: "SwiftOCAXMI",
    dependencies: ["SwiftOCA"],
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings
  ),
  // a device's class manager serving its model; apart so SwiftOCADevice needs no XMI
  .target(
    name: "SwiftOCAXMIDevice",
    dependencies: [
      "SwiftOCADevice",
      "SwiftOCAXMI",
      .product(name: "FlyingFox", package: "FlyingFox", condition: .when(traits: ["NonEmbeddedBuild"])),
    ],
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings
  ),
  .testTarget(
    name: "SwiftOCAXMITests",
    dependencies: [
      "SwiftOCAXMI",
      "SwiftOCADevice",
      "SwiftOCAXMIDevice",
      .product(name: "FlyingFox", package: "FlyingFox", condition: .when(traits: ["NonEmbeddedBuild"])),
      .product(name: "FlyingSocks", package: "FlyingFox"),
    ],
    resources: [.copy("Resources")],
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings
  ),
  .testTarget(
    name: "SwiftOCAMacrosTests",
    dependencies: [
      "SwiftOCAMacros",
      .product(name: "SwiftSyntaxMacrosGenericTestSupport", package: "swift-syntax"),
    ]
  ),
  .testTarget(
    name: "SwiftOCADeviceTests",
    dependencies: [
      .target(name: "SwiftOCADevice"),
      .target(name: "SwiftOCAProxy"),
      .target(name: "SwiftOCASecure", condition: .when(traits: ["NonEmbeddedBuild"])),
      .target(name: "SwiftOCASecureDevice", condition: .when(traits: ["NonEmbeddedBuild"])),
      // Ocp2TransportTests and the Apple-only test files (WebSocketConnectionTests,
      // AppleTLSPolicyRegressionTests) import these directly. SwiftPM doesn't
      // re-export a target's deps, so we have to declare them on the test target too.
      .product(
        name: "FlyingSocks",
        package: "FlyingFox",
        condition: .when(platforms: [.macOS, .iOS, .linux])
      ),
      .product(
        name: "FlyingFox",
        package: "FlyingFox",
        condition: .when(platforms: [.macOS, .iOS, .linux], traits: ["NonEmbeddedBuild"])
      ),
    ],
    // the golden device method statuses, read and rewritten by path from the test source
    resources: [.copy("Resources")],
    swiftSettings: [
      .unsafeFlags(ASANSwiftFlags),
    ],
    linkerSettings: [] + ASANLinkerSettings
  ),
]

// the benchmark measures with getrusage and POSIX sockets, which Windows lacks
#if os(Windows)
let PerfBenchTargets: [Target] = []
#else
let PerfBenchTargets: [Target] = [
  .executableTarget(
    name: "OCAPerfBench",
    dependencies: ["SwiftOCA", "SwiftOCADevice"],
    path: "Examples/OCAPerfBench"
  ),
]
#endif

let package = Package(
  name: "SwiftOCA",
  platforms: [
    .macOS(.v15),
    .iOS(.v18),
  ],
  products: CommonProducts + PlatformProducts,
  traits: [
    .default(enabledTraits: ["NonEmbeddedBuild"]),
    .init(name: "NonEmbeddedBuild", description: "Default build footprint"),
  ],
  dependencies: CommonPackageDependencies + PlatformPackageDependencies,
  targets: CommonTargets + PlatformTargets + AndroidTargets + PerfBenchTargets
)
