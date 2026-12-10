# Fuente Privacy Policy

Effective December 9, 2026

Fuente exports your Apple Health data to places you choose. The Fuente iPhone app does not collect, sell or share your data, and its developers never see it.

## What Fuente collects

The iPhone app collects nothing. It has no accounts, no analytics, no advertising, no crash reporting and no tracking. It contains no third-party SDKs that collect data.

The optional self-hosted server has one opt-in usage report, which is off by default. If whoever runs the server sets `TELEMETRY_ENABLED=true`, the server sends a single report when it first starts, to https://telemetry-worker.amalgamated-tools.workers.dev unless `TELEMETRY_ENDPOINT` points elsewhere. The report contains a random installation ID, the server's version, operating system and processor type, and the time. It contains no health data and nothing about you.

## Your health data

With your permission, Fuente reads health data from Apple Health on your iPhone. You choose which types it can read in the Health permission sheet, and you can change that at any time in Health → your profile → Apps → Fuente.

Fuente sends that data only to the destination you set up:

- **A folder you choose,** on your iPhone or in a cloud folder you pick in the Files app. If you pick a cloud folder, that service's own privacy policy applies to the files.
- **A Fuente server you run yourself.** Data goes only to the address you enter or scan. Connections use HTTPS, except to addresses on your local network or Tailscale.

Fuente never sends your health data anywhere else. It doesn't write to Apple Health and doesn't use your health data for advertising or any purpose other than the export you set up.

## Data stored on your iPhone

To pick up where the last export stopped, Fuente keeps the following on your iPhone:

- your export settings: the chosen folder or the server address
- your server's access token, in the iPhone's Keychain
- a record of how far each type of health data has been exported
- a copy of the last profile it exported (date of birth, biological sex, blood type, skin type, wheelchair use and activity move mode, for whichever you've shared), so it can tell when your profile changes and export it again

Fuente's diagnostic messages stay in your iPhone's system log and aren't sent to anyone. Deleting Fuente removes its settings, export progress and profile copy. iOS may keep the access token in the Keychain after the app is deleted; to remove it, tap Remove Saved Token in Fuente's Settings, then Save, before deleting the app. Data already exported stays in your folder or on your server until you delete it there.

## Children

Fuente isn't directed at children, and the iPhone app collects no data from anyone.

## Changes

If this policy changes, the new version will be posted here with a new effective date.

## Contact

Questions about this policy: open an issue at https://github.com/amalgamated-tools/fuente/issues.
