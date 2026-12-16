import Foundation
import Testing
@testable import Mediaflow

@Suite("Appearance surface structure")
struct AppearanceSurfaceStructureTests {
    @Test("every background declares its own opaque ground")
    func backgroundsAreSelfOpaque() throws {
        // A translucent ground takes its tone from whatever the surface leaves behind it: an
        // isolation plate on a cover, the bare system backdrop on the tab shell. That is how one
        // theme came out near-black on a library grid and grey on Home (upstream #131).
        let grounds: [BackgroundStyle: (file: String, ground: String)] = [
            .graphiteGlass: (
                "Mediaflow/Extensions/GlassBackground.swift",
                "Color.Theme.surfaceElevated"
            ),
            .oledBlack: (
                "Mediaflow/Features/Support/AppBackgroundView.swift",
                "Color.black.ignoresSafeArea()"
            )
        ]

        for style in BackgroundStyle.allCases {
            let entry = try #require(
                grounds[style],
                "\(style.rawValue) declares no opaque ground"
            )
            #expect(try sourceFile(entry.file).contains(entry.ground))
        }

        // iOS uses the same opaque system color on its browsing pages and themed surfaces.
        let graphite = try sourceFile("Mediaflow/Extensions/GlassBackground.swift")
        #expect(graphite.contains("BackgroundStyle.graphiteGlass.mobileSurface.ignoresSafeArea()"))
    }

    @Test("every themed surface floors its background on an opaque plate")
    func themedSurfacesFloorTheirBackground() throws {
        let source = try sourceFile("Mediaflow/Extensions/GlassBackground.swift")
        let plate = "Color.black.ignoresSafeArea()"

        // Graphite Glass is a material, and a tvOS fullScreenCover keeps the presenter composited
        // behind the cover (measured), so the plate is what makes a surface opaque, not the
        // presentation style. Asserted per surface: a plate in a neighbouring declaration must not
        // satisfy this.
        #expect(declaration(named: "IsolatedThemedSurface", in: source)?.contains(plate) == true)
        #expect(
            declaration(named: "ThemedStaticBackgroundModifier", in: source)?
                .contains(plate) == true
        )

        for modifier in ["ThemedRootBackgroundModifier", "ThemedPresentationBackgroundModifier"] {
            #expect(
                declaration(named: modifier, in: source)?
                    .contains("IsolatedThemedSurface(") == true
            )
        }
    }

    @Test("presentation surface isolates content over the selected background")
    func presentationSurfacePrimitive() throws {
        let source = try sourceFile("Mediaflow/Extensions/GlassBackground.swift")
        #expect(source.contains("func themedPresentationBackground()"))
        #expect(source.contains("Color.black.ignoresSafeArea()"))
        #expect(source.contains("AppBackgroundView(style: theme.background)"))
        #expect(source.contains(".presentationBackground(.clear)"))
    }

    @Test("path navigation has the same clear iOS container")
    func pathNavigationPrimitive() throws {
        let source = try sourceFile("Mediaflow/Extensions/View+PlatformCompat.swift")
        #expect(source.contains("struct ThemeNavigationPathStack"))
        #expect(source.contains("NavigationStack(path: $path)"))
        #expect(source.contains("func themedNavigationDestination()"))
        #expect(source.contains("containerBackground(.clear, for: .navigation)"))
    }

    @Test("backdrop-less Settings pushes clear their destination hosts")
    func settingsDestinationHosts() throws {
        let destinationModifier = ".themedNavigationDestination()"
        let settings = try sourceFile("Mediaflow/Features/Settings/SettingsView.swift")
        for tile in ["SettingsTile<", "GatedSettingsTile<"] {
            let tileSource = try #require(declaration(named: tile, in: settings))
            #expect(occurrenceCount(of: destinationModifier, in: tileSource) == 1, "\(tile) destination")
        }

        let mobileSettings = try sourceFile("Mediaflow/Platforms/iOS/MobileSettingsRoot.swift")
        let mobileDestination = try #require(
            mobileSettings.components(separatedBy: ".navigationDestination(item: $selectedPage)")
                .dropFirst().first?.components(separatedBy: ".sheet(").first
        )
        #expect(occurrenceCount(of: destinationModifier, in: mobileDestination) == 1)

        // Catalog's "Set up Seerr" opens the same backdrop-less page as Settings on iPad.
        let catalog = try sourceFile("Mediaflow/Features/Catalog/CatalogView.swift")
        #expect(catalog.range(
            of: #"NavigationLink\s*\{\s*SeerrSettingsView\(\)\s*\.hidesShellTabBar\(\)\s*\.themedNavigationDestination\(\)"#,
            options: .regularExpression
        ) != nil)

        let profile = try sourceFile("Mediaflow/Features/Settings/ProfileSettingsView.swift")
        let compactProfile = profile.filter { !$0.isWhitespace }
        #expect(compactProfile.contains("addProfilePage.themedNavigationDestination()"))
        #expect(compactProfile.contains("ServerUserManagementView(administration:administration).themedNavigationDestination()"))
        #expect(occurrenceCount(of: destinationModifier, in: profile) == 2)

        let expectedCounts = [
            "Mediaflow/Features/Support/AppearanceSettingsView.swift": 1,
            "Mediaflow/Features/Settings/Licenses/LicensesView.swift": 1
        ]

        for (path, expectedCount) in expectedCounts {
            let source = try sourceFile(path)
            #expect(occurrenceCount(of: destinationModifier, in: source) == expectedCount, "\(path)")
        }
    }

    @Test("backdrop-less Auth pushes clear their destination hosts")
    func authDestinationHosts() throws {
        let discovery = try sourceFile("Mediaflow/Features/Auth/ServerDiscoveryView.swift")
        let invitation = #"case\s+\.invitation:\s*InvitationLinkEntryView\(\)\s*\.themedNavigationDestination\(\)"#
        #expect(discovery.range(of: invitation, options: .regularExpression) != nil)
        // Login and manual entry each have two platform branches, plus credentials and the invitation.
        #expect(occurrenceCount(of: ".themedNavigationDestination()", in: discovery) == 6)
        let expectedCounts = [
            "Mediaflow/Features/Auth/LaunchProfilePickerView.swift": 1,
            // One shared destination modifier, used by all three platform variants (audit ASD-R202).
            "Mediaflow/Features/Auth/ServerAddressEntryView.swift": 1,
            "Mediaflow/Features/Auth/UserPickerView.swift": 1
        ]

        for (path, expectedCount) in expectedCounts {
            let source = try sourceFile(path)
            #expect(
                occurrenceCount(
                    of: ".themedNavigationDestination()",
                    in: source
                ) == expectedCount
            )
        }
        let addressEntry = try sourceFile("Mediaflow/Features/Auth/ServerAddressEntryView.swift")
        #expect(occurrenceCount(of: ".modifier(TrustAndLoginDestination(", in: addressEntry) == 3)
    }

    @Test("settings owns one presentation renderer and child pages inherit it")
    func settingsSurfaceOwnership() throws {
        let tabRoot = try sourceFile("Mediaflow/App/TabRootView.swift")
        let settings = try sourceFile("Mediaflow/Features/Settings/SettingsView.swift")
        let seerr = try sourceFile("Mediaflow/Features/Settings/SeerrSettingsView.swift")
        let licenses = try sourceFile("Mediaflow/Features/Settings/Licenses/LicensesView.swift")
        let changelog = try sourceFile("Mediaflow/Features/Changelog/ChangelogListView.swift")

        let settingsRoute = """
            SettingsView(onClose: { profileDestination = nil }, initialMobilePage: settingsPage(for: destination))
            .id(settingsEpoch)
            .parentalGateHost(Self.settingsGateHost)
            .themedPresentationBackground()
            """
        let trimmedSource = tabRoot.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        #expect(trimmedSource.contains(settingsRoute))
        #expect(settings.contains("ThemeNavigationStack {"))
        #expect(!seerr.contains(".themedStaticBackground()"))
        #expect(!licenses.contains(".themedStaticBackground()"))
        #expect(!changelog.contains(".themedStaticBackground()"))
    }

    @Test("URL forms reveal only their isolated theme surface")
    func themedURLForms() throws {
        let source = try sourceFile(
            "Mediaflow/Features/Settings/DualURLEditSheet.swift"
        )
        let form = try sourceFile("Mediaflow/Platforms/iOS/MobileSettingsRoot.swift")
        #expect(source.contains("ThemeNavigationStack {"))
        #expect(source.contains("MobileSettingsForm(title: title)"))
        #expect(form.contains("Form(content: content)"))
        #expect(form.contains(".mobileSettingsForm()"))
        #expect(form.contains(".mobileSettingsAppearance()"))
        #expect(form.contains("scrollContentBackground(.hidden)"))
        #expect(source.contains(".themedPresentationBackground()"))
    }

    @Test("auth roots inherit one selected theme surface")
    func authSurfaceOwnership() throws {
        let router = try sourceFile("Mediaflow/App/AppRouter.swift")
        let discovery = try sourceFile("Mediaflow/Features/Auth/ServerDiscoveryView.swift")
        let launchPicker = try sourceFile("Mediaflow/Features/Auth/LaunchProfilePickerView.swift")

        #expect(router.contains(".themedRootBackground()"))
        #expect(discovery.contains("ThemeNavigationPathStack(path: $path)"))
        #expect(launchPicker.contains("ThemeNavigationStack {"))

        for path in [
            "Mediaflow/Features/Auth/ServerDiscoveryView.swift",
            "Mediaflow/Features/Auth/LaunchProfilePickerView.swift",
            "Mediaflow/Features/Auth/UserPickerView.swift",
            "Mediaflow/Features/Auth/ServerAddressEntryView.swift",
            "Mediaflow/Features/Auth/LoginView.swift"
        ] {
            let source = try sourceFile(path)
            #expect(!source.contains(".glassBackground()"))
        }
    }

    @Test("auth covers own isolated presentation surfaces")
    func authPresentationOwnership() throws {
        let router = try sourceFile("Mediaflow/App/AppRouter.swift")
        let launchPicker = try sourceFile("Mediaflow/Features/Auth/LaunchProfilePickerView.swift")
        let switchSheet = try sourceFile("Mediaflow/Features/Auth/ServerSwitchSheet.swift")

        #expect(router.contains("context: .chooser"))
        #expect(router.contains("context: .switchServer"))
        #expect(router.contains(".themedPresentationBackground()"))
        #expect(launchPicker.contains("ServerDiscoveryView(addMode: true)"))
        #expect(launchPicker.contains(".themedPresentationBackground()"))
        #expect(switchSheet.contains(".themedPresentationBackground()"))
    }

    @Test("second URL form owns an isolated theme surface")
    func themedSecondURLForm() throws {
        let source = try sourceFile(
            "Mediaflow/Features/Auth/AddSecondURLSheet.swift"
        )
        #expect(source.contains("ThemeNavigationStack {"))
        #expect(source.contains(".scrollContentBackground(.hidden)"))
        #expect(source.contains(".themedPresentationBackground()"))
    }

    @Test("What's New uses a themed presentation without fixed page black")
    func whatsNewSurface() throws {
        let router = try sourceFile("Mediaflow/App/AppRouter.swift")
        let whatsNew = try sourceFile("Mediaflow/Features/Changelog/WhatsNewView.swift")
        let cover = try #require(
            router.components(
                separatedBy: ".fullScreenCoverCompat(isPresented: $showWhatsNew)"
            ).dropFirst().first
        )
        let coverBody = cover.components(
            separatedBy: ".fullScreenCoverCompat(item: Binding("
        ).first ?? cover

        #expect(coverBody.contains("WhatsNewView(entry: entry)"))
        #expect(coverBody.contains(".themedPresentationBackground()"))
        #expect(!whatsNew.contains("Color.black.opacity(0.96)"))
    }

    @Test("security surfaces remain deliberately dark")
    func securitySurfaceExclusions() throws {
        #expect(try sourceFile(
            "Mediaflow/Features/Settings/ParentalControls/PINEntryView.swift"
        ).contains("Color.black.opacity(0.92).ignoresSafeArea()"))
        #expect(try sourceFile(
            "Mediaflow/Features/Settings/ParentalControls/PINRecoveryView.swift"
        ).contains("Color.black.opacity(0.95).ignoresSafeArea()"))
    }

    /// One top-level declaration, so a per-surface assertion cannot be satisfied by a neighbour.
    private func declaration(named name: String, in source: String) -> String? {
        source
            .components(separatedBy: "\nstruct ")
            .flatMap { $0.components(separatedBy: "\nprivate struct ") }
            .first { $0.hasPrefix(name) }
    }

    private func sourceFile(_ relativePath: String) throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(
            contentsOf: repository.appendingPathComponent(relativePath),
            encoding: .utf8
        )
    }

    private func occurrenceCount(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }
}
