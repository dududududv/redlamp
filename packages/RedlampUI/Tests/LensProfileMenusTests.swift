import Foundation
import RedlampEngineAPI
import Testing
@testable import RedlampUI

/// Lightroom's Setup, Make, Model and Profile menus for lens profiles (LNS-15), as the editor works them.
@MainActor
struct LensProfileMenusTests {
    static let options = [
        LensProfileOption(
            make: "Canon", model: "Canon EF 24-70mm f/2.8L II USM", name: "Adobe (Canon EF 24-70mm f/2.8L II USM)",
            fileName: "Canon EOS 5D Mark III (Canon EF 24-70mm f2.8L II USM) - RAW.lcp", folder: .cameraRaw,
        ),
        LensProfileOption(
            make: "Helios", model: "Helios 44-2 58mm f/2", name: "Mine (Helios 44-2)", fileName: "Helios.lcp",
            folder: .redlamp,
        ),
        LensProfileOption(
            make: "Helios", model: "Helios 44-2 58mm f/2", name: "Mine (Helios 44-2)", fileName: "Helios A7.lcp",
            folder: .cameraRawUser,
        ),
    ]

    @Test func `lens bypass is temporary and keeps other edits`() async throws {
        let (model, cleanup) = try await openEditor()
        defer { cleanup() }
        let engine = try #require(model.engine as? StubEngine)
        model.canvas.updateView(size: CGSize(width: 480, height: 320), backingScale: 1)
        model.setValue(.exposure, 0.25)
        model.setValue(.lensDistortion, 15)
        let edit = model.recipe
        let count = model.history.count
        #expect(model.canPreviewLens)
        model.previewWithoutLens = true
        let preview = try #require(engine.lastRender?.recipe.rendered)
        #expect(preview[.lensDistortion] == 0 && preview[.lensProfile] == 0)
        #expect(preview[.exposure] == 0.25)
        model.previewWithoutLens = false
        #expect(engine.lastRender?.recipe[.lensDistortion] == 15)
        #expect(model.recipe == edit && model.history.count == count)
        model.showBefore = true
        #expect(!model.canPreviewLens)
    }

    @Test func `the menus show the effective automatic source and disambiguate same-folder names`() async throws {
        let (model, cleanup) = try await openEditor()
        defer { cleanup() }
        var request = Self.options[0].choice
        request.setup = .auto
        model.setLensProfileChoice(request)
        #expect(model.lensCorrection?.source == .sony)
        #expect(model.shownLensProfile == nil)
        model.setLensProfileSetup(.custom)
        #expect(model.lensProfileChoice?.namesProfile == false)
        var duplicate = Self.options[1]
        duplicate.fileName = "Second.lcp"
        model.lensProfileOptions = [Self.options[1], duplicate]
        model.chooseLensProfile(duplicate)
        let profiles = LensProfilePicker.items(.profile, in: model)
        #expect(profiles.count == 2)
        #expect(profiles[0].title.contains("Helios.lcp"))
        #expect(profiles[1].title.contains("Second.lcp"))
        #expect(model.shownLensProfile == duplicate)
    }

    @Test func `a fallback LCP is not labelled as a manual match during discovery`() async throws {
        var lens = LensPanelTextTests.correction(.profile, name: "Helios")
        lens.profileFileName = "Helios.lcp"
        let (model, cleanup) = try await openEditor(lens: lens)
        defer { cleanup() }
        model.lensProfileOptions = nil
        model.setLensProfileChoice(.init(setup: .custom, fileName: "missing.lcp"))
        #expect(!model.usesNamedLensProfile)
        model.setLensProfileChoice(.init(setup: .custom, fileName: "HELIOS.LCP"))
        #expect(model.usesNamedLensProfile)
    }

