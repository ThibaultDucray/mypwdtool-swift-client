import SwiftUI

/// Shown once, before any other screen, until the user accepts the Terms and Conditions.
/// Placeholder body text — final legal text lives at the linked website URL and will replace
/// this once available; the acceptance flag/gate itself doesn't change when that happens.
struct TermsAcceptanceView: View {
    @AppStorage("hasAcceptedTerms") private var hasAcceptedTerms: Bool = false

    private let termsURL = URL(string: "https://tducray.fr/mypwdtool/terms-and-conditions/")!

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield")
                .font(.system(size: 48))
                .foregroundStyle(.tint)

            Text("Terms and Conditions")
                .font(.title2.bold())

            Text("Before using MyPwdTool, please review and accept our Terms and Conditions. MyPwdTool encrypts your data on your device, but no security system is infallible — the Terms explain what MyPwdTool does and does not guarantee.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Link("Read the Terms and Conditions", destination: termsURL)
                .font(.body)

            Button("I Accept") {
                hasAcceptedTerms = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: 480)
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 420)
        #endif
    }
}
