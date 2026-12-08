# Code signing policy

Free code signing provided by [SignPath.io](https://signpath.io), certificate by [SignPath Foundation](https://signpath.org).

## Scope

Official Windows release binaries (`3code.exe` in `3code-windows-amd64.zip` on [GitHub Releases](https://github.com/capocasa/3code/releases)) are Authenticode-signed using the SignPath Foundation certificate.

Non-tag CI builds (`main` and feature branches) are signed with SignPath's self-signed `test-signing` certificate so the signing pipeline stays continuously exercised and developers testing `main` builds can optionally verify/trust the test certificate locally. The SignPath Foundation production certificate is used exclusively for manually approved tagged releases.

## Build and approval process

- All signed binaries are built automatically on GitHub-hosted runners from tagged commits in the public [`capocasa/3code`](https://github.com/capocasa/3code) repository via [`.github/workflows/windows.yml`](../.github/workflows/windows.yml).
- Release signing (`release-signing` policy) requires manual approval before SignPath applies the SignPath Foundation certificate and RFC 3161 timestamp.
- Each release publishes `SHASUMS256.txt` alongside the archives, and the installers verify archive checksums before installing.

## Team roles

- **Author / Reviewer / Approver:** Carlo Capocasa ([`@capocasa`](https://github.com/capocasa))

## Privacy

3code collects no telemetry, analytics, or crash reports. It does not transmit user data to third parties except to the LLM provider and web-search endpoints configured or invoked by the user, plus optional GitHub Releases update checks when auto-update is enabled.

See the full [privacy policy](https://3code.capocasa.dev/privacy.html).
