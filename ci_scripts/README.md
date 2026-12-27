# Keyline Apple builds

Open `Keyline.xcodeproj` and select the paid team for the Keyline target. In Xcode, choose **Product → Xcode Cloud → Create Workflow** or the equivalent option in the Cloud navigator. Limit source access to this repository. The project uses the shared Keyline scheme and the Xcode dependency lockfile in the project workspace.

Start with a manual iOS archive on the setup branch. Use automatic signing and the registered bundle ID `org.pinney.keyline`. Check the archive before enabling internal TestFlight distribution. If Apple requests a different identifier, check the OAuth client registration first. The KeylinePhoneTests scheme is for Simulator tests.

The post-clone script uses Apple's team ID and optionally the public iOS OAuth client ID in `KEYLINE_GOOGLE_CLIENT_ID`. No credentials belong in the repository. The script leaves the GitHub configuration alone. Run `bash script/tests/xcode_cloud.sh` to check it with temporary fixtures.

For macOS, use a separate manual archive and a notarization post-action to test direct distribution. This produces the standalone sandboxed app. Test it away from the installed copy. The current GitHub updater requires its existing local signer. Keep the notarized candidate out of the automatic update feed until a migration is tested.

After dependency changes, resolve packages in Xcode, review and commit the updated project lockfile.
