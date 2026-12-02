import Foundation

// MARK: - RelayMasterKey
//
// Deliberately kept OUTSIDE Sync/ and Crypto/: those two directories are what's meant to be
// shared publicly as a design/crypto writeup (see MyPwdTool-doc.md and the plan to open-source
// the relay itself) — this value must never end up in that share. Physically separating it into
// its own top-level folder means "copy Sync/ and Crypto/ for the public writeup" naturally
// excludes it, with no risk of forgetting to scrub a literal out of a file that's otherwise fine
// to publish.
//
// This still compiles directly into the app binary as Swift source — not a bundled resource or
// Info.plist entry, both of which are trivially extracted from a shipped .app/.ipa with
// `plutil`/`unzip`/`codesign -d --entitlements` without even needing a disassembler. Storing the
// bytes XOR-obfuscated additionally means a plain `strings` dump of the binary won't show the
// key in cleartext.
//
// Be clear-eyed about what this does and doesn't achieve: it is NOT real secrecy. Anyone with
// the binary and a disassembler (or just a breakpoint on `base64URL`) can recover the key
// deterministically — no client-embedded secret can be truly hidden from the app that embeds
// it. This matches the honest framing already documented in the relay API spec: the key proves
// "this request came from a legitimate app build," not a user identity — it's anti-abuse gating
// on the registration endpoint, not authentication. The obfuscation here just raises the bar
// above "grep the binary," nothing more.
//
// The actual obfuscated bytes live in RelayMasterKeyData.swift, which is git-ignored (see
// RelayMasterKeyData.swift.template for the file to copy and fill in locally, using
// scripts/generate-relay-master-key.py in the windows-client repo). This file stays committed
// and never carries a real key value.
enum RelayMasterKey {

    static var base64URL: String {
        String(decoding: RelayMasterKeyData.obfuscatedBytes.map { $0 ^ RelayMasterKeyData.obfuscationByte }, as: UTF8.self)
    }
}
