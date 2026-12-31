# Keyline

Search clipboard history, snippets, Google Drive, Fastmail, Calendar, Contacts and Reminders from one field on Mac and iPhone. Type a snippet alias, part of a clip or a file name. **Return** copies a clip or snippet and opens an account result. Choose **Clipboard** or **Snippets** for a strictly local search. The empty All view keeps clip contents out of sight.

## Run an action

Select a result and tap the wand or press **⌘K**. Type a verb like **summarize**, **uppercase**, **schedule tomorrow at 9**, **email**, **append** or **translate**. The same menu is available in a clip’s preview. Use **Manage actions** to save a text template or a named Shortcut on this device.

- Actions use the selected text, or the title and available public link for an account result. A summary extracts sentences from that input. Keyline doesn’t download the underlying document to summarize it.
- Review drafts, file changes and Shortcut inputs before confirming. Append supports existing UTF-8 text and Markdown files up to 8 MB including the addition. System translation is available from iOS 17.4 and macOS 14.4. Earlier versions offer a Shortcut named Translate.
- **Shift+Return** opens Quick Look for account items. **Tab** lets you choose an action or a person. For clips and snippets both keys open the action menu.

## Clipboard and keyboard

Open the clipboard beside Settings. Search by content, title, type or source. Pin an item, put it on a named board, edit it, drag it out, copy plain text, combine a selection or queue items for reuse. Right-click or hold a web result in the launcher to save its link. No account is required.

Saved screenshots and images are searchable after on-device text recognition. Open a clip to copy its text, a detected date, phone number, street address or likely tracking number. **Clean link** offers a copy without common advertising parameters. The original stays intact. Review the proposed URL before sharing it.

- **Mac** — Enable automatic capture in Clipboard Settings. Press **⌃⌥V** from another app to search, then **Return** to copy and return. Press **⌘V** in the destination or enable **Paste directly from Quick Clips** and allow Accessibility access. **⇧Return** requests plain text. **⌥Return** takes the next queued clip. Enable **⌃⌥⇧V** for a global queue shortcut. If Keyline cannot confirm the target and permission, paste manually. If the shortcut is taken, use **Clipboard → Quick Clips**. **⇧⌘V** opens full history in Keyline.
- **iPhone and iPad** — Hold the app icon for Clipboard History, Search, Scan Document or New Text Item. Use Paste, **Save to Keyline** in the share sheet, or a Shortcut with **Get Clipboard → Save Text to Keyline**. A shared item appears when you next open Keyline. Scanning recognizes text on device.
- **Keyboard** — In **Settings → General → Keyboard → Keyboards → Add New Keyboard**, choose **Keyline**. Leave Full Access off. In Keyline, open **Clipboard → Keyboard**. Type an alias in the keyboard and tap the result to insert it. Enable history and queue sharing separately under Clipboard Settings. **Paste Next** inserts eligible queued text for ten minutes. The keyboard has its own position, which resets if iOS restarts it. [Setup, import and privacy](KeyboardKit/README.md).
- **Upgrading from Keyline Keyboard** — Install Keyline on the same phone first. Verify your existing snippets and pins in the new library before removing the standalone app. Both builds use the original protected catalog. A keyboard with the new name must be enabled separately.
- **Sync** — Choose the same private folder on both devices in **Clipboard Settings → Sync Across Devices**. Pins and boards sync when connected. Opt into recent history, saved snippets and links, or launcher settings separately on each device. Synced launcher choices include assigned abbreviations, favorites and the destination suggestion setting. Sign-ins, capture options and learned searches stay local. **Sync Now** retries changes after reconnecting. Folder delivery can take time. History deletion and expiry can propagate across devices. Configure retention on each device before enabling history sync.

## Connect an account

Open Settings on each device. Connect only what you use.

