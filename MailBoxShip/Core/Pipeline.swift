import Foundation

/// The whole path from source to TestFlight, driven only by an App Store
/// Connect API key.
///
/// Ordering here is not cosmetic. Push is enabled on the App ID *before* the
/// profile is issued, because a profile inherits capabilities at creation and
/// one made from an App ID without push silently drops `aps-environment`.
/// Export re-signs the archive rather than trusting it, because `archive`
/// produces a development-signed build whose entitlements are wrong for the
/// store. And validate runs before upload, because an upload permanently
/// consumes a build number.
struct Pipeline {

    enum Configuration: String, CaseIterable, Identifiable {
        case debug = "Debug"
        case release = "Release"
        var id: String { rawValue }

        /// Debug builds go to a device for testing; only Release is uploadable.
        /// The App Store profile type is platform-specific and lives on
        /// `ShipPlatform.profileType(_:)` instead.
        var certificateType: String {
            self == .release ? "DISTRIBUTION" : "DEVELOPMENT"
        }
        var exportMethod: String {
            self == .release ? "app-store-connect" : "development"
        }
        var signingCertificate: String {
            self == .release ? "Apple Distribution" : "Apple Development"
        }

        /// A development profile names the machines it is valid on; a store
        /// profile must carry no devices at all.
        var profileNeedsDevices: Bool { self == .debug }
    }

    struct Input {
        var projectPath: String
        var scheme: String
        var configuration: Configuration
        /// iOS unless the scheme builds a Mac app. Determines the archive
        /// destination, the App Store profile type, the App ID platform, and
        /// whether a `.pkg` and an installer certificate are part of the run.
        var platform: ShipPlatform = .iOS
        var bundleID: String
        /// Extra bundle ids embedded in the app (extensions), each needing its
        /// own App ID and profile.
        var extensionBundleIDs: [String]
        var keyPath: String
        var keyID: String
        var issuerID: String
        var marketingVersion: String
        var buildNumber: String

        /// Resolved entitlements file per bundle id, filled in by detection.
        ///
        /// Needed so each App ID gets exactly the capabilities its own target
        /// declares — enabling the app's push entitlement on an extension that
        /// does not have it is a provisioning error, not a harmless extra.
        var entitlementsByBundleID: [String: String] = [:]

        /// Egress proxy, resolved on the main actor before the run starts, because reading a
        /// password now touches main-actor state and the pipeline itself is not
        /// main-isolated.
        var proxyDictionary: [AnyHashable: Any]?
        var proxyEnvironment: [String: String] = [:]
        var proxyDescription = "direct"

        /// Reusable signing identity (.p12) chosen by the user. Empty means
        /// one will be created and written next to the API key.
        var identityPath: String = ""

        func entitlementsPath(for bundleID: String) -> String {
            entitlementsByBundleID[bundleID] ?? ""
        }
    }

