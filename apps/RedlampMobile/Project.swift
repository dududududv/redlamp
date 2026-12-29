import ProjectDescription
import ProjectDescriptionHelpers

let dependencies: [TargetDependency] = [
    Module.engine.dependency, Module.engineAPI.dependency, Module.document.dependency,
]
let project = Project(
    name: "RedlampMobile",
    settings: .settings(
        base: redlampBaseSettings,
        configurations: redlampConfigurations(xcconfig: .relativeToRoot("Version.xcconfig")),
    ),
    targets: [
        .target(
            name: "RedlampMobile",
            destinations: [.iPad, .iPhone],
            product: .app,
            bundleId: "\(redlampBundlePrefix).mobile.prototype",
            deploymentTargets: .iOS(redlampIOSVersion),
            infoPlist: .extendingDefault(with: [
                "CFBundleDisplayName": "Redlamp",
                "UILaunchScreen": [:],
                "UISupportedInterfaceOrientations": [
                    "UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft",
                    "UIInterfaceOrientationLandscapeRight", "UIInterfaceOrientationPortraitUpsideDown",
                ],
            ]),
            sources: ["Shared/**", "Sources/**"],
            dependencies: dependencies,
            settings: .settings(base: ["DEVELOPMENT_TEAM": "", "TARGETED_DEVICE_FAMILY": "1,2"]),
        ),
        // Exercise the same editor against Metal and local RAW fixtures without loading UIKit.
        .target(
            name: "RedlampMobileTests",
            destinations: [.mac],
            product: .unitTests,
            bundleId: "\(redlampBundlePrefix).mobileTests",
            deploymentTargets: .macOS(redlampMacOSVersion),
            sources: ["Shared/**", "Tests/**"],
            dependencies: dependencies,
        ),
    ],
    schemes: [
        .scheme(
            name: "RedlampMobileTests",
            buildAction: .buildAction(targets: ["RedlampMobileTests"]),
            testAction: .targets(["RedlampMobileTests"]),
        ),
    ],
)
