# Hangar on iPhone and iPad

The app shows what Hangar on one of your Macs last read: Macs, runners, queue and recent failures. It changes nothing.

The Mac writes that reading to your private iCloud database (CloudKit), encrypted, and the phone reads it. The phone needs
no SSH key, GitHub token or VPN. The reading holds Mac, repository, branch and job names.

**Status:** a Mac build signed for iCloud has written a reading (Development environment). An iPhone has shown it. The
Production environment and notarised release are untested.

## Set up

You need a paid Apple developer account. The first signed build registers an iCloud container in it, which Apple does not
let you delete.

1. In `Local.xcconfig`, set `DEVELOPMENT_TEAM` and uncomment the three iCloud lines. Use your own identifiers.
2. `xcodegen`, then run the `HangarMobile` scheme from Xcode on your iPhone or iPad.
3. Run the `Hangar` scheme signed for iCloud on the Mac, and turn on **Settings ▸ iPhone and iPad**.
4. Both devices must use the same Apple Account, with iCloud on.

A new container can take a few minutes before CloudKit serves it ("Bad Container" until then).

Builds you run from Xcode use CloudKit's Development environment. A release uses Production: first deploy the record type
`Snapshot`, and `Alert` (fields `at`, Date/Time, and `kind`, String), to Production in CloudKit Console.

The bell on the phone switches alerts on: a notification when a job fails or a runner stalls, while the Mac is sharing.

`scripts/release.sh` sees the iCloud lines and archives and exports the app, so Xcode makes the Developer ID provisioning
profile. An app signed with such a profile stops launching if the profile expires.

The reading updates only while that Mac is awake and Hangar is open. The phone warns after three minutes without one.
