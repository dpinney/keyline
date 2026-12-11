# Keyline

Keyline 0.6.0 is a keyboard-first launcher for iPhone and Mac. Search by title or initials. Open a result to teach Keyline what that abbreviation means. Use the same keys next time.

## Install on iPhone

Use a Mac with Xcode 16 or newer and a signed-in Apple account. Connect and unlock your iPhone, trust the Mac, pair in Xcode and enable Developer Mode. From the repository, run the following command with your Apple team ID.

```bash
bash script/install_iphone.sh --team ABCDE12345
```

Omit `--team` if `DEVELOPMENT_TEAM` is already set in Xcode or Configuration/Local.xcconfig. The installer selects a single available iPhone, provisions and signs the app, verifies the profile and launches Keyline. With multiple phones, pass `--device IPHONE_UDID` using the list it prints. Use your own bundle ID in Local.xcconfig if your team cannot register the default. This is a development install. A free Personal Team build needs periodic renewal. The unsigned CI archive is for inspection and cannot be installed through Files or TestFlight.

1. Tap **Add Folder**. Pick a folder in iCloud Drive or On My iPhone. If a provider only offers individual documents, use **Pin Files**. Both choices keep the originals in place. No Google configuration is needed for Files.
2. Type a few initials. Tap the eye for Quick Look. Tap a file to bring up iOS Open In, a folder to browse, or the arrow to send. Pull down on results to refresh. Long-press a result to assign a specific abbreviation.
3. Assign **Open Keyline Search** to the Action button in Shortcuts. It returns to an empty title search from any folder. A shortcut can also open `keyline://search?q=annual%20plan` to prefill the query without launching an item or starting a remote content search.
4. Relaunch to check that pinned titles and previously scanned folders are still searchable. Keyline rechecks access before opening a document. Only selected items are accessible. A stale or revoked grant may require reselecting the item. Forget an individual grant in Settings to remove it from Keyline.
5. For account-wide Google Drive search, [configure Google Sign-In](#connect-google-drive) before building. CI uses placeholders. The first page of recent titles becomes searchable during the initial sync. Only a completed index replaces the saved Drive cache.

## Run

1. Open `Keyline.xcodeproj` in Xcode 16 or newer. Choose **My Mac** or an iPhone simulator and Run. Keyline supports macOS 14 and iOS 17 or later. A local Mac build runs with **Sign to Run Locally**. A physical iPhone needs your Apple signing team.
2. For sample results, enable **Show example files** in Settings, type `mr` and use ↑ or ↓ to select a result. Space opens Quick Look. Use Shift–Space to type a literal space with a hardware keyboard. Return hands the selected item to its app, and → enters a folder. On touch screens, tap the eye next to a file or use the Quick Look context menu.
3. On Mac, use Control–Space to show and hide Keyline. If macOS reserves the chord, Keyline tries Option–Space. You can select Command–Space in Keyline settings after freeing it in Spotlight or your other launcher. On iPhone, open **Open Keyline Search** in Shortcuts and assign it to the Action button or launch it from a Home Screen shortcut. The optional deep link is `keyline://search`. A hardware keyboard uses ↑, ↓, and Return inside the app.

## Browse and Send To

- **Browse** with the folder button or ⌘B on Mac. Choose a root, then use → to enter a folder and ← to retrace your steps. Return opens a selected folder in its default app. Type to filter the current folder. On iPhone, tap a folder and use the Back button. On either platform you can start by searching for a folder and entering it.
- **Browse folders on your device** by choosing **Add Folder** in Settings. A single grant covers descendants. Choose a broad root such as Documents, a volume, or an iCloud Drive folder if the platform's picker offers it. Google Drive browsing uses the same local metadata index as search.
- **Send To** with Tab on a selected file or Drive item. On iPhone, tap the Send To arrow on a result, or press Tab on a hardware keyboard. Type a compatible Mac app, an indexed writable folder, or an action such as Share. Return or a tap chooses the destination. Shift–Tab or Escape cancels.
- **Copy into a folder** by granting it through **Add a copy destination**. From Send To, choose the folder, browse deeper if needed, then choose **Copy here**. This copies local and Files-provider items, leaves originals in place, and rejects an existing item with the same name. For a Drive result, Send To shares or copies its link.
- **Share** presents the system share UI on both devices. On Mac, you can also open the selected file or link in a specific compatible app.

## Search titles or contents

Keyline starts in title-only mode. Search filenames, email subjects, contact names, event titles, and Safari page titles. Learned abbreviations stay available.

Turn on **Full Text** beside the search field or press **⇧⌘F** on Mac. Keyline adds matches from indexed fields and searches the following contents after you type at least two characters.

- **Google Drive** searches text Google has indexed in your connected Drive.
- **Files on Mac** uses Spotlight on locally indexed volumes. Title mode matches filenames. Full Text also matches content that Spotlight has indexed. Choose **Files** to show local matches. Add a folder in Keyline Settings if macOS requires access for Quick Look, browsing, or copying.
- **Files on iPhone** searches folders you’ve added, including available text, CSV, code, Word (.docx), and PDFs with a text layer in Full Text mode. Large files and cloud placeholders may be skipped.
- **Mail** searches headers and message bodies in the connected iCloud Inbox. You can find older messages even if the headers haven’t been indexed locally.
- **Calendar and Reminders** include notes and other indexed fields. **Contacts** includes searchable contact fields. **Safari History** includes URLs.

Title matches still rank ahead of content matches, and learned shortcuts for Full Text stay on the device. Keyline sends content queries to Google Drive or iCloud Mail when the selected filter includes those sources. Local file contents stay on-device.

## Contacts, Reminders, and Apps

- **Contacts** searches names by default. Full Text adds organizations, emails, and phone numbers you permit Keyline to read. Space previews the contact’s details using Quick Look. Return opens Contacts where the system supports the handoff. Contacts details stay in memory, and contact abbreviations stay out of automatic iCloud learning sync.
- **Reminders** searches incomplete reminders across your lists. Full Text includes notes, list names, and formatted due dates. Space previews the reminder’s metadata using Quick Look. Return opens Reminders where the system supports the handoff. Keyline uses EventKit for read-only access to your reminders.
- **Apps on Mac** searches installed apps in standard Applications folders and running apps. Select a result and press Return to launch it.
- **Apps on iPhone** includes starter launch links. To add another app, create a shortcut in Apple Shortcuts with an **Open App** action. In Keyline, open **Settings → Apps → Add an app launcher**, give the item a searchable name, and enter the exact shortcut name. You can also enter an app's launch URL. Custom launchers are stored on the device.

Use the Contacts and Reminders filters or Settings to grant access. iOS supports limited Contacts access when the system offers it.

## Search iCloud Mail and Safari history

- **Mail** reads headers for up to 1,000 recent iCloud inbox messages over IMAP for title-only search. In Keyline Settings, enter your iCloud Mail username or email address and an [app-specific password](https://support.apple.com/en-us/102654). Passwords are stored in Keychain when available. Header previews use a local temporary file. Return asks Apple Mail to open the email by Message-ID where supported. The message must be available in Mail.
- **Safari History on Mac** reads the most recent 20,000 unique pages directly from Safari, including named profiles. Enable **Search live Safari history** in Keyline Settings, then add Keyline.app in **System Settings → Privacy & Security → Full Disk Access** if prompted. If macOS offers folder-specific access, select `~/Library/Safari` and `~/Library/Containers/com.apple.Safari/Data/Library/Safari/Profiles` as needed. Keyline refreshes when its window opens and every 15 seconds while active. The live index stays in memory and includes iPhone and iPad visits that [Safari syncs to the Mac](https://support.apple.com/guide/icloud/what-you-can-do-with-icloud-and-safari-mm9b8da4f328/icloud).
- **Safari History on iPhone** uses a [Safari browsing data export](https://developer.apple.com/documentation/safariservices/importing-data-exported-from-safari). Choose History when exporting, then select the ZIP or History JSON in Keyline Settings. Reimport to refresh. This option also works on Mac with live search off. Use **Clear imported history** to delete the saved snapshot.
- Safari Quick Look shows the page title, URL, and visit date. Return opens the URL in your default browser. Mail and Safari history learning stays local when iCloud learning sync is enabled.
- Local files use Quick Look for the file itself. For remote results, Quick Look shows the indexed metadata. On Mac, Return uses Finder or the associated app for local files. On iPhone, the system’s Open In options handle local documents.

## Connect Google Drive

1. Create or select a project in [Google Cloud Console](https://console.cloud.google.com/), enable **Google Drive API**, and configure the Google Auth Platform consent screen. For a personal Gmail account with **External / Testing**, add your Google account as a test user. A Workspace account may require administrator approval.
2. Add the scope `https://www.googleapis.com/auth/drive.metadata.readonly` in **Data Access**. Create an OAuth client of type **iOS** with bundle ID `org.pinney.keyline`. The same client works on macOS. If you change the bundle ID in Xcode use the same value in Google Cloud.
3. Copy `Configuration/Local.xcconfig.example` to `Configuration/Local.xcconfig`. Enter your Apple team, client ID and reversed client ID, as shown in the example. The reverse of `123-abc.apps.googleusercontent.com` is `com.googleusercontent.apps.123-abc`. This OAuth client has no client secret in the app. For Google Sign-In on Mac, use Apple Development signing and uncomment `KEYLINE_MAC_ENTITLEMENTS = Configuration/Keyline.macOS.entitlements`. Add that setting to an existing `Local.xcconfig` if it already configures Google Sign-In. If you use the iCloud entitlement file, keep that setting instead.
4. Rebuild, open Keyline settings, and connect Google Drive on both devices. The app builds a local index of filenames, folders and open links. It incrementally refreshes after foregrounding and also checks shared drives periodically. Use **Refresh index** to refresh on demand. If Google reports incomplete shared-drive coverage, Settings shows it. Google expires external testing refresh tokens after seven days for this scope. Reconnect after expiration.

[Google Sign-In setup](https://developers.google.com/identity/sign-in/ios/start-integrating) · [Drive API scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth) · [Google token expiration](https://developers.google.com/identity/protocols/oauth2#expiration)

## Other sources and learning

- **Calendar** indexes the past 90 days and the next year from accounts already in Apple Calendar. Space previews the event’s metadata and Return opens Calendar where available.
- **Files** uses Spotlight on Mac and a local title catalog for folders you select on iPhone. The phone scans up to 25,000 entries per folder and skips hidden files. Folder scans request metadata only. A cached title can remain searchable if its provider is temporarily offline. Open, Quick Look and sharing can require downloading the chosen file. Browsing reads each folder directly. Individual pins work on both platforms. Folder and pin grants and their learned queries stay local.
- **Learning** is local by default. In Settings, export it on one device and import it on the other. The import merges counts and assignments and can safely be repeated. To enable automatic learning sync, enable **iCloud Key-value storage** for your App ID with Apple, choose the iCloud entitlement files in `Local.xcconfig`, and enable **Sync learning with iCloud** on both signed builds. Both devices need the same Apple account and bundle ID. iCloud synchronizes asynchronously. It carries usage counts and abbreviations. Each device builds its own file index.
- **iPhone invocation** uses Shortcuts or the app icon. macOS has system-wide hotkeys.

Drive search covers metadata. Google opens the file through its system URL, using the browser or Google app the system selects. The local index contains file names and links, and search learns from opens made in Keyline. It stays usable while offline after a successful index, though opening Drive content can require network access.

## Development

`swift test` exercises the portable search engine and mocked Drive integration. On a Mac, `./script/build_and_run.sh` builds and opens the app. The build workflow checks an Apple silicon Mac package, an unsigned iPhone Release build and an iOS Simulator build. With an installed runtime, the simulator smoke test exercises nested files, bookmark restoration, offline titles, content search, Quick Look eligibility, folder navigation, pinning and deep-link routing. It uses isolated local fixtures. Live OAuth, provider downloads, Open In destinations and Action button behavior require a signed device test.
