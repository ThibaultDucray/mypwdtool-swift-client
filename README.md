# MyPwdTool — Swift client (macOS / iOS)

Zero-knowledge password manager: the macOS and iOS client, built in Swift/SwiftUI. Vault storage,
encryption, AutoFill, and the end-to-end-encrypted multi-device sync engine all live here — see
`Crypto/`, `Sync/`, and `AutoFillProvider*` for the core.

## Website

For information, downloads, and the user manual, see **[mypwdtool.com](https://mypwdtool.com)**.

## Open source

This entire repository is open source under the **MIT license** — see [`LICENSE`](LICENSE). The
sync protocol and encryption design are documented on the website at
[mypwdtool.com/open-source](https://mypwdtool.com/open-source/) and
[mypwdtool.com/security](https://mypwdtool.com/security/).

The relay server these clients talk to is also open source:
[github.com/ThibaultDucray/e2eerelay](https://github.com/ThibaultDucray/e2eerelay).

## Related repository

- **[mypwdtool-windows-client](https://github.com/ThibaultDucray/mypwdtool-windows-client)** —
  the Kotlin Multiplatform client (Windows, Android, older Intel Macs, Linux). Both clients
  implement the same wire format and cryptographic protocol, cross-verified byte-for-byte against
  each other, so devices on either platform can sync in the same group.