    /// The visible steps of a run.
    ///
    /// Reported separately from the log because a wall of xcodebuild output
    /// answers "what is it printing" but not "how far along is it" — and on a
    /// five-minute archive the second question is the one being asked.
    enum Stage: Int, CaseIterable, Identifiable, Sendable {
        case account, certificate, profiles, archive, export, validate, upload

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .account: "Resolving account"
            case .certificate: "Signing certificate"
            case .profiles: "Provisioning profiles"
            case .archive: "Archiving"
            case .export: "Exporting"
            case .validate: "Validating"
            case .upload: "Uploading"
            }
        }

        var symbol: String {
            switch self {
            case .account: "person.badge.key"
            case .certificate: "checkmark.seal"
            case .profiles: "doc.badge.gearshape"
            case .archive: "shippingbox"
            case .export: "square.and.arrow.down"
            case .validate: "checklist"
            case .upload: "icloud.and.arrow.up"
            }
        }

        /// Roughly how long each step takes, so the detail line can set
        /// expectations rather than leaving a silent minute looking like a hang.
        var hint: String {
            switch self {
            case .account: "Reading the team from your API key"
            case .certificate: "Requesting a certificate for this run"
            case .profiles: "Creating App Store profiles"
            case .archive: "Compiling — this is the slow part"
            case .export: "Re-signing for distribution"
            case .validate: "Checking before anything is sent"
            case .upload: "Transferring to App Store Connect"
            }
        }

        static func steps(upload: Bool) -> [Stage] {
            upload ? allCases : [.account, .certificate, .profiles, .archive, .export]
        }
    }

    let input: Input
    let log: @Sendable (String) -> Void
    /// Called as each stage begins.
    var onStage: @Sendable (Stage) -> Void = { _ in }
    /// Called once, with the path of a newly created signing identity, so the
    /// caller can remember it. Without this the tool creates the file, prints
    /// where it went, and then still shows "Not chosen" — leaving the one
    /// step that makes certificates reusable as a manual chore.
    var onIdentityCreated: @Sendable (String) -> Void = { _ in }

    /// Passphrase on the identity file.
    ///
    /// Fixed and not a secret: macOS `security import` rejects an
    /// empty-password PKCS#12 outright — "MAC verification failed" — so one is
    /// required whether or not it protects anything. It does not: anyone
    /// holding the .p12 can sign with it regardless, exactly as with the .p8.
    /// Guard the file, not this string.
    static let identityPassphrase = "mailboxship"

    /// Names this run's own scratch folder and provisioning profiles, so
    /// several apps can be shipped side by side without touching each other's.
    private let runID = String(UUID().uuidString.prefix(8)).lowercased()

    /// This run's scratch folder: archive, export, DerivedData and the
    /// certificate request. One per run — a single shared folder meant a second
    /// app starting up deleted the first one's archive out from under it.
    private var work: URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MailBoxShip/Runs/\(runID)", isDirectory: true)
    }

    // MARK: - Shared between concurrent runs

    /// Signing is the one step two runs cannot share. It needs the run's
    /// keychain on the user's search list, and two runs on one account hold
    /// the same certificate — listed twice, `codesign` may pick either copy.
    /// It takes seconds against an archive's minutes, so queueing it costs
    /// almost nothing and everything slow still runs side by side.
    private static let signing = AsyncLock()

    /// Minting a certificate, one run per account and type at a time. Two runs
    /// that both find no identity would otherwise each ask Apple for one —
    /// and at the cap, the second revokes the certificate the first is about
    /// to sign with.
    private static let certificateLocks = KeyedLocks()

    /// Identities used by a run in this session, by team and type, so a run
    /// queued behind another reuses what that one found or made — even when
    /// its own API key sits in a different folder from the first one's.
    private static let sessionIdentities = Locked<[String: String]>([:])

    // MARK: - Entry points

    /// The reusable result of `prepare` — the account-side setup a build needs.
    private struct BuildContext {
        let client: ASCClient
        /// The run's temporary keychain, attached to the search list only for
        /// the signing step.
        let keychain: EphemeralKeychain
        let team: String
        let certificate: ASCClient.Certificate
        /// The Mac installer identity that signs the `.pkg`, present only on a
        /// macOS run.
        let installerCertificate: ASCClient.Certificate?
        let profiles: [String: String]
        /// What the project itself reports — version, build, entitlements —
        /// captured once during preflight so later decisions need not re-run
        /// xcodebuild.
        let projectInfo: ProjectInspector.Info
        /// Embedded targets shipping under a different id than the project
        /// gave them, because their original App ID belongs to another team.
        /// Applied to the archive after it is built.
        var bundleIDRenames: [String: String]
        /// SHA-1 of the distribution identity inside the ephemeral keychain,
        /// for signing bundles in the archive with the real certificate.
        let signingIdentity: String?
        /// The downloaded provisioning profile per bundle id, for embedding
        /// into iOS bundles before export.
        var profileFiles: [String: URL]
        /// Devices every development profile in this run is scoped to. Empty on
        /// a Release run, where a profile must not name any.
        let deviceIDs: [String]
    }

    /// Build a signed .ipa and return its path.
    func buildIPA() async throws -> String {
        try await inOwnWorkspace {
            let keychain = EphemeralKeychain()
            // Runs on every exit path. A failed build must not leave a keychain
            // holding someone else's certificate on this machine.
            defer { Task { await keychain.destroy(log: log) } }

            let context = try await prepare(keychain: keychain)
            return try await assemble(context, buildNumberOverride: nil)
        }
    }

    /// Run `body`, then delete this run's scratch folder whichever way it
    /// ended.
    ///
    /// Every run now has a folder of its own, and each one holds a full
    /// DerivedData — left behind, they would add gigabytes per build. The one
    /// exception is an artifact still sitting inside it, which happens only
    /// when it could not be copied to the Builds folder.
    private func inOwnWorkspace(_ body: () async throws -> String) async throws -> String {
        do {
            let artifact = try await body()
            if !artifact.hasPrefix(work.path + "/") {
                try? FileManager.default.removeItem(at: work)
            }
            return artifact
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
    }

    /// Team, signing certificate and provisioning profiles — the account work a
    /// build depends on.
    ///
    /// Split out from the archive so a rebuild (to land on a build number App
    /// Store Connect will accept, say) reuses all of it rather than asking Apple
    /// for a second certificate and tripping the per-account limit.
    private func prepare(keychain: EphemeralKeychain) async throws -> BuildContext {
        let client = ASCClient(
            keyID: input.keyID, issuerID: input.issuerID,
            privateKeyPath: input.keyPath, proxyDictionary: input.proxyDictionary,
        )
        if input.proxyDictionary != nil {
            // Redacted deliberately: this line ends up in a log the user may
            // paste somewhere.
            log("  Proxy: \(input.proxyDescription)\n")
        }

        onStage(.account)
        let projectInfo = try await preflight()

        log("→ Resolving team from the API key…\n")
        let team = try await client.teamID()
        log("  Team: \(team)\n")

        try await keychain.create(log: log)

        let certificate = try await prepareCertificate(
            client: client, keychain: keychain, team: team)

        // A Mac App Store package is signed by a second, installer identity —
        // the app inside is signed by the Apple Distribution certificate above,
        // exactly as on iOS.
        let installerCertificate = input.platform.needsInstallerCertificate(input.configuration)
            ? try await prepareInstallerCertificate(client: client, keychain: keychain, team: team)
            : nil

        var renames: [String: String] = [:]
        var profileFiles: [String: URL] = [:]
        var deviceIDs: [String] = []
        let profiles = try await prepareProfiles(
            client: client, team: team, certificate: certificate, renames: &renames,
            profileFiles: &profileFiles, devices: &deviceIDs)

        return BuildContext(
            client: client, keychain: keychain, team: team, certificate: certificate,
            installerCertificate: installerCertificate, profiles: profiles,
            projectInfo: projectInfo, bundleIDRenames: renames,
            signingIdentity: await Self.codesigningIdentityHash(inKeychainAt: keychain.path),
            profileFiles: profileFiles, deviceIDs: deviceIDs)
    }

    /// The one codesigning identity the ephemeral keychain holds, by SHA-1 —
    /// the only unambiguous way to hand codesign a specific certificate when
    /// the login keychain may hold identities from other teams.
    private static func codesigningIdentityHash(inKeychainAt path: String) async -> String? {
        let result = await Shell.run(
            "/usr/bin/security", ["find-identity", "-v", "-p", "codesigning", path])
        guard let range = result.output.range(
            of: "[0-9A-F]{40}", options: .regularExpression) else { return nil }
        return String(result.output[range])
    }

    /// Archive and export a signed .ipa. Repeatable with a different build
    /// number without redoing the account setup in `prepare`.
    private func assemble(
        _ context: BuildContext, buildNumberOverride: String?,
        marketingVersionOverride: String? = nil,
    ) async throws -> String {
        try prepareWorkspace()
        try await archive(team: context.team, buildNumberOverride: buildNumberOverride,
                          marketingVersionOverride: marketingVersionOverride)

        // Stamp first, so the repaired metadata below records what ships.
        stampVersion(inArchiveAt: archivePath,
                     buildNumber: buildNumberOverride ?? input.buildNumber,
                     marketingVersion: marketingVersionOverride ?? input.marketingVersion)
        try repairArchive(team: context.team)
        ensureAppCategory(inArchiveAt: archivePath)

        // The archive is the first place a companion watch app becomes visible,
        // so top up the profile map from what was actually built — this is also
        // where a foreign-team App ID surfaces and earns its rename.
        var renames = context.bundleIDRenames
        var profileFiles = context.profileFiles
        var extraEntitlements: [String: String] = [:]
        let complete = try await coverEmbeddedProfiles(
            prepared: context.profiles, client: context.client,
            team: context.team, certificate: context.certificate,
            devices: context.deviceIDs, renames: &renames,
            profileFiles: &profileFiles, extraEntitlements: &extraEntitlements)

        // Plist edits stay ahead of signing: the renames rewrite Info.plist,
        // which would invalidate a signature already sealed over it.
        applyBundleIDRenames(inArchiveAt: archivePath, renames: renames)

        // Signing and export, one run at a time. See `signing`.
        return try await Self.signing.run(whileWaiting: {
            log("\n  Waiting for another app to finish signing…\n")
        }) {
            await context.keychain.attach()
            do {
                let declared = try await embedEntitlements(
                    inArchiveAt: archivePath, team: context.team,
                    renames: renames,
                    signingIdentity: context.signingIdentity,
                    profileFiles: profileFiles,
                    extraEntitlements: extraEntitlements)
                let artifact = try await export(profiles: complete, team: context.team,
                                                expectedEntitlements: declared)
                await context.keychain.detach()
                return artifact
            } catch {
                await context.keychain.detach()
                throw error
            }
        }
    }

    /// Build, validate and upload — bumping the build number and rebuilding on
    /// its own if App Store Connect reports the number as already used.
    ///
    /// Returns the artifact that was uploaded, which is kept outside the build
    /// directory: an accepted upload is still the build someone will want to
    /// open, hand over or archive, and the copy is the only one that survives
    /// the next run.
    @discardableResult
    func shipToAppStore() async throws -> String {
        try await inOwnWorkspace { try await ship() }
    }

    private func ship() async throws -> String {
        guard input.configuration == .release else {
            throw ShipError("Only a Release build can be uploaded to App Store Connect.")
        }
        // altool finds the API key by name, so `validate`/`upload` hand it the
        // exact path with `--p8-file-path` — but the file has to be there.
        guard FileManager.default.fileExists(atPath: input.keyPath) else {
            throw ShipError("Couldn't find the API key file at \(input.keyPath). "
                + "Choose the .p8 again for this profile and try once more.")
        }
        // Asked here, before anything is built or registered, because the only
        // other place it gets answered is validation — after a full archive and
        // export, and in a message that names a missing .properties file rather
        // than a missing app.
        guard Transporter.isInstalled else { throw ShipError(Transporter.missingMessage) }

        let keychain = EphemeralKeychain()
        defer { Task { await keychain.destroy(log: log) } }
        let context = try await prepare(keychain: keychain)

        // Ask Apple what the app already holds *before* archiving — every build
        // number ever uploaded, and every App Store version with its state. A
        // clash found at validation has already cost a full build; both answers
        // are one API call each. Explicitly configured values are exactly the
        // ones that need checking: they stay whatever they were until someone
        // edits them, so they clash on every ship after the first.
        let appID = input.bundleID.isEmpty
            ? nil : try? await context.client.appID(bundleID: input.bundleID)
        try await requirePlatformOnRecord(appID: appID, client: context.client)

        let (buildStart, versionStart) = await resolveAgainstAppStore(
            context: context, appID: appID)
        var buildOverride = buildStart
        var versionOverride = versionStart

        // The version this run ships without an override — the explicit field,
        // else the project's own, read during preflight.
        let configuredVersion = input.marketingVersion.isEmpty
            ? context.projectInfo.marketingVersion : input.marketingVersion

        var rebuilds = 0
        let maxRebuilds = 5
        while true {
            let ipa = try await assemble(context, buildNumberOverride: buildOverride,
                                         marketingVersionOverride: versionOverride)

            onStage(.validate)
            log("\n→ Validating before upload…\n")
            switch await validate(ipa: ipa) {
            case .passed:
                break

            case .buildNumberTaken(let next) where rebuilds < maxRebuilds:
                rebuilds += 1
                buildOverride = String(next)
                log("\n↻ Build number already used on App Store Connect — "
                    + "rebuilding as build \(next) automatically…\n")
                continue

            case .buildNumberTaken(let next):
                throw ShipError("Bumped the build number up to \(next) but App Store Connect "
                    + "kept reporting it as already used. Nothing was uploaded.")

            case .versionTooLow(let approved) where rebuilds < maxRebuilds:
                // The pre-archive check can miss — lookup lag, a version
                // approved mid-run — so the refusal is handled here too rather
                // than surfaced as a dead end.
                rebuilds += 1
                let shipped = versionOverride ?? configuredVersion
                let floor = [approved, shipped.isEmpty ? nil : shipped]
                    .compactMap { $0 }
                    .max(by: Self.versionOrdered) ?? "1.0"
                let bumped = Self.bumpPatch(floor)
                versionOverride = bumped
                log("\n↻ Version \(shipped.isEmpty ? floor : shipped) is closed on the "
                    + "App Store — rebuilding as \(bumped) automatically…\n")
                continue

            case .versionTooLow:
                throw ShipError("Raised the version \(rebuilds) times but App Store Connect "
                    + "kept refusing it as not above the approved release. Nothing was uploaded.")

            case .failed(let message):
                throw ShipError(message + " Nothing was uploaded, so no build number was used.")
            }

            onStage(.upload)
            log("\n→ Uploading…\n")
            try await upload(ipa: ipa)

            // The build number this run actually stamped, in the same order
            // `assemble` resolves it — the override, else the explicit field,
            // else whatever the project carries.
            let shipped = buildOverride
                ?? (input.buildNumber.isEmpty ? context.projectInfo.buildNumber : input.buildNumber)
            await confirmArrival(appID: appID, client: context.client, buildNumber: shipped)
            return ipa
        }
    }

    /// Refuse a run whose platform the app record cannot accept.
    ///
    /// Apple's upload service takes a package addressed to a bundle id without
    /// checking that the record behind it has that platform, and App Store
    /// Connect then discards it. `altool` exits zero, this tool says uploaded,
    /// and the build never appears anywhere — no error, no entry, only an
    /// email to the account holder. Asking the record what platforms it has
    /// costs one call and turns that into a refusal before anything is built.
    ///
    /// Only a record that demonstrably holds *another* platform is rejected.
    /// An empty or unreadable answer means the question could not be settled,
    /// and a check that cannot see is not allowed to block a ship.
    private func requirePlatformOnRecord(appID: String?, client: ASCClient) async throws {
        guard let appID else { return }
        let platforms = await client.recordPlatforms(appID: appID)
        let wanted = input.platform.storePlatform
        guard !platforms.isEmpty, !platforms.contains(wanted) else { return }

        let has = platforms.map { $0 == "MAC_OS" ? "macOS" : $0 == "IOS" ? "iOS" : $0 }
            .sorted().joined(separator: " and ")
        throw ShipError(
            "The App Store Connect record for \(input.bundleID) is \(has)-only — it has no "
            + "\(input.platform.displayName) app. Apple would accept the upload and then discard "
            + "the build, so nothing was built. A \(input.platform.displayName) app needs its own "
            + "record, and Apple will not let a second record reuse this bundle id — give the "
            + "\(input.platform.displayName) target a different one. (A Mac Catalyst build is "
            + "the exception: it shares the iOS app's record, so ship it as Mac Catalyst.)"
        )
    }

    /// Wait for the uploaded build to actually show up in App Store Connect.
    ///
    /// `altool` exiting zero means the package was *accepted for delivery*, not
    /// that it became a build — the two come apart often enough, and silently
    /// enough, that reporting the first as if it were the second is how a ship
    /// gets called done with nothing on the other end. So the claim is checked
    /// before it is made.
    private func confirmArrival(appID: String?, client: ASCClient, buildNumber: String) async {
        guard let appID, !buildNumber.isEmpty else {
            log("\n✅ Uploaded. Processing in App Store Connect takes 5–15 minutes.\n")
            return
        }

        log("\n→ Waiting for App Store Connect to register the build…\n")
        // Six minutes — twelve waits of thirty seconds after the first look.
        // Apple usually lists a build within two, and past six a wait long
        // enough to be sure is longer than anyone will watch.
        for attempt in 1...13 {
            if attempt > 1 { try? await Task.sleep(for: .seconds(30)) }
            let seen = await client.buildNumberStrings(
                appID: appID, platform: input.platform.storePlatform)
            if seen.contains(buildNumber) {
                log("\n✅ Uploaded — build \(buildNumber) is in App Store Connect and processing. "
                    + "It becomes selectable in 5–15 minutes.\n")
                return
            }
        }

        log("""

            ⚠️ Apple accepted the upload but build \(buildNumber) has not appeared in App Store \
            Connect after six minutes. That usually means the build was discarded after delivery \
            rather than queued — check the email on the Apple ID for this account, which is where \
            Apple explains why. Do not assume this build shipped.

            """)
    }

    /// One past the highest build number App Store Connect already has for this
    /// app, or nil when there is nothing to go on — a brand-new app, or build
    /// numbers that are not plain integers — in which case the project's own
    /// number stands and any clash is caught and fixed after the fact.
    /// What to actually ship as, given everything Apple already holds.
    ///
    /// Returns a build-number override and a marketing-version override, either
    /// nil when the configured value is already safe. Decisions, in order:
    ///
    /// - No app record yet: a first upload, ship exactly as configured.
    /// - Version's train already closed (released, in review, or otherwise not
    ///   accepting builds): adopt the open version App Store Connect already
    ///   has if one exists — that is the version the user created to ship next
    ///   — otherwise bump the closed version's patch component.
    /// - Build number at or below any build ever uploaded: highest + 1.
    ///
    /// When App Store Connect cannot answer the versions question, Apple's free
    /// unauthenticated lookup supplies the released version as a fallback, so
    /// the check degrades rather than disappears.
    private func resolveAgainstAppStore(
        context: BuildContext, appID: String?,
    ) async -> (buildOverride: String?, versionOverride: String?) {
        guard !input.bundleID.isEmpty else { return (nil, nil) }

        // The version whose train matters: the explicit field, else the
        // project's own, read during preflight.
        let effectiveVersion = input.marketingVersion.isEmpty
            ? context.projectInfo.marketingVersion : input.marketingVersion

        var versions: [(version: String, state: String)] = []
        if let appID {
            versions = (try? await context.client.appStoreVersionStrings(
                appID: appID, platform: input.platform.storePlatform)) ?? []
        }
        // Apple's public store lookup is an independent witness that needs no
        // App Store Connect visibility at all — the app record can sit under a
        // team this key cannot see, and the API can simply fail to answer.
        // Merged rather than used as a fallback, so a live version is never
        // missed just because ASC was only partially informative.
        if let live = await liveVersionFromStoreLookup(),
           !versions.contains(where: { $0.version == live }) {
            versions.append((live, "READY_FOR_SALE"))
        }

        // States still accepting builds. Everything else — released, pending
        // release, in review, processing — is a closed train.
        let open: Set<String> = [
            "PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED",
            "METADATA_REJECTED", "INVALID_BINARY", "WAITING_FOR_REVIEW",
        ]
        let closedHighest = versions.filter { !open.contains($0.state) }.map(\.version)
            .max(by: Self.versionOrdered)
        let openHighest = versions.filter { open.contains($0.state) }.map(\.version)
            .max(by: Self.versionOrdered)

        var versionOverride: String?
        if let closedHighest, !effectiveVersion.isEmpty,
           !Self.versionOrdered(closedHighest, effectiveVersion) {
            // The configured version is at or below a closed train.
            if let openHighest, Self.versionOrdered(closedHighest, openHighest) {
                versionOverride = openHighest
            } else {
                versionOverride = Self.bumpPatch(closedHighest)
            }
        }

        var numbers: [Int] = []
        if let appID {
            numbers = await context.client.allBuildNumbers(
                appID: appID, platform: input.platform.storePlatform)
        }
        var buildOverride: String?
        if let highest = numbers.max(),
           input.buildNumber.isEmpty || (Int(input.buildNumber) ?? 0) <= highest {
            buildOverride = String(highest + 1)
        }

        var findings: [String] = []
        if let closedHighest { findings.append("latest released \(closedHighest)") }
        if let openHighest { findings.append("open \(openHighest)") }
        if let highest = numbers.max() { findings.append("highest build \(highest)") }
        let state = findings.isEmpty
            ? (appID == nil ? "no app record and nothing live — first upload" : "no versions or builds yet")
            : findings.joined(separator: ", ")
        let shipVersion = versionOverride ?? (effectiveVersion.isEmpty ? "project version" : effectiveVersion)
        let shipBuild = buildOverride ?? (input.buildNumber.isEmpty ? "project build" : input.buildNumber)
        log("→ App Store Connect: \(state) → shipping \(shipVersion) (\(shipBuild))\n")

        return (buildOverride, versionOverride)
    }

    /// The version live on the App Store, from Apple's free unauthenticated
    /// lookup — the fallback witness when the App Store Connect call fails.
    ///
    /// The result is only accepted when its `kind` matches the platform being
    /// shipped ("software" for iOS, "mac-software" for the Mac App Store).
    /// The lookup answers by bundle id alone and ignores `entity`, so on a Mac
    /// run it will happily hand back the *iOS* listing — and that version, fed
    /// into the train logic below as a closed release, bumps the Mac version
    /// past a release the Mac side never had.
    private func liveVersionFromStoreLookup() async -> String? {
        guard let url = URL(string:
            "https://itunes.apple.com/lookup?bundleId=\(input.bundleID)&country=us")
        else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = input.proxyDictionary
        guard let (data, _) = try? await URLSession(configuration: configuration).data(from: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (json["results"] as? [[String: Any]])?.first,
              first["kind"] as? String == input.platform.storeKind
        else { return nil }
        return first["version"] as? String
    }

    /// Numeric, component-wise "strictly before": 1.0.9 before 1.0.10, and
    /// 1.0 equal to 1.0.0 (so not before it).
    private static func versionOrdered(_ a: String, _ b: String) -> Bool {
        let left = a.split(separator: ".").map { Int($0) ?? 0 }
        let right = b.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l < r }
        }
        return false
    }

    /// The next patch release after a version: 1.0.0 → 1.0.1, 2.1 → 2.1.1.
    private static func bumpPatch(_ version: String) -> String {
        var parts = version.split(separator: ".").map { Int($0) ?? 0 }
        while parts.count < 3 { parts.append(0) }
        parts[parts.count - 1] += 1
        return parts.map(String.init).joined(separator: ".")
    }

    // MARK: - Preflight

    /// Check the configured identifiers against the ones the project actually
    /// builds, before anything is created on the account.
    ///
    /// Nothing downstream catches a mismatch. Export re-signs whatever the
    /// archive holds, and when the profile map has no entry for the app's real
    /// bundle id `xcodebuild` does not object — it signs with the certificate
    /// alone, omits `embedded.mobileprovision`, and exits zero. The first
    /// complaint then arrives from Apple minutes later as "Missing Provisioning
    /// Profile (90174)", by which point App IDs and profiles have been created
    /// on the account for an app that was never being built.
    ///
    /// The identifiers are stored per app profile while the project path is
    /// editable, so the two drift apart simply by pointing an existing profile
    /// at a different project.
    private func preflight() async throws -> ProjectInspector.Info {
        log("→ Checking the project against this app…\n")
        let info = await ProjectInspector.inspect(
            projectPath: input.projectPath, scheme: input.scheme, platform: input.platform)

        // An unreadable project is not evidence of a mismatch. Let the archive
        // report the real problem rather than blocking on a guess.
        //
        // A scheme the project does not contain is the exception: it is not a
        // guess, it is the reason the settings could not be read at all, and it
        // is the one unreadable case that is certainly wrong. It also cannot be
        // left to the archive. Everything between here and there — App IDs,
        // certificates, provisioning profiles, the build number claimed from
        // App Store Connect — is created for `input.bundleID`, which at this
        // point nothing has checked against this project. A profile repointed
        // at a different project arrives here naming the previous app, and the
        // archive's own error, when it finally comes, reports a missing scheme
        // and says nothing about the account work already done under the wrong
        // identifier.
        guard !info.bundleID.isEmpty else {
            let (schemes, _) = await ProjectInspector.list(projectPath: input.projectPath)
            if !schemes.isEmpty, !schemes.contains(input.scheme) {
                let names = schemes.map { "“\($0)”" }.joined(separator: ", ")
                throw ShipError(
                    "This project has no scheme named \(input.scheme) — it builds "
                    + "\(names). Choose the right scheme, or the project that builds "
                    + "\(input.bundleID). Nothing was created on your account.")
            }
            log("  Could not read the project's identifiers; continuing\n")
            return info
        }

        guard info.bundleID == input.bundleID else {
            throw ShipError(
                "Scheme \(input.scheme) builds \(info.bundleID), but Bundle ID is set to "
                + "\(input.bundleID). Nothing was created on your account. Change Bundle ID "
                + "to \(info.bundleID), or choose the project that builds \(input.bundleID).")
        }

        // The platform, checked against what the scheme can actually build.
        //
        // SUPPORTED_PLATFORMS came back with the settings already read above, so
        // this is free — and it is the last point before the run starts creating
        // App IDs, certificates and profiles on the account. Catching it here
        // costs nothing; catching it at the archive costs a signing setup for a
        // build that cannot happen. Only a scheme that demonstrably lists its
        // platforms and does not list this one objects: an unreadable setting is
        // not evidence, and a scheme supporting several leaves the choice alone.
        //
        // macOS and Mac Catalyst both answer "macosx" there, so the list alone
        // cannot separate them and would wave through the one mistake that
        // costs the most: a Catalyst app asked to ship as macOS archives
        // perfectly and then dies at export, having already spent a
        // certificate, an App ID and a profile. Whether a Mac build is Catalyst
        // is a property of the target, and the target says so.
        let targetSettings = info.buildSettings[info.bundleID] ?? [:]
        let supported = (targetSettings["SUPPORTED_PLATFORMS"] ?? "").lowercased()
        let isCatalyst = ["IS_MACCATALYST", "SUPPORTS_MACCATALYST"]
            .contains { targetSettings[$0]?.uppercased() == "YES" }
        func canBuild(_ platform: ShipPlatform) -> Bool {
            if platform == .macCatalyst, isCatalyst, supported.contains("iphoneos") || supported.contains("macosx") { return true }
            guard supported.contains(platform.supportedPlatformName) else { return false }
            switch platform {
            case .iOS: return true
            case .macOS: return !isCatalyst
            case .macCatalyst: return isCatalyst
            }
        }
        if !supported.isEmpty, !canBuild(input.platform) {
            let buildable = ShipPlatform.allCases.filter(canBuild)
            // The usual cause is the other half of a universal-purchase app: the
            // iPhone scheme selected while shipping the Mac app. Name the scheme
            // that does build it, rather than leaving that to be guessed.
            let (schemes, _) = await ProjectInspector.list(projectPath: input.projectPath)
            let sibling = await ProjectInspector.scheme(
                building: input.bundleID, for: input.platform,
                among: schemes, excluding: input.scheme, projectPath: input.projectPath)
            throw ShipError(
                "Scheme \(input.scheme) cannot build for \(input.platform.displayName)"
                + (buildable.isEmpty ? "." : " — it builds for "
                   + buildable.map(\.displayName).joined(separator: " and ") + ".")
                + (sibling.map { " Scheme \($0.scheme) builds \(input.bundleID) for "
                    + "\(input.platform.displayName): choose it as the Scheme." }
                   ?? " Set “Upload as” accordingly.")
                + " Nothing was created on your account.")
        }

        let unknown = input.extensionBundleIDs.filter { !info.extensionBundleIDs.contains($0) }
        guard unknown.isEmpty else {
            let embeds = info.extensionBundleIDs.isEmpty
                ? "this scheme embeds none"
                : "it embeds \(info.extensionBundleIDs.joined(separator: ", "))"
            throw ShipError(
                "\(unknown.joined(separator: ", ")) \(unknown.count == 1 ? "is" : "are") listed "
                + "under Extensions, but \(embeds). Correct the field or clear it.")
        }

        var confirmed = "  \(info.bundleID)"
        if !info.extensionBundleIDs.isEmpty {
            confirmed += " + " + info.extensionBundleIDs.joined(separator: ", ")
        }
        log(confirmed + " ✓\n")
        return info
    }

    // MARK: - Signing assets

    /// Obtain a signing identity, reusing the account's existing one.
    ///
    /// A certificate belongs to the *account*, not to an app: one distribution
    /// certificate signs every app on the team. Creating a fresh one per build
    /// — which this used to do, because the private key died with the
    /// temporary keychain — burns through Apple's cap of two within a couple
    /// of runs and then forces a revocation every time. For anyone shipping
    /// several apps repeatedly that is unusable.
    ///
    /// So the identity is kept: the PKCS#12 (certificate plus private key) is
    /// stored in the macOS Keychain, keyed by team and type, and imported into
    /// the run's temporary keychain each time. The login keychain still never
    /// gains a signing identity, and the secret is protected by the Keychain
    /// rather than left on disk — but the certificate itself is created once
    /// and then reused indefinitely.
    private func prepareCertificate(
        client: ASCClient, keychain: EphemeralKeychain, team: String,
    ) async throws -> ASCClient.Certificate {
        let type = input.configuration.certificateType
        onStage(.certificate)
        log("→ Preparing \(type.lowercased()) certificate…\n")

        // One run per account and type at a time — see `certificateLocks`.
        let lock = await Self.certificateLocks.lock(for: "\(team)|\(type)")
        return try await lock.run(whileWaiting: {
            log("  Waiting for another app on this account to finish with its certificate…\n")
        }) {
            try await obtainCertificate(client: client, keychain: keychain, team: team, type: type)
        }
    }

    private func obtainCertificate(
        client: ASCClient, keychain: EphemeralKeychain, team: String, type: String,
    ) async throws -> ASCClient.Certificate {
        let sessionKey = "\(team)|\(type)"
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let scratchP12 = work.appendingPathComponent("identity.p12").path

        // Reuse the identity file if it still matches a live certificate.
        //
        // A certificate belongs to the account, not to an app — one signs every
        // app on the team. Creating a fresh one per build burns Apple's cap of
        // two within a couple of runs and then forces a revocation every time,
        // which is unusable for several apps built repeatedly. The identity is
        // checked against the account rather than trusted, because one revoked
        // elsewhere would import fine and then fail at signing.
        // Two candidates, because the profile stores one identity path and a
        // run needs the one matching its own certificate type: a Debug run
        // signs with a development certificate and a Release run with a
        // distribution one. Looking only at the stored path makes the other
        // type invisible, so it is minted again on every run of the other
        // configuration — straight into Apple's cap of two, and a revocation
        // of somebody else's certificate to get under it.
        var attempted: Set<String> = []
        var found: [ASCClient.Certificate]?
        for candidate in [
            input.identityPath,
            Self.identityDestination(near: input.keyPath, team: team, type: type),
            Self.sessionIdentities.value[sessionKey] ?? "",
        ] {
            guard !candidate.isEmpty, attempted.insert(candidate).inserted,
                  FileManager.default.fileExists(atPath: candidate) else { continue }

            let live: [ASCClient.Certificate]
            if let cached = found {
                live = cached
            } else {
                live = try await client.certificates(type: type)
                found = live
            }
            let serial = await Self.serial(ofP12: candidate)

            // Compared with leading zeros stripped. OpenSSL prints a serial
            // with them, Apple's API returns it without — so an exact string
            // match always fails, the identity looks stale, and a fresh
            // certificate is minted on every single run. That silently undoes
            // the reuse this whole path exists for.
            if !serial.isEmpty,
               let match = live.first(where: {
                   Self.normalisedSerial($0.serialNumber) == Self.normalisedSerial(serial)
               }) {
                try await keychain.importIdentity(
                    p12Path: candidate, p12Password: Self.identityPassphrase)
                log("  Reusing identity from \((candidate as NSString).lastPathComponent)\n")
                Self.sessionIdentities.mutate { $0[sessionKey] = candidate }
                return match
            }
        }
        if !attempted.isEmpty {
            log("  No \(type.lowercased()) identity on this machine is still valid on the "
                + "account; requesting a new one\n")
        }

        let keyPath = work.appendingPathComponent("signing.key").path
        let csrPath = work.appendingPathComponent("signing.csr").path

        // The private half never leaves this machine — Apple only sees the
        // CSR's public half.
        _ = await Shell.run("/usr/bin/openssl", ["genrsa", "-out", keyPath, "2048"])
        _ = await Shell.run("/usr/bin/openssl", [
            "req", "-new", "-key", keyPath, "-out", csrPath,
            "-subj", "/CN=MailBoxShip/O=\(team)/C=US",
        ])

        guard let csr = try? String(contentsOfFile: csrPath, encoding: .utf8) else {
            throw ShipError("Could not generate a certificate signing request")
        }
        let stripped = csr
            .replacingOccurrences(of: "-----BEGIN CERTIFICATE REQUEST-----", with: "")
            .replacingOccurrences(of: "-----END CERTIFICATE REQUEST-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines).joined()

        let certificate = try await issueCertificate(client: client, type: type, csr: stripped)
        log("  Issued: \(certificate.displayName)\n")

        try await installIdentity(certificate: certificate, privateKeyPath: keyPath)
        try await keychain.importIdentity(
            p12Path: scratchP12, p12Password: Self.identityPassphrase)

        // Keep it beside the API key, so the next build — and every other app
        // on this account — reuses it instead of asking Apple for another.
        let destination = Self.identityDestination(
            near: input.keyPath, team: team, type: type)
        try? FileManager.default.removeItem(atPath: destination)
        try? FileManager.default.copyItem(atPath: scratchP12, toPath: destination)
        log("  Saved identity → \(destination)\n")
        Self.sessionIdentities.mutate { $0[sessionKey] = destination }
        // Only the distribution identity is reported back: that is the one the
        // profile stores and shows. A development identity from a Debug run
        // would replace it there and leave the next Release run naming a
        // certificate of the wrong type. It is still saved beside the key,
        // which is where the reuse above looks for it.
        if type == "DISTRIBUTION" { onIdentityCreated(destination) }

        return certificate
    }

    /// Serials differ in presentation between OpenSSL and Apple; compare on a
    /// canonical form rather than the printed one.
    private static func normalisedSerial(_ raw: String) -> String {
        let trimmed = raw.uppercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "0" })
        return String(trimmed)
    }

    /// Serial of the certificate inside a .p12, used to check it is still live.
    private static func serial(ofP12 path: String) async -> String {
        let pem = await Shell.run("/usr/bin/openssl", [
            "pkcs12", "-in", path, "-clcerts", "-nokeys",
            "-passin", "pass:\(identityPassphrase)", "-legacy",
        ])
        // -legacy is unavailable on LibreSSL; fall back to a plain read.
        let source = pem.succeeded ? pem.output : (await Shell.run("/usr/bin/openssl", [
            "pkcs12", "-in", path, "-clcerts", "-nokeys",
            "-passin", "pass:\(identityPassphrase)",
        ])).output

        guard let begin = source.range(of: "-----BEGIN CERTIFICATE-----") else { return "" }
        let certPEM = String(source[begin.lowerBound...])

        // Named per call: runs read serials concurrently.
        let tmp = NSTemporaryDirectory() + "/mbs-serial-\(UUID().uuidString).pem"
        try? certPEM.write(toFile: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tmp) }

        let out = await Shell.run("/usr/bin/openssl", [
            "x509", "-in", tmp, "-noout", "-serial",
        ])
        return out.output
            .replacingOccurrences(of: "serial=", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
    }

    private static func identityDestination(
        near keyPath: String, team: String, type: String,
    ) -> String {
        let directory = keyPath.isEmpty
            ? NSHomeDirectory()
            : (keyPath as NSString).deletingLastPathComponent
        return (directory as NSString)
            .appendingPathComponent("Identity_\(team)_\(type).p12")
    }

    private func issueCertificate(
        client: ASCClient, type: String, csr: String,
    ) async throws -> ASCClient.Certificate {
        // Revoke-and-retry in a loop, not once.
        //
        // Apple refuses at the cap and says only "you already have a current
        // certificate" — it does not say how many over you are. An account
        // sitting two or three above the limit therefore needs several
        // revocations, and a single retry just fails again with the identical
        // message, which reads like nothing was done.
        //
        // Automatic, not opt-in. Reusing the existing certificates is
        // impossible here — their private keys live on the machines that made
        // them — so at the cap the only route to a build is to revoke one, and
        // a run that stops to ask has nothing else to offer. Revoking is still
        // destructive to whoever else signs with that certificate, so it
        // happens only after Apple actually refuses, takes the oldest first,
        // and names every certificate it removes in the log.
        let maxRevocations = 5
        var revoked = 0

        while true {
            do {
                return try await client.createCertificate(type: type, csr: csr)
            } catch let error as ShipError where error.message.contains("409") {
                let existing = (try? await client.certificates(type: type)) ?? []

                guard revoked < maxRevocations else {
                    throw ShipError(
                        "Revoked \(revoked) \(type.lowercased()) certificate(s) and Apple still "
                        + "refuses a new one. Check developer.apple.com → Certificates — something "
                        + "else is holding the slot."
                    )
                }
                guard let oldest = existing.min(by: { $0.expirationDate < $1.expirationDate }) else {
                    throw ShipError(
                        "Apple reported the certificate limit but lists none that can be replaced."
                    )
                }

                if revoked == 0 {
                    log("  ⚠︎ At the limit — \(existing.count) \(type.lowercased()) "
                        + "certificate(s) exist; revoking oldest first\n")
                }
                log("    revoking \(oldest.displayName) (expires \(oldest.expirationDate.prefix(10)))\n")
                try await client.revokeCertificate(id: oldest.id)
                revoked += 1
            }
        }
    }

    /// Obtain and install the Mac Installer Distribution identity that signs a
    /// Mac App Store `.pkg`, reusing the saved one while it still matches a live
    /// certificate.
    ///
    /// A second identity, of a different type, needed only on macOS: the app is
    /// signed by the Apple Distribution certificate exactly as on iOS, but the
    /// installer package Apple requires for the Mac App Store is signed by this
    /// one. Kept beside the API key like the app identity, so Apple's
    /// two-per-type cap is not burned on every run.
    private func prepareInstallerCertificate(
        client: ASCClient, keychain: EphemeralKeychain, team: String,
    ) async throws -> ASCClient.Certificate {
        let type = "MAC_INSTALLER_DISTRIBUTION"
        log("→ Preparing Mac installer certificate…\n")

        let lock = await Self.certificateLocks.lock(for: "\(team)|\(type)")
        return try await lock.run(whileWaiting: {
            log("  Waiting for another app on this account to finish with its installer certificate…\n")
        }) {
            try await obtainInstallerCertificate(
                client: client, keychain: keychain, team: team, type: type)
        }
    }

    private func obtainInstallerCertificate(
        client: ASCClient, keychain: EphemeralKeychain, team: String, type: String,
    ) async throws -> ASCClient.Certificate {
        let sessionKey = "\(team)|\(type)"
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        // Reuse the saved installer identity if it still matches a live cert,
        // checked against the account rather than trusted — one revoked
        // elsewhere would import fine and then fail at signing. The copy beside
        // this run's key first, then whichever one another run this session
        // found or made.
        let destination = Self.identityDestination(near: input.keyPath, team: team, type: type)
        var attempted: Set<String> = []
        for candidate in [destination, Self.sessionIdentities.value[sessionKey] ?? ""] {
            guard !candidate.isEmpty, attempted.insert(candidate).inserted,
                  FileManager.default.fileExists(atPath: candidate) else { continue }
            let live = (try? await client.certificates(type: type)) ?? []
            let serial = await Self.serial(ofP12: candidate)
            if !serial.isEmpty,
               let match = live.first(where: {
                   Self.normalisedSerial($0.serialNumber) == Self.normalisedSerial(serial)
               }) {
                try await keychain.importIdentity(
                    p12Path: candidate, p12Password: Self.identityPassphrase)
                log("  Reusing installer identity from \((candidate as NSString).lastPathComponent)\n")
                Self.sessionIdentities.mutate { $0[sessionKey] = candidate }
                return match
            }
        }
        if !attempted.isEmpty {
            log("  Saved installer identity is no longer valid on the account; requesting a new one\n")
        }

        let keyPath = work.appendingPathComponent("installer.key").path
        let csrPath = work.appendingPathComponent("installer.csr").path
        _ = await Shell.run("/usr/bin/openssl", ["genrsa", "-out", keyPath, "2048"])
        _ = await Shell.run("/usr/bin/openssl", [
            "req", "-new", "-key", keyPath, "-out", csrPath,
            "-subj", "/CN=MailBoxShip Installer/O=\(team)/C=US",
        ])
        guard let csr = try? String(contentsOfFile: csrPath, encoding: .utf8) else {
            throw ShipError("Could not generate an installer certificate request")
        }
        let stripped = csr
            .replacingOccurrences(of: "-----BEGIN CERTIFICATE REQUEST-----", with: "")
            .replacingOccurrences(of: "-----END CERTIFICATE REQUEST-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines).joined()

        let certificate = try await issueCertificate(client: client, type: type, csr: stripped)
        log("  Issued: \(certificate.displayName)\n")

        // installIdentity writes the identity to work/identity.p12; import that,
        // then keep a copy for reuse.
        try await installIdentity(certificate: certificate, privateKeyPath: keyPath)
        let scratchP12 = work.appendingPathComponent("identity.p12").path
        try await keychain.importIdentity(p12Path: scratchP12, p12Password: Self.identityPassphrase)

        try? FileManager.default.removeItem(atPath: destination)
        try? FileManager.default.copyItem(atPath: scratchP12, toPath: destination)
        log("  Saved installer identity → \(destination)\n")
        Self.sessionIdentities.mutate { $0[sessionKey] = destination }
        return certificate
    }

    private func installIdentity(
        certificate: ASCClient.Certificate, privateKeyPath: String,
    ) async throws {
        guard let der = Data(base64Encoded: certificate.content) else {
            throw ShipError("Apple returned a certificate that could not be decoded")
        }
        let cerPath = work.appendingPathComponent("signing.cer")
        try der.write(to: cerPath)

        let pemPath = work.appendingPathComponent("signing.pem").path
        let p12Path = work.appendingPathComponent("identity.p12").path

        // /usr/bin/openssl explicitly, not whatever is first on PATH.
        // That one is LibreSSL, which writes a PKCS#12 the macOS keychain
        // accepts; Homebrew's OpenSSL 3 defaults to AES-256/SHA-256 and
        // `security import` rejects the result as "MAC verification failed".
        let toPem = await Shell.run("/usr/bin/openssl", [
            "x509", "-inform", "DER", "-in", cerPath.path, "-out", pemPath,
        ])
        guard toPem.succeeded else {
            throw ShipError("Could not convert the certificate: \(toPem.output)")
        }

        let toP12 = await Shell.run("/usr/bin/openssl", [
            "pkcs12", "-export", "-inkey", privateKeyPath, "-in", pemPath,
            "-out", p12Path, "-passout", "pass:\(Self.identityPassphrase)",
        ])
        guard toP12.succeeded else {
            throw ShipError("Could not package the signing identity: \(toP12.output)")
        }
    }

    private var profileDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/MobileDevice/Provisioning Profiles", isDirectory: true)
    }

    /// Apple caps a profile's device list; past it the create is rejected
    /// outright rather than truncated.
    private static let profileDeviceLimit = 100

    /// The devices a development profile in this run has to name.
    ///
    /// Development signing is per-machine, so Apple requires the relationship
    /// and answers its absence with 409 "The relationship 'devices' is required
    /// but was not provided" — a message about the request, for what is really
    /// an empty Devices list on the account. Empty for Release, where naming a
    /// device is itself an error.
    ///
    /// A Mac run can fix the empty case by itself: the machine that needs to be
    /// in the profile is the one running the build, and its UDID is readable
    /// here. An iPhone is not attached to this process in any reliable way, so
    /// that case says which list to add it to instead.
    private func developmentDevices(client: ASCClient) async throws -> [String] {
        guard input.configuration.profileNeedsDevices else { return [] }

        // The portal's device platform is spelled the same as an App ID's.
        let platform = input.platform.bundleIDPlatform
        let registered = try await client.devices()
        var usable = registered.filter { $0.platform == platform && $0.isEnabled }

        if input.platform.isMacBundle, let udid = await Self.provisioningUDID() {
            if let mine = usable.first(where: { $0.udid == udid }) {
                // First in the list: it is trimmed to Apple's cap below, and
                // the machine doing the building is the one entry that must
                // survive the trim.
                usable.removeAll { $0.id == mine.id }
                usable.insert(mine, at: 0)
            } else if let disabled = registered.first(where: { $0.udid == udid }) {
                throw ShipError(
                    "This Mac is registered on the account as \u{201C}\(disabled.name)\u{201D} "
                    + "but is disabled, so no development profile can include it. Re-enable "
                    + "it at developer.apple.com → Devices, or build Release instead.")
            } else {
                let added = try await client.registerDevice(
                    name: Host.current().localizedName ?? "Mac",
                    udid: udid, platform: platform)
                log("  Registered this Mac for development: \(added.name) — \(added.udid)\n")
                usable.removeAll { $0.id == added.id }
                usable.insert(added, at: 0)
            }
        }

        let kind = platform == "IOS" ? "iOS device" : "Mac"
        guard !usable.isEmpty else {
            throw ShipError(
                "A development profile has to name at least one device, and this account "
                + "has no enabled \(kind) registered. Add one at developer.apple.com → "
                + "Devices — a device's identifier is in Xcode → Window → Devices and "
                + "Simulators — or build Release, which needs no devices at all.")
        }

        let scoped = Array(usable.prefix(Self.profileDeviceLimit))
        log("  Devices: \(scoped.count) \(kind)\(scoped.count == 1 ? "" : "s")\n")
        return scoped.map(\.id)
    }

    /// This Mac's Provisioning UDID — how the Developer portal identifies a Mac.
    ///
    /// Not the Hardware UUID. On Apple silicon the two differ, and a device
    /// registered under the hardware UUID yields a profile Apple issues happily
    /// and the machine then fails to match, which surfaces much later as an
    /// unsigned-launch failure rather than as a bad registration. On Intel there
    /// is no separate line and the hardware UUID *is* the provisioning one.
    private static func provisioningUDID() async -> String? {
        let result = await Shell.run("/usr/sbin/system_profiler", ["SPHardwareDataType"])
        for key in ["Provisioning UDID", "Hardware UUID"] {
            guard let line = result.output
                .split(separator: "\n")
                .first(where: { $0.contains("\(key):") })
            else { continue }
            let value = line.split(separator: ":", maxSplits: 1)
                .last?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if !value.isEmpty { return value.uppercased() }
        }
        return nil
    }

    private func prepareProfiles(
        client: ASCClient, team: String, certificate: ASCClient.Certificate,
        renames: inout [String: String], profileFiles: inout [String: URL],
        devices: inout [String],
    ) async throws -> [String: String] {
        onStage(.profiles)
        log("→ Preparing provisioning profiles…\n")

        // Resolved once for the whole run: every profile it issues names the
        // same machines, and registering this Mac twice would be pointless
        // traffic against the account.
        devices = try await developmentDevices(client: client)

        let profileDir = profileDirectory
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

        var mapping: [String: String] = [:]
        for identifier in [input.bundleID] + input.extensionBundleIDs {
            let prepared = try await prepareProfile(
                for: identifier, client: client, team: team, certificate: certificate,
                profileDir: profileDir,
                entitlementsPath: input.entitlementsPath(for: identifier),
                devices: devices, renames: &renames)
            mapping[prepared.identifier] = prepared.profileName
            if let file = prepared.profileFile { profileFiles[prepared.identifier] = file }
        }
        return mapping
    }

    /// The App ID this team can actually ship a bundle under.
    ///
    /// Normally the identifier itself. When that id is registered to a
    /// *different* team, Apple will never allow this key to use it — but an
    /// embedded target (a watch app, an extension) is free to ship under any id
    /// prefixed by its host, so it is renamed to a deterministic, team-owned
    /// variant instead of failing the run. Deterministic, so every rebuild and
    /// every future ship of this app resolves to the same id and reuses the
    /// same App ID and profiles. Only the host app cannot be renamed: its id
    /// *is* the app's identity on the store.
    private func registeredBundleID(
        for identifier: String, client: ASCClient, team: String,
        renames: inout [String: String],
    ) async throws -> (identifier: String, resource: String) {
        func register(_ id: String) async throws -> String {
            try await client.bundleID(
                identifier: id,
                name: id.replacingOccurrences(of: ".", with: " "),
                seedID: team,
                platform: input.platform.bundleIDPlatform,
            )
        }

        do {
            return (identifier, try await register(identifier))
        } catch let foreign as ASCClient.ForeignTeamBundleID {
            guard identifier != input.bundleID else {
                throw ShipError(
                    "The App ID \(foreign.identifier) already exists on Apple's side under a "
                    + "different team, and it is this app's own identifier, so it cannot be "
                    + "renamed. Ship with the key for the team that owns it, or change the "
                    + "app's bundle id in the project.")
            }
            // A suffix on the existing segment, not a new segment: Apple
            // rejects an extension id with more than one period after its
            // containing app's id (90347).
            let renamed = "\(identifier)-t\(team.lowercased())"
            do {
                let resource = try await register(renamed)
                log("  ⚠︎ \(identifier) belongs to another team — shipping it as \(renamed)\n")
                renames[identifier] = renamed
                return (renamed, resource)
            } catch is ASCClient.ForeignTeamBundleID {
                throw ShipError(
                    "\(identifier) belongs to another team, and so does the fallback "
                    + "\(renamed). Rename the target's bundle id in the project.")
            }
        }
    }

    /// Create an App ID (if needed) and a fresh provisioning profile for one
    /// bundle id, and drop the profile where `xcodebuild` looks for it.
    ///
    /// The identifier actually provisioned is returned — it differs from the
    /// one asked for when the App ID had to be renamed onto this team.
    private func prepareProfile(
        for requested: String, client: ASCClient, team: String,
        certificate: ASCClient.Certificate, profileDir: URL, entitlementsPath: String,
        devices: [String], renames: inout [String: String],
    ) async throws -> (identifier: String, profileName: String, profileFile: URL?) {
        let (identifier, resource) = try await registeredBundleID(
            for: requested, client: client, team: team, renames: &renames)

        // Turn on whatever this target's entitlements imply, before the profile
        // is issued — a profile inherits capabilities at creation, so enabling
        // one afterwards has no effect on it.
        let keys = Capabilities.entitlementKeys(atPath: entitlementsPath)
        let (enable, manual) = Capabilities.resolve(entitlementKeys: keys)
        await applyCapabilities(enable, entitlements: keys,
                                client: client, resource: resource)
        for note in manual {
            // Cannot be fixed from here, and silently omitting it would produce
            // an archive failure that names the profile instead.
            log("    ⚠︎ \(note)\n")
        }

        // Timestamped: profile names are unique per team, and reusing one from a
        // previous run collides. The run id as well, because the iPhone and Mac
        // halves of one app share an identifier and can be provisioned in the
        // same second — and `createProfile` answers a name clash by taking the
        // profile already holding the name, which would be the other
        // platform's.
        let name = "Ship \(identifier) \(Int(Date().timeIntervalSince1970)) \(runID)"
        let profile = try await client.createProfile(
            name: name,
            type: input.platform.profileType(input.configuration),
            bundleIDResource: resource,
            certificateID: certificate.id,
            deviceIDs: devices,
        )

        var file: URL?
        if let data = Data(base64Encoded: profile.content) {
            let destination = profileDir.appendingPathComponent("\(profile.uuid).mobileprovision")
            try data.write(to: destination)
            file = destination
        }
        log("  \(identifier) → \(profile.uuid)\n")
        return (identifier, profile.name, file)
    }

    /// Turn on the capabilities a target's entitlements imply, and say what
    /// actually happened to each one.
    ///
    /// The previous version fired each request, discarded the result and then
    /// printed the full list as though it had worked. That reads as a report
    /// and is not one: a capability Apple refuses — Sign in with Apple without
    /// its consent setting was the case that prompted this — left a profile
    /// missing the feature, a log claiming otherwise, and a failure that
    /// surfaces later as an archive error naming the profile.
    private func applyCapabilities(
        _ wanted: [String], entitlements keys: [String],
        client: ASCClient, resource: String,
    ) async {
        guard !wanted.isEmpty else { return }

        let already = await client.capabilities(bundleIDResource: resource)
        var enabled: [String] = []
        var refused: [(capability: String, reason: String)] = []

        for capability in wanted where !already.contains(capability) {
            if let reason = await client.enableCapability(
                capability, bundleIDResource: resource) {
                refused.append((capability, reason))
            } else {
                enabled.append(capability)
            }
        }

        let unchanged = wanted.filter { already.contains($0) }
        var parts: [String] = []
        if !enabled.isEmpty { parts.append("enabled \(enabled.joined(separator: ", "))") }
        if !unchanged.isEmpty { parts.append("already on \(unchanged.joined(separator: ", "))") }
        if !parts.isEmpty { log("    capabilities: \(parts.joined(separator: "; "))\n") }

        for (capability, reason) in refused {
            // An entitlement the project actually declares is the serious case:
            // the archive will fail, or the feature ships dead. One Apple asks
            // for on every App ID is not worth alarming anyone over.
            let declared = keys.contains { Capabilities.map[$0] == capability }
            if declared {
                log("    ⚠︎ Could not enable \(capability), which this target's "
                    + "entitlements require: \(reason)\n"
                    + "      The profile will not carry it. Enable it at "
                    + "developer.apple.com → Identifiers → \(input.bundleID), or the "
                    + "archive will fail naming the profile instead of this.\n")
            } else {
                log("    · \(capability) not set: \(reason)\n")
            }
        }
    }

    /// Ensure every bundle the archive actually embeds has a profile, creating
    /// any that preparation missed.
    ///
    /// `-showBuildSettings` on the app's scheme reports the app and its app
    /// extensions, but not a **companion watch app** — that has its own scheme
    /// and is folded in only at archive time, embedded under `…/Watch/`. So the
    /// profile map built before the archive has no entry for it, export re-signs
    /// it without one, and Apple rejects the upload as 90174. Reading the bundle
    /// ids straight out of the finished archive is the one source that cannot
    /// miss them: whatever is in there is exactly what must be signed.
    /// Make the archive the single-app form Xcode's export understands.
    ///
    /// A scheme that archives a second installable product — a watch app whose
    /// target leaves SKIP_INSTALL unset is the classic case — puts *two* apps
    /// under Products/Applications. Xcode then cannot tell which one is "the"
    /// application, writes the archive's Info.plist without any
    /// ApplicationProperties, and the archive is generic: export offers no
    /// distribution methods for it and dies on `expected one {}` before even
    /// reading the options. The stray product is exactly that — a copy already
    /// embedded inside the host — so it is removed, and the missing
    /// ApplicationProperties is written the way Xcode would have written it.
    private func repairArchive(team: String) throws {
        let fm = FileManager.default
        let root = (archivePath as NSString).appendingPathComponent("Products/Applications")
        let apps = ((try? fm.contentsOfDirectory(atPath: root)) ?? [])
            .filter { $0.hasSuffix(".app") }.sorted()

        func identifier(ofAppNamed name: String) -> String? {
            let base = (root as NSString).appendingPathComponent(name)
            for plist in [base + "/Info.plist", base + "/Contents/Info.plist"]
            where fm.fileExists(atPath: plist) {
                return bundleIdentifier(atPlist: plist)
            }
            return nil
        }

        guard let host = apps.first(where: { identifier(ofAppNamed: $0) == input.bundleID })
            ?? (apps.count == 1 ? apps.first : nil)
        else {
            throw ShipError("The archive holds \(apps.count) apps and none of them is "
                + "\(input.bundleID). The scheme is archiving the wrong products.")
        }
        let hostPath = (root as NSString).appendingPathComponent(host)

        for stray in apps where stray != host {
            let strayID = identifier(ofAppNamed: stray)
            let embeddedInHost = bundleRootInfoPlists(inArchiveAt: archivePath).contains {
                $0.hasPrefix(hostPath + "/") && bundleIdentifier(atPlist: $0) == strayID
            }
            guard embeddedInHost else {
                throw ShipError("The scheme archives a second app, \(stray), that is not "
                    + "embedded in \(host). Ship it from its own scheme, or set "
                    + "SKIP_INSTALL=YES on its target.")
            }
            try? fm.removeItem(atPath: (root as NSString).appendingPathComponent(stray))
            log("  Removed stray top-level \(stray) — the copy embedded in \(host) ships\n")
        }

        let infoPath = (archivePath as NSString).appendingPathComponent("Info.plist")
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let data = fm.contents(atPath: infoPath),
              var info = try? PropertyListSerialization.propertyList(
                  from: data, format: &format) as? [String: Any],
              info["ApplicationProperties"] == nil
        else { return }

        var properties: [String: Any] = [
            "ApplicationPath": "Applications/\(host)",
            "Architectures": ["arm64"],
            "Team": team,
        ]
        let hostPlist = fm.fileExists(atPath: hostPath + "/Contents/Info.plist")
            ? hostPath + "/Contents/Info.plist" : hostPath + "/Info.plist"
        if let plistData = fm.contents(atPath: hostPlist),
           let plist = try? PropertyListSerialization.propertyList(
               from: plistData, format: nil) as? [String: Any] {
            properties["CFBundleIdentifier"] = plist["CFBundleIdentifier"] ?? input.bundleID
            if let version = plist["CFBundleShortVersionString"] {
                properties["CFBundleShortVersionString"] = version
            }
            if let build = plist["CFBundleVersion"] { properties["CFBundleVersion"] = build }
        }
        info["ApplicationProperties"] = properties
        if let updated = try? PropertyListSerialization.data(
            fromPropertyList: info, format: format, options: 0) {
            try? updated.write(to: URL(fileURLWithPath: infoPath))
            log("  Restored the archive's application metadata — the stray product had "
                + "made it generic\n")
        }
    }

    private func coverEmbeddedProfiles(
        prepared: [String: String], client: ASCClient, team: String,
        certificate: ASCClient.Certificate, devices: [String],
        renames: inout [String: String],
        profileFiles: inout [String: URL], extraEntitlements: inout [String: String],
    ) async throws -> [String: String] {
        let embedded = embeddedBundleIDs(inArchiveAt: archivePath)
        // A bundle already renamed is covered under its new id.
        let missing = embedded
            .filter { prepared[renames[$0] ?? $0] == nil }
            .sorted()
        guard !missing.isEmpty else { return prepared }

        log("→ Covering embedded targets the scheme did not surface: "
            + "\(missing.joined(separator: ", "))\n")

        // A watch app carries its own entitlements on its own target, so gather
        // them across every scheme — otherwise its App ID is created bare and a
        // capability its code relies on (App Groups, say) is silently dropped.
        let entitlements = await ProjectInspector.entitlementsAcrossSchemes(
            projectPath: input.projectPath)
        // These are also what embedding needs later: a watch app's entitlements
        // are invisible to the main scheme, so without this they would never
        // be signed into the bundle.
        for (identifier, path) in entitlements
        where extraEntitlements[identifier] == nil
            && input.entitlementsPath(for: identifier).isEmpty {
            extraEntitlements[identifier] = path
        }

        let profileDir = profileDirectory
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

        var mapping = prepared
        for identifier in missing {
            let prepared = try await prepareProfile(
                for: identifier, client: client, team: team, certificate: certificate,
                profileDir: profileDir,
                entitlementsPath: entitlements[identifier]
                    ?? input.entitlementsPath(for: identifier),
                devices: devices, renames: &renames)
            mapping[prepared.identifier] = prepared.profileName
            if let file = prepared.profileFile { profileFiles[prepared.identifier] = file }
        }
        return mapping
    }

    /// Rewrite the archive so every renamed bundle actually carries its new id.
    ///
    /// Two kinds of edit: each renamed bundle's own `CFBundleIdentifier`, and
    /// every *reference* to an old id from any other bundle — a watch app names
    /// its phone app in `WKCompanionAppBundleIdentifier`, an extension names its
    /// watch app in `WKAppBundleIdentifier`, and missing one leaves the pair
    /// pointing at an id that no longer exists in the archive. Values are
    /// rewritten wherever they appear in each plist rather than at known keys,
    /// so the next container relationship Apple invents is covered too.
    private func applyBundleIDRenames(inArchiveAt archive: String, renames: [String: String]) {
        guard !renames.isEmpty else { return }

        func rewrite(_ value: Any) -> Any {
            if let string = value as? String { return renames[string] ?? string }
            if let array = value as? [Any] { return array.map(rewrite) }
            if let dictionary = value as? [String: Any] {
                return dictionary.mapValues(rewrite)
            }
            return value
        }

        for path in bundleRootInfoPlists(inArchiveAt: archive) {
            var format = PropertyListSerialization.PropertyListFormat.xml
            guard let data = FileManager.default.contents(atPath: path),
                  let plist = try? PropertyListSerialization.propertyList(
                      from: data, format: &format) as? [String: Any]
            else { continue }
            let rewritten = rewrite(plist)
            if let updated = try? PropertyListSerialization.data(
                fromPropertyList: rewritten, format: format, options: 0) {
                try? updated.write(to: URL(fileURLWithPath: path))
            }
        }
        for (old, new) in renames.sorted(by: { $0.key < $1.key }) {
            log("  Shipping \(old) as \(new)\n")
        }
    }

    /// The Info.plist at the root of every bundle inside the archive's app: the
    /// host, its extensions, an embedded watch app and anything that app embeds
    /// in turn.
    ///
    /// iOS keeps a bundle's Info.plist at its root (`X.app/Info.plist`); macOS
    /// keeps it under `X.app/Contents/Info.plist`. Accept both, but nothing
    /// deeper — a framework's own Info.plist is not a target.
    private func bundleRootInfoPlists(inArchiveAt archive: String) -> [String] {
        let root = (archive as NSString).appendingPathComponent("Products/Applications")
        guard let walker = FileManager.default.enumerator(atPath: root) else { return [] }

        var paths: [String] = []
        for case let relative as String in walker {
            guard (relative as NSString).lastPathComponent == "Info.plist" else { continue }
            let directory = (relative as NSString).deletingLastPathComponent as NSString
            let container = directory.lastPathComponent
            let parent = (directory.deletingLastPathComponent as NSString).lastPathComponent
            let atBundleRoot = container.hasSuffix(".app") || container.hasSuffix(".appex")
            let atMacBundleRoot = container == "Contents"
                && (parent.hasSuffix(".app") || parent.hasSuffix(".appex"))
            guard atBundleRoot || atMacBundleRoot else { continue }
            paths.append((root as NSString).appendingPathComponent(relative))
        }
        return paths
    }

    /// Every bundle id inside the archive's app, read from each bundle's own
    /// Info.plist, so it reflects what was built, not what was predicted.
    private func embeddedBundleIDs(inArchiveAt archive: String) -> [String] {
        var ids = Set<String>()
        for path in bundleRootInfoPlists(inArchiveAt: archive) {
            if let data = FileManager.default.contents(atPath: path),
               let plist = try? PropertyListSerialization.propertyList(
                   from: data, format: nil) as? [String: Any],
               let id = plist["CFBundleIdentifier"] as? String, !id.isEmpty {
                ids.insert(id)
            }
        }
        return Array(ids)
    }

    /// What the Mac App Store requires of every executable it accepts, on top
    /// of whatever the project declares for itself.
    ///
    /// The sandbox is the hard requirement: an upload whose app is not
    /// sandboxed is refused outright ("App sandbox not enabled"). A Catalyst
    /// build trips it every time — the key lives in an entitlements file, and
    /// an iOS target has no reason to have ever written one, because iOS
    /// sandboxes every app whether it asks to be or not.
    ///
    /// The other two are here because the sandbox on its own turns a working
    /// app into a broken one. Sandboxed, an app reaches the network and the
    /// files a person picks only by saying so, and neither failure is visible
    /// from the outside: purchases never load, a chosen file is unreadable.
    /// Both are things the app already had before the sandbox existed, so
    /// granting them restores it rather than widening it.
    ///
    /// Only keys the project never mentions are filled. A declared value —
    /// including a deliberate `false` — is left exactly as written.
    ///
    /// Printing belongs with them for the same reason. An iOS app prints with
    /// no entitlement at all; the same code sandboxed on the Mac is refused
    /// before the print panel opens, with a system alert telling the user that
    /// "This application does not support printing". The entitlement grants
    /// nothing beyond the system print panel itself.
    private static let macAppStoreEntitlements: [String: Any] = [
        "com.apple.security.app-sandbox": true,
        "com.apple.security.network.client": true,
        "com.apple.security.files.user-selected.read-write": true,
        "com.apple.security.print": true,
    ]

    /// Sandbox entitlements an app has already asked the person for, as told
    /// by the usage descriptions in its Info.plist.
    ///
    /// On iOS the usage description *is* the permission: write it, and the
    /// camera prompt appears. On the Mac the sandbox sits in front of that
    /// prompt, and without the matching entitlement the request is refused
    /// before any prompt is shown — the camera is simply black, the photo
    /// library empty. A Catalyst app carried over from iOS has every usage
    /// description and none of these keys, so it ships looking fine and
    /// breaks in exactly the features its descriptions name.
    private static let macEntitlementsByUsageDescription: [(usage: [String], key: String)] = [
        (["NSCameraUsageDescription"], "com.apple.security.device.camera"),
        (["NSMicrophoneUsageDescription"], "com.apple.security.device.audio-input"),
        (["NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription"],
         "com.apple.security.personal-information.photos-library"),
        (["NSContactsUsageDescription"], "com.apple.security.personal-information.addressbook"),
        (["NSCalendarsUsageDescription", "NSCalendarsFullAccessUsageDescription",
          "NSCalendarsWriteOnlyAccessUsageDescription"],
         "com.apple.security.personal-information.calendars"),
        (["NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription",
          "NSLocationAlwaysAndWhenInUseUsageDescription"],
         "com.apple.security.personal-information.location"),
        (["NSBluetoothAlwaysUsageDescription"], "com.apple.security.device.bluetooth"),
    ]

    /// The sandbox entitlements a bundle's Info.plist usage descriptions call for.
    private static func macEntitlementsImplied(byInfoPlistAt path: String) -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: path),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, format: nil) as? [String: Any]
        else { return [:] }
        var implied: [String: Any] = [:]
        for (usage, key) in macEntitlementsByUsageDescription
        where usage.contains(where: { plist[$0] != nil }) {
            implied[key] = true
        }
        return implied
    }

    /// Embed each bundle's declared entitlements into the archive.
    ///
    /// Entitlements are written *by* codesign, and the archive is deliberately
    /// built unsigned — so nothing the project declares is in it, and
    /// `-exportArchive` then signs from the provisioning profile alone. The
    /// shipped app comes out carrying only `com.apple.application-identifier`
    /// and `com.apple.developer.team-identifier`: App Sandbox, keychain groups,
    /// app groups and the rest are gone. macOS catches that at validation
    /// ("App sandbox not enabled"); iOS does not, and uploads an app that
    /// installs and then fails at runtime wherever a missing entitlement bites.
    ///
    /// Signing ad-hoc here is only a carrier — export re-signs with the real
    /// identity and the per-bundle profiles, and keeps the entitlements it
    /// finds. Archiving ad-hoc instead would be simpler, but Xcode refuses:
    /// a target declaring entitlements demands a provisioning profile at build
    /// time, which is exactly what signing at export exists to avoid.
    ///
    /// Returns the entitlement keys each bundle was signed with, by the bundle
    /// id it ships as, so the exported artifact can be checked against them.
    @discardableResult
    private func embedEntitlements(
        inArchiveAt archive: String, team: String, renames: [String: String] = [:],
        signingIdentity: String? = nil, profileFiles: [String: URL] = [:],
        extraEntitlements: [String: String] = [:],
    ) async throws -> [String: Set<String>] {
        // macOS keeps the ad-hoc carrier — export re-signs over it and the
        // path is proven through validation and upload. iOS cannot: Xcode
        // derives an iOS archive's *eligible distribution methods* from the
        // signature it finds on the app, and ad-hoc yields none at all —
        // export then dies on `expected one {}` before reading any options.
        // So iOS bundles carry the real distribution identity and their
        // provisioning profile, making the archive look exactly like one
        // Xcode signed itself.
        let identity = input.platform == .iOS ? (signingIdentity ?? "-") : "-"
        // Deepest first, so a bundle is always signed after everything it
        // contains — codesign will not seal a bundle around unsigned code.
        let bundles = archivedBundles(inArchiveAt: archive)
            .sorted { $0.bundle.count > $1.bundle.count }

        // A renamed bundle's plist now carries the new id, but the project's
        // entitlements are still filed under the original.
        let originalByRenamed = Dictionary(
            renames.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })

        var declared: [(path: String, id: String, file: URL, keys: Set<String>)] = []
        for (path, plist) in bundles {
            guard let identifier = bundleIdentifier(atPlist: plist) else { continue }
            let declaredAs = originalByRenamed[identifier] ?? identifier
            // Not a `guard`: a target that declares nothing can still need
            // entitlements adopted from its profile below.
            var resolved = try await resolvedEntitlements(
                for: declaredAs, signedAs: identifier, team: team,
                sourceOverride: extraEntitlements[declaredAs])

            // On iOS, a bundle can only be signed with entitlements its
            // provisioning profile carries — export refuses anything more
            // ("doesn't support the X App Group"). And the profile can carry
            // no more than the API can put on the App ID: app groups in
            // particular are assignable only in the developer portal. So keys
            // the profile does not support are dropped, loudly — shipping
            // without them is exactly what every build before entitlement
            // embedding shipped, and the warning names the manual fix.
            // macOS is exempt: its App Store profiles never list the sandbox
            // keys, and its export accepts the full declared set.
            if input.platform == .iOS, let profile = profileFiles[identifier] {
                let allowed = await Self.profileEntitlements(at: profile)

                if let current = resolved {
                    let unsupported = Self.entitlementKeysUnsupported(
                        byProfile: allowed, atEntitlementsFile: current.file)
                    if !allowed.isEmpty, !unsupported.isEmpty {
                        resolved = try Self.removingKeys(
                            unsupported, fromEntitlementsAt: current.file)
                        for key in unsupported.sorted() {
                            log("  ⚠︎ \(identifier): dropped \(key) — its provisioning "
                                + "profile cannot sign that value. Assign the capability's "
                                + "details (the app group, say) to the App ID in the "
                                + "developer portal to restore it.\n")
                        }
                    }
                }

                // The mirror of that drop. A capability turned on for this App
                // ID that the target never declared is carried by the profile
                // and absent from the binary — which is a build that uploads
                // cleanly and then does not work. Take it from the profile,
                // with the profile's own value.
                let adopt = allowed.filter {
                    Capabilities.adoptable.contains($0.key)
                        && !(resolved?.keys.contains($0.key) ?? false)
                }
                if !adopt.isEmpty {
                    resolved = try Self.adding(
                        adopt, toEntitlementsAt: resolved?.file,
                        stagedAs: identifier, in: work)
                    for key in adopt.keys.sorted() {
                        log("  + \(identifier): adopted \(key) — enabled on the App ID "
                            + "but not declared by the target, so the shipped app would "
                            + "not have carried it.\n")
                    }
                }
            }
            // The Mac App Store refuses an unsandboxed app, and refuses it at
            // the very end — altool raises it once the archive, the signing and
            // the export have all already succeeded, minutes into a run.
            if input.platform.isMacBundle, input.configuration == .release {
                let missing = Self.macAppStoreEntitlements.filter {
                    !(resolved?.keys.contains($0.key) ?? false)
                }
                if !missing.isEmpty {
                    resolved = try Self.adding(
                        missing, toEntitlementsAt: resolved?.file,
                        stagedAs: identifier, in: work)
                    for key in missing.keys.sorted() {
                        log("  + \(identifier): added \(key) — required by the Mac App "
                            + "Store and not declared by the target.\n")
                    }
                }

                // What the app's own usage descriptions already ask for. Only
                // keys the target never mentions; a declared `false` stays.
                let implied = Self.macEntitlementsImplied(byInfoPlistAt: plist).filter {
                    !(resolved?.keys.contains($0.key) ?? false)
                }
                if !implied.isEmpty {
                    resolved = try Self.adding(
                        implied, toEntitlementsAt: resolved?.file,
                        stagedAs: identifier, in: work)
                    for key in implied.keys.sorted() {
                        log("  + \(identifier): added \(key) — its Info.plist asks for this "
                            + "permission, and the Mac sandbox refuses it without the "
                            + "entitlement.\n")
                    }
                }

                // A declared `false` is the one value Apple will not take: the
                // Mac App Store refuses an unsandboxed app outright ("App
                // sandbox not enabled"), and it refuses it at the very end,
                // minutes into a run after the archive, signing and export have
                // all succeeded. Leaving it as written only defers that failure,
                // and there is no shippable form of the app in which the key is
                // false — so flip it to true here rather than warn. This is a
                // repair of the one setting the store mandates, not a change of
                // the target's intent; the ad-hoc carrier is overwritten at
                // export, and this value is what the shipped app ends up with.
                if let file = resolved?.file,
                   Self.entitlementFlag("com.apple.security.app-sandbox", at: file) == false {
                    resolved = try Self.adding(
                        ["com.apple.security.app-sandbox": true], toEntitlementsAt: file,
                        stagedAs: identifier, in: work)
                    log("  + \(identifier): com.apple.security.app-sandbox was declared "
                        + "false — set to true, which the Mac App Store requires.\n")
                }
            }

            guard let final = resolved, !final.keys.isEmpty else { continue }
            declared.append((path, identifier, final.file, final.keys))
        }

        // A project that declares no entitlements anywhere needs no signing
        // here — leave the archive exactly as export has always received it.
        guard !declared.isEmpty else { return [:] }

        // Nested code first. A failure here is reported but not fatal: if it
        // actually matters, sealing the bundle around it fails next and that
        // *is* fatal, with a better message than this loop could give.
        for nested in nestedCode(inArchiveAt: archive).sorted(by: { $0.count > $1.count }) {
            let result = await Shell.run(
                "/usr/bin/codesign", ["--force", "--sign", identity, nested])
            if !result.succeeded {
                log("  ⚠︎ Could not sign \((nested as NSString).lastPathComponent)\n")
            }
        }

        // Then every bundle — with its entitlements where it declares them, bare
        // where it does not. A nested app or extension that declares none still
        // has to be signed, or the bundle containing it cannot be sealed.
        let entitlementsByPath = Dictionary(
            declared.map { ($0.path, $0.file) }, uniquingKeysWith: { first, _ in first })
        for (path, plist) in bundles {
            // The profile the bundle will ship with, in the place Xcode puts
            // it. Keyed by the id actually being shipped — after a rename that
            // is the new one, which is what the plist now carries.
            if input.platform == .iOS,
               let identifier = bundleIdentifier(atPlist: plist),
               let profile = profileFiles[identifier] {
                let embedded = (path as NSString)
                    .appendingPathComponent("embedded.mobileprovision")
                try? FileManager.default.removeItem(atPath: embedded)
                try? FileManager.default.copyItem(
                    atPath: profile.path, toPath: embedded)
            }

            var arguments = ["--force", "--sign", identity]
            if let file = entitlementsByPath[path] {
                arguments += ["--entitlements", file.path]
            }
            arguments.append(path)

            let result = await Shell.run("/usr/bin/codesign", arguments)
            guard result.succeeded else {
                throw ShipError("Could not sign \((path as NSString).lastPathComponent) inside "
                    + "the archive, so its entitlements would have been dropped and Apple would "
                    + "reject or silently break the app.\n\(result.output)")
            }
        }

        // Trust nothing: read back what each bundle actually carries. A codesign
        // that exits zero having quietly attached nothing is the failure this
        // whole step exists to prevent.
        for target in declared {
            let embedded = await embeddedEntitlementKeys(at: target.path)
            let missing = target.keys.subtracting(embedded).sorted()
            guard missing.isEmpty else {
                throw ShipError("\(target.id) was signed but is missing "
                    + "\(missing.joined(separator: ", ")). Nothing was uploaded.")
            }
            log("  Entitlements embedded for \(target.id) "
                + "(\(target.keys.count) key\(target.keys.count == 1 ? "" : "s"))\n")
        }
        return Dictionary(declared.map { ($0.id, $0.keys) }, uniquingKeysWith: { $0.union($1) })
    }

    /// Read the entitlements back out of the artifact that will actually be
    /// uploaded, and refuse to go on if any declared key is gone.
    ///
    /// The check in `embedEntitlements` reads the ad-hoc carrier; export then
    /// re-signs every bundle with the real identity and profile. A key lost in
    /// that re-sign uploads cleanly, passes review, and fails on the user's
    /// machine — a sandboxed Mac app without `com.apple.security.print` shows
    /// "This application does not support printing" — so it is checked here,
    /// where nothing has been sent yet.
    ///
    /// An artifact that cannot be unpacked leaves the verdict to validation; a
    /// tool failing to read the package is not evidence the package is wrong.
    private func verifyShippedEntitlements(
        artifact: String, expected: [String: Set<String>],
    ) async throws {
        guard !expected.isEmpty else { return }
        let fm = FileManager.default
        let unpacked = work.appendingPathComponent("build/shipped-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: unpacked) }

        let extraction: Shell.Result
        if artifact.hasSuffix(".app") {
            // A Mac development export is the bundle itself; copy it so the
            // walk below sees it the same way as an unpacked package.
            try? fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
            extraction = await Shell.run("/usr/bin/ditto", [
                artifact,
                unpacked.appendingPathComponent((artifact as NSString).lastPathComponent).path,
            ])
        } else if artifact.hasSuffix(".pkg") {
            // --expand-full unpacks each component's Payload into a real tree.
            extraction = await Shell.run(
                "/usr/sbin/pkgutil", ["--expand-full", artifact, unpacked.path])
        } else {
            try? fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
            extraction = await Shell.run(
                "/usr/bin/ditto", ["-x", "-k", artifact, unpacked.path])
        }
        guard extraction.succeeded, let walker = fm.enumerator(atPath: unpacked.path) else {
            log("  ⚠︎ Could not unpack \((artifact as NSString).lastPathComponent) to check its "
                + "entitlements; validation will judge it.\n")
            return
        }

        var found: [String: String] = [:]
        for case let relative as String in walker
        where relative.hasSuffix(".app") || relative.hasSuffix(".appex") {
            let bundle = unpacked.appendingPathComponent(relative).path
            let plist = [
                (bundle as NSString).appendingPathComponent("Contents/Info.plist"),
                (bundle as NSString).appendingPathComponent("Info.plist"),
            ].first { fm.fileExists(atPath: $0) }
            if let plist, let id = bundleIdentifier(atPlist: plist), found[id] == nil {
                found[id] = bundle
            }
        }

        for (id, keys) in expected.sorted(by: { $0.key < $1.key }) {
            guard let bundle = found[id] else {
                log("  ⚠︎ \(id) was not found in the exported package to check.\n")
                continue
            }
            let shipped = await embeddedEntitlementKeys(at: bundle)
            let missing = keys.subtracting(shipped).sorted()
            guard missing.isEmpty else {
                throw ShipError("\(id) lost \(missing.joined(separator: ", ")) when export re-signed "
                    + "it. The app would install and then fail wherever those are needed, so "
                    + "nothing was uploaded.")
            }
            log("  ✓ \(id) ships with all \(keys.count) declared entitlement"
                + "\(keys.count == 1 ? "" : "s")\n")
        }
    }

    /// The entitlements a provisioning profile is able to sign, values and all.
    ///
    /// Decoded to a file, not parsed from process output — the shell merges
    /// stdout and stderr, and any diagnostic line would corrupt the plist.
    private static func profileEntitlements(at file: URL) async -> [String: Any] {
        let decoded = file.deletingPathExtension().appendingPathExtension("decoded.plist")
        defer { try? FileManager.default.removeItem(at: decoded) }
        let result = await Shell.run(
            "/usr/bin/security", ["cms", "-D", "-i", file.path, "-o", decoded.path])
        guard result.succeeded,
              let data = FileManager.default.contents(atPath: decoded.path),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any]
        else { return [:] }
        return entitlements
    }

    /// The declared entitlement keys this profile cannot sign.
    ///
    /// Presence of the key is not enough: a profile whose App ID has the App
    /// Groups capability but no groups assigned carries
    /// `com.apple.security.application-groups = ()` — the key exists, allows
    /// nothing, and export rejects any declared group against it. So list
    /// values are checked for coverage, item by item, honouring the `TEAM.*`
    /// wildcards profiles use for keychain groups.
    private static func entitlementKeysUnsupported(
        byProfile allowed: [String: Any], atEntitlementsFile file: URL,
    ) -> Set<String> {
        guard !allowed.isEmpty,
              let data = FileManager.default.contents(atPath: file.path),
              let declared = try? PropertyListSerialization.propertyList(
                  from: data, format: nil) as? [String: Any]
        else { return [] }

        var unsupported = Set<String>()
        for (key, value) in declared {
            guard let allowedValue = allowed[key] else {
                unsupported.insert(key)
                continue
            }
            guard let wanted = value as? [String] else { continue }
            let patterns = allowedValue as? [String] ?? []
            let covered = wanted.allSatisfy { want in
                patterns.contains { pattern in
                    pattern == want
                        || (pattern.hasSuffix("*")
                            && want.hasPrefix(String(pattern.dropLast())))
                }
            }
            if !covered { unsupported.insert(key) }
        }
        return unsupported
    }

    /// Rewrite — or create — a staged entitlements file carrying extra keys.
    ///
    /// `file` is nil when the target declared no entitlements at all, which is
    /// exactly the case adoption exists for: there is nothing to amend, so the
    /// staged file is written from scratch.
    private static func adding(
        _ values: [String: Any], toEntitlementsAt file: URL?,
        stagedAs identifier: String, in work: URL,
    ) throws -> (file: URL, keys: Set<String>) {
        var plist: [String: Any] = [:]
        if let file, let data = FileManager.default.contents(atPath: file.path),
           let existing = try? PropertyListSerialization.propertyList(
               from: data, format: nil) as? [String: Any] {
            plist = existing
        }
        for (key, value) in values { plist[key] = value }

        let destination = file ?? work.appendingPathComponent(
            "build/entitlements-\(pathSafe(identifier)).plist")
        try? FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? PropertyListSerialization.data(
                  fromPropertyList: plist, format: .xml, options: 0),
              (try? data.write(to: destination)) != nil
        else {
            throw ShipError("Could not stage the adopted entitlements for \(identifier).")
        }
        return (destination, Set(plist.keys))
    }

    /// A boolean entitlement's declared value in a staged file, if it has one.
    private static func entitlementFlag(_ key: String, at file: URL) -> Bool? {
        guard let data = FileManager.default.contents(atPath: file.path),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist[key] as? Bool
    }

    /// Rewrite an entitlements file without the given keys.
    private static func removingKeys(
        _ keys: Set<String>, fromEntitlementsAt file: URL,
    ) throws -> (file: URL, keys: Set<String>) {
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let data = FileManager.default.contents(atPath: file.path),
              var plist = try? PropertyListSerialization.propertyList(
                  from: data, format: &format) as? [String: Any]
        else { throw ShipError("Could not re-read staged entitlements at \(file.path)") }
        for key in keys { plist.removeValue(forKey: key) }
        let updated = try PropertyListSerialization.data(
            fromPropertyList: plist, format: format, options: 0)
        try updated.write(to: file)
        return (file, Set(plist.keys))
    }

    /// What a signed bundle actually carries, read back from its signature.
    private func embeddedEntitlementKeys(at bundle: String) async -> Set<String> {
        let dump = work.appendingPathComponent("build/embedded-entitlements.plist")
        try? FileManager.default.removeItem(at: dump)
        _ = await Shell.run(
            "/usr/bin/codesign", ["-d", "--entitlements", dump.path, "--xml", bundle])

        guard let data = FileManager.default.contents(atPath: dump.path),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, format: nil) as? [String: Any]
        else { return [] }
        return Set(plist.keys)
    }

    /// Code inside a bundle that is not itself one of the bundles above:
    /// embedded frameworks, loadable dylibs, XPC services and plug-ins.
    private func nestedCode(inArchiveAt archive: String) -> [String] {
        let signable = [".framework", ".dylib", ".so", ".xpc",
                        ".systemextension", ".pluginkit", ".plugin", ".qlgenerator", ".bundle"]
        let root = (archive as NSString).appendingPathComponent("Products/Applications")
        guard let walker = FileManager.default.enumerator(atPath: root) else { return [] }

        var paths: [String] = []
        for case let relative as String in walker {
            let name = (relative as NSString).lastPathComponent
            guard signable.contains(where: { name.hasSuffix($0) }) else { continue }
            paths.append((root as NSString).appendingPathComponent(relative))
        }
        return paths
    }

    private func bundleIdentifier(atPlist path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, format: nil) as? [String: Any],
              let identifier = plist["CFBundleIdentifier"] as? String, !identifier.isEmpty
        else { return nil }
        return identifier
    }

    /// A bundle's declared entitlements, written out with Xcode's build
    /// variables resolved.
    ///
    /// Xcode expands `$(AppIdentifierPrefix)` and `$(TeamIdentifierPrefix)` from
    /// the provisioning profile as it signs. codesign expands nothing, and would
    /// embed the literal text — which passes validation and then fails at
    /// runtime, where a keychain group reading `$(AppIdentifierPrefix)com.x.y`
    /// simply never matches.
    private func resolvedEntitlements(
        for identifier: String, signedAs: String? = nil, team: String,
        sourceOverride: String? = nil,
    ) async throws -> (file: URL, keys: Set<String>)? {
        // The id embedded in expanded variables is the one the bundle is
        // *signed* as — after a rename that differs from the id the project
        // declared the entitlements under.
        let signedIdentifier = signedAs ?? identifier
        // No entitlements declared is normal and not a problem.
        var source = input.entitlementsPath(for: identifier)
        if source.isEmpty { source = sourceOverride ?? "" }
        guard !source.isEmpty else { return nil }

        // Declared but unreadable is a problem, and a silent skip here is how an
        // app ships stripped of everything it asked for.
        guard let declared = try? String(contentsOfFile: source, encoding: .utf8) else {
            throw ShipError("\(identifier) points at an entitlements file that could not be "
                + "read: \(source)")
        }

        var expanded = declared
            .replacingOccurrences(of: "$(AppIdentifierPrefix)", with: "\(team).")
            .replacingOccurrences(of: "$(TeamIdentifierPrefix)", with: "\(team).")
            .replacingOccurrences(of: "$(DEVELOPMENT_TEAM)", with: team)
            .replacingOccurrences(of: "$(CFBundleIdentifier)", with: signedIdentifier)
            .replacingOccurrences(of: "$(PRODUCT_BUNDLE_IDENTIFIER)", with: signedIdentifier)

        // What is left is a setting the project defines itself, like a
        // `$(BASE_PACKAGE_IDENTIFIER)` shared between an app and its extensions.
        // Those are perfectly real — just not names this tool knows — so ask the
        // project rather than refuse to ship. Only asked when one turns up:
        // `-showBuildSettings` is not cheap on a large project.
        if Self.firstBuildVariable(in: expanded) != nil {
            expanded = await expandProjectVariables(in: expanded)
        }

        // Xcode expands build variables as it signs; codesign expands nothing
        // and would embed the literal text. That passes validation and fails at
        // runtime, where a keychain group reading `$(Whatever)com.x.y` simply
        // never matches — the worst possible place to find out.
        if let leftover = Self.firstBuildVariable(in: expanded) {
            throw ShipError("\((source as NSString).lastPathComponent) uses \(leftover), which "
                + "this tool cannot resolve. Replace it with a literal value and ship again.")
        }

        guard let data = expanded.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, format: nil) as? [String: Any]
        else {
            throw ShipError("\((source as NSString).lastPathComponent) is not a readable "
                + "property list.")
        }

        let destination = work.appendingPathComponent(
            "build/entitlements-\(Self.pathSafe(identifier)).plist")
        guard (try? expanded.write(to: destination, atomically: true, encoding: .utf8)) != nil
        else {
            throw ShipError("Could not stage the entitlements for \(identifier).")
        }
        return (destination, Set(plist.keys))
    }

    /// Resolve `$(SETTING)` against the project's own resolved build settings.
    ///
    /// Every target's settings are merged, because an entitlements file names
    /// settings defined on the target that owns it, not necessarily on the app.
    /// Anything still unresolved is left in place for the caller to reject.
    private func expandProjectVariables(in text: String) async -> String {
        let info = await ProjectInspector.inspect(
            projectPath: input.projectPath, scheme: input.scheme, platform: input.platform)

        var merged: [String: String] = [:]
        for (_, settings) in info.buildSettings {
            merged.merge(settings) { existing, _ in existing }
        }

        // Bounded: a setting whose value names another setting would otherwise
        // loop, and xcodebuild is not guaranteed to have resolved every one.
        var result = text
        for _ in 0..<16 {
            guard let variable = Self.firstBuildVariable(in: result),
                  let value = merged[String(variable.dropFirst(2).dropLast())]
            else { break }
            result = result.replacingOccurrences(of: variable, with: value)
        }
        return result
    }

    /// The first `$(BUILD_VARIABLE)` left in a string, if any.
    private static func firstBuildVariable(in text: String) -> String? {
        guard let range = text.range(of: "\\$\\([A-Za-z_][A-Za-z0-9_]*\\)",
                                     options: .regularExpression)
        else { return nil }
        return String(text[range])
    }

    /// The bundles inside the archive's app, each with its own Info.plist.
    private func archivedBundles(inArchiveAt archive: String) -> [(bundle: String, plist: String)] {
        bundleRootInfoPlists(inArchiveAt: archive).map { plist in
            let directory = (plist as NSString).deletingLastPathComponent
            // macOS nests the plist one deeper, under `X.app/Contents`.
            let isMac = (directory as NSString).lastPathComponent == "Contents"
            return (isMac ? (directory as NSString).deletingLastPathComponent : directory, plist)
        }
    }

    /// Write the version and build number into the archive itself, and bring
    /// every embedded bundle into line with the host app.
    ///
    /// Two separate failures live here.
    ///
    /// The first is the *override*. `CURRENT_PROJECT_VERSION` on the command
    /// line only reaches the built app when its Info.plist asks for it — a
    /// generated plist, or a literal one written as `$(CURRENT_PROJECT_VERSION)`.
    /// A project that instead hardcodes `<string>1</string>` ignores the
    /// override completely, and nothing says so: every rebuild ships the same
    /// number, App Store Connect rejects each one as already used, and the
    /// automatic bump loops until it gives up having burned a full build per
    /// attempt. Stamping the archive is the one place that works whatever the
    /// project does.
    ///
    /// The second is the *embedded mismatch*. Apple refuses an upload whose
    /// companion watch app or extension carries a different
    /// CFBundleShortVersionString — or CFBundleVersion — from its host
    /// ("CFBundleShortVersionString Mismatch … does not match … of its
    /// containing iOS application"). That needs no override to happen: a watch
    /// target that hardcodes `<string>1.0</string>` while the iOS app reads
    /// `$(MARKETING_VERSION)` drifts apart the moment the app's version moves,
    /// and the failure only surfaces at validation, after a full archive and
    /// export. So even when the user set no override, the host's own built
    /// version and build number are read back from the archive and forced onto
    /// every embedded bundle, which is exactly what Apple requires.
    ///
    /// Safe because the archive is built unsigned and export signs it
    /// afterwards.
    private func stampVersion(
        inArchiveAt archive: String, buildNumber: String, marketingVersion: String,
    ) {
        // With no override, follow the host app's own built values so the watch
        // app and extensions are normalised to it rather than left to drift.
        let hostPlist = hostAppPlist(inArchiveAt: archive)
        var hostShort = "", hostBuild = ""
        if let hostPlist, let data = FileManager.default.contents(atPath: hostPlist),
           let plist = try? PropertyListSerialization.propertyList(
               from: data, format: nil) as? [String: Any] {
            hostShort = plist["CFBundleShortVersionString"] as? String ?? ""
            hostBuild = plist["CFBundleVersion"] as? String ?? ""
        }
        let shortVersion = marketingVersion.isEmpty ? hostShort : marketingVersion
        let build = buildNumber.isEmpty ? hostBuild : buildNumber

        guard !build.isEmpty || !shortVersion.isEmpty else { return }

        var normalised: [String] = []
        for path in bundleRootInfoPlists(inArchiveAt: archive) {
            var format = PropertyListSerialization.PropertyListFormat.xml
            guard let data = FileManager.default.contents(atPath: path),
                  var plist = try? PropertyListSerialization.propertyList(
                      from: data, format: &format) as? [String: Any]
            else { continue }

            let hadShort = plist["CFBundleShortVersionString"] as? String
            let hadBuild = plist["CFBundleVersion"] as? String
            if !build.isEmpty { plist["CFBundleVersion"] = build }
            if !shortVersion.isEmpty { plist["CFBundleShortVersionString"] = shortVersion }
            let changed = hadShort != (plist["CFBundleShortVersionString"] as? String)
                || hadBuild != (plist["CFBundleVersion"] as? String)

            if let updated = try? PropertyListSerialization.data(
                fromPropertyList: plist, format: format, options: 0) {
                try? updated.write(to: URL(fileURLWithPath: path))
                // Report only the embedded bundles we had to move — the host
                // already holds these values, so it never appears here.
                if changed, path != hostPlist {
                    normalised.append(bundleName(ofRootPlist: path))
                }
            }
        }

        if !normalised.isEmpty {
            let stamp = [shortVersion, build.isEmpty ? "" : "build \(build)"]
                .filter { !$0.isEmpty }.joined(separator: ", ")
            log("  Matched \(normalised.joined(separator: ", ")) to the app's version "
                + "(\(stamp)) so the upload isn't rejected for a version mismatch\n")
        }
    }

    /// The host app's own root Info.plist inside the archive — the top-level
    /// `.app` whose bundle id is the one being shipped. Embedded bundles and
    /// stray products are passed over; their versions must follow this one.
    private func hostAppPlist(inArchiveAt archive: String) -> String? {
        let root = (archive as NSString).appendingPathComponent("Products/Applications")
        let apps = ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [])
            .filter { $0.hasSuffix(".app") }.sorted()

        func plistPath(forAppNamed name: String) -> String? {
            let base = (root as NSString).appendingPathComponent(name)
            for candidate in [base + "/Info.plist", base + "/Contents/Info.plist"]
            where FileManager.default.fileExists(atPath: candidate) { return candidate }
            return nil
        }

        let host = apps.first {
            plistPath(forAppNamed: $0).flatMap(bundleIdentifier(atPlist:)) == input.bundleID
        } ?? (apps.count == 1 ? apps.first : nil)
        return host.flatMap(plistPath(forAppNamed:))
    }

    /// A readable name for the bundle a root Info.plist belongs to, e.g.
    /// "Printer.app" — the directory holding it, or holding its `Contents`.
    private func bundleName(ofRootPlist path: String) -> String {
        let directory = (path as NSString).deletingLastPathComponent as NSString
        if directory.lastPathComponent == "Contents" {
            return (directory.deletingLastPathComponent as NSString).lastPathComponent
        }
        return directory.lastPathComponent
    }

    /// Give a Mac app a category when it doesn't declare one.
    ///
    /// Apple refuses a macOS upload whose Info.plist has no
    /// `LSApplicationCategoryType` — error 90242, raised by `altool` only after
    /// the archive, the signing and the export have all already succeeded.
    /// Nothing earlier in the run mentions the key, and no iOS build ever needs
    /// it, so a project that has only ever shipped from Xcode's organizer —
    /// which writes the key from the target editor's Category popup — meets
    /// this the first time it ships from here, minutes into a run.
    ///
    /// The value is a placeholder on purpose. A category is metadata: the one
    /// customers see comes from the app's App Store Connect listing, and the
    /// only thing the upload checks is that the key holds a category UTI. So a
    /// missing key is filled rather than reported, and anything already shaped
    /// like a category is left untouched — silently overwriting a deliberate
    /// choice would be the worse failure of the two.
    ///
    /// Safe for the same reason `stampVersion` is: the archive is unsigned
    /// until export signs it.
    private func ensureAppCategory(inArchiveAt archive: String) {
        guard input.platform.isMacBundle else { return }

        let root = (archive as NSString).appendingPathComponent("Products/Applications")
        let apps = archivedBundles(inArchiveAt: archive).filter {
            ($0.bundle as NSString).deletingLastPathComponent == root
        }
        // `repairArchive` has already removed strays and proved one app is the
        // host, so this resolves; prefer the id match anyway rather than assume.
        guard let host = apps.first(where: { bundleIdentifier(atPlist: $0.plist) == input.bundleID })
            ?? (apps.count == 1 ? apps.first : nil)
        else { return }

        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let data = FileManager.default.contents(atPath: host.plist),
              var plist = try? PropertyListSerialization.propertyList(
                  from: data, format: &format) as? [String: Any]
        else { return }

        // Deliberately a prefix test and not a list of Apple's categories:
        // a checked-in list goes stale the day Apple adds one, and the stale
        // branch is the damaging one — it would replace a valid new category
        // with the placeholder. This rejects what is definitely not a category
        // UTI (absent, empty, a bare "utilities") and trusts the rest.
        let declared = (plist["LSApplicationCategoryType"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !declared.hasPrefix("public.app-category.") else { return }

        let placeholder = "public.app-category.utilities"
        plist["LSApplicationCategoryType"] = placeholder
        guard let updated = try? PropertyListSerialization.data(
            fromPropertyList: plist, format: format, options: 0) else { return }
        try? updated.write(to: URL(fileURLWithPath: host.plist))

        log("  No app category in Info.plist — set \(placeholder) so the upload is "
            + "accepted. Your listing's real category is set in App Store Connect.\n")
    }

    // MARK: - Build

    private func prepareWorkspace() throws {
        try? FileManager.default.removeItem(at: work.appendingPathComponent("build"))
        try FileManager.default.createDirectory(
            at: work.appendingPathComponent("build"), withIntermediateDirectories: true,
        )
    }

    private var archivePath: String {
        work.appendingPathComponent("build/App.xcarchive").path
    }

    private func archive(
        team: String, buildNumberOverride: String? = nil,
        marketingVersionOverride: String? = nil,
    ) async throws {
        onStage(.archive)
        log("\n→ Archiving (\(input.configuration.rawValue))… this takes a few minutes\n")

        // An override wins over the project's own number; it is how a rebuild
        // lands on a version and build number App Store Connect will accept.
        let buildNumber = buildNumberOverride ?? input.buildNumber
        let marketingVersion = marketingVersionOverride ?? input.marketingVersion

        var args = ProjectInspector.container(forProjectPath: input.projectPath).arguments + [
            "-scheme", input.scheme,
            "-configuration", input.configuration.rawValue,
            "-destination", input.platform.archiveDestination,
            "-archivePath", archivePath,
            "-derivedDataPath", work.appendingPathComponent("build/DerivedData").path,
            "DEVELOPMENT_TEAM=\(team)",

            // Archive unsigned; sign entirely at export.
            //
            // Most projects use automatic signing, and automatic signing wants
            // an Apple ID account in Xcode. With only an API key it refuses —
            // and it refuses *misleadingly*, reporting "requires a provisioning
            // profile with the Push Notifications feature" even when a correct
            // profile carrying exactly that is already installed, because it
            // never looks at installed profiles at all.
            //
            // Signing at export instead is also the only way to give the app
            // and each extension a *different* profile: build settings passed
            // on the command line apply to every target at once, whereas
            // ExportOptions.plist maps a profile per bundle id.
            "CODE_SIGNING_ALLOWED=NO",
            "CODE_SIGNING_REQUIRED=NO",
            "CODE_SIGN_IDENTITY=",
            "CODE_SIGN_STYLE=Manual",
        ]
        if !marketingVersion.isEmpty { args.append("MARKETING_VERSION=\(marketingVersion)") }
        if !buildNumber.isEmpty { args.append("CURRENT_PROJECT_VERSION=\(buildNumber)") }
        args.append("archive")

        let result = await Shell.run("/usr/bin/xcodebuild", args, onOutput: log)
        guard result.succeeded else {
            throw ShipError(archiveFailureMessage(in: result.output))
        }
        log("  Archive succeeded\n")
    }

    /// What to say when `xcodebuild archive` fails.
    ///
    /// Usually nothing better than the compiler's own message exists, and
    /// paraphrasing it would only hide it. The exception is a rejected
    /// destination: xcodebuild prints the specifier it could not match and a
    /// list of the ones it can, but never that the two are different platforms
    /// — so a Mac app asked to archive for iOS reads as an inscrutable wall of
    /// `{ platform:macOS, arch:… }` lines. That one is worth naming, because
    /// the fix is a single click on the platform picker.
    private func archiveFailureMessage(in output: String) -> String {
        let generic = "Archive failed. The log above has the compiler's own message."
        guard output.contains("Unable to find a destination matching") else { return generic }

        // The available destinations, as the platforms they actually name. A
        // scheme that offers nothing for the platform being built is the case
        // worth explaining; anything else is a genuine destination problem and
        // keeps the generic message.
        // macOS and Mac Catalyst are both announced as `platform:macOS`, and
        // only Catalyst carries a variant, so the variant decides which of the
        // two is being offered — naming the wrong one sends the user to a
        // picker setting that fails the same way again.
        let variant = output.contains("variant:Mac Catalyst")
        let offered = ShipPlatform.allCases.filter { candidate in
            guard candidate != input.platform,
                  output.contains("platform:\(candidate.destinationName)")
            else { return false }
            switch candidate {
            case .iOS: return true
            case .macOS: return !variant
            case .macCatalyst: return variant
            }
        }
        guard let actual = offered.first else { return generic }

        return "The \(input.scheme) scheme builds for \(actual.displayName), but this run asked "
            + "for \(input.platform.displayName). Set “Upload as” to \(actual.displayName) and "
            + "deploy again — nothing was uploaded."
    }

    private func export(
        profiles: [String: String], team: String,
        expectedEntitlements: [String: Set<String>] = [:],
    ) async throws -> String {
        onStage(.export)
        let exportsPackage = input.platform.isMacBundle && input.configuration == .release
        log("\n→ Exporting signed \(exportsPackage ? "package" : "app")…\n")
        let exportDir = work.appendingPathComponent("build/export")

        var options: [String: Any] = [
            "method": input.configuration.exportMethod,
            "destination": "export",
            "teamID": team,
            // Manual, always. Automatic routes through Xcode's cloud signing,
            // which refuses App Store Connect API keys — the failure reads
            // "Cloud signing permission error" and misleadingly suggests the
            // key lacks permissions it actually has.
            "signingStyle": "manual",
            "signingCertificate": input.configuration.signingCertificate,
            "provisioningProfiles": profiles,
            "manageAppVersionAndBuildNumber": false,
        ]
        if input.configuration == .release { options["uploadSymbols"] = true }
        if exportsPackage {
            // The Mac App Store package is signed by the installer identity;
            // without naming it here, manual export leaves the .pkg unsigned and
            // Apple rejects the upload. A development export has no package, and
            // naming an identity for one it will not produce is an export error.
            options["installerSigningCertificate"] = "3rd Party Mac Developer Installer"
        }

        let plistPath = work.appendingPathComponent("build/ExportOptions.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: options, format: .xml, options: 0,
        )
        try data.write(to: plistPath)

        let result = await Shell.run("/usr/bin/xcodebuild", [
            "-exportArchive",
            "-archivePath", archivePath,
            "-exportPath", exportDir.path,
            "-exportOptionsPlist", plistPath.path,
        ], onOutput: log)

        guard result.succeeded else { throw ShipError("Export failed. See the log above.") }

        let contents = try FileManager.default.contentsOfDirectory(atPath: exportDir.path)
        let suffix = input.platform.artifactSuffix(input.configuration)
        guard let artifact = contents.first(where: { $0.hasSuffix(suffix) }) else {
            throw ShipError("Export reported success but produced no \(suffix)")
        }
        // Kept before it is judged: a rejected artifact is exactly the one worth
        // opening, and the build directory it would otherwise sit in is deleted
        // at the start of the next run.
        let kept = preserve(ipa: exportDir.appendingPathComponent(artifact).path, exportDir: exportDir)
        log("  \(kept)\n")
        // The provisioning check reads an .ipa's zip layout; a macOS .pkg is a
        // different container that export has already signed, so skip it there
        // rather than fail on a format it cannot read.
        if input.platform == .iOS {
            try await verifyProvisioned(ipa: kept)
        }
        try await verifyShippedEntitlements(artifact: kept, expected: expectedEntitlements)
        return kept
    }

    /// Where finished .ipa files are kept, outside the build directory.
    ///
    /// `~/Developer` rather than `~/Documents`: writing to Documents raises a
    /// TCC prompt mid-run and leaves the build stranded in a temporary folder
    /// if it is denied. Neither Developer nor Application Support prompts, and
    /// of the two only one is somewhere a person would think to open.
    static var outputRoot: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Developer/MailBoxShip", isDirectory: true)
    }

    /// Copy the signed .ipa somewhere it survives the next run.
    ///
    /// Export writes into the temporary build directory, which `prepareWorkspace`
    /// deletes at the start of every run — so by the time there is any reason to
    /// look at a build (comparing it against the next one, checking what was
    /// actually signed, uploading it by hand) it is already gone. Filed by
    /// scheme and configuration, and named with the version, build and time, so
    /// a folder of them can be read without opening any.
    ///
    /// Failure here is reported and ignored: the .ipa exists and is valid, and
    /// losing a successful build over a copy would be the worse outcome.
    private func preserve(ipa: String, exportDir: URL) -> String {
        let folder = Self.outputRoot
            .appendingPathComponent(Self.pathSafe(input.scheme), isDirectory: true)
            .appendingPathComponent(input.configuration.rawValue, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(fileName(exportDir: exportDir))
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: ipa), to: destination)
            return destination.path
        } catch {
            log("  ⚠︎ Could not keep a copy in \(folder.path): \(error.localizedDescription)\n")
            return ipa
        }
    }

    /// `Craftly-1.0.0-b12-Release-20260802-2219.ipa`.
    private func fileName(exportDir: URL) -> String {
        var version = input.marketingVersion
        var build = input.buildNumber

        // Export's own summary is authoritative. The version fields are
        // optional here, and when they are left blank the numbers come from the
        // project — this is the only place they are reported back.
        if let data = try? Data(
            contentsOf: exportDir.appendingPathComponent("DistributionSummary.plist")),
           let plist = try? PropertyListSerialization.propertyList(
               from: data, format: nil) as? [String: Any],
           let entry = plist.values.compactMap({ ($0 as? [[String: Any]])?.first }).first {
            version = entry["versionNumber"] as? String ?? version
            build = entry["buildNumber"] as? String ?? build
        }

        let stamp = DateFormatter()
        // Fixed locale: a filename built from a non-Gregorian calendar sorts
        // and reads as something else entirely.
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmm"

        var name = Self.pathSafe(input.scheme)
        if !version.isEmpty { name += "-\(version)" }
        if !build.isEmpty { name += "-b\(build)" }
        name += "-\(input.configuration.rawValue)-\(stamp.string(from: Date()))"
            + input.platform.artifactSuffix(input.configuration)
        return name
    }

    /// "/" is a path separator, and Finder still shows ":" as one.
    private static func pathSafe(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "App" : cleaned
    }

    /// Confirm every bundle in the .ipa carries a provisioning profile.
    ///
    /// A zero exit from `-exportArchive` is not evidence of a provisioned app:
    /// given a profile map with no entry for a bundle id, it re-signs with the
    /// certificate and simply leaves the profile out. Apple rejects that as
    /// 90174, but only after an upload attempt — reading the zip's table of
    /// contents costs a moment and gives the same answer here.
    private func verifyProvisioned(ipa: String) async throws {
        // unzip writes the listing to a file of its own rather than to Shell's
        // pipe, which carries stderr too: a warning landing between two of
        // unzip's buffered writes would cut an entry in half, and half of
        // "Payload/PrinterApp.app/…" reads as a bundle "pp.app" with no profile.
        let listingPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("ship-ipa-listing-\(UUID().uuidString).txt").path
        defer { try? FileManager.default.removeItem(atPath: listingPath) }
        let listing = await Shell.run("/bin/sh", [
            "-c", #"exec /usr/bin/unzip -Z1 "$0" > "$1""#, ipa, listingPath,
        ])
        // Unreadable listing means the check is unavailable, not that the app
        // is unsigned; leave the verdict to validation.
        guard listing.succeeded, let contents = FileManager.default.contents(atPath: listingPath)
        else { return }

        let entries = Set(String(decoding: contents, as: UTF8.self)
            .split(separator: "\n").map(String.init))

        // Every path component ending in .app or .appex is a bundle that needs
        // its own profile — the host app and each extension it embeds.
        var bundles = Set<String>()
        for entry in entries {
            var prefix = ""
            for component in entry.split(separator: "/").dropLast() {
                prefix += component + "/"
                if component.hasSuffix(".app") || component.hasSuffix(".appex") {
                    bundles.insert(prefix)
                }
            }
        }

        let missing = bundles
            .filter { !entries.contains($0 + "embedded.mobileprovision") }
            .map { ($0 as NSString).lastPathComponent }
            .sorted()

        guard missing.isEmpty else {
            throw ShipError(
                "\(missing.joined(separator: ", ")) came out of export without a provisioning "
                + "profile, which Apple rejects as 90174. The profiles prepared for this run "
                + "do not cover the bundle ids these targets actually build.")
        }
    }

    // MARK: - Delivery

    /// What validation decided, in a form the ship loop can act on.
    private enum Validation {
        case passed
        /// App Store Connect already has this build number; rebuild as `next`.
        case buildNumberTaken(next: Int)
        /// The marketing version is not above the last approved release
        /// (90062 / 90186); rebuild with a higher one.
        case versionTooLow(approved: String?)
        /// Something else, already in plain language.
        case failed(message: String)
    }

    private func validate(ipa: String) async -> Validation {
        let result = await Shell.run("/usr/bin/xcrun", [
            "altool", "--validate-app", "-f", ipa, "-t", input.platform.altoolType,
            "--apiKey", input.keyID, "--apiIssuer", input.issuerID,
            "--p8-file-path", input.keyPath,
        ], environment: input.proxyEnvironment, onOutput: log)

        if result.succeeded, !Self.reportsFailure(inAltool: result.output) { return .passed }
        // The uploader going missing between the pre-flight check and here is
        // unlikely but not impossible, and altool's own wording for it is
        // unreadable. Translate rather than pass it through.
        if result.output.contains("Defaults.properties") {
            return .failed(message: Transporter.missingMessage)
        }
        if let previous = Self.usedBuildNumber(in: result.output) {
            return .buildNumberTaken(next: previous + 1)
        }
        if Self.versionTrainClosed(in: result.output) {
            return .versionTooLow(approved: Self.approvedVersion(in: result.output))
        }
        return .failed(message: Self.humanize(Self.reason(fromAltool: result.output) ?? "Validation failed."))
    }

    /// Whether altool refused the archive because its marketing version is not
    /// above the last approved App Store release. Apple reports it as 90062
    /// ("must contain a higher version than that of the previously approved
    /// version") and often 90186 ("train … closed for new build submissions")
    /// together.
    private static func versionTrainClosed(in output: String) -> Bool {
        output.contains("90062") || output.contains("90186")
            || output.contains("previously approved version")
            || output.contains("closed for new build submissions")
    }

    /// The approved version Apple named in the refusal:
    /// "… previously approved version [1.0] …".
    private static func approvedVersion(in output: String) -> String? {
        guard let range = output.range(of: "previously approved version [") else { return nil }
        let tail = output[range.upperBound...]
        guard let close = tail.firstIndex(of: "]") else { return nil }
        let version = String(tail[..<close]).trimmingCharacters(in: .whitespaces)
        return version.isEmpty ? nil : version
    }

    /// The build number App Store Connect reports as already used, when that is
    /// why altool refused the archive.
    ///
    /// Apple phrases it two ways depending on the path — a plain "must be higher
    /// than the previously uploaded version: '1'", or a redelivery that names
    /// `previousBundleVersion` — so both markers are checked.
    private static func usedBuildNumber(in output: String) -> Int? {
        let markers = [
            "previously uploaded version: '",
            "previousBundleVersion : ",
            "previousBundleVersion: ",
        ]
        for marker in markers {
            guard let range = output.range(of: marker) else { continue }
            let digits = output[range.upperBound...].prefix { $0.isNumber }
            if let value = Int(digits) { return value }
        }
        return nil
    }

    /// App Store Connect's delivery errors in plain language.
    ///
    /// altool passes Apple's raw wording straight through — accurate, but
    /// written for a machine ("-19232", "ENTITY_ERROR.ATTRIBUTE…"). Recognise
    /// the common ones and say what happened and what to do about it. Anything
    /// unrecognised falls through unchanged: a specific Apple sentence still
    /// beats a vague paraphrase.
    private static func humanize(_ reason: String) -> String {
        let lower = reason.lowercased()
        func has(_ needle: String) -> Bool { lower.contains(needle) }

        if has("-19232") || (has("bundle version") && (has("higher") || has("already been used"))) {
            return "That build number is already on App Store Connect — every upload needs a higher one."
        }
        if has("redundant binary") || (has("already been used") && has("version")) {
            return "App Store Connect already has this exact version and build number. Raise the build number and try again."
        }
        if has("failed to load authkey") || has("(-43)") {
            return "The App Store Connect API key (.p8) couldn't be found. Choose the key again."
        }
        if has("not authorized") || has("authentication credentials") || has("401") || has("forbidden") {
            return "App Store Connect rejected the API key. Check the key, its Issuer ID, and that its role is App Manager."
        }
        if has("no suitable application") || has("no app ") || (has("cannot find") && has("app")) {
            return "There's no app record for this bundle id in App Store Connect yet. Create the app there first (My Apps → +)."
        }
        if has("90174") || (has("provisioning profile") && has("without")) {
            return "A target was signed without a provisioning profile."
        }
        if has("invalid code sign") || has("code signing") {
            return "Code signing was rejected — the certificate or a provisioning profile doesn't match what was built."
        }
        if has("asset validation") && has("icon") {
            return "An app icon is missing or the wrong size. Fix the icons in the asset catalog and rebuild."
        }
        return reason
    }

    /// The one line worth repeating out of altool's output.
    ///
    /// altool exits non-zero having already printed the cause, but that cause
    /// sits inside hundreds of lines of transfer chatter — so "Validation
    /// failed" on its own sends the reader back to search a log for the
    /// sentence the tool has already read. Apple's wording names the problem
    /// and its numeric code, which is also what makes it searchable.
    /// Whether altool's own output says it failed, whatever its exit status.
    ///
    /// `altool` exits **zero** after printing "VERIFY FAILED with 1 error" and
    /// refusing the package. Keying off the exit status alone therefore reads a
    /// rejected validation as a pass: the run went on to upload, the upload
    /// failed the same way and was read the same way, and the pipeline arrived
    /// at "waiting for the build to register" for a build App Store Connect had
    /// never accepted. A ship that reports success having delivered nothing is
    /// the one failure this tool must never produce, so the output is read as
    /// well — these banners are altool's own, printed only on refusal.
    private static func reportsFailure(inAltool output: String) -> Bool {
        let banners = [
            "VERIFY FAILED", "UPLOAD FAILED",
            "Failed to validate package", "Failed to upload package",
            // The machine-readable code Apple attaches to a refusal.
            "STATE_ERROR.",
        ]
        return banners.contains { output.contains($0) }
    }

    private static func reason(fromAltool output: String) -> String? {
        for line in output.split(separator: "\n") {
            var text = String(line)
            guard let marker = text.range(of: "ERROR: ") ?? text.range(of: "*** Error: ")
            else { continue }
            text = String(text[marker.upperBound...])

            // "[altool.1037A6DD0] " — a subsystem id, never useful.
            if text.hasPrefix("["), let close = text.range(of: "] ") {
                text = String(text[close.upperBound...])
            }
            // The exit status only repeats what the caller already knows.
            if text.hasPrefix("ExitFailure") { continue }
            // Apple appends the raw server body after the sentence; the
            // sentence is the part a person can act on.
            if let tail = text.range(of: "The server") { text = String(text[..<tail.lowerBound]) }

            text = text.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { return String(text.prefix(220)) }
        }
        return nil
    }

    private func upload(ipa: String) async throws {
        let result = await Shell.run("/usr/bin/xcrun", [
            "altool", "--upload-app", "-f", ipa, "-t", input.platform.altoolType,
            "--apiKey", input.keyID, "--apiIssuer", input.issuerID,
            "--p8-file-path", input.keyPath,
        ], environment: input.proxyEnvironment, onOutput: log)
        // Same as validate: altool exits zero on a refused upload, so its own
        // output decides.
        guard result.succeeded, !Self.reportsFailure(inAltool: result.output) else {
            if result.output.contains("Defaults.properties") {
                throw ShipError(Transporter.missingMessage)
            }
            throw ShipError(Self.humanize(
                Self.reason(fromAltool: result.output) ?? "Upload failed. See the log above."))
        }
    }
}

