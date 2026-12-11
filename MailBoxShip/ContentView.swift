import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct AdvancedView: View {
    @ObservedObject var store: ProfileStore
    /// The selected profile's runner. Other profiles' runs carry on in `runs`.
    @ObservedObject var runner: Runner
    @ObservedObject var runs: RunCenter
    @ObservedObject var sync: SyncStore
    /// Return to the simple screen. Injected by the root so the two screens
    /// share one store and one runner — switching never loses a selection or a
    /// run in flight.
    var onSimple: () -> Void = {}

    /// Real app icons and names, read from each profile's project. Owned here
    /// so one walk per project serves every row for the life of the window.
    @StateObject private var identities = AppIdentityStore()

    @State private var configuration: Pipeline.Configuration = .release
    @State private var renaming = false
    @State private var draftName = ""
    @State private var showingStorageInfo = false
    @State private var showingLog = false
    @State private var showSync = false
    @State private var showShipMany = false

    @State private var detected = ProjectInspector.Info()
    @State private var detecting = false
    @State private var detectionNote = ""
    @State private var detectionWarning = false

    // TestFlight
    @State private var builds: [ASCClient.BuildInfo] = []
    @State private var groups: [ASCClient.BetaGroup] = []
    @State private var loadingTestFlight = false
    @State private var testFlightNote = ""
    @State private var copiedLink = false

    // Beta App Review contact + demo account
    @State private var review: ASCClient.ReviewDetail?
    @State private var savingReview = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            detail
        }
        .frame(minWidth: 900, minHeight: 640)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: $store.selectedID) {
                Section("Apps") {
                    // Each app's platform versions together, the extra ones
                    // indented beneath it — "CriFly" and "CriFly · macOS" read
                    // as one app shipped twice, not as two strangers.
                    ForEach(store.listOrder) { entry in
                        profileRow(entry.profile, nested: entry.nested).tag(entry.id)
                    }
                }
            }
            .listStyle(.sidebar)

            // What is building, waiting or done — across every app, whichever
            // one is on screen. Absent until something has been started.
            if !runs.recent.isEmpty {
                Divider()
                ScrollView {
                    ActivityPanel(store: store, runs: runs, identities: identities)
                        .padding(.horizontal, Design.Gap.small)
                        .padding(.vertical, Design.Gap.small)
                }
                .frame(maxHeight: 230)
                .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            // Two groups, not six evenly spaced glyphs: making a profile sits
            // apart from acting on the one selected, and the gap between them
            // says which is which without a label on either.
            HStack(spacing: 1) {
                sidebarButton("plus", "New profile") { store.addProfile() }
                sidebarButton("plus.square.on.square", "Duplicate") { store.duplicateSelected() }
                sidebarButton("pencil", "Rename") {
                    draftName = store.current.name
                    renaming = true
                }
                Spacer(minLength: Design.Gap.medium)
                sidebarButton("arrow.triangle.2.circlepath", "Sync across Macs") { showSync = true }
                sidebarButton("info.circle", "Where profiles are stored") { showingStorageInfo = true }
                sidebarButton("trash", "Delete", danger: true) { deleteSelected() }
                    .disabled(store.profiles.count <= 1 || runner.isBusy)
            }
            .padding(.horizontal, Design.Gap.small)
            .padding(.vertical, 7)
        }
        // Not disabled while a run is going: each profile has a runner of its
        // own, so the next app can be set up and started while one builds.
        .alert("Rename profile", isPresented: $renaming) {
            TextField("Name", text: $draftName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { store.rename(to: draftName) }
        }
        .alert("Where everything is stored", isPresented: $showingStorageInfo) {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(
                    [URL(fileURLWithPath: store.storageDescription)])
            }
            Button("Move…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.prompt = "Use Folder"
                if panel.runModal() == .OK, let url = panel.url {
                    SecretStore.shared.relocate(to: url.path)
                    store.reload()
                }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text("\(store.storageDescription)\n\n"
                 + "Everything lives in this one file: stores, paths, identifiers and "
                 + "passwords. It sits outside the app, so deleting or replacing "
                 + "MailBoxShip.app leaves it untouched and the next install picks it "
                 + "straight back up.\n\n"
                 + "Not in it: the .p8 and .p12 themselves — only their paths.\n\n"
                 + "It is plaintext and owner-readable only. No Keychain is used.")
        }
    }

    private func profileRow(_ profile: ShipProfile, nested: Bool = false) -> some View {
        let identity = identities.identity(for: profile)
        return HStack(spacing: 9) {
            profileIcon(profile, icon: identity?.icon, size: nested ? 20 : 26)

            VStack(alignment: .leading, spacing: 1) {
                Text(displayName(for: profile, identity: identity))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(profile.bundleID.isEmpty ? "Not configured" : profile.bundleID)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)

            PlatformMark(platform: profile.knownPlatform)

            if let activity = runs.activity(for: profile.id) {
                RunBadge(runner: activity)
            } else if !profile.missingFiles.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Design.warning)
                    .help("\(profile.missingFiles.joined(separator: " and ")) missing on disk")
            }
        }
        .padding(.vertical, 3)
        .padding(.leading, nested ? 16 : 0)
        .task(id: profile.projectPath + profile.bundleID) {
            guard let found = await identities.load(profile),
                  let name = found.displayName
            else { return }
            // Only ever fills in the "New profile 11" placeholder — a name the
            // user typed is theirs and is left alone.
            store.adoptDisplayName(name, forProjectPath: profile.projectPath)
        }
    }

    /// The app's real icon, or the initial of its name until one is found.
    @ViewBuilder
    private func profileIcon(_ profile: ShipProfile, icon: NSImage?, size: CGFloat = 26) -> some View {
        if let icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                // iOS icons are shipped square and masked by the system; a Mac
                // icon already has its own rounding baked in and is padded to
                // the corners, so the same clip leaves it untouched.
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Design.accent)
                .frame(width: size, height: size)
                .overlay(
                    Text(String(profile.name.prefix(1)).uppercased())
                        .font(.system(size: size * 0.46, weight: .bold))
                        .foregroundStyle(.white),
                )
        }
    }

    /// What to call this profile in the list. The saved name wins, except while
    /// it is still the placeholder nobody chose — then the app's own name is
    /// shown as soon as it is read, without waiting for the rename to be saved.
    private func displayName(for profile: ShipProfile, identity: AppIdentity?) -> String {
        if ProfileStore.isPlaceholderName(profile.name), let real = identity?.displayName {
            return real
        }
        return profile.name
    }

    /// A hover fill and a real hit area, because six bare glyphs in a row read
    /// as decoration until one of them lights up under the pointer. Delete is
    /// the one that turns red — it is the only button here that destroys
    /// something, and it should say so before it is pressed rather than after.
    private func sidebarButton(
        _ symbol: String, _ help: String, danger: Bool = false,
        action: @escaping () -> Void,
    ) -> some View {
        SidebarIconButton(symbol: symbol, help: help, danger: danger, action: action)
    }

    // MARK: - Detail

    private var detail: some View {
        VStack(spacing: 0) {
            header
            Divider()
            versionStrip
            Divider()

            ScrollView {
                VStack(spacing: 14) {
                    projectCard
                    credentialsCard
                    proxyCard
                    testFlightCard
                    releaseCard
                }
                .padding(18)
            }

            Divider()
            if let result = runner.result {
                ResultCard(result: result, compact: true)
                Divider()
            }
            runBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeInOut(duration: 0.2), value: runner.result)
        .sheet(isPresented: $showingLog) { logSheet }
        .sheet(isPresented: $showSync) { SyncView(sync: sync) }
        .sheet(isPresented: $showShipMany) {
            ShipManyView(store: store, runs: runs, identities: identities) { showShipMany = false }
        }
        // Read the project on arrival and whenever another profile is selected.
        // Detection state is per-view, not stored, so without this a freshly
        // opened window shows a scheme text field instead of the project's
        // actual schemes and cannot notice a stale identifier until someone
        // thinks to press Detect. Never adopts — arriving somewhere is not a
        // decision to change it.
        .task(id: store.selectedID) { await detect() }
    }

    /// The app being shipped, its version, and the two things you can reach for
    /// from anywhere.
    ///
    /// Shows the *app's own icon* where it can be read, rather than the
    /// paperplane on every profile. A window that looks identical whichever
    /// client is selected is a window it is easy to ship the wrong app from,
    /// and the icon is the fastest thing on screen to recognise.
    private var header: some View {
        HStack(spacing: Design.Gap.medium) {
            headerIcon

            VStack(alignment: .leading, spacing: 3) {
                Text(store.current.name)
                    .font(.system(size: 16, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: Design.Gap.tight + 2) {
                    Text(store.current.bundleID.isEmpty
                         ? "No bundle identifier yet" : store.current.bundleID)
                        .font(Design.Face.mono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !shippedExtensions.isEmpty {
                        Pill(text: "+\(shippedExtensions.count) extension",
                             color: .secondary)
                    }
                }
            }

            Spacer(minLength: Design.Gap.medium)

            if !detected.marketingVersion.isEmpty {
                let version = store.current.marketingVersion.isEmpty
                    ? detected.marketingVersion : store.current.marketingVersion
                let build = store.current.buildNumber.isEmpty
                    ? detected.buildNumber : store.current.buildNumber

                // Set in a well of its own. These are the two figures that
                // decide whether an upload is accepted at all, and loose on the
                // background they read as a caption on the buttons beside them.
                HStack(spacing: 5) {
                    Text(version).font(Design.Face.figure)
                    Text("build \(build)")
                        .font(Design.Face.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, Design.Gap.small)
                .padding(.vertical, 5)
                .fieldSurface()
                .help("Marketing version and build number this run would ship")
            }

            ActionButton(title: runs.busyCount > 0 ? "Ship many · \(runs.busyCount)" : "Ship many",
                         symbol: "square.stack.3d.up.fill", tint: Design.accentSolid,
                         prominent: true) { showShipMany = true }
                .help("Build or upload several apps at once — up to \(runs.limit) side by side")

            QuietButton(title: "Builds", symbol: "tray.full") { Builds.open() }
                .help("Open the folder every finished build is kept in")

            QuietButton(title: "Simple", symbol: "wand.and.stars",
                        enabled: !runner.isBusy, action: onSimple)
                .help("Switch to the simple one-screen deploy")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    /// The app's platform versions as tabs, under its name.
    private var versionStrip: some View {
        HStack(spacing: Design.Gap.medium) {
            Text("Versions")
                .font(Design.Face.label)
                .foregroundStyle(.secondary)
            VersionTabs(
                store: store, runs: runs, currentPlatform: selectedPlatform,
                canAdd: !detecting && !store.current.projectPath.isEmpty,
            ) { platform in
                Task { await addPlatformVersion(platform) }
            }
            Spacer(minLength: Design.Gap.small)
            // iPad is not a platform of its own: say where an iOS build runs,
            // so nobody goes looking for an iPad tab.
            if selectedPlatform == .iOS, !detected.deviceFamilies.isEmpty {
                Label("Runs on \(detected.deviceFamilies.joined(separator: " and "))"
                      + (shippedExtensions.contains(where: detected.watchAppBundleIDs.contains)
                         ? ", with an Apple Watch app" : ""),
                      systemImage: detected.deviceFamilies.contains("iPad") ? "ipad.and.iphone" : "iphone")
                    .font(Design.Face.caption)
                    .foregroundStyle(.secondary)
                    .help("From the target's TARGETED_DEVICE_FAMILY. iPhone and iPad ship in one iOS build.")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.018))
    }

    /// The real app icon once one has been read, the accent badge until then.
    @ViewBuilder private var headerIcon: some View {
        if let icon = identities.identity(for: store.current)?.icon {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .shadow(color: .black.opacity(0.14), radius: 2.5, y: 1)
        } else {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Design.accent)
                .frame(width: 40, height: 40)
                .overlay(
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white),
                )
                .shadow(color: Design.accentSolid.opacity(0.30), radius: 4, y: 1.5)
        }
    }

    // MARK: Cards

    private var projectCard: some View {
        Card("Project", symbol: "hammer.fill", accessory: AnyView(
            Button {
                Task { await detect() }
            } label: {
                HStack(spacing: 4) {
                    if detecting { InlineSpinner(size: 11) }
                    else { Image(systemName: "arrow.clockwise").font(.system(size: 10)) }
                    Text("Detect").font(.system(size: 11))
                }
            }
            .buttonStyle(.borderless)
            .disabled(detecting || store.current.projectPath.isEmpty || runner.isBusy),
        )) {
            Row("Xcode project") {
                pathField(
                    path: store.current.projectPath,
                    prompt: "Choose…",
                    types: [UTType(filenameExtension: "xcodeproj") ?? .directory],
                ) { chosen in
                    // A .xcodeproj is a package, so the panel must allow
                    // directories — which makes picking the enclosing folder an
                    // easy mistake. Resolve it rather than failing later.
                    guard let resolved = ProjectInspector.resolveProject(at: chosen) else {
                        detectionNote = "No .xcodeproj found in that folder."
                        detectionWarning = true
                        return
                    }
                    store.adoptProject(path: resolved)
                    Task { await detect(adopting: true) }
                }
            }

            Row("Scheme") {
                if detected.schemes.isEmpty {
                    ShipTextField("MailBox", text: store.binding(\.scheme))
                } else {
                    // Bound by hand rather than through `store.binding`, so that
                    // re-detection follows a choice made *here* and not every
                    // other way this value changes — switching profiles in the
                    // sidebar also moves it, and that must not rewrite the
                    // profile being switched to.
                    Picker("", selection: Binding(
                        get: { store.current.scheme },
                        set: { chosen in
                            guard chosen != store.current.scheme else { return }
                            store.binding(\.scheme).wrappedValue = chosen
                            Task { await detect(adopting: true) }
                        },
                    )) {
                        ForEach(detected.schemes, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                }
            }

            Row("Bundle ID") {
                ShipTextField("com.example.app", text: store.binding(\.bundleID), mono: true)
            }

            Row("Extensions") {
                ShipTextField("optional, comma separated", text: store.binding(\.extensionBundleIDsRaw), mono: true)
            }

            // "Ships as", not "Platform": this changes what *this* profile
            // builds, while the Versions strip above adds or opens another.
            Row("Ships as") {
                Picker("", selection: platformBinding) {
                    ForEach(ShipPlatform.allCases) { platform in
                        Text(platform.displayName).tag(platform)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .disabled(runner.isBusy)
                if store.current.platformOverride == nil {
                    Pill(text: "detected", color: .secondary)
                }
                Spacer()
            }

            if !detectionNote.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: detectionWarning
                          ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(detectionWarning ? Design.warning : Design.success)
                    Text(detectionNote)
                        .font(.system(size: 11))
                        .foregroundStyle(detectionWarning ? Design.warning : .secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Offered rather than applied: a typed identifier is a
                    // deliberate choice, and overwriting one silently would be
                    // the same kind of surprise this warning exists to prevent.
                    if detectionWarning, !detected.bundleID.isEmpty,
                       detected.bundleID != store.current.bundleID {
                        Button("Use it") { adoptDetectedIdentifiers() }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                    }
                }
                .padding(.leading, Design.labelWidth + 10)
            }
        }
    }

    private var credentialsCard: some View {
        Card("App Store Connect", symbol: "key.fill") {
            Row("API key (.p8)") {
                pathField(
                    path: store.current.keyPath,
                    prompt: "Choose…",
                    types: [UTType(filenameExtension: "p8") ?? .data],
                    onPick: store.adoptKey(path:),
                )
            }

            Row("Key ID") {
                ShipTextField("ABCDE12345", text: store.binding(\.keyID), mono: true)
                if store.keyIDLooksWrong {
                    Pill(text: "expects 10 chars", color: Design.warning,
                         symbol: "exclamationmark")
                }
            }

            Row("Issuer ID") {
                ShipTextField("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", text: store.binding(\.issuerID), mono: true)

                if !store.knownKeys.isEmpty {
                    Menu {
                        ForEach(store.knownKeys) { key in
                            Button(key.label) { store.applyKnownKey(key) }
                        }
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 28)
                    .help("Reuse a key from another store")
                }

                if store.issuerLooksWrong {
                    Pill(text: "expects a UUID", color: Design.warning,
                         symbol: "exclamationmark")
                }
            }

            Row("Signing identity") {
                pathField(
                    path: store.current.identityPath,
                    prompt: "Choose .p12…",
                    types: [UTType(filenameExtension: "p12") ?? .data],
                    onPick: { store.binding(\.identityPath).wrappedValue = $0 },
                )
            }

            Note(
                text: "No Apple ID, and nothing kept in the Keychain. Both files stay where you "
                    + "put them — only paths are saved — and signing happens in a keychain "
                    + "deleted after each run. Reusing one identity across every app on the "
                    + "account is what avoids Apple's two-certificate cap.",
                symbol: "lock.shield.fill",
            )
            .padding(.top, 2)
        }
    }

    private var proxyCard: some View {
        Card("Network", symbol: "network") {
            Toggle(isOn: store.proxyBinding(\.enabled, default: false)) {
                Text("Route App Store Connect traffic through a proxy")
                    .font(.system(size: 12))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if store.current.proxy.enabled {
                Row("Host") {
                    ShipTextField("gw.example.com", text: store.proxyBinding(\.host, default: ""), mono: true)

                    if !store.knownProxies.isEmpty {
                        Menu {
                            ForEach(store.knownProxies) { known in
                                Button(known.label) { store.applyKnownProxy(known) }
                            }
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 28)
                        .help("Reuse a proxy from another store (new port assigned)")
                    }
                }
                Row("Sticky port") {
                    // Bound through a formatter rather than a string, so this
                    // one keeps `TextField` and wears the shared well directly.
                    TextField("10000", value: store.proxyBinding(\.port, default: 0),
                              formatter: NumberFormatter())
                        .textFieldStyle(.plain)
                        .font(Design.Face.body)
                        .padding(.horizontal, Design.Gap.small)
                        .padding(.vertical, 5)
                        .fieldSurface()
                        .frame(width: 90)
                    Button("Assign free port") { store.assignStickyPort() }
                        .controlSize(.small)
                    Text("\(ProxyConfig.stickyPortRange.lowerBound)–"
                         + "\(ProxyConfig.stickyPortRange.upperBound)")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                }
                Row("Username") {
                    ShipTextField("optional", text: store.proxyBinding(\.username, default: ""), mono: true)
                }
                Row("Password") {
                    ShipSecureField("optional", text: store.proxyPasswordBinding())
                }
                Row("Session token") {
                    ShipTextField("only if your provider keys sessions on the username", text: store.proxyBinding(\.sessionSuffix, default: ""), mono: true)
                }

                HStack(spacing: 6) {
                    Image(systemName: "key.horizontal.fill")
                        .font(.system(size: 11)).foregroundStyle(Design.success)
                    Text("The password is saved in your data file alongside everything else, "
                         + "and is redacted from the build log.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Text("Sticky, never rotating: one port per store means one stable exit IP. "
                         + "A new store inherits the host and credentials but is assigned the "
                         + "next free port, so two stores never share an address. Note a proxy "
                         + "does not stop Apple associating accounts — that is decided by Apple "
                         + "ID sign-ins and device identifiers, which using an API key already "
                         + "avoids.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var testFlightCard: some View {
        Card("TestFlight", symbol: "airplane.departure", accessory: AnyView(
            Button {
                Task { await loadTestFlight() }
            } label: {
                HStack(spacing: 4) {
                    if loadingTestFlight { InlineSpinner(size: 11) }
                    else { Image(systemName: "arrow.clockwise").font(.system(size: 10)) }
                    Text("Refresh").font(.system(size: 11))
                }
            }
            .buttonStyle(.borderless)
            .disabled(loadingTestFlight || store.current.bundleID.isEmpty
                      || store.current.keyPath.isEmpty),
        )) {
            if builds.isEmpty && groups.isEmpty {
                Text(testFlightNote.isEmpty
                     ? "Refresh to see uploaded builds, review status and your share link."
                     : testFlightNote)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                ForEach(builds.prefix(4)) { build in
                    HStack(spacing: 8) {
                        Text("Build \(build.version)")
                            .font(.system(size: 12, weight: .medium)).frame(width: 78, alignment: .leading)

                        Pill(text: build.processingState.capitalized,
                             color: build.processingState == "VALID" ? Design.success : Design.warning)

                        if build.readyInternally {
                            Pill(text: "Internal ready", color: Design.success,
                                 symbol: "checkmark")
                        }
                        if build.approvedExternally {
                            Pill(text: "Link live", color: Design.success, symbol: "link")
                        } else if build.inReview {
                            Pill(text: "In review", color: Design.warning, symbol: "clock")
                        } else if build.needsReviewSubmission {
                            Pill(text: "Needs review", color: Design.warning,
                                 symbol: "exclamationmark")
                        }

                        Spacer()
                        Text(build.uploaded).font(.system(size: 10)).foregroundStyle(.secondary)

                        if build.needsReviewSubmission && build.processingState == "VALID" {
                            Button("Submit for review") {
                                Task { await submitForReview(build) }
                            }
                            .controlSize(.small)
                            .disabled(loadingTestFlight)
                        }
                    }
                }

                if !groups.isEmpty { Divider().padding(.vertical, 2) }

                ForEach(groups) { group in
                    HStack(spacing: 8) {
                        Image(systemName: group.isInternal ? "lock.fill" : "globe")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        Text(group.name).font(.system(size: 12, weight: .medium))
                        Pill(text: group.isInternal ? "Internal" : "External",
                             color: group.isInternal ? .secondary : Color.accentColor)
                        Text("\(group.testerCount) tester\(group.testerCount == 1 ? "" : "s")")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        Spacer()
                        if !group.publicLink.isEmpty {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(group.publicLink, forType: .string)
                                copiedLink = true
                                Task {
                                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                                    copiedLink = false
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: copiedLink ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 9))
                                    Text(copiedLink ? "Copied" : "Copy link")
                                        .font(.system(size: 11))
                                }
                            }
                            .controlSize(.small)
                        }
                    }
                    if !group.publicLink.isEmpty {
                        Text(group.publicLink)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(.leading, 18)
                    }
                }

                if !testFlightNote.isEmpty {
                    Text(testFlightNote).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }

            if let detail = review {
                Divider().padding(.vertical, 2)

                HStack(spacing: 6) {
                    Image(systemName: "person.text.rectangle")
                        .font(.system(size: 11)).foregroundStyle(Design.accent)
                    Text("Review contact & demo account")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button(savingReview ? "Saving…" : "Save to Apple") {
                        Task { await saveReview() }
                    }
                    .controlSize(.small)
                    .disabled(savingReview)
                }

                Row("Contact") {
                    ShipTextField("First", text: store.binding(\.reviewFirstName))
                    ShipTextField("Last", text: store.binding(\.reviewLastName))
                }
                Row("Email") {
                    ShipTextField("you@example.com", text: store.binding(\.reviewEmail))
                }
                Row("Phone") {
                    ShipTextField("+44 7700 900000", text: store.binding(\.reviewPhone))
                }

                Toggle(isOn: store.boolBinding(\.demoAccountRequired)) {
                    Text("App requires sign-in (provide a demo account)")
                        .font(.system(size: 12))
                }
                .toggleStyle(.switch).controlSize(.small)

                if store.current.demoAccountRequired {
                    Row("Demo username") {
                        ShipTextField("qa@example.com", text: store.binding(\.demoAccountName), mono: true)
                    }
                    Row("Demo password") {
                        ShipSecureField("", text: store.demoPasswordBinding())
                    }
                }

                Row("Notes") {
                    ShipTextField("anything the reviewer needs to know", text: store.binding(\.reviewNotes))
                }

                Text("Saved with this store, so each client keeps its own contact and demo "
                     + "login. Detail id \(detail.id.prefix(8))…")
                    .font(.system(size: 10)).foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 11)).foregroundStyle(Design.success)
                    Text("A reviewer cannot get past a sign-in screen without working "
                         + "credentials, and the submission is rejected for it. The demo "
                         + "password is kept in the Keychain, never in profiles.json.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text("Testers install from the link with their own Apple ID — no device UDIDs are "
                 + "collected or registered. Internal testers work as soon as a build finishes "
                 + "processing; a public link additionally needs Beta App Review, once per "
                 + "version.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var releaseCard: some View {
        Card("Release", symbol: "number") {
            HStack(spacing: 10) {
                Text("Version").font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(width: Design.labelWidth, alignment: .leading)
                ShipTextField(detected.marketingVersion.isEmpty ? "1.0" : detected.marketingVersion, text: store.binding(\.marketingVersion)).frame(width: 90)
                Text("Build").font(.system(size: 12)).foregroundStyle(.secondary)
                ShipTextField(detected.buildNumber.isEmpty ? "1" : detected.buildNumber, text: store.binding(\.buildNumber)).frame(width: 90)
                Spacer()
            }

            Text("Blank keeps whatever the project sets. Each upload needs a build number "
                 + "higher than the last.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.leading, Design.labelWidth + 10)

            Divider().padding(.vertical, 2)

            Text("Certificates")
                .font(.system(size: 12, weight: .medium))

            Text("Apple caps certificates per account and refuses the next one. This tool "
                 + "cannot reuse existing certificates — their private keys live on the "
                 + "machines that made them — so at the limit it revokes the oldest "
                 + "automatically and retries, naming each one it removes in the log. That "
                 + "breaks signing for anyone still using the revoked certificate.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Run bar

    private var runBar: some View {
        VStack(spacing: 0) {
            if runner.isBusy || runner.finished {
                stageStrip
                Divider()
            }

            HStack(spacing: 12) {
                Picker("", selection: $configuration) {
                    ForEach(Pipeline.Configuration.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 160)
                .disabled(runner.isBusy)

                if !runner.log.isEmpty {
                    QuietButton(title: "Log", symbol: "text.alignleft") { showingLog = true }
                }

                Spacer(minLength: Design.Gap.medium)

                if runner.isQueued {
                    HStack(spacing: 5) {
                        Image(systemName: "clock").font(.system(size: 10))
                        Text(runner.status).font(Design.Face.label).lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                    Button("Cancel") { runs.cancelQueued(store.current.id) }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }

                if runner.failed {
                    // The failure text and the buttons were competing for the
                    // same strip of bar. An icon and a tint make it read as a
                    // status rather than as another label.
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                        Text(runner.status)
                            .font(Design.Face.label)
                            .lineLimit(2)
                    }
                    .foregroundStyle(Design.failure)
                    .frame(maxWidth: 320, alignment: .trailing)
                }

                // Detection has to land first: it is what says which platform
                // the scheme builds, and a run started before it reports is
                // built from whatever was left in state.
                ActionButton(
                    title: "Build IPA", symbol: "hammer.fill",
                    enabled: !runner.isBusy && !detecting,
                ) { start(upload: false) }

                PrimaryButton(
                    title: runner.isQueued ? "Queued…" : runner.isRunning ? "Working…" : "Build & Upload",
                    symbol: runner.isBusy ? "hourglass" : "arrow.up.circle.fill",
                    enabled: !runner.isBusy && !detecting && configuration == .release,
                ) { start(upload: true) }
                .frame(width: 170)
                .help(detecting ? "Reading the project…"
                      : configuration == .release
                      ? "Archive, sign, validate and upload"
                      : "Only a Release build can be uploaded")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(.regularMaterial)
    }

    /// Live pipeline progress — what is happening now, and what is left.
    private var stageStrip: some View {
        HStack(spacing: 0) {
            ForEach(Array(runner.steps.enumerated()), id: \.element.id) { index, stage in
                let state = runner.state(of: stage)

                HStack(spacing: 7) {
                    ZStack {
                        Circle()
                            .fill(state.tint.opacity(state == .pending ? 0.12 : 0.18))
                            .frame(width: 22, height: 22)
                        if state == .active {
                            InlineSpinner(size: 9)
                        } else {
                            Image(systemName: state == .done ? "checkmark"
                                  : state == .failed ? "xmark" : stage.symbol)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(state.tint)
                        }
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        Text(stage.title)
                            .font(.system(size: 10, weight: state == .active ? .semibold : .regular))
                            .foregroundStyle(state == .pending ? .secondary : .primary)
                        if state == .active {
                            Text(stage.hint)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                if index < runner.steps.count - 1 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(height: 1)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 6)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .animation(.easeInOut(duration: 0.2), value: runner.currentStage)
    }

    private var logSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Build log").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(runner.fullLog, forType: .string)
                }
                Button("Done") { showingLog = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    Text(runner.log.isEmpty ? "Nothing yet." : runner.log)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .id("bottom")
                }
                .onChange(of: runner.log) { _ in
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
        .frame(width: 760, height: 520)
    }

    // MARK: - Actions

    /// Read the project and reconcile the profile with what it builds.
    ///
    /// `adopting` marks the cases where the thing being built actually changed
    /// — a different project chosen, or a different scheme picked. Every
    /// identifier the profile holds then describes what came before, and
    /// keeping it is never right: that is precisely what produced an .ipa built
    /// from one app's source and signed for another's bundle id.
    private func detect(adopting: Bool = false) async {
        var path = store.current.projectPath
        guard !path.isEmpty, !detecting else { return }

        detecting = true
        detectionNote = "Reading project…"
        defer { detecting = false }

        // Self-heal a stored path that points at a broken or renamed project,
        // so detection and the build read what actually opens.
        if let resolved = ProjectInspector.resolveProject(at: path), resolved != path {
            store.binding(\.projectPath).wrappedValue = resolved
            path = resolved
        }

        let (schemes, _) = await ProjectInspector.list(projectPath: path)
        guard !schemes.isEmpty else {
            detected = ProjectInspector.Info()
            detectionWarning = true
            detectionNote = "No schemes found. Is that a valid project with a shared scheme?"
            return
        }

        // Keep the chosen scheme if it is still valid, so re-detecting is not
        // a reset of the user's decision.
        var scheme = schemes.contains(store.current.scheme) ? store.current.scheme : schemes[0]
        if store.current.scheme != scheme { store.binding(\.scheme).wrappedValue = scheme }

        var info = await ProjectInspector.inspect(
            projectPath: path, scheme: scheme, shipping: store.current.platformOverride)
        info.schemes = schemes
        detected = info

        // The Watch app's scheme builds only the half that ships inside the
        // iPhone app, and cannot be archived for iOS. Move to the scheme that
        // embeds it; a watch-only app has none, and is said so plainly.
        var watchNote = ""
        if info.isWatchApp {
            if let companion = await ProjectInspector.companionScheme(
                of: info, among: schemes, excluding: scheme, projectPath: path) {
                watchNote = "Scheme \(scheme) builds the Apple Watch app, which ships inside "
                    + "\(companion.info.bundleID) — switched to \(companion.scheme). "
                scheme = companion.scheme
                store.binding(\.scheme).wrappedValue = scheme
                info = companion.info
                info.schemes = schemes
                detected = info
            } else {
                watchNote = "Scheme \(scheme) builds an Apple Watch app, and no iPhone scheme here embeds it. "
            }
        }

        // Remember the platform, so the next launch knows this is a Mac app
        // before it has had time to read the project again.
        if let platform = info.platform {
            store.binding(\.detectedPlatformRaw).wrappedValue = platform.rawValue
        }

        // A platform chosen earlier that this scheme cannot build. Picking the
        // scheme by hand is the newer decision, so the platform follows it;
        // otherwise the scheme follows the platform once detection settles.
        if let chosen = store.current.platformOverride, !schemeBuilds(chosen) {
            if adopting {
                store.binding(\.platformRaw).wrappedValue = ""
            } else {
                Task { await reconcileScheme(with: chosen) }
            }
        }

        if adopting, !info.bundleID.isEmpty {
            // Replace, rather than fill. Guarded on having actually read
            // something: a project that could not be parsed is no reason to
            // throw away identifiers that may still be correct.
            adoptDetectedIdentifiers()
        } else {
            // Fill blanks only. A typed value is a deliberate choice.
            if store.current.bundleID.isEmpty, !info.bundleID.isEmpty {
                store.binding(\.bundleID).wrappedValue = info.bundleID
            }
            if store.current.extensionBundleIDsRaw.isEmpty, !shippedExtensions.isEmpty {
                store.binding(\.extensionBundleIDsRaw).wrappedValue =
                    shippedExtensions.joined(separator: ", ")
            }
        }

        // A stored identifier that contradicts the project is almost always
        // left over from another app: pointing an existing profile at a new
        // project keeps the old bundle id, and nothing later objects. Export
        // signs without a profile, and the first complaint is Apple's 90174 —
        // after a full build, and after App IDs and profiles have been
        // registered for an app that was never being built.
        detectionWarning = false
        if info.isWatchApp {
            detectionWarning = true
            detectionNote = watchNote + "Choose the iPhone app's scheme to ship it."
        } else if !info.bundleID.isEmpty, !store.current.bundleID.isEmpty,
           info.bundleID != store.current.bundleID {
            detectionWarning = true
            detectionNote = "Scheme \(scheme) builds \(info.bundleID), not \(store.current.bundleID)."
        } else if let stray = store.current.extensionBundleIDs.first(where: {
            !shippedExtensions.contains($0)
        }) {
            detectionWarning = true
            detectionNote = "\(stray) is listed under Extensions, but this scheme does not build it."
        } else {
            detectionNote = watchNote + "Detected \(info.summary)"
        }
    }

    /// Replace the stored identifiers with the ones the project actually builds.
    private func adoptDetectedIdentifiers() {
        guard !detected.bundleID.isEmpty else { return }
        store.binding(\.bundleID).wrappedValue = detected.bundleID
        store.binding(\.extensionBundleIDsRaw).wrappedValue =
            shippedExtensions.joined(separator: ", ")
        detectionWarning = false
        detectionNote = "Detected \(detected.summary)"
    }

    private func client() -> ASCClient {
        let p = store.current
        return ASCClient(keyID: p.keyID, issuerID: p.issuerID,
                         privateKeyPath: p.keyPath,
                         proxyDictionary: p.proxy.sessionProxyDictionary)
    }

    private func loadTestFlight() async {
        guard !loadingTestFlight else { return }
        loadingTestFlight = true
        testFlightNote = ""
        defer { loadingTestFlight = false }

        do {
            let api = client()
            let appID = try await api.appID(bundleID: store.current.bundleID)
            builds = try await api.builds(appID: appID)
            groups = try await api.betaGroups(appID: appID)
            if builds.isEmpty { testFlightNote = "No builds uploaded yet." }

            // Contact and demo details live on the app, not on a build, so they
            // are fetched once here and can be filled in before any submission.
            review = try? await api.reviewDetail(appID: appID)
            // Seed the store from Apple the first time only; after that the
            // local values are what the user edits and what gets pushed.
            if let detail = review, store.current.reviewEmail.isEmpty {
                store.binding(\.reviewFirstName).wrappedValue = detail.contactFirstName
                store.binding(\.reviewLastName).wrappedValue = detail.contactLastName
                store.binding(\.reviewEmail).wrappedValue = detail.contactEmail
                store.binding(\.reviewPhone).wrappedValue = detail.contactPhone
                store.binding(\.demoAccountName).wrappedValue = detail.demoAccountName
                store.boolBinding(\.demoAccountRequired).wrappedValue = detail.demoAccountRequired
                store.binding(\.reviewNotes).wrappedValue = detail.notes
            }
        } catch {
            builds = []; groups = []
            testFlightNote = error.localizedDescription
        }
    }

    private func saveReview() async {
        guard let existing = review else { return }
        savingReview = true
        defer { savingReview = false }

        // Built from the store, so what Apple receives is exactly what is on
        // screen for this client.
        let p = store.current
        var detail = existing
        detail.contactFirstName = p.reviewFirstName
        detail.contactLastName = p.reviewLastName
        detail.contactEmail = p.reviewEmail
        detail.contactPhone = p.reviewPhone
        detail.demoAccountName = p.demoAccountName
        detail.demoAccountRequired = p.demoAccountRequired
        detail.notes = p.reviewNotes

        do {
            try await client().updateReviewDetail(
                detail, demoPassword: SecretStore.shared.get(p.demoPasswordKey))
            store.save()
            testFlightNote = "Review contact and demo details saved to App Store Connect."
        } catch {
            testFlightNote = error.localizedDescription
        }
    }

    private func submitForReview(_ build: ASCClient.BuildInfo) async {
        loadingTestFlight = true
        defer { loadingTestFlight = false }
        do {
            try await client().submitForBetaReview(buildID: build.id)
            testFlightNote = "Submitted build \(build.version) for Beta App Review. "
                + "Usually under 24 hours; the link goes live once it passes."
            await loadTestFlight()
        } catch {
            // Missing review contact details are the usual cause, and Apple
            // says so in the error — so show it rather than paraphrasing.
            testFlightNote = error.localizedDescription
        }
    }

    /// The platform this run ships as: the user's explicit choice, else what the
    /// project detected. A scheme building both a Mac and an iPhone app under one
    /// bundle id detects as a single platform, so the override reaches the other.
    private var selectedPlatform: ShipPlatform {
        store.current.shipPlatform(detected: detected.platform)
    }

    /// What the scheme embeds when built for the platform this run ships as —
    /// not for the one detection resolved it for. See
    /// `ProjectInspector.Info.extensionBundleIDs(shippingAs:)`.
    private var shippedExtensions: [String] {
        detected.extensionBundleIDs(shippingAs: selectedPlatform)
    }

    /// Writes the segmented picker's choice back to the profile as an explicit
    /// override, so it persists and the other platform can be shipped next time.
    private var platformBinding: Binding<ShipPlatform> {
        Binding(
            get: { selectedPlatform },
            set: { choose($0) },
        )
    }

    /// The platform picker. The choice is kept as an override, and when the
    /// selected scheme cannot build it the scheme follows — see
    /// `reconcileScheme(with:)`.
    private func choose(_ platform: ShipPlatform) {
        store.binding(\.platformRaw).wrappedValue = platform.rawValue
        // The same scheme building the other platform embeds a different set
        // of targets — the iPhone build's Watch app is no part of a Mac one.
        if schemeBuilds(platform), !detected.bundleID.isEmpty {
            store.binding(\.extensionBundleIDsRaw).wrappedValue =
                detected.extensionBundleIDs(shippingAs: platform).joined(separator: ", ")
        }
        Task { await reconcileScheme(with: platform) }
    }

    /// Make a second profile for this app on `platform`, pointed at the scheme
    /// that builds it, and switch to it.
    ///
    /// The search runs here, against what this screen already detected, so
    /// the new profile arrives with the right scheme and identifiers instead
    /// of a copy of this one's that the next detection then has to argue with.
    /// Nothing found still makes the profile: the Mac app may live in another
    /// project entirely, and choosing that project is the next step.
    private func addPlatformVersion(_ platform: ShipPlatform) async {
        let source = store.current
        guard !source.projectPath.isEmpty, !detecting else { return }

        detecting = true
        detectionWarning = false
        detectionNote = "Looking for the scheme that builds \(platform.displayName)…"
        let found = detected.schemes.isEmpty ? nil : await ProjectInspector.scheme(
            forPlatformVersion: platform, of: detected,
            scheme: source.scheme, projectPath: source.projectPath)
        detecting = false

        store.addPlatformVersion(
            of: source.id, platform: platform,
            projectPath: found?.projectPath ?? source.projectPath,
            scheme: found?.scheme ?? source.scheme,
            bundleID: found.map { $0.info.bundleID.isEmpty ? source.bundleID : $0.info.bundleID }
                ?? source.bundleID,
            extensions: found?.info.extensionBundleIDs(shippingAs: platform) ?? [])
        // The new profile is now selected, and `.task(id:)` reads it afresh.
    }

    private func deleteSelected() {
        guard let id = store.selectedID, !runs.isBusy(id) else { return }
        store.deleteSelected()
        runs.forget(id)
    }

    /// Whether the scheme as detected can ship as `platform`: what it builds,
    /// or a multiplatform target whose supported platforms include it.
    private func schemeBuilds(_ platform: ShipPlatform) -> Bool {
        detected.platform == platform || detected.canBuild(platform) == true
    }

    /// Switches to the scheme that builds this app for `platform` when the
    /// selected one cannot.
    ///
    /// Universal purchase is normally two schemes sharing one bundle id — the
    /// iPhone app and the Mac app — and picking macOS with the iPhone scheme
    /// selected used to be left standing until the run refused it at the first
    /// step. The sibling is in the scheme list, so the choice is carried
    /// through: the scheme changes, and with it the bundle id and the
    /// extensions (an iPhone scheme's Watch app is no part of the Mac upload).
    private func reconcileScheme(with platform: ShipPlatform) async {
        guard !detecting, !detected.schemes.isEmpty, detected.platform != nil,
              !schemeBuilds(platform) else { return }
        let path = store.current.projectPath
        let current = store.current.scheme
        let builtFor = detected.platform?.displayName ?? "another platform"

        detecting = true
        detectionWarning = false
        detectionNote = "Looking for the scheme that builds \(platform.displayName)…"
        // The Mac app is often a project of its own beside this one.
        let found = await ProjectInspector.scheme(
            building: detected.bundleID, for: platform,
            among: detected.schemes, excluding: current, inOrBeside: path)
        // Nothing builds this app there, but a project beside it may build
        // another app for the platform — a Mac app under its own identifier.
        let other = found == nil
            ? await ProjectInspector.scheme(building: "", for: platform, besides: path) : nil
        detecting = false

        guard let found, store.current.projectPath == path else {
            detectionWarning = true
            detectionNote = "Scheme \(current) builds for \(builtFor), and no other scheme here builds "
                + "\(detected.bundleID.isEmpty ? "this app" : detected.bundleID) for \(platform.displayName)."
            if let other {
                detectionNote += " \((other.projectPath as NSString).lastPathComponent) builds "
                    + "\(other.info.bundleID) — choose it if that is this app."
            }
            return
        }

        if found.projectPath != path { store.binding(\.projectPath).wrappedValue = found.projectPath }
        store.binding(\.scheme).wrappedValue = found.scheme
        let info = found.info
        detected = info
        store.binding(\.detectedPlatformRaw).wrappedValue = platform.rawValue
        // The platform is now simply what the scheme builds.
        store.binding(\.platformRaw).wrappedValue = ""
        adoptDetectedIdentifiers()
        let project = found.projectPath == path ? "" : " in \((found.projectPath as NSString).lastPathComponent)"
        detectionNote = "Switched to scheme \(found.scheme)\(project) for \(platform.displayName) · \(info.summary)"
    }

    private func start(upload: Bool) {
        let problems = store.problems()
        guard problems.isEmpty else {
            runner.fail(problems.joined(separator: " · "),
                        detail: "Before starting:\n" + problems.map { "  • \($0)" }.joined(separator: "\n"))
            return
        }
        store.markUsed()
        store.save()

        let id = store.current.id
        let input = Pipeline.Input(
            profile: store.current,
            configuration: configuration,
            platform: selectedPlatform,
            entitlementsByBundleID: detected.entitlements(shippingAs: selectedPlatform),
        )
        // Remember a freshly created identity, so every later build — and
        // every other app on this account — reuses it instead of asking Apple
        // for another certificate. By id: by the time it lands, another
        // profile may well be on screen.
        runs.submit(id, upload: upload, onIdentityCreated: { [store] path in
            store.update(id) { $0.identityPath = path }
        }) { _ in input }
    }

    // MARK: - Pieces

    private func pathField(
        path: String,
        prompt: String,
        types: [UTType],
        onPick: @escaping (String) -> Void,
    ) -> some View {
        PathField(path: path, prompt: prompt, types: types, onPick: onPick)
    }
}

/// A chosen-file row: shows the current path, offers a "Choose…" panel, and
/// also accepts a file dragged onto it. Both routes call `onPick` with a plain
/// path, and the pipeline hands that exact path to the tools (`--p8-file-path`
/// for the key, the project path, the identity) — so the file can live in any
/// folder the user likes, picked or dropped, with nothing copied into a
/// privileged location.
struct PathField: View {
    let path: String
    let prompt: String
    let types: [UTType]
    let onPick: (String) -> Void

    @State private var isTargeted = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: path.isEmpty ? "questionmark.folder" : "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(path.isEmpty ? .secondary : Design.success)
                Text(path.isEmpty ? "Not chosen" : (path as NSString).lastPathComponent)
                    .font(.system(size: 12))
                    .foregroundStyle(path.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.05)),
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: isTargeted ? 1.5 : 0),
            )

            Button(prompt) {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = types
                panel.canChooseDirectories = true
                panel.canChooseFiles = true
                panel.allowsMultipleSelection = false
                panel.showsHiddenFiles = true   // .p8 keys live in dot-directories
                if panel.runModal() == .OK, let url = panel.url { onPick(url.path) }
            }
            .controlSize(.small)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: { $0.isFileURL && accepts($0) }) else { return false }
            onPick(url.path)
            return true
        } isTargeted: { isTargeted = $0 }
    }

    /// Only adopt a drop whose extension this field actually asks for, so a
    /// stray file dragged onto the key row cannot silently be taken as the key.
    /// This mirrors the panel's `allowedContentTypes`; the generic `.data` /
    /// `.directory` fallbacks the caller passes when a UTType is unavailable
    /// accept anything, exactly as the panel would.
    private func accepts(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return types.contains { type in
            if let want = type.preferredFilenameExtension?.lowercased() { return want == ext }
            return type == .data || type == .directory
        }
    }
}

// MARK: - Runner

@MainActor
final class Runner: ObservableObject {
    enum StageState {
        case pending, active, done, failed

        var tint: Color {
            switch self {
            case .pending: .secondary
            case .active: Color.accentColor
                
            case .done: Design.success
            case .failed: Design.failure
            }
        }
    }

    @Published private(set) var log = ""
    @Published private(set) var status = "Ready"
    @Published private(set) var isRunning = false
    /// Waiting in `RunCenter` for a free slot. Counts as busy everywhere a
    /// second start must be refused.
    @Published private(set) var isQueued = false
    @Published private(set) var failed = false
    @Published private(set) var finished = false
    @Published private(set) var currentStage: Pipeline.Stage?
    @Published private(set) var steps: [Pipeline.Stage] = []

    /// What the last successful run produced. Held past the end of the run so
    /// the screen can keep offering the artifact — the log line naming it is
    /// gone as soon as anything else is built, and the folder it lands in is
    /// not one anyone opens by habit.
    @Published private(set) var result: BuildResult?

    private var completed: Set<Pipeline.Stage> = []
    private var task: Task<Void, Never>?

    /// The complete log, accumulated off the render path. What Copy writes to
    /// the pasteboard, and deliberately never bound to a view: a full archive
    /// log is far larger than a single SwiftUI `Text` can lay out, and appending
    /// it to a `@Published` string per output chunk re-rendered the whole window
    /// on every line of a multi-thousand-line build and locked it up. `log`
    /// above holds only the recent tail, refreshed a few times a second.
    private let logStore = Locked("")
    var fullLog: String { logStore.value }

    /// Copies the buffered tail into `log` on a throttle while a run is active.
    private var flushTask: Task<Void, Never>?

    /// A readable tail of a log, bounded so the view stays light however long
    /// the build ran. The whole log is still available through `fullLog`.
    private static func tail(of text: String, limit: Int = 16_000) -> String {
        guard text.count > limit else { return text }
        let clipped = text.suffix(limit)
        if let newline = clipped.firstIndex(of: "\n") {
            return "… earlier output trimmed — press Copy for the full log …\n"
                + clipped[clipped.index(after: newline)...]
        }
        return "…\n" + clipped
    }

    /// Running, or queued to run. Either way a second start is refused.
    var isBusy: Bool { isRunning || isQueued }

    /// How far along the run is, 0…1, for a bar in a list of runs. A stage
    /// under way counts as half done, so the bar moves when a five-minute
    /// archive starts rather than only once it ends.
    var progress: Double {
        guard !steps.isEmpty else { return finished && !failed ? 1 : 0 }
        if finished && !failed { return 1 }
        let underway = currentStage != nil && !failed ? 0.5 : 0
        return min(1, (Double(completed.count) + underway) / Double(steps.count))
    }

    /// "3 of 7" for the stage under way, or nil before the first one.
    var stagePosition: String? {
        guard let stage = currentStage, let index = steps.firstIndex(of: stage) else { return nil }
        return "\(index + 1) of \(steps.count)"
    }

    func state(of stage: Pipeline.Stage) -> StageState {
        if completed.contains(stage) { return .done }
        if currentStage == stage { return failed ? .failed : .active }
        return .pending
    }

    func fail(_ short: String, detail: String) {
        isQueued = false
        failed = true
        finished = true
        steps = []
        result = nil
        status = short
        logStore.mutate { $0 = detail + "\n" }
        log = Self.tail(of: detail + "\n")
        onStateChange?()
    }

    /// Set when a run creates a signing identity, so the view can store its
    /// path against the profile.
    var onIdentityCreated: ((String) -> Void)?

    /// Called whenever this runner starts, queues or finishes, so the pool can
    /// start whatever is waiting and keep its counts current.
    var onStateChange: (() -> Void)?

    /// Show the run as waiting for a slot. The screen keeps the stage strip,
    /// so it is clear what will happen, and says why nothing is moving yet.
    func markQueued(upload: Bool) {
        guard !isBusy else { return }
        isQueued = true
        failed = false
        finished = false
        logStore.mutate { $0 = "" }
        log = ""
        completed = []
        currentStage = nil
        result = nil
        steps = Pipeline.Stage.steps(upload: upload)
        status = "Queued — starts when another app finishes"
        onStateChange?()
    }

    /// Take a queued run back out of the queue.
    func unqueue() {
        guard isQueued else { return }
        isQueued = false
        steps = []
        status = "Ready"
        onStateChange?()
    }

    /// Start a run whose input is only settled once it starts.
    ///
    /// A run launched from the screen already has its input: that screen read
    /// the project. One launched from Ship Many does not — reading a project is
    /// several `xcodebuild` calls, and doing that for a dozen apps before any of
    /// them starts would be a long wait for nothing — so it reads its project
    /// here, inside its own slot, and the log says so.
    func run(
        upload: Bool, revealWhenBuilt: Bool = true,
        input makeInput: @escaping @MainActor (_ log: @escaping @Sendable (String) -> Void) async throws -> Pipeline.Input,
    ) {
        guard !isRunning else { return }
        isQueued = false
        isRunning = true
        failed = false
        finished = false
        logStore.mutate { $0 = "" }
        log = ""
        completed = []
        currentStage = nil
        result = nil
        steps = Pipeline.Stage.steps(upload: upload)
        status = upload ? "Building and uploading…" : "Building…"
        onStateChange?()

        // Accumulate output off the main thread; a throttled task copies a
        // bounded tail into `log` a few times a second. Appending per chunk to a
        // @Published property instead re-rendered the window on every line of a
        // multi-thousand-line archive and froze it.
        let store = logStore
        let append: @Sendable (String) -> Void = { text in
            store.mutate { $0 += text }
        }
        flushTask?.cancel()
        flushTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let self else { return }
                let tail = Self.tail(of: store.value)
                if tail != self.log { self.log = tail }
            }
        }

        let stage: @Sendable (Pipeline.Stage) -> Void = { [weak self] next in
            Task { @MainActor in
                guard let self else { return }
                // Everything before the new stage is, by definition, finished.
                if let previous = self.currentStage { self.completed.insert(previous) }
                self.currentStage = next
            }
        }

        task = Task {
            var resolved: Pipeline.Input?
            do {
                let input = try await makeInput(append)
                resolved = input
                var pipeline = Pipeline(input: input, log: append)
                pipeline.onStage = stage
                pipeline.onIdentityCreated = { [weak self] path in
                    Task { @MainActor in self?.onIdentityCreated?(path) }
                }
                if upload {
                    let ipa = try await pipeline.shipToAppStore()
                    if let last = currentStage { completed.insert(last) }
                    currentStage = nil
                    status = "Uploaded to App Store Connect"
                    append("\n✅ Uploaded — \(ipa)\n")
                    result = BuildResult(path: ipa, uploaded: true)
                } else {
                    let ipa = try await pipeline.buildIPA()
                    if let last = currentStage { completed.insert(last) }
                    currentStage = nil
                    status = "Built"
                    append("\n✅ \(ipa)\n")
                    result = BuildResult(path: ipa, uploaded: false)
                    // Not for a batch: a Finder window per app, popping up as
                    // each one lands, is noise. The result card still offers it.
                    if revealWhenBuilt {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: ipa)])
                    }
                }
            } catch {
                failed = true
                status = error.localizedDescription
                append("\n❌ \(error.localizedDescription)\n")
                // Record the failure so it can be read back — and fixed — from
                // any machine, not just the one that produced it. A run that
                // never got as far as an input failed before touching anything.
                if let resolved {
                    ErrorLog.record(input: resolved, stage: currentStage, error: error, log: store.value)
                }
            }
            finished = true
            isRunning = false
            flushTask?.cancel()
            log = Self.tail(of: store.value)   // final flush, so the last lines land
            onStateChange?()
        }
    }
}