| Source | Setup | What you can find |
| --- | --- | --- |
| Google Drive | **Sign in with Google** and grant read-only metadata access. | File and folder names in My Drive and shared drives. Browse folders or open the original in Drive. |
| Fastmail | Paste a read-only JMAP token from [Fastmail’s API token settings](https://app.fastmail.com/settings/security/tokens). | Recent subjects and older mail across folders. Quick Look fetches plain text without marking a message read. |
| Calendar | Allow Calendar access. | Events from the past 90 days through the next year. |
| Contacts | Allow Contacts access. | People and their email addresses for drafts. |
| Reminders | Allow Reminders access. | Unfinished tasks in account lists. |

Apple’s services provide the accounts you’ve already added in system settings. Use the same accounts on both devices. Keyline includes CalDAV, iCloud and Exchange calendars and reminder lists, plus CardDAV and Exchange contacts. Device-only stores, subscribed calendars and birthday calendars are excluded. Availability depends on what each device has synced and which records you’ve allowed it to share.

Sign-ins made with Keyline 0.6.1 or newer use the system browser and Keychain. If you last signed in with an older version, sign in once more. Keyline checks the Drive owner before reusing an index.

### Find something right away

- **All** starts with the titles already available on the device. Select **Google Drive** or **Fastmail** to check online from two characters, even if the first refresh hasn’t finished or you already have a result. If there are no saved matches, use the online search button below the search field. **More from Fastmail** fetches another page of older matches.
- To automate those checks, switch on **Search online from All** for each account you choose. This sends title queries to that service after a short pause. Opening a search link keeps the incoming query on the device.
- Switch **Titles** to **Full Text** for text indexed by Google or Fastmail and additional record details. In All, this explicitly searches connected services. Use **⇧⌘F** on Mac to switch back.
- Keyline saves a title index for Drive and encrypts up to 1,000 recent Fastmail headers. Credentials stay in Keychain. Disconnecting removes that service’s saved index from Keyline on this device. Your account and its contents stay intact.

### Use a result

Select a Drive document, press **Tab** and type a person’s name to start an email with its link. Try **New reminder** on a message or **New event** on a contact. Keyline shows compatible actions and lets you review a draft before saving. Events and reminders require a writable account calendar or list. Use **Back** to go up one step or **Escape** to return to your search. On iPhone, tap the action arrow and use **Cancel**.

**Quick Look** shows file information for Drive. Use **Open** to read the actual file. Fastmail previews contain plain text and attachment names, with a shorter preview for long or HTML-only messages. Keyline doesn’t download attachments. It removes the temporary preview when you close it and checks for interrupted previews at launch.

Return or a tap looks up the selected record again using its local identifier. For recurring events, Keyline checks the occurrence and start time. On iPhone, Apple’s contact and event cards open inside Keyline. On Mac, Keyline targets the specific item in Contacts or Calendar. Both platforms try to open the individual reminder in Reminders. Some Apple app links depend on the OS version. If the OS declines a link, Keyline uses Quick Look. If the OS accepts a link but opens a different view, use **Shift+Enter** or the eye to check the exact item. Keyline leaves existing records unchanged.

On Mac, press Control–Space to show and hide Keyline. If macOS reserves that combination, Keyline tries Option–Space. Change the shortcut in **Settings → General**. On iPhone you can launch **Open Keyline Search** from the Action button or use `keyline://search`. These open Keyline’s search field.

## Assign an abbreviation

Right-click a result on Mac or touch and hold it on iPhone. Choose **Add to Favorites** to keep it near the top of an empty search. An empty **All** search shows available favorites first, then recent opens, then other matches learned from title searches in All. The recent list keeps up to 32 distinct items opened in title search. Type to search everything or choose a filter to browse its index.

Choose **Assign abbreviation…** in title search and enter a shortcut such as `qp`. The letters can be unrelated to the title. Use **All** for a shortcut across sources, or assign one in a specific filter to override it there. **Use for this abbreviation** assigns the current query.

For automatic matches, opening a different result three consecutive times with the same title query retrains the abbreviation during that session. Explicit assignments stay in place. Four-letter words also tolerate one adjacent swap.

If a saved result or a file you selected with the arrow keys disappears during a refresh, Keyline leaves the selection empty. If it comes back, Keyline selects it again. Tap another result or select it with an arrow key. Choose **Forget abbreviation** to clear the assignment and keep the item’s open count. You can also forget an available match from its context menu.

**Settings → General → Clear search history** resets favorites, recents, abbreviations and action suggestions on this device.

## Upgrading an existing installation

Both platforms search five account sources and two local collections. Keyline no longer reads local files, Spotlight, Apple Mail, iCloud Mail, Safari, apps or shortcut lists. The old file index and account sync are retired. Separate local indexes let you search a new clip without rebuilding the account indexes. Saved shortcuts to removed sources stop appearing. You can still share an account result from Keyline. Your original files, messages and Apple records stay where they are.

The Mac updaters in 0.11 and 0.12 sign the first automatic upgrade with the previous sandbox permissions. The new app has no readers for those retired sources. To apply the smaller permission set right away, use the new direct installer over your existing direct installation. TestFlight uses its own signed permissions.

## Downloads

| Device | [Latest release](https://github.com/dpinney/keyline/releases/latest) |
| --- | --- |
| Mac | [Keyline-Mac-Installer.zip](https://github.com/dpinney/keyline/releases/latest/download/Keyline-Mac-Installer.zip) — open **Install Keyline** once to enable automatic updates. |
| iPhone | [Keyline-iPhone-Installer.zip](https://github.com/dpinney/keyline/releases/latest/download/Keyline-iPhone-Installer.zip) — open this installer on your Mac. It signs and installs Keyline using Xcode. |

Both ZIPs run on Apple silicon Macs with macOS 14 or later. Each [release](https://github.com/dpinney/keyline/releases) also includes a SHA-256 checksum list and an unsigned IPA for use with an iOS signing tool. The IPA cannot be installed directly from Files.

## Install on Mac

1. Download [Keyline-Mac-Installer.zip](https://github.com/dpinney/keyline/releases/latest/download/Keyline-Mac-Installer.zip), unzip it, open **Install Keyline** and choose **Install and Open**. This also upgrades earlier ad hoc installations. You need write access to Applications. Keep the app at `/Applications/Keyline.app`.
2. Allow Keychain access if prompted. The installer creates a dedicated, non-exportable **Keyline Local Signing** key in your login Keychain. This is a local signature. Apple has not notarized the download. macOS may require approval in **System Settings → Privacy & Security** or ask for permissions again after the first change of signer.
3. Keyline 0.10.0 and later check public releases without GitHub credentials. Earlier versions still need their original login for the upgrade. If that fails, run the Mac installer above. Revoke any obsolete update token on GitHub.

### Automatic Mac updates

**If an update fails**, open **Settings → General → Updates** to check the status. Use **Check for Updates…** for details. For a manual upgrade, quit Keyline, download [Keyline-Mac-Installer.zip](https://github.com/dpinney/keyline/releases/latest/download/Keyline-Mac-Installer.zip) and run **Install Keyline** over your existing copy. Leave the app, the Keychain signing key and the Updates folder in place. If the original key is missing, restore it before trying again.

After installation, Keyline checks daily while running. It waits for the launcher to be hidden with no open sheet. It retries interrupted downloads up to twice, rechecking the entire ZIP. If GitHub is still publishing the release, it checks again after five minutes. An interrupted download or a temporarily unavailable login Keychain gets another check after 15 minutes. Updates shows the earliest time for the next automatic check. An update is prepared in the background. If you return to Keyline before it can quit, the restart is deferred. **Keyline → Check for Updates…** checks immediately and asks before restarting. **Settings → General → Updates** shows status and lets you disable automatic installation.

The launcher stays sandboxed. Its separate update helper verifies the public GitHub release, commit, successful main-branch build, archive length and SHA-256 against the build record. This trusts GitHub and the maintainers of dpinney/keyline. Your signing key stays on the Mac. The helper signs the new copy with the original certificate, verifies both signing requirements and the app sandbox, then swaps the bundles atomically. If the original key is missing it stops. There is no login item or persistent background service.

If the new app exits during startup, the helper restores the previous copy and skips that version during automatic checks. It leaves a running app in place if startup cannot be confirmed. To recover manually, quit Keyline, open `~/Library/Application Support/Keyline/Updates/` in Finder, unzip `Previous-Update.zip` and restore the app to Applications. Keep the identity file and signing key. The separate `Keyline-macOS-arm64.zip` on GitHub is an ad hoc build for testing. Dropping it over a locally signed installation will replace that signature.

## Install on iPhone

Unzip the iPhone installer on your Mac and open **Keyline iPhone Installer**. This Mac utility is signed locally and isn’t notarized. macOS may ask for approval in System Settings → Privacy & Security.

1. **First install.** Open Xcode 16 or newer and sign in with your Apple account. Use an Xcode version that supports your iPhone. Connect by cable, unlock the phone, trust the Mac, pair in Xcode and enable Developer Mode on the phone.
2. **Click Install on iPhone.** Choose a phone or team if prompted. If a team is missing, click **Open Xcode Project**, select the Keyline target and choose your team under **Signing & Capabilities**. Save, return to the installer and click **Try Again**. If your team cannot register the default bundle ID, choose an available one that also matches your Google OAuth client.
3. **Refresh.** Reopen the same installer and click **Install on iPhone** again. For a new version, download the new installer. Keep the same team and bundle ID to update the existing app. The installer remembers these identifiers locally when it can read the profile. Xcode handles credentials. The installer shows the profile’s actual expiry when available. Apple’s [free Personal Team profiles](https://developer.apple.com/help/account/basics/about-your-developer-account/) expire after seven days. There is no background service.

This version’s extensions need a team with App Groups support. If you sign a fork, replace the group identifier in the app, keyboard, share extension, and their entitlements with your own. The installer includes the complete project. Both apps use only Apple frameworks and the Swift standard library. For a source checkout, run `bash script/install_iphone.sh` from the repository. Use `--team ABCDE12345` or `--device IPHONE_UDID` if needed. The unsigned app in CI needs Apple signing before it can run on a phone.

## TestFlight on Mac and iPhone

Internal testers can use the native Mac and iPhone builds in Apple’s TestFlight app. On Mac, choose one installation at a time. The TestFlight app keeps the hotkey and updates through TestFlight. The [direct Mac installer](#install-on-mac) updates from GitHub. Switching signatures may require signing in again and granting access to Apple data again.

### Set up internal testing

TestFlight needs an active [Apple Developer Program membership](https://developer.apple.com/programs/whats-included/). Use the same team and bundle ID for every update. The GitHub build uses `org.pinney.keyline`. Check that your team controls this [explicit App ID](https://developer.apple.com/help/account/identifiers/register-an-app-id/) and has a matching [iOS app record](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/). If the app name is taken, choose an available name in App Store Connect. For native Mac distribution, add the macOS platform to the matching app record.

**First upload from Xcode.** This route keeps Apple credentials off GitHub. In Xcode, sign in under Settings → Accounts. Open `Keyline.xcodeproj`, select the Keyline target and choose your paid team in Signing & Capabilities with automatic signing enabled. Select the Keyline scheme and Any iOS Device (arm64). Choose Product → Archive, then Distribute App → TestFlight Internal Only. Review the details and upload. Xcode can help register the ID and create the app record if needed.

**Install and update.** In [App Store Connect](https://appstoreconnect.apple.com/apps), select Keyline → TestFlight. Under [Internal Testing](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/), create a group, enable automatic distribution if desired and add yourself. Add the processed build if needed. On each device, install TestFlight, accept the invitation and turn on Automatic Updates for Keyline. Each build expires after 90 days.

**Export compliance.** Keyline uses Apple CryptoKit to encrypt recent Fastmail headers. The developer confirmed the exemption for the current use of Apple’s system encryption. The archive check verifies that `ITSAppUsesNonExemptEncryption` is set to `false`. Revisit this declaration if Keyline or a dependency changes how it encrypts data, and complete any further questions from Apple.

#### Optional uploads from GitHub-hosted Macs

Use this route to sign and upload without Xcode on your Mac. The app record must already exist. Simulator and pull request checks work without any Apple credentials.

1. In the repository’s Settings → Environments, create `testflight`. Restrict deployments to the `main` branch and enable approval where available. Keep the private key in this environment only. If branch restrictions are unavailable, use the Xcode route to keep credentials local.
2. Use a dedicated [App Store Connect team API key](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/) with upload and [cloud signing](https://developer.apple.com/help/account/certificates/cloud-managed-certificates/) access. Team keys apply across the account’s apps. Review the role before granting access. Save the original .p8 securely, outside the checkout. Apple permits one download.
3. In the `testflight` environment set variables `APPLE_TEAM_ID` ([Team ID](https://developer.apple.com/help/account/keys/get-team-id/)), `ASC_ISSUER_ID` and `ASC_KEY_ID`. Set the environment **secret** `ASC_PRIVATE_KEY` to the entire text of the .p8, including its header and footer. Never commit it or paste it into a workflow input.
4. Once the full release run on the intended `main` commit passes, request an upload. For iPhone, run [Build](https://github.com/dpinney/keyline/actions/workflows/build.yml) with only **Upload to internal TestFlight** selected. For Mac, run [Native Mac TestFlight](https://github.com/dpinney/keyline/actions/workflows/mac-testflight.yml) and select the upload option. Approve the deployment if prompted.

Each upload checks the original workflow, successful platform tests, commit, Google configuration and SHA-256 of the archive. Both archives include symbols and expire after seven days. The Mac upload requires the tested Mac archive and successful update rehearsal. The iPhone workflow can build and retest if an eligible archive is unavailable. An unfinished or failed main build blocks upload.

Only the protected signing step receives Apple credentials. Xcode manages the build number and limits distribution to internal testers. The Mac archive has the app sandbox and omits the GitHub updater. The iPhone archive uses only the app’s Keychain group.

**Check distribution.** A successful upload can still be waiting for Apple processing or export compliance. On `main`, select only **Only check Keyline’s internal TestFlight status** in the Build workflow. The read-only job lists the platform, recent Keyline versions, build numbers, processing and internal testing states. It cannot assign testers, declare compliance or upload an app. A non-main run of this option tests the reader with fixtures and skips Apple access.

For an existing [Xcode Cloud](https://developer.apple.com/documentation/xcode/configuring-your-first-xcode-cloud-workflow) setup, Apple also supports a [TestFlight post-action](https://developer.apple.com/documentation/xcode/distributing-your-xcode-cloud-builds-through-testflight). Check which builds are assigned to your group in App Store Connect.

## Development

Open `Keyline.xcodeproj` in Xcode 16 or newer. Choose **My Mac** or an iPhone simulator and Run. Keyline supports macOS 14 and iOS 17 or later. A local Mac build runs with **Sign to Run Locally**. A physical iPhone needs your Apple signing team.

### Developer configuration

Developers can override the default public iOS client ID with the `KEYLINE_GOOGLE_CLIENT_ID` repository variable or use `Configuration/Local.xcconfig` for a local build. GitHub Actions generates the callback scheme and verifies both values in built apps. Keep credentials out of both settings.

[Google Sign-In setup](https://developers.google.com/identity/sign-in/ios/start-integrating) · [Drive API scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth) · [Google token expiration](https://developers.google.com/identity/protocols/oauth2#expiration)

### Keep Mac and iPhone builds fast and inexpensive

1. **Start on Linux.** Pull requests and pushes to `main` with a version already tagged on another commit run the release-script tests, portable Swift tests and Apple source syntax checks. A green Linux check does not verify Apple frameworks or UI. Feature branch pushes without an open PR use no runners.
2. **Check the app only when needed.** Run [Quick Mac and iPhone check](.github/workflows/quick-apple.yml) on the feature branch. One GitHub-hosted Mac builds Debug, runs the Mac launcher with simulated Drive and Fastmail accounts, and exercises the iPhone UI on one disposable simulator. Screenshots and the Mac icon are retained for two days. The job stops after 48 minutes and never publishes. Add `-f installers=true` only for installer or icon work.

   ```sh
   gh workflow run quick-apple.yml --ref "$(git branch --show-current)"
   ```

3. **Batch changes for release.** Bump both version settings once when ready to ship. A push to `main` with an untagged version runs the full Mac, signed update, installer and two-profile iPhone suite before publishing. Tag pushes and release events also request full checks. For a full pre-merge rehearsal, explicitly run `build.yml` on a feature branch with all options unchecked. That costs another full run.
4. **Reuse both tested archives.** Run the internal TestFlight uploads on the same main commit. Verify each upload identifies the original build run. The Mac archive and direct download share the same compiled executable. The iPhone upload can run on one Mac without repeating the three simulator jobs.

Check the failed job and logs before retrying. Avoid rerunning a passing suite. A rerun with multiple attempts invalidates automatic archive reuse. Keep budgets intact and report expected runner costs before expensive retries.

### Search and release checks

Run `swift test` for the portable search engine and mocked Drive integration. On a Mac, `./script/build_and_run.sh` builds and opens the app. The Mac tests also check Fastmail, Google authorization and Apple store eligibility. Run `python3 -m unittest discover -s script/tests` for release tooling. Keep personal records and service credentials out of fixtures and CI logs.

[The benchmark](script/benchmark_search.swift) checks ranking on 50,000 titles, repeated lookups and late results. The Debug launcher measures seven edits from the input binding through SwiftUI’s list update. The [reliability suite](UITests/SearchReliability.swift) runs against 100,000 synthetic titles in the optimized Mac benchmark and the iPhone Release test runner. It checks results, late online titles, repeated subjects, renames, stale matches and isolation of Full Text. These timings exclude remote requests and physical keyboard and display latency.

To ship a new release, increment `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in both app configurations in `Keyline.xcodeproj/project.pbxproj`. Put optional release notes in `release-notes/X.Y.Z.md`. Push to `main`. After the Mac, installer and iPhone jobs pass, GitHub Actions creates a `vX.Y.Z` tag on the tested commit and publishes the downloads. Subsequent pushes at the same version leave the release intact. For intermediate downloads, explicitly run the full workflow on a feature branch and use the [Actions artifacts](https://github.com/dpinney/keyline/actions/workflows/build.yml). Keep the generated Verified build link in the release notes. The updater accepts releases created by the successful push workflow on main. Manually tagged or uploaded builds remain manual downloads.

### Test iPhone changes on GitHub

Apple requires the iOS 27 SDK or later for uploads starting in April 2027 (ITMS-90725). Use GitHub’s [Xcode 27 image](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md) for the iPhone archive, simulator tests and TestFlight export. The workflow checks the SDK recorded in the archive before signing. Keyline still supports iOS 17 and later.

In [GitHub Actions](https://github.com/dpinney/keyline/actions/workflows/build.yml), choose **Run workflow**, select the branch and enable **Test the iPhone app and installer without publishing**. From a pushed branch, you can also run the workflow with the GitHub CLI.

```sh
gh workflow run build.yml --ref "$(git branch --show-current)" -f iphone_only=true
```

GitHub-hosted Macs build the installer, archive the Release app and compile the UI test runner for iPhoneOS without signing. They check the search shortcut, URL scheme and privacy manifest in the packaged app. Each simulator starts clean. The logs list the exact model and iOS version. Download the three **Keyline-iPhone-Simulator** artifacts to review screenshots.

Debug tests exercise setup, immediate typing, permission handling, the search intent, Drive changes and online queries, Fastmail archive paging and previews, compatible actions and search links. A second pass on a disposable simulator grants Contacts, Calendar and Reminders access, creates test records, then relaunches to check them. Only the Debug test fixture can use the simulator’s device-only stores. A compact simulator runs the unmodified Release app. Each simulator is deleted after the job.

Use a signed device to check physical shortcuts, service sign-in, synchronization of real accounts, system permissions and handoff to other apps.