extension Pipeline.Input {
    /// Assemble the pipeline input straight from a saved profile.
    ///
    /// Both the simple and the advanced screen start a run the same way, so the
    /// mapping from a `ShipProfile` to what the pipeline consumes lives here
    /// once — otherwise the two paths drift and one of them quietly ships with,
    /// say, the proxy environment left off.
    @MainActor
    init(
        profile p: ShipProfile,
        configuration: Pipeline.Configuration,
        platform: ShipPlatform = .iOS,
        entitlementsByBundleID: [String: String],
    ) {
        self.init(
            projectPath: p.projectPath,
            scheme: p.scheme,
            configuration: configuration,
            platform: platform,
            bundleID: p.bundleID,
            extensionBundleIDs: p.extensionBundleIDs,
            keyPath: p.keyPath,
            keyID: p.keyID,
            issuerID: p.issuerID,
            marketingVersion: p.marketingVersion,
            buildNumber: p.buildNumber,
            entitlementsByBundleID: entitlementsByBundleID,
            proxyDictionary: p.proxy.sessionProxyDictionary,
            proxyEnvironment: p.proxy.toolEnvironment,
            proxyDescription: p.proxy.redactedDescription,
            identityPath: p.identityPath,
        )
    }
}

// MARK: - Upload tooling