    @Test func `a matched profile applies in one undo step`() async throws {
        let (model, cleanup) = try await openEditor()
        defer { cleanup() }
        var option = Self.options[0]
        option.folder = .lightroomClassic
        option.matchesPhoto = true
        model.lensProfileOptions = [option]
        model.setValue(.lensProfile, 0)
        model.setPanel(.lens, on: false)
        let prior = model.recipe
        let count = model.history.count
        model.applyLensMatch(option)
        #expect(model.isOn(.lens) && model.value(.lensProfile) == 1)
        #expect(model.lensProfileChoice == option.choice)
        #expect(model.history.count == count + 1)
        model.undo()
        #expect(model.recipe == prior)
    }

    private func openEditor(lens: LensCorrection = LensPanelTextTests
        .correction(.sony)) async throws -> (EditorModel, () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let engine = StubEngine()
        engine.lensCorrection = lens
        let model = EditorModel(engine: engine)
        model.select(folder.appending(path: "IMG_0001.ARW"))
        for _ in 0 ..< 200 where model.info == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.info != nil)
        model.lensProfileOptions = Self.options
        return (model, { try? FileManager.default.removeItem(at: folder) })
    }

    @Test func `the menus choose a profile by its make, its model or itself, which makes the Setup Custom`(
    ) async throws {
        let (model, cleanup) = try await openEditor()
        defer { cleanup() }
        #expect(model.lensProfileSetup == .defaults && model.shownLensProfile == nil)
        #expect(LensProfilePicker.items(.make, in: model).map(\.title) == ["None", "Canon", "Helios"])
        #expect(LensProfilePicker.items(.model, in: model).map(\.title) == ["None"])
        model.chooseLensProfile(make: "Helios")
        #expect(model.recipe.lensProfileChoice == Self.options[1].choice && model.lensProfileSetup == .custom)
        #expect(LensProfilePicker.items(.model, in: model).map(\.title) == ["Helios 44-2 58mm f/2"])
        // Two profiles of one name are told apart by their folders.
        #expect(LensProfilePicker.items(.profile, in: model).map(\.title) == [
            "Mine (Helios 44-2) (Redlamp)", "Mine (Helios 44-2) (your Camera Raw)",
        ])
        model.chooseLensProfile(Self.options[2])
        #expect(LensProfilePicker.selection(.profile, in: model) == "Helios A7.lcp")
        #expect(model.history.last?.name.hasPrefix("Lens Profile") == true)
    }

    @Test func `Default and Auto forget a profile chosen by hand, and Custom keeps the one shown`() async throws {
        let (model, cleanup) = try await openEditor()
        defer { cleanup() }
        model.chooseLensProfile(Self.options[0])
        model.setLensProfileSetup(.auto)
        #expect(model.recipe.lensProfileChoice == LensProfileChoice(setup: .auto))
        model.setLensProfileSetup(.custom)
        #expect(model.recipe.lensProfileChoice == LensProfileChoice(setup: .custom), "the file's own correction shown")
        model.setLensProfileSetup(.defaults)
        #expect(model.recipe.lensProfileChoice == nil)
    }

    @Test func `a profile the edit names that isn't used is reported, with what stands in`() async throws {
        let (model, cleanup) = try await openEditor()
        defer { cleanup() }
        #expect(model.missingLensProfile == nil)
        model.setLensProfileChoice(LensProfileChoice(setup: .custom, name: "Gone", fileName: "Gone.lcp"))
        #expect(model.missingLensProfile?.text == "Profile not on this Mac: Gone")
        #expect(model.missingLensProfile?.help.hasSuffix("using the lens correction the Sony file carries") == true)
        // On this Mac, but the stub engine resolves nothing.
        model.chooseLensProfile(Self.options[0])
        #expect(model.missingLensProfile?.text == "Profile can't be used: Adobe (Canon EF 24-70mm f/2.8L II USM)")
        // Auto passes over a named profile of another lens for the photo's own correction, quietly.
        model.setLensProfileChoice(LensProfileChoice(
            setup: .auto,
            name: Self.options[0].name,
            fileName: Self.options[0].fileName,
        ))
        #expect(model.missingLensProfile == nil)
    }
}
