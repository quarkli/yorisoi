# Android release checklist

An APK passing CI is a release candidate, not proof that calling works on real devices.

## Automated gates

- Reject a `versionCode` whose update manifest already exists in a GitHub release.
- Run Flutter signaling and description reassembly tests.
- Run relay authentication, offline delivery, ordered multi-part delivery, and TURN response tests.
- Build, sign, and verify the APK with the project signing key.

## Required two-device smoke test

Use two devices updated to the exact same release candidate and record the release tag and `versionCode`.

1. On the same Wi-Fi, place and answer a call in both directions.
2. Confirm local and remote video, two-way audio, and clean hang-up.
3. Start authorized remote assistance.
4. Confirm the companion screen is visible and one harmless control action succeeds.
5. Repeat once after force-stopping and reopening both apps.
6. Only after the same-Wi-Fi test passes, repeat the call and remote-assistance test across different networks.

If a test fails, record only the displayed diagnostic code, both roles, a temporary random correlation ID, stage, elapsed time, and error category. Never record media, full SDP/ICE, IP addresses, device or pairing identifiers, keys, or credentials.

## Relay deployment gate

- Verify `/health` reports the expected protocol version from the intended Git commit.
- Verify registration, delivery acknowledgement, and TURN response against the deployed service.
- Do not infer a Render deployment from a Git push or from a successful APK workflow.

Promote a candidate as fixed only after the same-Wi-Fi call and remote-assistance smoke test passes on real devices.
