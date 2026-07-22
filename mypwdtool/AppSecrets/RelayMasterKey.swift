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
enum RelayMasterKey {

    private static let obfuscationByte: UInt8 = 0x5A

    /// XOR-obfuscated UTF-8 bytes of the base64url-encoded master key (must match the relay's
    /// own RELAY_MASTER_KEY). To regenerate after rotating the key on the server:
    ///   let raw = Array("<new base64url key>".utf8)
    ///   raw.map { $0 ^ 0x5A }   // paste the resulting bytes below
    private static let obfuscatedBytes: [UInt8] = [
        0x0F, 0x16, 0x62, 0x68, 0x19, 0x38, 0x6A, 0x77, 0x2F, 0x08, 0x6A, 0x08,
        0x08, 0x1F, 0x08, 0x0E, 0x12, 0x09, 0x31, 0x62, 0x62, 0x0C, 0x29, 0x1E,
        0x20, 0x1D, 0x31, 0x63, 0x2C, 0x29, 0x0C, 0x09, 0x62, 0x2F, 0x3B, 0x02,
        0x31, 0x0B, 0x36, 0x3C, 0x12, 0x69, 0x1B,
    ]

    static var base64URL: String {
        String(decoding: obfuscatedBytes.map { $0 ^ obfuscationByte }, as: UTF8.self)
    }
}
