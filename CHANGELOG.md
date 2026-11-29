# Changelog

Meeting Archive for macOS follows [semantic versioning](https://semver.org): the major number changes when something stops working the way it did (the archive's format, what assistants can call), the minor number for new features, the patch number for fixes. The build number Apple sees is separate and counts commits.

## 1.2.0 (not yet released)

- **Opening at login is asked, not assumed.** Setup's last page has a checkbox, "Open Meeting Archive when I log in", with the reason beside it. Ticked to start with in the direct download; unticked in the App Store version, whose rules (2.4.5(iii)) require the user's consent before anything starts at login. The answer is also whether an assistant may reopen the app if it stops. Settings → General can change it at any time.

## 1.1.0 (not released on its own; part of 1.2.0)

Backups that take no thought, and a new Mac that sets itself up from them.

- **iCloud Drive by default.** Setup suggests iCloud Drive for backups before any other cloud drive. In the App Store version it is the app's own iCloud Drive folder (iCloud Drive › Meeting Archive › Backups), which needs no permission dialog. Google Drive, Dropbox and any other folder are still one click away.
- **A copy that keeps up.** Whenever meetings are added or changed, `meetings-latest.db.gz` in the backup folder is refreshed within the hour, so the cloud is never more than about an hour behind. The dated nightly copies stay the history, and pruning never touches the latest copy.
- **Bring it back on a new Mac.** If setup finds a backup where it would put them and there is no archive on this Mac yet, it offers to bring the newest one back (waiting for iCloud to download it if needed) and carries on backing up to the same place.
- Folder names read as people say them: "iCloud Drive › Meeting Archive › Backups".

## 1.0.0 (not released)

Uploaded to App Store Connect as builds 11 (refused in processing: a quarantine attribute on the provisioning profile) and 13 (processed, never submitted); 1.2.0 was submitted instead. The first version: one archive of every meeting from Granola and Jamie, search, Claude and other assistants connected over MCP, nightly checked backups, a record of what assistants asked. Available as a notarized download with a 14-day trial and as a sandboxed Mac App Store app.
