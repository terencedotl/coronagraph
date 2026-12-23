# Reporting a security issue

Use [GitHub private vulnerability reporting](https://github.com/terencedotl/coronagraph/security/advisories/new) if available. If the private form is unavailable, ask the maintainer for a private contact channel in a GitHub issue without disclosing the vulnerability.

Include the app version and build number, macOS version, installation method, expected behavior, observed behavior and reproduction steps using synthetic data. Omit access tokens, Keychain contents, real session records, private hostnames and monitoring databases.

## Distribution and local access

- Verify the origin and checksum of the package before installation. The optional installer checks code signature integrity and version. A local signature does not establish Apple Developer ID trust or notarization.
- Keep the private signing identity under your control. The signed app and its XPC service check each other's identifiers and signing certificates. The helper accepts only supported accounts. Anyone able to sign code with that identity is within that trust boundary.
- A provider key and a proxy secret share the same Keychain item. Removing a provider from the sidebar does not revoke a key. See [Privacy and data controls](PRIVACY.md) for credential cleanup and local history.
- Do not expose the local monitoring socket through a public proxy. Software running as your user may be able to query the same data.
