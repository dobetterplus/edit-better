// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "EditBetter",
  platforms: [.macOS("26.0")],
  products: [
    .library(name: "EditBetterCore", targets: ["EditBetterCore"]),
    .executable(name: "EditBetter", targets: ["EditBetter"]),
    .executable(name: "eb-mcp", targets: ["eb-mcp"]),
  ],
  targets: [
    .target(name: "AVConfigurationGuard", publicHeadersPath: "include"),
    .target(name: "EditBetterCore", dependencies: ["AVConfigurationGuard"]),
    .executableTarget(name: "EditBetter", dependencies: ["EditBetterCore"]),
    // The Claude panel's bridge; build.sh copies it into the app beside the main program.
    .executableTarget(name: "eb-mcp", dependencies: ["EditBetterCore"]),
  ]
)