/// Finds the App Store upload runtime, which is no longer Xcode's to provide.
///
/// Xcode 26 stopped bundling `iTMSTransporter`. What ships now is a shim: it
/// looks for a real one in a fixed set of places and, finding none, fails deep
/// inside its own machinery with "The file "Defaults.properties" couldn't be
/// opened because there is no such file." That names a resource of the missing
/// component rather than the component, so the one thing the message cannot
/// convey is that an app needs installing.
///
/// The tool answers it instead, and answers it *before* the build: this is a
/// file-existence question costing microseconds, and letting it surface at
/// validation spends a full archive, export and signing run to learn it.
enum Transporter {

    /// Where the runtime sits inside a bundle that carries one. Taken from the
    /// shim's own `CDTransporterSubPaths`, so this looks exactly where it does.
    private static let subPaths = [
        "Contents/itms/bin/iTMSTransporter",
        "Contents/SharedFrameworks/ContentDeliveryServices.framework/itms/bin/iTMSTransporter",
        "Contents/Frameworks/ContentDeliveryServices.framework/itms/bin/iTMSTransporter",
    ]

    /// Bundles that might carry it: Transporter.app wherever it was installed,
    /// and Xcode itself — versions before 26 bundle the runtime, and on those
    /// nothing needs installing and this check must not object.
    private static var bundles: [String] {
        var out = ["/Applications/Transporter.app"]
        if let home = ProcessInfo.processInfo.environment["HOME"] {
            out.append("\(home)/Applications/Transporter.app")
        }
        // Shell.developerDir points at <Xcode>/Contents/Developer.
        out.append((("\(Shell.developerDir)" as NSString)
            .deletingLastPathComponent as NSString).deletingLastPathComponent)
        return out
    }

