// swift-tools-version: 6.2
import PackageDescription

// Every target compiles with the same strictness: a warning fails the build, and the stricter upcoming language rules are already on.
// With imports internal by default, a file whose public API exposes a type from another module imports it with `public import`.
let strict: [SwiftSetting] = [
  .treatAllWarnings(as: .error),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .enableUpcomingFeature("MemberImportVisibility"),
]

// Rename the package and its targets; every target added later takes `swiftSettings: strict` too.
let package = Package(
  name: "App",
  targets: [
    .target(name: "App", swiftSettings: strict),
    .testTarget(name: "AppTests", dependencies: ["App"], swiftSettings: strict),
  ]
)
