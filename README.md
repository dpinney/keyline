# Keyline

Keyline is a keyboard-first launcher for iPhone and Mac. Type a title or initials, then press **Return** to open the result or **Tab** to choose what to do with it. On iPhone, tap the result or use the arrow above the keyboard.

Try a contact → **New event**, a message → **New reminder**, or a document → a recipient. The original item stays visible while you search for a destination. [See how Tab works](#browse-and-use-actions).

These instructions describe the source tree. The latest published downloads may predate changes here.

## Downloads

| Device | [Latest release](https://github.com/dpinney/keyline/releases/latest) |
| --- | --- |
| Mac | [Keyline-Mac-Installer.zip](https://github.com/dpinney/keyline/releases/latest/download/Keyline-Mac-Installer.zip) — open **Install Keyline** once to enable automatic updates. |
| iPhone | [Keyline-iPhone-Installer.zip](https://github.com/dpinney/keyline/releases/latest/download/Keyline-iPhone-Installer.zip) — open this installer on your Mac. It signs and installs Keyline using Xcode. |

Both ZIPs run on Apple silicon Macs with macOS 14 or later. Each [release](https://github.com/dpinney/keyline/releases) also includes a SHA-256 checksum list and an unsigned IPA for use with an iOS signing tool. The IPA cannot be installed directly from Files.

## Install on Mac

1. Download [Keyline-Mac-Installer.zip](https://github.com/dpinney/keyline/releases/latest/download/Keyline-Mac-Installer.zip), unzip it, open **Install Keyline** and choose **Install and Open**. This also upgrades earlier ad hoc installations. You need write access to Applications. Keep the app at `/Applications/Keyline.app`.
2. Allow Keychain access if prompted. The installer creates a dedicated, non-exportable **Keyline Local Signing** key in your login Keychain. This is a local signature. Apple has not notarized the download. macOS may require approval in **System Settings → Privacy & Security** or ask for permissions again after the first change of signer.
3. Keyline 0.10.0 and later check public releases without GitHub credentials. Earlier versions still need their original login for the upgrade. If that fails, run the Mac installer above. **Settings → Updates → Remove old update token** removes the saved token from this Mac. Revoke an obsolete token separately on GitHub.

### Automatic Mac updates

**If an update fails**, open **Settings → Updates** to check the status. Use **Check for Updates…** for details. For a manual upgrade, quit Keyline, download [Keyline-Mac-Installer.zip](https://github.com/dpinney/keyline/releases/latest/download/Keyline-Mac-Installer.zip) and run **Install Keyline** over your existing copy. Leave the app, the Keychain signing key and the Updates folder in place. If the original key is missing, restore it before trying again.

After installation, Keyline checks daily while running. It waits for the launcher to be hidden with no open sheet. It retries interrupted downloads up to twice, rechecking the entire ZIP. If GitHub is still publishing the release, it checks again after five minutes. An interrupted download or a temporarily unavailable login Keychain gets another check after 15 minutes. Updates shows the earliest time for the next automatic check. An update is prepared in the background. If you return to Keyline before it can quit, the restart is deferred. **Keyline → Check for Updates…** checks immediately and asks before restarting. **Settings → Updates** shows status and lets you disable automatic installation.

The launcher stays sandboxed. Its separate update helper verifies the public GitHub release, commit, successful main-branch build, archive length and SHA-256 against the build record. This trusts GitHub and the maintainers of dpinney/keyline. Your signing key stays on the Mac. The helper signs the new copy with the original certificate, verifies both signing requirements and the app sandbox, then swaps the bundles atomically. If the original key is missing it stops. There is no login item or persistent background service.

If the new app exits during startup, the helper restores the previous copy and skips that version during automatic checks. It leaves a running app in place if startup cannot be confirmed. To recover manually, quit Keyline, open `~/Library/Application Support/Keyline/Updates/` in Finder, unzip `Previous-Update.zip` and restore the app to Applications. Keep the identity file and signing key. The separate `Keyline-macOS-arm64.zip` on GitHub is an ad hoc build for testing. Dropping it over a locally signed installation will replace that signature.

## Install on iPhone

Unzip the iPhone installer on your Mac and open **Keyline iPhone Installer**. This Mac utility is signed locally and isn’t notarized. macOS may ask for approval in System Settings → Privacy & Security.

1. **First install.** Open Xcode 16 or newer and sign in with your Apple account. Use an Xcode version that supports your iPhone. Connect by cable, unlock the phone, trust the Mac, pair in Xcode and enable Developer Mode on the phone.
2. **Click Install on iPhone.** Choose a phone or team if prompted. If a team is missing, click **Open Xcode Project**, select the Keyline target and choose your team under **Signing & Capabilities**. Save, return to the installer and click **Try Again**. If your team cannot register the default bundle ID, choose an available one that also matches your Google OAuth client.
3. **Refresh.** Reopen the same installer and click **Install on iPhone** again. For a new version, download the new installer. Keep the same team and bundle ID to update the existing app. The installer remembers these identifiers locally when it can read the profile. Xcode handles credentials. The installer shows the profile’s actual expiry when available. Apple’s [free Personal Team profiles](https://developer.apple.com/help/account/basics/about-your-developer-account/) expire after seven days. There is no background service.

The installer includes the project and its dependency lockfile. Xcode downloads the pinned packages on the first build. For a source checkout, run `bash script/install_iphone.sh` from the repository. Use `--team ABCDE12345` or `--device IPHONE_UDID` if needed. The unsigned app in CI needs Apple signing before it can run on a phone.

### Automatic updates with TestFlight

TestFlight needs an active [Apple Developer Program membership](https://developer.apple.com/programs/whats-included/). Use the same team and bundle ID for every update. The GitHub build uses `org.pinney.keyline`. Check that your team controls this [explicit App ID](https://developer.apple.com/help/account/identifiers/register-an-app-id/) and has a matching [iOS app record](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/). If the app name is taken, choose an available name in App Store Connect.

**First upload from Xcode.** This route keeps Apple credentials off GitHub. In Xcode, sign in under Settings → Accounts. Open `Keyline.xcodeproj`, select the Keyline target and choose your paid team in Signing & Capabilities with automatic signing enabled. Select the Keyline scheme and Any iOS Device (arm64). Choose Product → Archive, then Distribute App → TestFlight Internal Only. Review the details and upload. Xcode can help register the ID and create the app record if needed.

**Install and update.** In [App Store Connect](https://appstoreconnect.apple.com/apps), select Keyline → TestFlight. Under [Internal Testing](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/), create a group, enable automatic distribution if desired and add yourself. Add the processed build if needed. On the iPhone, install TestFlight, accept the invitation and turn on Automatic Updates for Keyline. Each build expires after 90 days.

**Export compliance.** Keyline uses Apple CryptoKit to encrypt device sync data. The developer confirmed the exemption for the current use of Apple’s system encryption. The archive check verifies that `ITSAppUsesNonExemptEncryption` is set to `false`. Revisit this declaration if Keyline or a dependency changes how it encrypts data, and complete any further questions from Apple.

#### Optional uploads from GitHub-hosted Macs

Use this route to sign and upload without Xcode on your Mac. The app record must already exist. Simulator and pull request checks work without any Apple credentials.

1. In the repository’s Settings → Environments, create `testflight`. Restrict deployments to the `main` branch and enable approval where available. Keep the private key in this environment only. If branch restrictions are unavailable, use the Xcode route to keep credentials local.
2. Use a dedicated [App Store Connect team API key](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/) with upload and [cloud signing](https://developer.apple.com/help/account/certificates/cloud-managed-certificates/) access. Team keys apply across the account’s apps. Review the role before granting access. Save the original .p8 securely, outside the checkout. Apple permits one download.
3. In the `testflight` environment set variables `APPLE_TEAM_ID` ([Team ID](https://developer.apple.com/help/account/keys/get-team-id/)), `ASC_ISSUER_ID` and `ASC_KEY_ID`. Set the environment **secret** `ASC_PRIVATE_KEY` to the entire text of the .p8, including its header and footer. Never commit it or paste it into a workflow input.
4. Under [GitHub Actions](https://github.com/dpinney/keyline/actions/workflows/build.yml), choose Run workflow on `main` and select only **Upload to internal TestFlight**. Approve the deployment if prompted. Check processing and the internal group in App Store Connect after upload.

The upload first looks for a successful push to `main` at the exact same commit. It checks the repository, workflow, installer, all three iPhone simulator jobs, the Google Drive client configuration and the archive checksum. Reusing the tested archive skips those four Mac jobs. A changed client ID, a missing or expired archive, multiple attempts or an older toolchain triggers a fresh iPhone build and all simulator tests. An unfinished or failed main build or inconsistent verification data stops the upload. The workflow cancels superseded pull request runs and leaves releases and uploads alone.

Only the protected upload step receives Apple credentials. It rechecks the iPhone app and SDK before signing. Xcode manages the build number and restricts distribution to internal testers. The export step adds the host and share extension Keychain groups to the verified copy before Xcode cloud signing. The unsigned `TestFlight-Keyline-<configuration>.xcarchive.zip` includes debug symbols and is retained for seven days. Install on iPhone through TestFlight.

**Check distribution.** A successful upload can still be waiting for Apple processing or export compliance. On `main`, select only **Only check Keyline’s internal TestFlight status** in the same workflow. The read-only job lists recent Keyline versions, build numbers, processing and internal testing states. It cannot assign testers, declare compliance or upload an app. A non-main run of this option tests the reader with fixtures and skips Apple access.

For an existing [Xcode Cloud](https://developer.apple.com/documentation/xcode/configuring-your-first-xcode-cloud-workflow) setup, Apple also supports a [TestFlight post-action](https://developer.apple.com/documentation/xcode/distributing-your-xcode-cloud-builds-through-testflight). Check which builds are assigned to your group in App Store Connect.

## Pair your Mac and iPhone

**Device Sync** works with the standard builds. Pair one Mac and one iPhone using a private folder both devices can read and write. You can use iCloud Drive without giving Keyline an iCloud container. The iPhone installation and signing requirements above still apply.

1. On Mac, open **Keyline Settings → Device Sync**. Choose which indexes to send. Bookmarks and Shortcut names are selected initially. Safari history is optional. You can import these sources or enable [Mac-Only Sources](#search-settings) to use live Mac indexes.
2. Click **Choose sync folder…**. Select a private folder in iCloud Drive. Keyline creates a **Keyline Sync** subfolder. Click **Copy pairing code**. This code is the encryption key. Keep it private and separate from the folder.
3. On iPhone, open **Device Sync**, paste the code and choose the **same parent folder** as on the Mac. If you used iCloud Drive → Documents on Mac, choose Documents on iPhone. Allow time for Files to download the pairing file. Tap **Sync now** to check the counts.
4. Try a bookmark title in **All** or **Safari Bookmarks**. Add it to Favorites, assign an abbreviation, then try both on the other device after the next check.

With learning sync enabled, Device Sync compares enabled source names. It shows which accounts or permissions to set up on either device. It cannot tell whether two accounts or folders are identical. The Mac sends only the enabled indexes. These can contain Safari titles, links, folder or visit details, Shortcut names, identifiers and declared input types. Shortcut actions, local documents, mail bodies, credentials and contact cards stay on the device. A shared Shortcut must also be installed on the iPhone. A local input choice on the phone takes precedence. Existing iPhone imports remain separate.

Keyline publishes changes while running on the Mac. The iPhone checks at launch, when you return to the app and about once a minute while active. There is no always-on server. The phone caches the last verified index for offline search. An unchanged copy skips the large file read. Pull down to check for updates or choose **Sync now** to reread the shared index. A newer Mac index can take time to reach iCloud Drive.

**Sync favorites, recents and abbreviations** is on by default when paired. Both devices exchange favorites, recent opens, title abbreviations and open counts for matching records. These include Google Drive links, Fastmail, iCloud Inbox messages, enabled Safari pages and Shortcuts, shared app identifiers and reminders with server IDs. Local paths, device-specific IDs and Full Text queries are excluded. Repeated merges do not multiply counts. Explicit assignments take precedence over automatically learned ones.

Use **Tab → Continue on iPhone** or **Continue on Mac** for a shared file, Google Drive item, supported message, Safari result or reminder. The other launcher shows an offer above the results in an empty **All** search. Select it to reveal a local match, then open it separately. A handoff never opens a file or runs a command automatically. Each direction keeps one offer for 24 hours.

For a local file, choose the same folder on both devices. Keyline compares a fingerprint of the folder name, relative subfolders and filename. The recipient needs exactly one matching file. Confirm that it is the one you want. File contents and grants are never transferred. Look in **Device Sync** if a match is still waiting on access or an index refresh.

The pairing code and folder authorization live in Keychain. Shared data and the phone’s offline index use AES-256-GCM. **Disconnect this device** removes the local pairing and downloaded index. It retains your existing learning and the encrypted files in the shared folder. To reconnect, copy the code from the other paired device. If both copies are lost, pair again in a new folder. Disconnect both devices before removing the old shared folder.

## Try Keyline on iPhone

1. Tap **Add Folder**. Pick a folder in iCloud Drive or On My iPhone. If a provider only offers individual documents, use **Pin Files**. Both choices keep the originals in place. No Google configuration is needed for Files.
2. Start typing when the app opens or returns to the foreground. Use the arrows above the keyboard to select a result, the eye to preview it, or the arrow on a result to choose an action. Tap a file to bring up iOS Open In or tap a folder to browse. Pull down to refresh. Touch and hold a result to add it to Favorites or assign an abbreviation.
3. Assign **Open Keyline Search** to the Action button in Shortcuts. It returns to an empty title search from any folder. A shortcut can also open `keyline://search?q=annual%20plan` to prefill the query without launching an item or starting a remote content search.
4. Relaunch to check that pinned titles and previously scanned folders are still searchable. Keyline rechecks access before opening a document. Only selected items are accessible. A stale or revoked grant may require reselecting the item. Forget an individual grant in Settings to remove it from Keyline.
5. For account-wide Google Drive search, open **Settings → Google Drive** and [connect Google Drive](#connect-google-drive). You can do this after installation. The first page of recent titles becomes searchable during the initial sync. Only a completed index replaces the saved Drive cache.

## Run

1. Open `Keyline.xcodeproj` in Xcode 16 or newer. Choose **My Mac** or an iPhone simulator and Run. Keyline supports macOS 14 and iOS 17 or later. A local Mac build runs with **Sign to Run Locally**. A physical iPhone needs your Apple signing team.
2. For sample results, enable **Show example files** in Settings, type `mr` and use ↑ or ↓ to select a result. Space types a space. Press **Shift+Enter** (⇧Return) for Quick Look on Mac or an iPhone hardware keyboard. Return hands the selected item to its app, and → enters a folder. On touch screens, tap the eye next to the selected result or touch and hold any result for Quick Look.
3. On Mac, use Control–Space to show and hide Keyline. If macOS reserves the chord, Keyline tries Option–Space. You can select Command–Space in Keyline settings after freeing it in Spotlight or your other launcher. On iPhone, open **Open Keyline Search** in Shortcuts and assign it to the Action button or launch it from a Home Screen shortcut. The optional deep link is `keyline://search`. A hardware keyboard uses ↑, ↓, and Return inside the app.

## Search before indexing finishes

**All** checks titles and subjects on this device first. To look up a missing item once, choose **Drive** or **Mail** under **Search online**. **Files** also offers a Drive lookup. When you select an account filter, the same query stays in the search field.

To have **All** check automatically, turn on **Search online from All** for each account in **Settings → Google Drive** or **Settings → Mail Accounts**. Each switch starts off and applies to that account on this device. The switches stay out of learning exports and Device Sync. Disconnecting the account removes its permission.

- After two or more characters and a half-second pause, **All** can check Google Drive for a missing filename or an incomplete index. It can also check each enabled mail account for a missing subject. A local file or another account’s result does not suppress that lookup.
- Searches started by links or a handoff stay local until you select a provider or turn on **Full Text**. Clear the field to start a new search.
- **Google Drive** checks Google when a title is missing or the index is incomplete. Google may return text matches. Keyline verifies the filenames before displaying them in Titles mode.
- **Mail** checks older subjects across connected iCloud Mail and Fastmail accounts. **Full Text** explicitly includes content from supported sources in the active filter.
- Changing the search cancels pending requests. Each result appears once when its saved and online identifiers agree. The last saved Drive index remains searchable offline.

## Search settings

Open the gear or press **⌘,** on Mac. From a source filter, the gear opens its settings directly.

| Section | What belongs here |
| --- | --- |
| **Cloud** | **Files & Folders** for iCloud Drive, **Mail Accounts** for Fastmail and iCloud Mail, **Apple Sources** for Calendar, Contacts and Reminders, and **Google Drive**. |
| **Local** | **Safari Imports**, **Apps & Links**, **Apple Shortcuts** and, on Mac, **Mac-Only Sources**. |
| **Keyline** | **Device Sync**, **General** and, on Mac, **Updates**. |

For the same results on Mac and iPhone, sign in to the same accounts and choose the same cloud folders on each device. Grant access separately on each one. Local files and on-device calendars, lists and contacts are available only where they live. [Device Sync](#pair-your-mac-and-iphone) can share selected indexes and learning.

Choose **All** below the search field for filters grouped under **Cloud** and **Local**. The current filter replaces **All**. Use the × beside it to search both groups again. Open **…** to browse folders, add files, refresh sources or work with the clipboard. In iPhone landscape, the filter and gear are also in **…**.

- **Files & Folders** searches filenames, including files you pin. A matching name without its extension ranks above partial titles. Keyline shows the same file once across pins, folders and Spotlight. Files with the same name in different folders stay separate.
- **Mac-Only Sources** adds Spotlight, installed apps, Open With and local Drive discovery. This page also controls local Apple Mail, live Safari and automatic Shortcut indexing. Turning off **Include Mac-only sources** keeps your preferences and manual imports.
- On iPhone, **Apps & Links** lets you include Google Maps and Chrome. Both platforms leave their device-specific extras off by default.
- **General** controls Tab suggestions, example files, learning transfers and the Mac keyboard shortcut. **Updates** shows the Mac version and update status.

To diagnose a missing filename on Mac, open **Settings → Mac-Only Sources**, enable **Include Mac-only sources** and expand **Test a filename**. Enter part of its name and click **Check**. Spotlight starts at **Home Folder**. Choose **This Mac** for a wider search or **Off** to disable Spotlight. You can add a synced folder or Finder alias separately. Keyline saves access to the selected original and skips aliases and symbolic links within a scan.

## Search Apple Shortcuts

Type a name or initials in **All** or **Apple Shortcuts**. **Return** or a tap runs the selected shortcut without input. **Shift+Enter** or the eye previews its details. To inspect the actions without running them, right-click or long-press the result and choose **Show in Shortcuts**.

- **Both devices** accept one name per line in **Settings → Apple Shortcuts → Add Names**. To offer a shortcut as a destination, right-click or touch and hold it in search and choose **Input from Tab**. See [Browse and use actions](#browse-and-use-actions). A name alone does not grant access to the shortcut’s actions.
- **Mac** can optionally index your library automatically. Open **Settings → Mac-Only Sources** and turn on **Include Mac-only sources** and **Index my shortcuts**. Keyline reads names and identifiers on launch and when you return, at most once per minute. Use **Refresh Shortcuts** to update now. Renaming a detected shortcut preserves its ID.
- **iPhone** can receive names from the Mac with [Device Sync](#pair-your-mac-and-iphone). You can also add names on the device. Paste one name per line in **Settings → Apple Shortcuts** and tap **Add Names**. To import directly from the Shortcuts app, create a shortcut with **Get My Shortcuts → Get Name → Add Shortcut Names to Keyline**, passing each result to the next action. Run it again to pick up new names. It skips duplicates and returns the number added. Remove stale names in Keyline after renaming or deleting shortcuts.

Removing a name from Keyline leaves the original shortcut intact.

## Assign an abbreviation

Right-click a result on Mac or touch and hold it on iPhone. Choose **Add to Favorites** to keep it near the top of an empty search. An empty **All** search shows available favorites first, then recent opens, then other matches learned from title searches in All. The recent list keeps up to 32 distinct items opened in title search. Type to search everything or choose a filter to browse its index.

Choose **Assign abbreviation…** in title search and enter a shortcut such as `qp`. The letters can be unrelated to the title. Use **All** for a shortcut across sources, or assign one in a specific filter to override it there. **Use for this abbreviation** assigns the current query.

For automatic matches, opening a different result three consecutive times with the same title query retrains the abbreviation during that session. Explicit assignments stay in place. Four-letter words also tolerate one adjacent swap.

If a saved result or a file you selected with the arrow keys disappears during a refresh, Keyline leaves the selection empty. If it comes back, Keyline selects it again. Tap another result or select it with an arrow key. Choose **Forget abbreviation** to clear the assignment and keep the item’s open count. You can also forget an available match from its context menu.

After renaming a pinned file, pull down to refresh or choose **Refresh Files** in Settings. If the provider can’t follow the move, pick the file again. Keyline reuses the pin when the provider supplies a matching document identifier.

## Browse and use actions

- **Browse** with the folder button or ⌘B on Mac. Choose a root, then use → to enter a folder and ← to retrace your steps. Return opens a selected folder in its default app. Type to filter the current folder. On iPhone, tap a folder and use the Back button. On either platform you can start by searching for a folder and entering it.
- **Add Folder** gives Keyline access to a folder and its descendants. Choose the same folder on both devices for comparable results. Google Drive browsing uses the same local metadata index as search.

- **Plan by time.** Try a contact → Tab → `Friday at noon` or a message → Tab → `tomorrow at 9`. Choose New event or New reminder, review and create. The parser accepts English weekdays, today or tomorrow with a local time. Bare hours use the 24-hour clock. Creating an event never sends an invitation.
- **Share text.** Choose **+ → Actions for Clipboard** (⇧⌘V) to start from copied text or a web link. On iPhone, choose Keyline in the share sheet for text or a web link, tap **Use in Keyline**, then open Keyline and tap the pending item. A single share up to 3.5 KB is stored locally in the extension’s device-only Keychain. Keyline consumes it on activation and discards entries over 24 hours old. File attachments use Keyline’s own file search.
- **Share several files.** Right-click or hold a file and choose **Select for sharing**. Select up to 12 files across searches. Review the count menu and choose **Actions** for sharing or an editable email to a recipient. Email attachments in a group are limited to 20 MiB combined.
- **Move a file.** Grant both folders write access using **Add a writable folder**. Choose a file → Tab → destination folder → **Move here**. Confirm the move. Keyline rejects an existing name and limits moves to regular files on the same volume.

Select a result, press **Tab** or tap its arrow. Type an action or destination, or enter a group and search again. Try `meeting` for an event, `task` for a reminder or a recipient’s email address. A second **Tab** or **→** at the end of the field drills into a group, folder, address list, input choice or new draft. **Return** or a tap chooses a row. Use **Back** or **←** at the start of the field for one step. **Shift+Tab**, **Escape** or **Cancel** returns to your original query and selection.

| Action or destination | What happens |
| --- | --- |
| Open | Open a document in the default app on Mac, choose an app on iPhone, browse a folder, or open the selected link or record. An Apple shortcut is labeled **Run Shortcut**. |
| Quick Look | Preview a file in Apple’s native Quick Look viewer. Type `ql` or `preview` after Tab. An online Drive link needs **Open**. To preview the document, choose a copy in an accessible folder. |
| Clipboard or Share | Copy a title, link or local path, or open the system share sheet. On a linked event or reminder, choose **Copy original link** to retrieve its web or email link. Keyline leaves that link out of other actions. |
| Draft email or a contact | Open an editable message. Search for a person directly or choose **Contacts** and filter by name. Choose an address if there are several. Local documents require a compatible attachment composer. iPhone uses Mail and limits attachments to 20 MiB. Web results provide links. You send the draft yourself. |
| New reminder or New event | Review the title, notes, date, duration or due date and destination list or calendar. Choose **Create** to save. Choose whether to keep a link to the original email or web page. Local file paths stay out of the record. A meeting with a contact adds an event to your calendar without sending an invitation. |
| Continue on the other device | Offer a matching local result via [Device Sync](#pair-your-mac-and-iphone). |
| Shortcut | Choose the title, the link or both for a text shortcut. A web-only or file-only shortcut receives just the corresponding URL as text. |

After you use a destination twice, Tab can show it first with a clock. Keyline suggests up to three compatible choices from the last 12 actions for that kind of item. Typing still searches all available destinations. A person with several addresses still asks you to pick one, and a text Shortcut can still ask which format to use. **Settings → General → Send To** lets you pause suggestions or clear the history. Only destination fingerprints and item categories are kept on this device. This history stays out of Device Sync and learning exports.

Keyline shows destinations according to the item, the device’s capabilities and your permissions. It can ask for Calendar or Reminders access when you first choose a draft. It hides creation actions when the corresponding calendars or lists are all read-only. For named Shortcuts, Apple does not advertise accepted input types. Use **Input from Tab** to declare **Text**, **Web link only** or **File URL only**. **Launch only** removes it from Tab and preserves normal launching. Leave input disabled for shortcuts that cannot accept text.

- **1THT** is a built-in two-line format. Add or index the name `1THT` if you have that shortcut installed. Press Tab on a source result, type `1tht` in the destination field and press Return to supply the title and link on separate lines. A file URL only works when the shortcut can access that path.
- **Copy into a folder** by choosing **+ → Add a writable folder** or using **Files & Folders** in Settings. From **Actions**, choose the folder, browse deeper if needed, then choose **Copy here**. This copies local and Files-provider items, leaves originals in place, and rejects an existing item with the same name. For a Drive result, Send To shares or copies its link.
- **Open With** on Mac shows compatible apps when **Include Mac-only sources** is on.

## Search titles or contents

Keyline starts in title-only mode. Search filenames, email subjects, contact names, event titles and Safari page titles. Try initials, ordered word prefixes or a few letters in sequence. Learned matches come first. A mistyped letter or adjacent swap in one longer word can still find the intended result, even in a phrase such as `proejct sche`. Exact titles and ordinary title matches rank above corrections. The same title and web destination appear once in All.

Select **Titles** beside the search field to switch to **Full Text**, or press **⇧⌘F** on Mac. Select **Full Text** to return to titles. Opening a result from search or starting a new search through a launch link switches back to titles. Full Text adds matches from indexed fields and searches the following contents after you type at least two characters.

- **Google Drive** searches text Google has indexed in your connected Drive.
- **Files** includes names from granted folders, pins and any connected Google Drive catalog. On both devices Full Text reads available local text, CSV, code, Word (.docx) and PDFs with a text layer. Large files and cloud placeholders may be skipped. Use **Drive** or **All** to query Google’s text index. **Spotlight always searches file and folder names only**, including when Full Text is on. An explicit abbreviation can still point to a file with an unrelated name.
- **iCloud Mail** searches headers and message bodies in Inbox, Sent and Archive.
- **Fastmail** searches subjects across folders in Mail and also searches message content with Full Text enabled.
- **Local Apple Mail** on Mac can add senders and available message preview snippets when explicitly enabled.
- **Calendar and Reminders** include notes and other indexed fields. **Contacts** includes searchable contact fields. **Safari History** includes URLs. **Bookmarks** includes URLs and folder names.

Title matches still rank ahead of content matches, and learned shortcuts for Full Text stay on the device. Keyline sends content queries to Google Drive, Fastmail or iCloud Mail when the selected filter includes those sources. Local file contents stay on-device.

## Open a contact, event or reminder

Return or a tap looks up the selected record again using its local identifier. For recurring events, Keyline checks the occurrence and start time. On iPhone, Apple’s contact and event cards open inside Keyline. On Mac, Keyline targets the specific item in Contacts or Calendar. Both platforms try to open the individual reminder in Reminders. Some Apple app links depend on the OS version. If the OS declines a link, Keyline uses Quick Look. If the OS accepts a link but opens a different view, use **Shift+Enter** or the eye to check the exact item. Keyline leaves existing records unchanged.

## Contacts, Reminders, and Apps

- **Contacts** searches names by default. Full Text adds organizations, emails, and phone numbers you permit Keyline to read. Shift+Enter previews the contact’s details using Quick Look. Contacts details stay in memory, and contact abbreviations stay out of automatic iCloud learning sync.
- **Reminders** searches incomplete reminders across your lists. Full Text includes notes, list names and formatted due dates. Shift+Enter previews metadata. Search does not change an existing event or reminder. Tab can create a new one after you review it.
- **Apps & Links** includes Maps, Shortcuts, Compose Email and Compose Message on both devices. Enable **Mac-Only Sources** for installed and running apps.
- **Custom launchers** work on either device. To add an app, create a shortcut in Apple Shortcuts with an **Open App** action. In Keyline, open **Settings → Apps & Links → Add an app or link**, give the item a searchable name, and enter the exact shortcut name. You can also enter an app's launch URL. Custom launchers are stored on the device.

Use the Contacts and Reminders filters or **Settings → Apple Sources** to grant access. iOS supports limited Contacts access when the system offers it.

## Connect Fastmail on Mac or iPhone

1. In [Fastmail’s API token settings](https://app.fastmail.com/settings/security/tokens), create a **JMAP** token with **Read-only access**. Leave the write and submission scopes off. [Fastmail’s token guide](https://www.fastmail.help/hc/en-us/articles/5254602856719-API-tokens) describes eligible plans.
2. In Keyline open **Settings → Mail Accounts → Connect Fastmail…** and paste the token. Keyline checks the session and mail access before saving it in this device’s Keychain. Connect each device separately. Use a different token per device if you want to revoke access independently.
3. **All** searches up to 1,000 recent subjects across folders from memory. **Mail** also searches older subjects on Fastmail after two characters. Turn on **Search online from All** for Fastmail if you want the same fallback when a subject is missing in **All**. Turn on **Full Text** in All or Mail to search message content online. Server searches return up to 60 matches. Only headers are fetched. Opening an older saved match can retrieve it by ID without sending your abbreviation.
4. Return opens the Fastmail message link. You may need to sign in to Fastmail in your browser. The context menu also offers **Open in Apple Mail** for messages with a usable Message-ID. Duplicate mail results with a matching Message-ID keep the higher-ranked copy.

The header index refreshes on launch, on return and roughly every five minutes while active. **Refresh Fastmail** checks immediately. **Disconnect Fastmail** clears the local token and index. To revoke the token, remove it in Fastmail.

## Search Apple Mail on Mac

1. Open **Settings → Mac-Only Sources** and turn on **Include Mac-only sources** and **Search local Apple Mail**. This works with accounts already synced in Mail, including Fastmail, without another sign-in. Spotlight’s file search is independent.
2. If access is blocked, open **System Settings → Privacy & Security → Full Disk Access** and add Keyline.app. If macOS offers **Choose Folder**, choose only `~/Library/Mail`. Full Disk Access is broader. See [Apple’s permission guide](https://support.apple.com/en-us/149699). Quit and reopen Keyline after granting access. Recheck access if you replace the locally signed app.
3. Select **Mail** or **All**. Keyline holds up to 25,000 recent message subjects in memory for immediate matching by title or initials. Starting with two characters, it also checks older subjects for a literal phrase in the background. A background query returns up to 96 matches. **Full Text** adds names, sender addresses and Mail’s available preview snippets. Complete local bodies and attachments are outside this search.
4. **Shift+Enter** previews the subject, sender and date. **Enter** asks Mail to open the exact message using its Message-ID. When the index lacks that ID, Keyline checks the selected message’s downloaded header. If there is no usable ID, Keyline reports that it cannot open that message.

Keyline opens Apple Mail’s local Envelope Index read-only. It checks for changes on launch, when you return and every minute while active. Use **Refresh Apple Mail** for an immediate check. Turning off the source clears its in-memory results. Learned abbreviations, opaque IDs and usage counts stay local. Apple can change the database format, so support can vary by macOS version.

## Search Safari bookmarks and Favorites

Use **Settings → Safari Imports → Bookmarks** for an exported copy. Bookmarks and Safari History are independent.

- **Mac** — For live updates, open **Settings → Mac-Only Sources** and enable **Include Mac-only sources** and **Search live Safari bookmarks**. Allow access if macOS asks. If blocked, use the privacy settings link or turn off live search and import a copy. Keyline reads Safari’s local Bookmarks.plist into memory when the launcher opens and checks for changes every 15 seconds while active. Turning off live search restores any previous import.
- **iPhone** — Use [Device Sync](#pair-your-mac-and-iphone) for automatic updates. For a manual copy, in **Settings → Apps → Safari → Export**, select only **Bookmarks** and save the ZIP to Files. In Keyline, choose **Import Safari bookmarks** and select the ZIP. Repeat to refresh. You can also import a [Safari export](https://developer.apple.com/documentation/safariservices/importing-data-exported-from-safari), Bookmarks.html or Bookmarks.plist on Mac. **Clear imported bookmarks** removes the local copy and leaves Safari untouched.

Search **All** or **Safari Bookmarks** by title or initials. **Full Text** also matches folder names and URLs. Return opens the link in your default browser. Shift+Return previews its details. A page also found in History appears once in All, keeping the higher-ranked match. Paired devices can share bookmark abbreviations.

Keyline indexes HTTP and HTTPS bookmarks, including nested Favorites. It skips Reading List, bookmarklets and links with embedded credentials. The ZIP importer reads only HTML entries. It never needs your passwords or payment cards.

## Search iCloud Mail and Safari history

- **iCloud Mail** is an optional separate connection. It reads up to 1,000 recent headers from each of Inbox, Sent and Archive over IMAP. Sent results show the recipient. Copies with the same Message-ID appear once. If a folder is unavailable, Keyline identifies the gap and keeps results from the folders it could read. The Mail filter searches subjects online. Full Text also searches message content. Each lookup returns up to 60 messages across the three folders. Open **Settings → Mail Accounts → Connect iCloud Mail…** on either device. Use your primary iCloud Mail username or address and an [app-specific password](https://support.apple.com/en-us/102654) from [Apple Account](https://account.apple.com/) → Sign-In and Security → App-Specific Passwords. Paste all four groups at once. The password field supports AutoFill. Keyline checks your login before replacing any existing account and saves a successful login in Keychain. If storage fails, unlock the device and tap **Refresh iCloud Mail** to retry. Choose **Update sign-in** to replace a revoked password. Header previews use a local temporary file. Return asks Apple Mail to open the email by Message-ID where supported. The message must be available in Mail.
- **Live Safari History on Mac** requires **Include Mac-only sources**. It reads the most recent 20,000 unique pages directly from Safari, including named profiles. Enable **Search live Safari history** under **Settings → Mac-Only Sources**, then add Keyline.app in **System Settings → Privacy & Security → Full Disk Access** if prompted. If macOS offers folder-specific access, select `~/Library/Safari` and `~/Library/Containers/com.apple.Safari/Data/Library/Safari/Profiles` as needed. Keyline refreshes when its window opens and every 15 seconds while active. The live index stays in memory and includes iPhone and iPad visits that [Safari syncs to the Mac](https://support.apple.com/guide/icloud/what-you-can-do-with-icloud-and-safari-mm9b8da4f328/icloud).
- **Safari History on iPhone** can use Device Sync if you enable history on your Mac. You can also import a [Safari browsing data export](https://developer.apple.com/documentation/safariservices/importing-data-exported-from-safari). Choose History when exporting, then select the ZIP or History JSON under **Settings → Safari Imports → History**. Reimport to refresh. This option also works on Mac with live search off. Use **Clear imported history** to delete the saved snapshot.
- Safari Quick Look shows the page title, URL, and visit date. Return opens the URL in your default browser. Mail and Safari history learning stays local when iCloud learning sync is enabled.
- Local files use Quick Look for the file itself. For remote results, Quick Look shows the indexed metadata. On Mac, Return uses Finder or the associated app for local files. On iPhone, the system’s Open In options handle local documents.

## Search Google Drive for desktop on Mac

Enable **Settings → Mac-Only Sources → Include Mac-only sources** for Google Drive for desktop discovery. With this setting off, add specific folders under **Files & Folders** or connect the Drive account on each device.

If Finder shows your files, open **Settings → Files & Folders → Add Folder** and choose **My Drive** or a shared drive. Keyline can index the filenames and folders that Google Drive for desktop exposes without a separate Google login. The **Drive** and **Files** filters both include those titles. **Refresh Files** rescans and shows a local Drive title count. Scanning reads metadata. The provider may fetch directory listings, and opening a file can require downloading it.

With a home folder or startup disk grant, Keyline looks directly for Google Drive accounts under the current user's Library/CloudStorage folder. It skips unrelated trees. If macOS restricts the provider, select the specific folder in Finder. For a mirrored or custom Drive location, add that folder directly. Granting access to the entire disk is unnecessary.

The scanner visits up to 100,000 entries per recognized Drive account or selected Drive folder and 25,000 per other selected folder. It skips hidden entries, symbolic links and package contents. If a scan hits a limit, add a narrower folder or connect Google Drive for server-side coverage. Title snapshots stay in the app’s local cache. Removing a folder removes its grant, leaving original files untouched. A Drive API link and a Finder item may both appear. Keyline preserves files that share a name.

## Connect Google Drive

**Already have an iOS OAuth client?** Open **Settings → Google Drive**. Import the iOS configuration plist, or paste the public client ID and tap **Save client ID**. Choose **Sign in with Google**. Use **Share ID with another device** to send just the public identifier to your other device. Each device signs in separately. No Xcode edits or rebuild needed.

### First setup

1. [Enable the Google Drive API](https://console.cloud.google.com/apis/library/drive.googleapis.com) in a Google Cloud project. Configure Google Auth Platform for that project. If the audience is External and the app is in Testing, add your Google account as a test user.
2. In Data Access, add `https://www.googleapis.com/auth/drive.metadata.readonly`. [Create an OAuth client](https://console.cloud.google.com/auth/clients) of type **iOS** using the bundle ID shown in Keyline. The default is `org.pinney.keyline`. The same ID works for both platforms when their bundle IDs match.
3. Open **Settings → Google Drive** and follow the steps above. If sign-in expires, use **Reconnect Google Drive**. Google can expire refresh tokens after seven days for external projects in testing.

The app checks the browser callback and exchanges the code using PKCE. It gets your account identity from Drive, stores the refresh token in Keychain, and keeps the access token in memory. Only the public client ID is imported from a configuration file. Keep passwords, client secrets, refresh tokens and service account files out of Settings and GitHub. A pasted ID does not include its registered client type. Google verifies that registration during sign-in.

### Optional preconfigured builds

To skip client setup in future GitHub builds, set [the repository Actions variable](https://github.com/dpinney/keyline/settings/variables/actions) `KEYLINE_GOOGLE_CLIENT_ID` to the **public iOS client ID**. Actions validates the value, derives its reversed scheme and verifies the built app. GitHub variables are visible to collaborators. Locally built copies can still import the ID in Settings or use Configuration/Local.xcconfig. An ID saved on the device takes precedence. Disconnect Drive to change the client or remove the saved override.

The first page of titles is searchable while the index builds. A completed index is cached by account. Keyline checks for changes on foregrounding and rechecks shared drives periodically. If the connection drops, you can still search saved titles. Tap **Drive offline · Retry** to check for changes when the connection returns. **Rebuild Drive index** in Google Drive settings starts a full scan.

[Google Sign-In setup](https://developers.google.com/identity/sign-in/ios/start-integrating) · [Drive API scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth) · [Google token expiration](https://developers.google.com/identity/protocols/oauth2#expiration)

## Other sources and learning

- **Calendar** stays available even before granting access or when no events match. Choose **All → Calendar**, then **Allow Calendar access**. Keyline indexes the past 90 days and the next year from accounts already in Apple Calendar. Shift+Enter previews the event’s metadata.
- **Files** indexes up to 25,000 entries per chosen folder in shared search. It skips hidden files and requests metadata only. A cached title can remain searchable if a provider is temporarily offline. Open, Quick Look and sharing may require downloading the selected document. Browsing reads each folder directly. Individual pins work on both platforms. Folder and pin grants and their learned queries stay local.
- **Learning** is local until you [pair your devices](#pair-your-mac-and-iphone) or enable sync. For a manual transfer, export it on one device and import it on the other. The import merges counts and assignments and can safely be repeated. For the separate, optional Apple key-value sync backend in a custom build, enable **iCloud Key-value storage** for your App ID with Apple, choose the iCloud entitlement files in `Local.xcconfig`, and enable **Sync learning with iCloud** on both signed builds. Both devices need the same Apple account and bundle ID. iCloud synchronizes asynchronously. It carries usage counts and abbreviations. Each device builds its own file index.
- **iPhone invocation** uses Shortcuts or the app icon. macOS has system-wide hotkeys.

Drive search covers metadata. Google opens the file through its system URL, using the browser or Google app the system selects. The local index contains file names and links, and search learns from opens made in Keyline. It stays usable while offline after a successful index, though opening Drive content can require network access.

## Development

### Keep Mac and iPhone builds fast and inexpensive

1. **Start on Linux.** Pull requests and pushes to `main` with a version already tagged on another commit run the release-script tests, portable Swift tests and Apple source syntax checks. A green Linux check does not verify Apple frameworks or UI. Feature branch pushes without an open PR use no runners.
2. **Check the app only when needed.** Run [Quick Mac and iPhone check](.github/workflows/quick-apple.yml) on the feature branch. One GitHub-hosted Mac builds Debug, runs the Mac launcher with Drive and Spotlight, and tests launch, typing and search links on one iPhone simulator. Screenshots and the Mac icon are retained for two days. The job stops after twelve minutes and never publishes. Add `-f installers=true` only for installer or icon work.

   ```sh
   gh workflow run quick-apple.yml --ref "$(git branch --show-current)"
   ```

3. **Batch changes for release.** Bump both version settings once when ready to ship. A push to `main` with an untagged version runs the full Mac, signed update, installer and two-profile iPhone suite before publishing. Tag pushes and release events also request full checks. For a full pre-merge rehearsal, explicitly run `build.yml` on a feature branch with all options unchecked. That costs another full run.
4. **Reuse the tested archive.** Once the release passes, request internal TestFlight on the same `main` commit before another merge. Verify the upload summary identifies the original run. An upload after Linux-only checks or an expired archive requires a fresh native build. See the TestFlight section for the other checks.

Check the failed job and logs before retrying. Avoid rerunning a passing suite. A rerun with multiple attempts invalidates automatic archive reuse. Keep budgets intact and report expected runner costs before expensive retries.

### Search and release checks

The Mac launch check and iPhone simulator file fixture time seven edits from the input binding through the SwiftUI result list update. This excludes keyboard hardware and physical display latency. The benchmark in [script/benchmark_search.swift](script/benchmark_search.swift) measures refreshes from seven prepared indexes and times uncached ranking for initials, longer queries and typos on 50,000 titles. It also measures repeated lookups, merging 64 late results and cycling through more queries than the cache can hold. It excludes rendering, disk I/O, network access and the Spotlight query itself. The test suite compares the optimized results with exhaustive ranking, including learned targets, changes in scope, full text, renames and source removal. The packaged Mac app also checks shared document search, nested Tab destinations and cancellation, changes Spotlight scopes mid-query, checks the filename probe and runs live Spotlight queries before release.

To ship a new release, increment `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in both target configurations in `Keyline.xcodeproj/project.pbxproj`. Put optional release notes in `release-notes/X.Y.Z.md`. Push to `main`. After the Mac, installer and iPhone jobs pass, GitHub Actions creates a `vX.Y.Z` tag on the tested commit and publishes the downloads. Subsequent pushes at the same version leave the release intact. For intermediate downloads, explicitly run the full workflow on a feature branch and use the [Actions artifacts](https://github.com/dpinney/keyline/actions/workflows/build.yml). Keep the generated Verified build link in the release notes. The updater accepts releases created by the successful push workflow on main. Manually tagged or uploaded builds remain manual downloads.

`swift test` exercises the portable search engine and mocked Drive integration. On a Mac, `./script/build_and_run.sh` builds and opens the app. The Mac tests cover local Mail with synthetic SQLite databases, Fastmail with mocked JMAP sessions and encrypted folder exchange between isolated peers.

### Test iPhone changes on GitHub

Apple requires the iOS 27 SDK or later for uploads starting in April 2027 (ITMS-90725). Use GitHub’s [Xcode 27 image](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md) for the iPhone archive, simulator tests and TestFlight export. The workflow checks the SDK recorded in the archive before signing. Keyline still supports iOS 17 and later.

In [GitHub Actions](https://github.com/dpinney/keyline/actions/workflows/build.yml), choose **Run workflow**, select the branch and enable **Test the iPhone app and installer without publishing**. From a pushed branch, you can also run the workflow with the GitHub CLI.

```sh
gh workflow run build.yml --ref "$(git branch --show-current)" -f iphone_only=true
```

GitHub-hosted Macs build the installer, archive the Release app and compile the UI test runner for iPhoneOS without signing. They check the search shortcut, URL scheme and privacy manifest in the packaged app. Each simulator starts clean. The logs list the exact model and iOS version. Download the three **Keyline-iPhone-Simulator** artifacts to review screenshots.

- Both a Pro Max and a smaller iPhone run the Debug UI suite. The smaller phone uses dark mode and larger text. Xcode selects an SE or mini when available, with a standard iPhone as fallback.
- Tests exercise account setup, Calendar before permission, shortcut import and the search intent, paired data exchange, learned abbreviations, file bookmarks after relaunch, folder navigation, nested copies, Actions, Quick Look and search links. Simulated Google responses cover title and content search, offline recovery, incremental changes, copying the correct link and separation between accounts.
- The Pro Max then runs a separate Debug pass. The script grants Contacts, Calendar and Reminders access only to its disposable simulator. It checks a canceled draft, creates an event from a test contact and a reminder from a synthetic email, then relaunches to find both records, copy the saved message link and search for the link in Full Text. The simulator is deleted when the job ends.
- The simulator logs report time from SwiftUI app initialization to the first search-field focus. Debug also measures warm **Open Keyline Search** invocation. These measurements exclude the hardware button, system process startup and keyboard animation. Both configurations test typing immediately after launch without tapping the field. After the Release tests, seven standalone launches measure fresh processes on the same simulator without the UI test runner.
- A fresh compact simulator runs the Release build without test fixtures. It checks Calendar before permission, search links and rotation, then exports a document to On My iPhone, pins it through the system Files picker and searches its contents after relaunch.

A signed device is still needed to verify the physical Action button, live Google and mail accounts, iCloud Drive propagation and downloads, personal records and third-party Open In destinations.