    /// The runtime's path, or nil when this Mac has no uploader at all.
    static var path: String? {
        let fm = FileManager.default
        for bundle in bundles {
            for sub in subPaths {
                let candidate = (bundle as NSString).appendingPathComponent(sub)
                if fm.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        // Installed standalone rather than as an app bundle.
        let local = "/usr/local/itms/bin/iTMSTransporter"
        return fm.isExecutableFile(atPath: local) ? local : nil
    }

    static var isInstalled: Bool { path != nil }

    /// Said the same way wherever it is reported.
    static let missingMessage =
        "This Mac has no App Store uploader. Xcode 26 no longer includes one — xcrun altool "
        + "is only a shim to it — so uploading needs Apple's free Transporter app: "
        + "https://apps.apple.com/app/transporter/id1450874784 . Install it and deploy again. "
        + "Nothing else is wrong: “Build IPA only” works without it, and the build already made "
        + "is still valid."
}

// MARK: - Platform-specific shipping values

extension ShipPlatform {
    /// How xcodebuild names the platform in a destination — both in the
    /// `-destination` it is given and in the `{ platform:… }` lines it prints
    /// back when it cannot match one.
    var destinationName: String {
        switch self {
        case .iOS: "iOS"
        case .macOS, .macCatalyst: "macOS"
        }
    }

    /// How the platform appears in a target's `SUPPORTED_PLATFORMS`, which
    /// spells them as SDK names — "macosx", "iphoneos iphonesimulator".
    var supportedPlatformName: String {
        switch self {
        case .iOS: "iphoneos"
        case .macOS, .macCatalyst: "macosx"
        }
    }

    /// The `-destination` an archive is built for.
    ///
    /// Catalyst names the variant explicitly. A scheme whose only Mac flavour
    /// *is* Catalyst builds it from the bare macOS destination anyway, but one
    /// that can build both would silently archive the native Mac app instead —
    /// and the failure lands minutes later at export, on a profile mismatch
    /// that says nothing about the destination.
    var archiveDestination: String {
        switch self {
        case .iOS, .macOS: "generic/platform=\(destinationName)"
        case .macCatalyst: "generic/platform=macOS,variant=Mac Catalyst"
        }
    }

    /// `altool`'s `-t` on validate and upload.
    var altoolType: String {
        switch self {
        case .iOS: "ios"
        case .macOS, .macCatalyst: "macos"
        }
    }

    /// What `-exportArchive` produces for the App Store: an `.ipa` on iOS, a
    /// signed installer package on macOS and Catalyst alike.
    func artifactSuffix(_ configuration: Pipeline.Configuration) -> String {
        switch self {
        case .iOS: ".ipa"
        // A development export of a Mac app is the `.app` itself: there is no
        // package, because a development build is run rather than submitted.
        case .macOS, .macCatalyst: configuration == .release ? ".pkg" : ".app"
        }
    }

    /// App ID platform on the Developer portal. A Catalyst app is provisioned
    /// against a Mac App ID, under the same identifier the iOS app uses unless
    /// the target derives a `maccatalyst.`-prefixed one.
    var bundleIDPlatform: String {
        switch self {
        case .iOS: "IOS"
        case .macOS, .macCatalyst: "MAC_OS"
        }
    }

    /// Platform as App Store Connect names it, for filtering versions and
    /// builds. Spelled the same as `bundleIDPlatform` and kept separate anyway:
    /// they are two different Apple enums that happen to agree today, and the
    /// portal's also has `UNIVERSAL`, which App Store Connect has no idea about.
    var storePlatform: String {
        switch self {
        case .iOS: "IOS"
        case .macOS, .macCatalyst: "MAC_OS"
        }
    }

    /// `kind` in an iTunes lookup result — how the public store says which
    /// platform a listing is for.
    var storeKind: String {
        switch self {
        case .iOS: "software"
        case .macOS, .macCatalyst: "mac-software"
        }
    }

    /// A Mac App Store package is signed by an installer certificate the app
    /// build never touches; iOS has no equivalent. Catalyst ships the same
    /// `.pkg` and needs the same identity.
    ///
    /// Release only. A development run exports no package, so asking Apple for
    /// an installer certificate there spends one of the account's two against
    /// something nothing will sign.
    func needsInstallerCertificate(_ configuration: Pipeline.Configuration) -> Bool {
        self != .iOS && configuration == .release
    }

    /// Whether the shipped bundle is a Mac one: `X.app/Contents`, a `.pkg`
    /// signed by an installer identity, and an `LSApplicationCategoryType` the
    /// upload refuses to go without. True for Catalyst, which is a Mac app in
    /// every respect that reaches this pipeline.
    var isMacBundle: Bool { self != .iOS }

    /// The App Store provisioning profile type for a configuration.
    ///
    /// Catalyst has its own pair. Handing export a `MAC_APP_STORE` profile for
    /// a Catalyst archive fails with "is not a Mac Catalyst App Store profile",
    /// after the archive, the certificates and the App ID have all been made.
    func profileType(_ configuration: Pipeline.Configuration) -> String {
        switch (self, configuration) {
        case (.iOS, .release): "IOS_APP_STORE"
        case (.iOS, .debug): "IOS_APP_DEVELOPMENT"
        case (.macOS, .release): "MAC_APP_STORE"
        case (.macOS, .debug): "MAC_APP_DEVELOPMENT"
        case (.macCatalyst, .release): "MAC_CATALYST_APP_STORE"
        case (.macCatalyst, .debug): "MAC_CATALYST_APP_DEVELOPMENT"
        }
    }
}
