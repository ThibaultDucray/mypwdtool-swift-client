import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - FieldForm / FieldSection
//
// Cross-platform replacement for `Form { ... }.formStyle(.grouped)` + `Section { ... }`.
//
// `.formStyle(.grouped)` is documented by Apple as "leading aligned labels and TRAILING
// aligned controls" — on macOS this makes every TextField's text render right-aligned,
// regardless of any `.multilineTextAlignment`/`.frame(alignment:)` modifier applied to the
// field itself (confirmed: no per-field modifier can override it — see
// https://www.hackingwithswift.com/forums/swiftui/textfield-in-grouped-form-not-showed-as-leading/28440).
// The only real fixes are a full custom `FormStyle` (needs macOS 15+ APIs) or not using
// Form's grouped style at all. This is the latter: a plain, framework-independent VStack
// layout that looks like a grouped form (rounded card per section) but has no macOS-specific
// alignment behavior to fight — content renders exactly as it's laid out, identically on
// both platforms.

/// Drop-in replacement for `Form { content }.formStyle(.grouped)`.
struct FieldForm<Content: View>: View {
    @ViewBuilder let content: Content
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                content
            }
            .padding()
            // On a regular-width layout (iPad, a wide split-view pane, "iPhone Duo"/foldables
            // open wide) letting the card stretch to the full available width left a huge empty
            // gutter down the right edge with the Save button/favorite star floating alone in it
            // — the inner content never had anything forcing it wider than its intrinsic size, so
            // it just sat pinned left. Capping and centering only in that size class fixes the
            // wide layout without touching the compact (iPhone) one, where this frame is already
            // ~screen-width and the cap never engages.
            #if os(iOS)
            .frame(maxWidth: horizontalSizeClass == .regular ? 700 : .infinity, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            #else
            .frame(maxWidth: .infinity, alignment: .leading)
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 420)
        #endif
    }
}

/// Drop-in replacement for SwiftUI's `Section`, supporting the same shapes used in this app:
/// no header/footer, a view-builder header, a view-builder header + footer, or a plain string
/// title. Renders as a header line above a rounded-rect "card" containing the content, with
/// an optional footer line below — matching the grouped-Form look without inheriting its
/// macOS alignment quirk.
struct FieldSection<Content: View, Header: View, Footer: View>: View {
    let header: Header
    let footer: Footer
    let content: Content

    init(@ViewBuilder content: () -> Content) where Header == EmptyView, Footer == EmptyView {
        self.content = content()
        self.header = EmptyView()
        self.footer = EmptyView()
    }

    init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header) where Footer == EmptyView {
        self.content = content()
        self.header = header()
        self.footer = EmptyView()
    }

    init(@ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) where Header == EmptyView {
        self.content = content()
        self.header = EmptyView()
        self.footer = footer()
    }

    init(@ViewBuilder content: () -> Content, @ViewBuilder header: () -> Header, @ViewBuilder footer: () -> Footer) {
        self.content = content()
        self.header = header()
        self.footer = footer()
    }

    init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content) where Header == Text, Footer == EmptyView {
        self.content = content()
        self.header = Text(titleKey)
        self.footer = EmptyView()
    }

    init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) where Header == Text {
        self.content = content()
        self.header = Text(titleKey)
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            footer
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - FieldRow

/// A single field's caption-above-value row — the small secondary-colored label sits directly
/// above its control, inside a `FieldSection`'s card, rather than as a section-level header.
/// Use this instead of a `FieldSection(header:)` whenever a card holds exactly one editable
/// field (a `TextField`/`SecureField`): a section-level header sits above the *whole card* and
/// reads as a section title, not a field label, which looked inconsistent with fields that use
/// this row style directly (originally built for `EntryDetailView`, shared here so every screen
/// gets the same look).
@ViewBuilder
func fieldRow<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 3) {
        Text(label).font(.caption).foregroundStyle(.secondary)
        HStack(spacing: 8) { content() }
            .fieldBackground()
    }
    .padding(.vertical, 2)
}

// MARK: - Field background

/// Every `TextField`/`SecureField` in this app relies on macOS's default (`.automatic`)
/// `TextFieldStyle`, which outside a `List`/`Form` renders as a bordered `NSTextField` — a white
/// background *and* a thin grey bezel outline. The outline reads as a stray line/graphical
/// artifact against this app's flat `FieldSection` cards; the white background is wanted (kept
/// consistent with the Kotlin/Windows client's own field styling), the outline is not.
/// `.textFieldStyle(.plain)` strips the native chrome entirely (background included), so this
/// reintroduces just the background — using the adaptive `textBackgroundColor` rather than a
/// hardcoded white so it still reads correctly in dark mode (worth a visual check there, and on
/// Windows once the Kotlin client gets dark-theme support, which doesn't exist yet — see
/// `feedback_windows_ui_style.md` in memory).
extension View {
    @ViewBuilder
    func fieldBackground() -> some View {
        #if os(macOS)
        self
            .textFieldStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        #else
        // Previously a no-op here, which left the field fully transparent against the
        // FieldSection card's own gray tint — an editable field became visually
        // indistinguishable from its own non-editable surroundings ("gray on gray",
        // reproduced live in both light and dark mode, 2026-09-09). `.textFieldStyle(.plain)`
        // matches macOS's own reset above; the background is deliberately a fixed white/dark-gray
        // pair rather than an adaptive system color, since `UIColor.secondarySystemBackground`
        // (the obvious "give it a background" choice) renders the same shade as the card itself
        // in dark mode, reproducing the exact bug this fixes.
        self
            .textFieldStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.24, alpha: 1) : .white }),
                in: RoundedRectangle(cornerRadius: 6)
            )
        #endif
    }
}
