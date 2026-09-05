import SwiftUI

// MARK: - HealthFilter

enum HealthFilter: String, CaseIterable, Identifiable {
    case all      = "All"
    case weak     = "Weak"
    case reused   = "Reused"
    case outdated = "Outdated"
    case breached = "Breached"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .all:      return "checkmark.shield"
        case .weak:     return "exclamationmark.shield"
        case .reused:   return "arrow.triangle.2.circlepath"
        case .outdated: return "clock.badge.exclamationmark"
        case .breached: return "shield.slash"
        }
    }

    /// "All" doesn't read as an adjective the way the other cases do — `rawValue.lowercased()`
    /// alone produces the nonsensical "No all passwords found," so this needs its own wording
    /// rather than a single interpolated template across every case.
    var noneFoundDescription: String {
        switch self {
        case .all:      return String(localized: "No vulnerable passwords found.")
        case .weak:     return String(localized: "No weak passwords found.")
        case .reused:   return String(localized: "No reused passwords found.")
        case .outdated: return String(localized: "No outdated passwords found.")
        case .breached: return String(localized: "No breached passwords found.")
        }
    }
}

// MARK: - PasswordHealthView

struct PasswordHealthView: View {

    @StateObject private var viewModel = PasswordHealthViewModel()
    /// The breach-check scan itself lives on this app-level singleton, not the view model, so
    /// closing this view no longer cancels an in-progress scan (see BreachCheckService.swift).
    @ObservedObject private var breachService = BreachCheckService.shared
    /// Called when the user taps an entry row so the caller can navigate to it.
    var onSelectEntry: ((UUID) -> Void)?

    @State private var activeFilter: HealthFilter = .all

