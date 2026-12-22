# Hangar on iPhone and iPad

The app shows what Hangar on one of your Macs last read: Macs, runners, queue and recent failures. It changes nothing.

The Mac writes that reading to your private iCloud database (CloudKit), encrypted, and the phone reads it. The phone needs
no SSH key, GitHub token or VPN. The reading holds Mac, repository, branch and job names.

**Status: the iCloud link has not yet been run with a real signed build.** The app and the Mac side are tested without it.

## Set up

You need a paid Apple developer account. The first signed build registers an iCloud container in it, which Apple does not
let you delete.

1. In `Local.xcconfig`, set `DEVELOPMENT_TEAM` and uncomment the two iCloud lines. Use your own identifiers.
2. `xcodegen`, then run the `HangarMobile` scheme from Xcode on your iPhone or iPad.
3. Run the `Hangar` scheme signed for iCloud on the Mac, and turn on **Settings ▸ iPhone and iPad**.
4. Both devices must use the same Apple Account, with iCloud on.

The entitlements ask for CloudKit's Production environment, so the record type `Snapshot` may have to be deployed from
Development in CloudKit Console first.

For a notarised release, create a Developer ID provisioning profile with iCloud and set
`HANGAR_PROVISIONING_PROFILE` to its name before `scripts/release.sh`. An app signed with such a profile stops launching
if the profile expires.

The reading updates only while that Mac is awake and Hangar is open. The phone warns after three minutes without one.
