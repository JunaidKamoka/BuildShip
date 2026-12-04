# Ship

A small macOS app that archives, signs, validates and uploads an iOS build
using **only an App Store Connect API key**.

## Why it exists

Shipping an iOS app normally means signing an Apple ID into Xcode. For a
contractor that is a problem: Apple flags Apple IDs signed in across shared
hardware, and an account owner who is careful about that will not hand over a
login — nor should they.

An App Store Connect API key solves it. It is a JWT credential, not a login.
Nothing signs in, no Apple ID touches the machine, and the owner can revoke it
in one click. This app does the whole pipeline with one.

## What "nothing local" means here

The constraint is enforced, not merely intended:

| Concern | How it is handled |
|---|---|
| Apple ID | Never used. Every signing asset comes from the API key |
| Signing identity | Imported into a **temporary keychain created per run and deleted afterwards**, never the login keychain |
| Certificate private key | Generated locally per run, discarded with the temp directory. Apple only ever sees the CSR's public half |
| `xcode-select` | Untouched. `DEVELOPER_DIR` is set per process instead, so nothing system-wide changes |
| The `.p8` file | Never copied or stored. Only its *path* is remembered; the file is read at the moment a token is signed |
| Default keychain | Untouched. The temp keychain is appended to the search list, not made default |

The temp keychain is removed on every exit path, including a failed build — so
a broken archive does not leave someone else's distribution certificate sitting
on your machine.

## Setup

Fill in the form once; it is remembered.

- **Xcode project** — your `.xcodeproj`
- **Scheme** — the shared scheme to build
- **Bundle ID** — the app's identifier
- **Extension bundle IDs** — optional, comma separated. Each app extension
  needs its own App ID and profile; omitting them fails at export with "No
  profiles for …"
- **API key (.p8)** — from App Store Connect → Users and Access → Integrations
- **Key ID / Issuer ID** — shown on the same page. The Key ID is filled in
  automatically from the conventional `AuthKey_XXXXXXXXXX.p8` filename

The key needs the **App Manager** role. Admin is not required — despite
appearances, App Manager can create both distribution certificates and App
Store profiles through the API.

## Using it

**Build IPA** archives, signs and exports, then reveals the `.ipa` in Finder.
Works for Debug or Release.

**Build & Upload** does the same, then validates and uploads. Release only —
a Debug build is signed for devices and App Store Connect rejects it.

Validation always runs before upload, because an upload permanently consumes a
build number. Each upload needs a build number higher than the last.

Either way the finished build is kept in `~/Developer/MailBoxShip`, filed by
scheme and configuration and named with the version, build and time. When a run
ends the screen says what it produced and how big it is, with **Show in Finder**,
**Copy Path** and **All Builds** beside it — an uploaded build is still the one
you will want to hand over or archive. **Builds** in the title bar opens the
same folder at any time, including before anything has been run.

## Several apps at once

Each profile has its own run, so starting one no longer locks the list: pick
another profile and start that too. The profile list shows a spinner, a clock
(queued), a tick or a cross beside each app, and the **Activity** panel (foot
of the sidebar; "Other apps" on the simple screen) lists every app started this
session with its stage and progress — click one to open it. The Dock icon
shows how many are building.

**Ship many** (title bar; "Deploy several apps…" under Deploy on the simple
screen) ticks several apps and starts them together.
At most three build side by side by default (adjustable 1–6 in the same
sheet); the rest queue and start as slots free up. Each run reads its own
project when its turn comes, exactly as its own Deploy button would.

Archives, uploads and validation run in parallel. Two steps take turns, on
purpose: **signing** (a few seconds per app — two runs on one account hold the
same certificate, and `codesign` must never see two copies of it), and
**minting a certificate** per account, so parallel runs reuse one identity
instead of revoking each other's at Apple's cap.

## iPhone, iPad and Mac versions

iPad is not a separate platform — an iOS build runs on whatever
`TARGETED_DEVICE_FAMILY` names, shown beside the platform as
"iPhone + iPad".

An app's versions show as tabs under its name — **Versions: iOS · macOS** —
and sit together in the list, the extra ones indented. For the Mac version of
an app, use **+ Add → macOS version** (or Mac Catalyst) on that strip. That
makes a second profile, "App · macOS", pinned to that platform and pointed at
the scheme that builds it: the same scheme when the
target is multiplatform, a sibling scheme with the same bundle id (universal
purchase), or any scheme in the project that builds for the Mac. Key, issuer,
signing identity and review details carry over; build numbers do not, since
they are counted per platform. If the Mac app lives in another project, choose
that project on the new profile. Ship both from **Ship many**.

## Things that will bite you

**The app record must already exist** in App Store Connect. The API cannot
create one; that is a web-UI step for the account owner.

**Push must be enabled on the App ID.** The tool enables it automatically
before requesting the profile, because a profile issued from an App ID without
push silently omits `aps-environment` — the build uploads fine and push is
simply dead, with nothing to explain why.

**Capabilities come from your entitlements file — and from the App ID.**
Whatever the target's `.entitlements` declares is turned on for the App ID
before the profile is issued, because a profile inherits capabilities at
creation and enabling one afterwards does nothing for it. Each one is reported
individually; a capability Apple refuses is named, not glossed over.

The reverse also happens, which matters for a target that has no entitlements
file at all. A capability enabled on the App ID lands in the profile, but the
profile only grants permission — the binary still has to claim the entitlement,
and a target that never got a file claims nothing. Sign in with Apple is then
enabled, the profile carries it, the build uploads cleanly, and the button
fails on device with nothing to explain why. So capabilities that name nothing
outside the app — Sign in with Apple, push, App Attest, Game Center and the
like — are adopted from the profile, with the profile's own values, and each
one is named in the log. App groups, iCloud containers and associated domains
are not: those name specific external resources, and claiming a team's whole
list because the profile carries it would sign the app for things it has no
business claiming.

**A Mac build needs sandbox entitlements an iOS build never did.** On iOS,
printing needs nothing and a usage description is enough for the camera or
photos. Sandboxed on the Mac, each is refused without its entitlement: printing
shows "This application does not support printing", the camera stays black.
Mac entitlements are read for the platform being shipped, so a
`CODE_SIGN_ENTITLEMENTS[sdk=macosx*]` file is found. On top of whatever the
project declares, a Release Mac build gets the sandbox, network client,
user-selected files and printing, plus the entitlement for every usage
description its Info.plist carries (camera, microphone, photos, contacts,
calendars, location, Bluetooth). Keys the project mentions, including a
deliberate `false`, are left as written. Every addition is named in the log.

**The shipped artifact is checked, not just the archive.** After export
re-signs the app, the `.pkg` or `.ipa` is unpacked and each bundle's
entitlements are read back. If any declared key is missing, the run stops
before validation, so nothing is uploaded.

**Automatic signing does not work with an API key.** Xcode's *cloud signing*
service refuses these keys with "Cloud signing permission error", which reads
like a permissions problem with the key itself. It is not — the same key can
create the certificate and profiles directly. This tool always signs manually
for that reason.

**A new certificate is issued per run.** An existing certificate on the account
is useless without its private key, which lives on whichever machine created
it. Distribution certificate slots are limited, so revoke stale ones in the
developer portal occasionally.

## Building it

```
xcodegen generate
xcodebuild -project MailBoxShip.xcodeproj -scheme MailBoxShip -configuration Release build
```

Universal (arm64 + x86_64) and ad-hoc signed — it deliberately has no identity
of its own, since giving a tool that manages someone else's signing assets an
account of its own would be the exact coupling it exists to avoid.
