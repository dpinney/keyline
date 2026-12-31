# Keyline keyboard

On iPhone or iPad, open **Settings → General → Keyboard → Keyboards → Add New Keyboard** and choose **Keyline**. Leave Full Access off. Open **Keyboard Library → Set up** in Keyline, tap the practice field and hold the globe to switch keyboards. Type an alias, then tap a result. With an empty library, try `qr` for the sample reply.

**Moving from Keyline Keyboard?** Install the new Keyline build on the same device before removing the old app. Open the keyboard library and check your pins and snippets. Both apps use the existing on-device catalog. Use **Library → … → Export snippets and links** for a portable JSON copy. This includes permanent entries, aliases and pins. Temporary clips and clipboard history stay out of the export. Switch to the keyboard named Keyline before deleting the older app.

## What appears on the keyboard

- Add a snippet, HTTPS link or file link in **Library**. Swipe right to pin, left to delete. Assign a short alias to make the entry easy to find. Insertion preserves the original spacing, line breaks and URL parameters. File links leave sharing permissions unchanged.
- Turn on keyboard sharing in **Clipboard History** to include up to 100 recent text items. Use the filter button and select **History**. Each value must fit in 2,048 UTF-8 bytes. Longer text, images and local files stay in the app. The keyboard rechecks expiry and the shared snapshot on each insertion.
- To share only queued items, leave history sharing off and enable **Clipboard Settings → Show queue on Keyline Keyboard**. In History, choose **Add to Queue** in the order you want. Return to the keyboard with an empty search and the **All** filter. Tap **Paste Next** once per item. The preview shows what will go into the current field. At the end, **Restart** returns to the first item without inserting anything.
- The queue shares up to 100 text items or links as plain text. Each must fit in 2,048 UTF-8 bytes. They expire after ten minutes or sooner if the original clip expires. **Restart Keyboard Queue** in Settings renews the ten minutes. Clearing the app queue or turning off queue sharing removes its snapshot. Keyboard progress is local to the keyboard process and may reset when iOS restarts it. Pasting on the keyboard leaves the app’s queue intact.
- Save text in **Clips** for ten minutes. **Clip +** captures selected text into a separate, memory-only session for up to ten minutes when a host makes the selection available. Each temporary list holds up to 20 clips. The keyboard trash buttons affect only session clips.
- Backspace edits the search. The arrows move the host cursor. **Date** inserts the local date as YYYY-MM-DD. Some apps and secure fields disable third-party keyboards.

The extension never requests Full Access. It reads the shared catalog and the optional history and paste queue snapshots. Apple documents [read-only access to shared containers](https://developer.apple.com/documentation/uikit/configuring-open-access-for-a-custom-keyboard). The app writes protected files and excludes them from backup. Expired items stop appearing automatically. The app cleans up disk records when it can run. Avoid secrets in items shared with the keyboard.

## Import

Use **Library → … → Import JSON from Files**. Review the count before replacing permanent items. Files may contain a dictionary of aliases to snippets or an array like this one.

```json
[
  {"title":"Quick reply","alias":"qr","kind":"snippet","value":"Thanks for checking.","pinned":true},
  {"title":"Guide","alias":"gd","url":"https://example.invalid/guide"},
  {"title":"Manual","alias":"mp","kind":"file","value":"https://example.invalid/manual.pdf"}
]
```

The limit is 5,000 items and 4 MB. Titles may use up to 256 UTF-8 bytes, aliases 64 and values 2,048. A malformed record rejects the entire import.

## Checks

From the repository root, run `sh KeyboardKit/Scripts/test.sh`. The synthetic host covers insertion, queue order, expiry, migration, clipboard revocation and layout. On a signed device, test a unique snippet and a shared clipboard item with Full Access off, then turn off sharing and switch keyboards to verify removal. Queue two distinct items. Check that two taps insert them in order, that a third only restarts the queue, and that clearing the queue in Keyline removes the row on return. Test only in an unsent draft.
