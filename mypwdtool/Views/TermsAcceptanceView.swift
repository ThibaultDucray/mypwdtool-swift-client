import SwiftUI

/// Shown once, before any other screen, until the user accepts the Terms and Conditions —
/// and again after every app update, since RootView gates on the accepted version matching
/// the current one, not just a plain accepted/not-accepted flag (added 2026-09-08).
/// Placeholder body text — final legal text lives at the linked website URL and will replace
/// this once available; the acceptance flag/gate itself doesn't change when that happens.
struct TermsAcceptanceView: View {
    @AppStorage("acceptedTermsVersion") private var acceptedTermsVersion: String = ""
    @State private var showDeclineConfirm = false

    private let termsURL = URL(string: "https://tducray.fr/mypwdtool/terms-and-conditions/")!

    private var currentAppVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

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
                acceptedTermsVersion = currentAppVersion
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            // Matches the Kotlin clients' own Decline path (added 2026-09-08) — a confirmed quit,
            // since the app cannot be used without accepting.
            Button("Decline", role: .destructive) {
                showDeclineConfirm = true
            }
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: 480)
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 420)
        #endif
        .alert("Quit without accepting?", isPresented: $showDeclineConfirm) {
            Button("Quit", role: .destructive) {
                exit(0)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("MyPwdTool cannot be used without accepting the Terms and Conditions. The app will now close.")
        }
    }
}