    var body: some View {
        Group {
            if viewModel.isLoading {
                ProgressView("Analysing passwords…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    scoreSection
                    if breachService.isChecking { breachProgressRow }
                    if showSection(.weak)     { weakSection     }
                    if showSection(.reused)   { reusedSection   }
                    if showSection(.outdated) { outdatedSection }
                    if showSection(.breached) { breachedSection }
                    if viewModel.issues.isEmpty {
                        Section {
                            ContentUnavailableView(
                                "Nothing to audit",
                                systemImage: "checkmark.shield",
                                description: Text("No login entries with passwords found.")
                            )
                        }
                    } else if filteredEmpty {
                        Section {
                            ContentUnavailableView(
                                "All good",
                                systemImage: "checkmark.shield.fill",
                                description: Text(activeFilter.noneFoundDescription)
                            )
                            .foregroundStyle(.green)
                        }
                    }
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #else
                .listStyle(.inset)
                #endif
                .safeAreaInset(edge: .top, spacing: 0) {
                    filterBar
                }
            }
        }
        .navigationTitle("Password Health")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .confirmationAction) {
                if viewModel.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Button { viewModel.load() } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Button { viewModel.checkAllBreaches() } label: {
                    if breachService.isChecking {
                        Label("Stop breach check", systemImage: "stop.circle")
                    } else {
                        Label("Check all breaches", systemImage: "shield.slash")
                    }
                }
                .disabled(viewModel.isLoading)
            }
            #else
            ToolbarItemGroup(placement: .automatic) {
                if viewModel.isRefreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Button { viewModel.load() } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .help("Refresh audit")
                }
                Button { viewModel.checkAllBreaches() } label: {
                    if breachService.isChecking {
                        Label("Stop breach check", systemImage: "stop.circle")
                    } else {
                        Label("Check all breaches", systemImage: "shield.slash")
                    }
                }
                .help(breachService.isChecking ? "Stop breach check" : "Check all passwords against HaveIBeenPwned")
                .disabled(viewModel.isLoading)
            }
            #endif
        }
        .alert("Error", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("OK") { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .onAppear { viewModel.load() }
    }

    // MARK: - Filter helpers

    private func showSection(_ filter: HealthFilter) -> Bool {
        guard activeFilter == .all || activeFilter == filter else { return false }
        switch filter {
        case .weak:     return !viewModel.weakEntries.isEmpty
        case .reused:   return !viewModel.reusedEntries.isEmpty
        case .outdated: return !viewModel.outdatedEntries.isEmpty
        case .breached: return !viewModel.breachedEntries.isEmpty
        case .all:      return true
        }
    }

    /// True when the active filter yields no results (show "all good" placeholder).
    private var filteredEmpty: Bool {
        switch activeFilter {
        case .all:      return viewModel.affectedCount == 0
        case .weak:     return viewModel.weakEntries.isEmpty
        case .reused:   return viewModel.reusedEntries.isEmpty
        case .outdated: return viewModel.outdatedEntries.isEmpty
        case .breached: return viewModel.breachedEntries.isEmpty
        }
    }

    // MARK: - Filter bar

    @ViewBuilder
    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(HealthFilter.allCases) { filter in
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { activeFilter = filter }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: filter.systemImage)
                                .font(.system(size: 11, weight: .semibold))
                            Text(LocalizedStringKey(filter.rawValue))
                                .font(.system(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            activeFilter == filter
                                ? Color.accentColor
                                : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                        .foregroundStyle(activeFilter == filter ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }

    // MARK: - Score header

    @ViewBuilder
    private var scoreSection: some View {
        Section {
            HStack(spacing: 20) {
                // Circular score gauge
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.15), lineWidth: 8)
                        .frame(width: 72, height: 72)
                    Circle()
                        .trim(from: 0, to: CGFloat(viewModel.healthScore) / 100)
                        .stroke(scoreColor, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                        .frame(width: 72, height: 72)
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.6), value: viewModel.healthScore)
                    Text("\(viewModel.healthScore)")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundStyle(scoreColor)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(scoreLabel)
                        .font(.headline)
                    HStack(spacing: 16) {
                        statBadge(count: viewModel.weakEntries.count,
                                  label: "Weak", color: .red,
                                  filter: .weak)
                        statBadge(count: viewModel.reusedEntries.count,
                                  label: "Reused", color: .orange,
                                  filter: .reused)
                        statBadge(count: viewModel.outdatedEntries.count,
                                  label: "Outdated", color: .yellow,
                                  filter: .outdated)
                        statBadge(count: viewModel.breachedEntries.count,
                                  label: "Breached", color: .red,
                                  filter: .breached)
                    }
                }
                Spacer()
            }
            .padding(.vertical, 6)
        } footer: {
            Text("\(viewModel.issues.count) login entries analysed.")
                .font(.caption)
        }
    }

    private var scoreColor: Color {
        switch viewModel.healthScore {
        case 90...100: return .green
        case 70..<90:  return .yellow
        case 50..<70:  return .orange
        default:       return .red
        }
    }

    private var scoreLabel: String {
        switch viewModel.healthScore {
        case 90...100: return String(localized: "Excellent")
        case 70..<90:  return String(localized: "Good")
        case 50..<70:  return String(localized: "Fair")
        default:       return String(localized: "Needs attention")
        }
    }

    @ViewBuilder
    private func statBadge(count: Int, label: String, color: Color, filter: HealthFilter) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { activeFilter = (activeFilter == filter) ? .all : filter }
        } label: {
            VStack(spacing: 2) {
                Text("\(count)")
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(count > 0 ? color : .secondary)
                Text(LocalizedStringKey(label))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(
                activeFilter == filter ? color.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Weak section

    @ViewBuilder
    private var weakSection: some View {
        Section {
            ForEach(viewModel.weakEntries) { issue in
                issueRow(issue) {
                    HStack(spacing: 6) {
                        if let s = issue.strength {
                            strengthPill(s)
                        }
                    }
                }
            }
        } header: {
            Label("Weak passwords (\(viewModel.weakEntries.count))",
                  systemImage: "exclamationmark.shield")
        } footer: {
            Text("Passwords rated below 'Strong'. Consider using the built-in generator.")
                .font(.caption)
        }
    }

    // MARK: - Reused section

    @ViewBuilder
    private var reusedSection: some View {
        Section {
            ForEach(viewModel.reusedEntries) { issue in
                issueRow(issue) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Reused ×\(issue.reusedWith.count + 1)")
                            .font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15), in: Capsule())
                            .foregroundStyle(.orange)
                        if !issue.reusedWith.isEmpty {
                            Text(issue.reusedWith.map { $0.name }.joined(separator: ", "))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        } header: {
            Label("Reused passwords (\(viewModel.reusedEntries.count))",
                  systemImage: "arrow.triangle.2.circlepath")
        } footer: {
            Text("The same password is used for multiple entries. A breach of one exposes all.")
                .font(.caption)
        }
    }

    // MARK: - Outdated section

    @ViewBuilder
    private var outdatedSection: some View {
        Section {
            ForEach(viewModel.outdatedEntries) { issue in
                issueRow(issue) {
                    if let days = issue.daysSinceRotation {
                        Text("\(days / 365)y \(days % 365 / 30)m ago")
                            .font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.yellow.opacity(0.15), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Label("Not rotated in 12+ months (\(viewModel.outdatedEntries.count))",
                  systemImage: "clock.badge.exclamationmark")
        } footer: {
            Text("Password age is measured from the last time it was changed.")
                .font(.caption)
        }
    }

    // MARK: - Shared row

    @ViewBuilder
    private func issueRow<Badge: View>(_ issue: PasswordIssue,
                                       @ViewBuilder badge: () -> Badge) -> some View {
        if let callback = onSelectEntry {
            Button {
                callback(issue.entryID)
            } label: {
                issueContent(issue: issue, badge: badge(), showChevron: true)
            }
            .buttonStyle(.plain)
        } else {
            issueContent(issue: issue, badge: badge(), showChevron: false)
        }
    }

    @ViewBuilder
    private func issueContent<Badge: View>(issue: PasswordIssue,
                                           badge: Badge,
                                           showChevron: Bool) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(red: 0.33, green: 0.34, blue: 0.98).opacity(0.15))
                    .frame(width: 28, height: 28)
                Image(systemName: "key.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(red: 0.33, green: 0.34, blue: 0.98))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.entryName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let u = issue.username, !u.isEmpty {
                    Text(u)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            badge
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }

    // MARK: - Breached section

    @ViewBuilder
    private var breachedSection: some View {
        Section {
            ForEach(viewModel.breachedEntries) { issue in
                issueRow(issue) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(issue.hibpBreachCount ?? 0) breach\(issue.hibpBreachCount == 1 ? "" : "es")")
                            .font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.red.opacity(0.15), in: Capsule())
                            .foregroundStyle(.red)
                        if let d = issue.hibpCheckedAt {
                            Text(d.formatted(.relative(presentation: .named)))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Label("Breached passwords (\(viewModel.breachedEntries.count))",
                  systemImage: "shield.slash")
        } footer: {
            Text("Found in known data breaches via HaveIBeenPwned (k-anonymity — your password never leaves the device).")
                .font(.caption)
        }
    }

    // MARK: - Breach check progress row

    @ViewBuilder
    private var breachProgressRow: some View {
        Section {
            HStack(spacing: 12) {
                ProgressView(value: Double(breachService.progress),
                             total: Double(max(breachService.total, 1)))
                    .progressViewStyle(.linear)
                Text("\(breachService.progress)/\(breachService.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button {
                    viewModel.checkAllBreaches()   // second tap cancels
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        } header: {
            Label("Checking breaches…", systemImage: "shield.slash")
        }
    }

    // MARK: - Strength pill

    @ViewBuilder
    private func strengthPill(_ strength: PasswordStrength) -> some View {
        Text(strength.label)
            .font(.caption)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(strength.color.opacity(0.15), in: Capsule())
            .foregroundStyle(strength.color)
    }
}
