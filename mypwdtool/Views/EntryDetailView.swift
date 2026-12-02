import SwiftUI

struct EntryDetailView: View {

    @StateObject private var viewModel: EntryDetailViewModel
    var onSaved: ((UUID) -> Void)?
    var onDirtyChanged: ((Bool) -> Void)?
    var onDeleted: ((UUID) -> Void)?
    var onSelectSimilarEntry: ((UUID) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var showPasswordGenerator = false
    @State private var showHistory = false
    @State private var isDirty = false
    @State private var showQRScanner = false
    @State private var showTOTPClearConfirm = false
    @State private var pendingQRScan = false   // true = confirm is for QR replace, false = clear
    @State private var showPasskeyClearConfirm = false
    @State private var copiedField: String? = nil
    @State private var showVaultTransfer = false
    @State private var showDirtyTransferAlert = false
    @State private var showDeleteConfirm = false
    @State private var showTOTPSection: Bool = false
    @State private var showPasskeySection: Bool = false

    init(mode: EntryDetailViewModel.Mode,
         onSaved: ((UUID) -> Void)? = nil,
         onDirtyChanged: ((Bool) -> Void)? = nil,
         onDeleted: ((UUID) -> Void)? = nil,
         onSelectSimilarEntry: ((UUID) -> Void)? = nil) {
        _viewModel = StateObject(wrappedValue: EntryDetailViewModel(mode: mode))
        self.onSaved = onSaved
        self.onDirtyChanged = onDirtyChanged
        self.onDeleted = onDeleted
        self.onSelectSimilarEntry = onSelectSimilarEntry
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var entryToolbar: some ToolbarContent {
        // The favorite star used to sit in its own `.automatic`-placement ToolbarItem, which
        // SwiftUI/UIKit's unified toolbar renders wherever it decides — on a wide window that put
        // it visually isolated, floating alone far from Save with nothing connecting the two.
        // Grouping both under `.confirmationAction` anchors the star right next to Save instead
        // of leaving it stranded in otherwise-empty toolbar space.
        if !viewModel.isNewEntry {
            ToolbarItem(placement: .confirmationAction) {
                Button { viewModel.toggleFavorite() } label: {
                    Image(systemName: viewModel.isFavorite ? "star.fill" : "star")
                        .foregroundStyle(viewModel.isFavorite ? Color.yellow : Color.secondary)
                }
                .help(viewModel.isFavorite ? "Remove from favorites" : "Add to favorites")
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("Save") {
                #if os(iOS)
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                to: nil, from: nil, for: nil)
                #endif
                viewModel.save()
            }
            .disabled(viewModel.name.trimmingCharacters(in: .whitespaces).isEmpty
                      || (!viewModel.isNewEntry && !isDirty))
        }
        if viewModel.isNewEntry {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
        }
    }

    // MARK: - Dirty-tracking modifier

    private var dirtyTracking: some ViewModifier {
        _DirtyTrackingModifier(viewModel: viewModel, markDirty: markDirty, showTOTPSection: $showTOTPSection)
    }

    @ViewBuilder
    private var binBanner: some View {
        if let deletedAt = viewModel.deletedAt {
            Label {
                Text("In Bin — deleted \(deletedAt.formatted(date: .abbreviated, time: .shortened)). Permanently removed after 30 days.")
            } icon: {
                Image(systemName: "trash")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    @ViewBuilder
    private var formContent: some View {
        binBanner
        heroHeaderSection
        FieldSection("General") { generalSection }
        if viewModel.entryType == .login { loginSections }
        if viewModel.entryType == .card  { cardSection }
        healthSection
        similarEntriesSection
        metadataSection
    }

    var body: some View {
        FieldForm { formContent }
            #if os(iOS)
            .navigationTitle(viewModel.isNewEntry ? "New" : viewModel.name)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { entryToolbar }
            .modifier(dirtyTracking)
            .onAppear(perform: onAppear)
            .onDisappear {
                viewModel.stopTOTPTimer()
                viewModel.clearSensitiveFields()
            }
            .modifier(saveDeleteHandlers)
            .modifier(EntryDetailSheets(viewModel: viewModel,
                                        showPasswordGenerator: $showPasswordGenerator,
                                        showHistory: $showHistory,
                                        showQRScanner: $showQRScanner,
                                        showTOTPClearConfirm: $showTOTPClearConfirm,
                                        pendingQRScan: $pendingQRScan,
                                        showPasskeyClearConfirm: $showPasskeyClearConfirm,
                                        showPasskeySection: $showPasskeySection,
                                        showVaultTransfer: $showVaultTransfer))
            .alert("Unsaved changes", isPresented: $showDirtyTransferAlert) {
                Button("Save first") { viewModel.save() }
                Button("Transfer anyway", role: .destructive) { showVaultTransfer = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You have unsaved changes. Save before transferring so the latest data is copied.")
            }
    }

    private var saveDeleteHandlers: some ViewModifier {
        _SaveDeleteModifier(viewModel: viewModel,
                            isDirty: $isDirty,
                            showDeleteConfirm: $showDeleteConfirm,
                            onDirtyChanged: onDirtyChanged,
                            onSaved: onSaved,
                            onDeleted: onDeleted,
                            dismiss: dismiss)
    }

    // MARK: - Lifecycle

    private func onAppear() {
        if !viewModel.totpSecret.isEmpty {
            showTOTPSection = true
            viewModel.startTOTPTimer()
        }
        if !viewModel.passkeyRelyingPartyId.isEmpty
            || !viewModel.passkeyCredentialId.isEmpty
            || !viewModel.passkeyUserHandle.isEmpty {
            showPasskeySection = true
        }
    }

    // MARK: - Copy feedback

    /// Executes `action`, then briefly shows a green checkmark on the button identified by `id`.
    private func triggerCopy(id: String, action: () -> Void) {
        action()
        withAnimation(.easeInOut(duration: 0.15)) { copiedField = id }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if copiedField == id { copiedField = nil }
            }
        }
    }

    @ViewBuilder
    private func copyButtonIcon(id: String) -> some View {
        let copied = copiedField == id
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
            .foregroundStyle(copied ? Color.green : Color.secondary)
            #if os(iOS)
            .scaleEffect(copied ? 1.25 : 1.0)
            #endif
            .animation(.easeInOut(duration: 0.15), value: copiedField)
    }

    // MARK: - Dirty tracking

    private func markDirty() {
        guard !viewModel.isApplyingExternalRefresh else { return }
        guard !isDirty else { return }
        isDirty = true
        onDirtyChanged?(true)
    }

    // MARK: - Login sections — order: Password · 2FA · History · Note

    @ViewBuilder
    private var loginSections: some View {
        FieldSection {
            passwordRow
            HStack(spacing: 12) {
                if !showTOTPSection {
                    Button { showTOTPSection = true } label: {
                        Label("Add TOTP 2FA authenticator", systemImage: "lock.shield")
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
                if !showPasskeySection {
                    Button { showPasskeySection = true } label: {
                        Label("Add Passkey info", systemImage: "person.badge.key.fill")
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Text("Password")
        }
        if showTOTPSection { totpSection }
        if showPasskeySection { passkeySection }
        if !viewModel.passwordHistory.isEmpty {
            FieldSection {
                Button { showHistory.toggle() } label: {
                    Label("Password history (\(viewModel.passwordHistory.count))",
                          systemImage: "clock.arrow.circlepath")
                }
            }
        }
        FieldSection("Note") {
            TextEditor(text: $viewModel.note).frame(minHeight: 80)
        }
    }

    @ViewBuilder
    private var passwordRow: some View {
        valueRow("Password") {
            if viewModel.showPassword {
                TextField("", text: $viewModel.password)
            } else {
                SecureField("", text: $viewModel.password)
            }
            Spacer()
            Button {
                if !viewModel.showPassword {
                    SecurityEventLogger.shared.log(.passwordRevealed, detail: viewModel.name)
                }
                viewModel.showPassword.toggle()
            } label: {
                Image(systemName: viewModel.showPassword ? "eye.slash" : "eye").foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            Button { triggerCopy(id: "password") { viewModel.copyPassword() } } label: {
                copyButtonIcon(id: "password")
            }
            .buttonStyle(.plain)
            Button { showPasswordGenerator = true } label: {
                Image(systemName: "dice").foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Card section

    /// Binding that displays card digits in groups of 4 (e.g. "4242 4242 4242 4242")
    /// while storing only the raw digits in the view model.
    private var formattedCardNumber: Binding<String> {
        Binding(
            get: {
                let digits = viewModel.cardNumber.filter(\.isNumber)
                return stride(from: 0, to: digits.count, by: 4).map { i -> String in
                    let start = digits.index(digits.startIndex, offsetBy: i)
                    let end   = digits.index(start, offsetBy: min(4, digits.count - i))
                    return String(digits[start..<end])
                }.joined(separator: " ")
            },
            set: { newValue in
                viewModel.cardNumber = String(newValue.filter(\.isNumber).prefix(19))
            }
        )
    }

    @ViewBuilder
    private var cardSection: some View {
        FieldSection("Credit Card") {
            valueRow("Number") {
                TextField("", text: formattedCardNumber)
                    .font(.system(.body, design: .monospaced))
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                Spacer()
                Button { triggerCopy(id: "cardNumber") { viewModel.copyCardNumber() } } label: {
                    copyButtonIcon(id: "cardNumber")
                }
                .buttonStyle(.plain)
            }
            valueRow("Expires") {
                TextField("", text: $viewModel.cardExpiry)
            }
            valueRow("CVV") {
                if viewModel.showCVV {
                    TextField("", text: $viewModel.cardCVV).frame(width: 60)
                } else {
                    SecureField("", text: $viewModel.cardCVV).frame(width: 60)
                }
                Spacer()
                Button {
                    if viewModel.showCVV { viewModel.showCVV = false } else { viewModel.revealCVV() }
                } label: {
                    Image(systemName: viewModel.showCVV ? "eye.slash" : "eye").foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            valueRow("PIN") {
                if viewModel.showCardPin {
                    TextField("", text: $viewModel.cardPin).frame(width: 60)
                } else {
                    SecureField("", text: $viewModel.cardPin).frame(width: 60)
                }
                Spacer()
                Button {
                    if viewModel.showCardPin { viewModel.showCardPin = false } else { viewModel.revealCardPin() }
                } label: {
                    Image(systemName: viewModel.showCardPin ? "eye.slash" : "eye").foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        FieldSection("Note") {
            TextEditor(text: $viewModel.note).frame(minHeight: 80)
        }
    }

    // MARK: - TOTP section

    @ViewBuilder
    private var totpSection: some View {
        FieldSection {
            if !viewModel.totpSecret.isEmpty && !viewModel.totpCode.isEmpty {
                // Live code row
                HStack(spacing: 12) {
                    // Countdown ring
                    ZStack {
                        Circle()
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 3)
                        Circle()
                            .trim(from: 0, to: 1 - viewModel.totpProgress)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        Text("\(viewModel.totpSecondsRemaining)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 28, height: 28)

                    Text(formattedTOTPCode)
                        .font(.system(.title2, design: .monospaced).weight(.semibold))
                        .tracking(4)

                    Spacer()

                    Button { triggerCopy(id: "totp") { viewModel.copyTOTPCode() } } label: {
                        copyButtonIcon(id: "totp")
                    }
                    .buttonStyle(.plain)
                }
            }

            // Secret input row
            valueRow("2FA secret") {
                SecureField("Base32 seed", text: $viewModel.totpSecret)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .autocapitalization(.allCharacters)
                    .keyboardType(.asciiCapable)
                    #endif
                Spacer()
                #if os(iOS)
                Button {
                    if totpSecretIsValid {
                        pendingQRScan = true
                        showTOTPClearConfirm = true
                    } else {
                        showQRScanner = true
                    }
                } label: {
                    Image(systemName: "qrcode.viewfinder").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                #endif
                if !viewModel.totpSecret.isEmpty {
                    Button {
                        if totpSecretIsValid {
                            pendingQRScan = false
                            showTOTPClearConfirm = true
                        } else {
                            viewModel.totpSecret = ""
                            viewModel.stopTOTPTimer()
                        }
                    } label: {
                        Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Label("Two-Factor Auth", systemImage: "lock.shield")
        }
    }

    /// True when the current secret decodes to a non-empty TOTP code (i.e. is a valid base32 seed).
    private var totpSecretIsValid: Bool {
        !viewModel.totpSecret.trimmingCharacters(in: .whitespaces).isEmpty &&
        !viewModel.totpCode.isEmpty
    }

    private var formattedTOTPCode: String {
        let code = viewModel.totpCode
        guard code.count == 6 else { return code }
        return String(code.prefix(3)) + " " + String(code.suffix(3))
    }

    // MARK: - Passkey section

    @ViewBuilder
    private var passkeySection: some View {
        FieldSection {
            valueRow("Relying party") {
                TextField("e.g. github.com", text: $viewModel.passkeyRelyingPartyId)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .autocapitalization(.none)
                    .keyboardType(.URL)
                    #endif
            }
            valueRow("Credential ID") {
                SecureField("Base64url", text: $viewModel.passkeyCredentialId)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .autocapitalization(.none)
                    #endif
                if !viewModel.passkeyCredentialId.isEmpty {
                    Spacer()
                    Button { triggerCopy(id: "passkeyCredId") {
                        viewModel.copyToClipboard(viewModel.passkeyCredentialId)
                    }} label: { copyButtonIcon(id: "passkeyCredId") }
                    .buttonStyle(.plain)
                }
            }
            valueRow("User handle") {
                SecureField("Base64url", text: $viewModel.passkeyUserHandle)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .autocapitalization(.none)
                    #endif
                if !viewModel.passkeyUserHandle.isEmpty {
                    Spacer()
                    Button { triggerCopy(id: "passkeyUserHandle") {
                        viewModel.copyToClipboard(viewModel.passkeyUserHandle)
                    }} label: { copyButtonIcon(id: "passkeyUserHandle") }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            HStack {
                Label("Passkey", systemImage: "person.badge.key.fill")
                Spacer()
                Button {
                    let hasData = !viewModel.passkeyRelyingPartyId.isEmpty
                        || !viewModel.passkeyCredentialId.isEmpty
                        || !viewModel.passkeyUserHandle.isEmpty
                    if hasData {
                        showPasskeyClearConfirm = true
                    } else {
                        showPasskeySection = false
                    }
                } label: {
                    Image(systemName: "xmark.circle").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Health section

    @ViewBuilder
    private var healthSection: some View {
        if !viewModel.isNewEntry, viewModel.entryType == .login,
           !viewModel.password.isEmpty {
            FieldSection {
                if let audit = viewModel.auditRecord, audit.strength != nil {
                    if !audit.hasAnyIssue {
                        HStack {
                            Image(systemName: "checkmark.shield.fill").foregroundStyle(.green)
                            Text(audit.strength!.label).font(.subheadline)
                            Spacer()
                            Text(audit.strength!.label)
                                .font(.caption)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(audit.strength!.color.opacity(0.15), in: Capsule())
                                .foregroundStyle(audit.strength!.color)
                        }
                    } else {
                        auditIssueRows(audit: audit)
                    }
                }
                breachRow
            } header: {
                Label("Password health", systemImage: "checkmark.shield")
            }
        }
    }

    @ViewBuilder
    private var similarEntriesSection: some View {
        if !viewModel.isNewEntry, !viewModel.similarEntries.isEmpty {
            FieldSection {
                ForEach(viewModel.similarEntries) { entry in
                    Button {
                        onSelectSimilarEntry?(entry.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .foregroundStyle(.primary)
                                if let username = entry.username, !username.isEmpty {
                                    Text(username)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else if let url = entry.websites.first, !url.isEmpty {
                                    Text(url)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Label("Similar entries", systemImage: "doc.on.doc")
            } footer: {
                Text("These entries may be duplicates.")
                    .font(.caption)
            }
        }
    }

    @ViewBuilder
    private var breachRow: some View {
        let audit = viewModel.auditRecord
        let breachCount = audit?.hibpBreachCount
        let checkedAt   = audit?.hibpCheckedAt
        let isFresh     = HIBPService.isFresh(checkedAt: checkedAt)

        HStack(spacing: 10) {
            if viewModel.isCheckingBreach {
                ProgressView().controlSize(.small)
                Text("Checking breaches…").font(.subheadline).foregroundStyle(.secondary)
            } else if let count = breachCount {
                if count > 0 {
                    Image(systemName: "shield.slash.fill").foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Found in \(count) breach\(count == 1 ? "" : "es")")
                            .font(.subheadline)
                        if let d = checkedAt {
                            Text("Checked \(d.formatted(.relative(presentation: .named)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Image(systemName: "checkmark.shield.fill").foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Not found in known breaches").font(.subheadline)
                        if let d = checkedAt {
                            Text("Checked \(d.formatted(.relative(presentation: .named)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Image(systemName: "shield").foregroundStyle(.secondary)
                Text("Breach check not run").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if !viewModel.isCheckingBreach {
                Button {
                    viewModel.checkBreach()
                } label: {
                    Text(breachCount == nil ? "Check" : "Refresh")
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.accentColor.opacity(isFresh ? 0.05 : 0.1), in: Capsule())
                        .foregroundStyle(isFresh ? Color.accentColor.opacity(0.5) : Color.accentColor)
                }
                .buttonStyle(.plain)
            }
        }
        if let err = viewModel.breachCheckError {
            Text(err).font(.caption).foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func auditIssueRows(audit: AuditRecord) -> some View {
        if audit.isWeak, let s = audit.strength {
            HStack {
                Image(systemName: "exclamationmark.shield").foregroundStyle(.red)
                Text("Weak password").font(.subheadline)
                Spacer()
                Text(s.label)
                    .font(.caption)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(s.color.opacity(0.15), in: Capsule())
                    .foregroundStyle(s.color)
            }
        }
        if audit.isReused {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                    Text("Reused in \(audit.reuseCount + 1) entries").font(.subheadline)
                }
                if !audit.reusedWith.isEmpty {
                    Text(audit.reusedWith.map { $0.name }.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        if audit.isOutdated, let days = audit.daysSinceRotation {
            HStack {
                Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.yellow)
                Text("Not rotated in \(days / 365)y \(days % 365 / 30)m").font(.subheadline)
            }
        }
    }

    // MARK: - Metadata section

    @ViewBuilder
    private var metadataSection: some View {
        if !viewModel.isNewEntry {
            FieldSection("Informations") {
                let unknown = String(localized: "unknown")
                Text("Created at: \(viewModel.createdAt?.formatted(.dateTime.day().month().year()) ?? unknown)")
                Text("Updated at: \(viewModel.updatedAt?.formatted(.dateTime.day().month().year()) ?? unknown)")
            }
            FieldSection {
                if VaultRegistry.shared.vaults.count > 1 {
                    Button {
                        if isDirty {
                            showDirtyTransferAlert = true
                        } else {
                            showVaultTransfer = true
                        }
                    } label: {
                        Label("Copy / Move to another vault…", systemImage: "rectangle.portrait.and.arrow.right")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                }
                if viewModel.deletedAt != nil {
                    Button {
                        viewModel.restoreEntry()
                    } label: {
                        Label("Restore", systemImage: "arrow.uturn.up")
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .buttonStyle(.bordered)
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("Delete Permanently", systemImage: "trash")
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .buttonStyle(.bordered)
                } else {
                    // Reversible now (the Bin), so no confirmation needed here — the
                    // irreversible action is "Delete Permanently" above, from within the Bin.
                    Button(role: .destructive) {
                        viewModel.deleteEntry()
                    } label: {
                        Label("Delete Entry", systemImage: "trash")
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - Hero header section

    private var firstDomain: String? {
        viewModel.websites.lazy.compactMap { DuplicateDetector.extractDomain($0) }.first
    }

    private var entryTypeColors: (Color, Color) {
        viewModel.entryType == .login
            ? (Color(red: 0.33, green: 0.34, blue: 0.98), Color(red: 0.18, green: 0.55, blue: 0.98))
            : (Color(red: 0.98, green: 0.55, blue: 0.18), Color(red: 0.98, green: 0.80, blue: 0.10))
    }

    @ViewBuilder
    private var heroHeaderSection: some View {
        FieldSection {
            VStack(spacing: 12) {
                // Entry type picker as segmented control
                Picker("Type", selection: $viewModel.entryType) {
                    Label("Login", systemImage: "key.fill").tag(EntryType.login)
                    Label("Credit Card", systemImage: "creditcard.fill").tag(EntryType.card)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                // Favicon / icon + name field
                VStack(alignment: .leading, spacing: 3) {
                    Text("Entry name").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        FaviconView(
                            domain: firstDomain,
                            fallbackSystemImage: viewModel.entryType == .login ? "key.fill" : "creditcard.fill",
                            gradientColors: entryTypeColors,
                            size: 32
                        )
                        TextField("", text: $viewModel.name)
                            .font(.title3.weight(.semibold))
                            .fieldBackground()
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - General section

    @ViewBuilder
    private var generalSection: some View {
        if viewModel.entryType == .login {
            copyableField(label: "Username", text: $viewModel.username, placeholder: "", copyId: "username") {
                viewModel.copyUsername()
            }
            ForEach(Array(viewModel.websites.indices), id: \.self) { idx in
                websiteRow(idx: idx)
            }
            Button {
                viewModel.addWebsite()
            } label: {
                Label("Add URL", systemImage: "plus.circle")
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Website row helper

    @ViewBuilder
    private func websiteRow(idx: Int) -> some View {
        valueRow("URL") {
            TextField("", text: Binding(
                get: { idx < viewModel.websites.count ? viewModel.websites[idx] : "" },
                set: { if idx < viewModel.websites.count { viewModel.websites[idx] = $0 } }
            ))
            #if os(iOS)
            .keyboardType(.URL)
            .autocapitalization(.none)
            #endif
            if viewModel.websites.count > 1 {
                Spacer()
                Button {
                    viewModel.removeWebsite(at: idx)
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Value row (1Password-style: caption label above, value + controls below, all leading)

    /// Every field row in this screen uses this shape instead of a leading-label/trailing-value
    /// HStack — that older layout depended on `.multilineTextAlignment(.trailing)` on macOS to
    /// make values sit flush right, which triggers a real, unresolved SwiftUI framework bug: a
    /// trailing space typed at the end of a trailing-aligned field doesn't render until another
    /// non-space character follows it (https://developer.apple.com/forums/thread/715706).
    /// Stacking the label above a normally-flowing (leading) value sidesteps the bug entirely,
    /// works identically on macOS and iOS, and reads better with this screen's mix of short
    /// ("URL") and long ("2FA secret", "Credential ID") labels than a fixed-width leading-label
    /// column would.
    @ViewBuilder
    private func valueRow<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        fieldRow(label, content: content)
    }

    // MARK: - Copyable field helper

    @ViewBuilder
    private func copyableField(
        label: LocalizedStringKey,
        text: Binding<String>,
        placeholder: String,
        copyId: String,
        onCopy: @escaping () -> Void
    ) -> some View {
        valueRow(label) {
            TextField(placeholder, text: text)
            Spacer()
            Button { triggerCopy(id: copyId, action: onCopy) } label: {
                copyButtonIcon(id: copyId)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Field label style

private extension Text {
    func fieldLabel() -> some View {
        self.font(.caption).foregroundColor(.secondary)
    }
}


// MARK: - PasswordGeneratorSheet

struct PasswordGeneratorSheet: View {
    @Binding var password: String
    @State private var generated: String = ""
    // Persisted so the generator remembers the user's preferred shape (length, special-char
    // level, passphrase vs. random, …) across uses instead of resetting to the default every
    // time — same spirit as most password managers' generator settings.
    @AppStorage("passwordGeneratorOptions") private var storedOptionsData: Data = Data()
    @State private var options: PasswordGeneratorOptions = .default
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text(generated.isEmpty ? "—" : generated)
                    .font(.system(.title3, design: .monospaced))
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(Color.secondary.opacity(0.15))
                    .cornerRadius(8)
                    .textSelection(.enabled)

                Button("Regenerate", systemImage: "arrow.clockwise") { regenerate() }
                    .buttonStyle(.bordered)

                Picker("Type", selection: $options.mode) {
                    Text("Random").tag(PasswordMode.random)
                    Text("Numeric").tag(PasswordMode.numeric)
                    Text("Passphrase").tag(PasswordMode.passphrase)
                }
                .pickerStyle(.segmented)

                FieldForm {
                    switch options.mode {
                    case .random:
                        randomOptions
                    case .numeric:
                        numericOptions
                    case .passphrase:
                        passphraseOptions
                    }
                }

                Button("Use this password") {
                    password = generated
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(generated.isEmpty)
            }
            .padding()
            .navigationTitle("Generator")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .onAppear {
                if let decoded = try? JSONDecoder().decode(PasswordGeneratorOptions.self, from: storedOptionsData) {
                    options = decoded
                } else {
                    // First use: default the passphrase language to the app's current UI
                    // language (Settings → Language), not always English (feedback 2026-11-24).
                    let appLanguageCode = UserDefaults.standard.string(forKey: "appLanguage") ?? ""
                    options.language = PassphraseLanguage.matchingUI(appLanguageCode: appLanguageCode)
                }
                regenerate()
            }
            .onChange(of: options) { _, newValue in
                storedOptionsData = (try? JSONEncoder().encode(newValue)) ?? Data()
                regenerate()
            }
        }
    }

    private func regenerate() {
        generated = PasswordGenerator.generate(options: options)
    }

    @ViewBuilder
    private var randomOptions: some View {
        fieldRow("Length: \(options.length)") {
            lengthControl(value: $options.length, range: 4...30)
        }
        fieldRow("Characters") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Uppercase (A-Z)", isOn: $options.includeUppercase)
                Toggle("Lowercase (a-z)", isOn: $options.includeLowercase)
                Toggle("Digits (0-9)", isOn: $options.includeDigits)
                Text("Special characters").font(.caption).foregroundStyle(.secondary)
                Picker("Special characters", selection: $options.specialLevel) {
                    Text("None").tag(SpecialCharsLevel.none)
                    Text("Simple").tag(SpecialCharsLevel.simple)
                    Text("Complex").tag(SpecialCharsLevel.complex)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                specialCharsLegend
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Spells out the actual character set for the selected level, since the segmented control
    /// above only has room for "None"/"Simple"/"Complex" (a menu-style picker with the full symbol
    /// strings as labels was unreadable on iOS — reported live 2026-11-24). Reuses the already
    /// translated "Simple (…)"/"Complex (adds …)" strings as a caption instead of picker labels.
    private var specialCharsLegend: Text {
        switch options.specialLevel {
        case .none: return Text(" ")
        case .simple: return Text("Simple (!?.@+-/=_)")
        case .complex: return Text("Complex (adds #$%^&*()[]{}|;:,<>~`\"'\\)")
        }
    }

    @ViewBuilder
    private var numericOptions: some View {
        fieldRow("Length: \(options.length)") {
            lengthControl(value: $options.length, range: 4...32)
        }
        Text("Digits only — for sites and card/PIN fields that don't accept letters or symbols.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    /// Horizontal slider + a numeric field for typing an exact value directly — the plain
    /// Stepper this replaced only moved the value by 1 per tap, which was slow for a 4–64 range
    /// (reported live 2026-11-24).
    @ViewBuilder
    private func lengthControl(value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        HStack(spacing: 10) {
            Slider(
                value: Binding(
                    get: { Double(value.wrappedValue) },
                    set: { value.wrappedValue = Int($0.rounded()) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 1
            )
            TextField("", value: value, format: .number)
                .multilineTextAlignment(.trailing)
                .frame(width: 44)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
                .onChange(of: value.wrappedValue) { _, newValue in
                    let clamped = min(max(newValue, range.lowerBound), range.upperBound)
                    if clamped != newValue { value.wrappedValue = clamped }
                }
        }
    }

    @ViewBuilder
    private var passphraseOptions: some View {
        fieldRow("Words: \(options.wordCount)") {
            lengthControl(value: $options.wordCount, range: 3...8)
        }
        fieldRow("Language") {
            Picker("Language", selection: $options.language) {
                ForEach(PassphraseLanguage.allCases) { lang in
                    Text(lang.displayName).tag(lang)
                }
            }
        }
        fieldRow("Separator") {
            Picker("Separator", selection: $options.separator) {
                Text("-").tag("-")
                Text("_").tag("_")
                Text(".").tag(".")
                Text("space").tag(" ")
            }
        }
        fieldRow("Options") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Capitalize words", isOn: $options.capitalizeWords)
                Toggle("Add a number", isOn: $options.includeNumber)
            }
        }
    }
}

// MARK: - PasswordHistoryView

struct PasswordHistoryView: View {
    let history: [(date: Date, password: String)]
    let entryName: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(history.indices, id: \.self) { i in
                let item = history[i]
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.password)
                        .font(.system(.body, design: .monospaced))
                    Text(item.date, style: .date)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 2)
            }
            .navigationTitle("History")
#if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
#endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .onAppear {
                SecurityEventLogger.shared.log(.passwordHistoryRevealed, detail: entryName)
            }
        }
    }
}

// MARK: - DirtyTrackingModifier

private struct _DirtyTrackingModifier: ViewModifier {
    let viewModel: EntryDetailViewModel
    let markDirty: () -> Void
    @Binding var showTOTPSection: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.name)             { _, _ in markDirty() }
            .onChange(of: viewModel.username)         { _, _ in markDirty() }
            .onChange(of: viewModel.websites)         { _, _ in markDirty() }
            .onChange(of: viewModel.password)         { _, _ in markDirty(); viewModel.passwordFieldChanged() }
            .onChange(of: viewModel.note)             { _, _ in markDirty() }
            .onChange(of: viewModel.cardNumber)       { _, _ in markDirty() }
            .onChange(of: viewModel.cardExpiry)       { _, _ in markDirty() }
            .onChange(of: viewModel.cardCVV)          { _, _ in markDirty() }
            .onChange(of: viewModel.cardPin)          { _, _ in markDirty() }
            .onChange(of: viewModel.entryType)               { _, _ in markDirty() }
            .onChange(of: viewModel.passkeyRelyingPartyId)   { _, _ in markDirty() }
            .onChange(of: viewModel.passkeyCredentialId)     { _, _ in markDirty() }
            .onChange(of: viewModel.passkeyUserHandle)       { _, _ in markDirty() }
            .onChange(of: viewModel.totpSecret) { _, secret in
                markDirty()
                if secret.trimmingCharacters(in: .whitespaces).isEmpty {
                    viewModel.stopTOTPTimer()
                } else {
                    showTOTPSection = true
                    viewModel.startTOTPTimer()
                }
            }
    }
}

// MARK: - SaveDeleteModifier

private struct _SaveDeleteModifier: ViewModifier {
    let viewModel: EntryDetailViewModel
    @Binding var isDirty: Bool
    @Binding var showDeleteConfirm: Bool
    let onDirtyChanged: ((Bool) -> Void)?
    let onSaved: ((UUID) -> Void)?
    let onDeleted: ((UUID) -> Void)?
    let dismiss: DismissAction

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.isSaved) { _, saved in
                if saved, let id = viewModel.savedEntryID {
                    isDirty = false
                    onDirtyChanged?(false)
                    onSaved?(id)
                    viewModel.isSaved = false
                    if viewModel.isNewEntry { dismiss() }
                }
            }
            .onChange(of: viewModel.isDeleted) { _, deleted in
                if deleted, let id = viewModel.deletedEntryID {
                    onDeleted?(id)
                    // Unlike isSaved (reset right below the equivalent onChange above), this was
                    // never reset — harmless today since a fresh EntryDetailViewModel is created
                    // per entry, but latent: if this view/view model were ever reused across
                    // entries (e.g. a NavigationSplitView detail pane recycling instances instead
                    // of recreating one per selectedEntryID), a stale `true` here would carry over
                    // silently. Reset for the same reason isSaved already is — defensive hygiene,
                    // matching the pattern above exactly.
                    viewModel.isDeleted = false
                    dismiss()
                }
            }
            .confirmationDialog("Permanently delete this entry?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("Delete Permanently", role: .destructive) { viewModel.permanentlyDeleteEntry() }
                Button("Cancel", role: .cancel) {}
            }
    }
}

// MARK: - EntryDetailSheets

private struct EntryDetailSheets: ViewModifier {
    @ObservedObject var viewModel: EntryDetailViewModel
    @Binding var showPasswordGenerator: Bool
    @Binding var showHistory: Bool
    @Binding var showQRScanner: Bool
    @Binding var showTOTPClearConfirm: Bool
    @Binding var pendingQRScan: Bool
    @Binding var showPasskeyClearConfirm: Bool
    @Binding var showPasskeySection: Bool
    @Binding var showVaultTransfer: Bool
    /// Set by VaultTransferView's onMoved callback; consumed in the sheet's onDismiss.
    @State private var pendingMovedEntryID: UUID? = nil

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            .alert("Error", isPresented: errorBinding) {
                Button("OK") { viewModel.errorMessage = nil }
            } message: {
                Text(viewModel.errorMessage ?? "")
            }
            .sheet(isPresented: $showPasswordGenerator) {
                PasswordGeneratorSheet(password: $viewModel.password)
            }
            .sheet(isPresented: $showHistory) {
                PasswordHistoryView(history: viewModel.passwordHistory, entryName: viewModel.name)
                    #if os(macOS)
                    .frame(minWidth: 400, minHeight: 300)
                    #endif
            }
            .confirmationDialog("Replace existing 2FA secret?",
                                isPresented: $showTOTPClearConfirm,
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if pendingQRScan {
                        showQRScanner = true
                    } else {
                        viewModel.totpSecret = ""
                        viewModel.stopTOTPTimer()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The current 2FA secret will be permanently removed.")
            }
            .confirmationDialog("Remove passkey data?",
                                isPresented: $showPasskeyClearConfirm,
                                titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    viewModel.passkeyRelyingPartyId = ""
                    viewModel.passkeyCredentialId = ""
                    viewModel.passkeyUserHandle = ""
                    showPasskeySection = false
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The passkey metadata will be permanently removed.")
            }
            #if os(iOS)
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet { raw in
                    if let secret = OTPAuthParser.secret(from: raw) {
                        viewModel.totpSecret = secret
                    } else {
                        // Raw value might itself be a plain base32 secret
                        viewModel.totpSecret = raw.uppercased()
                            .replacingOccurrences(of: " ", with: "")
                            .replacingOccurrences(of: "-", with: "")
                    }
                }
            }
            #endif
            .sheet(isPresented: $showVaultTransfer, onDismiss: {
                // Post the reload notification AFTER the sheet is fully gone so
                // the view hierarchy is stable before EntryListView reacts.
                if let movedID = pendingMovedEntryID {
                    NotificationCenter.default.post(name: .entryTransferCompleted,
                                                    object: movedID as NSUUID)
                    pendingMovedEntryID = nil
                }
            }) {
                if let entryID = viewModel.entryID {
                    VaultTransferView(entryID: entryID, entryName: viewModel.name,
                                      onMoved: { id in pendingMovedEntryID = id })
                        .environmentObject(VaultRegistry.shared)
                        #if os(macOS)
                        .frame(minWidth: 400, minHeight: 300)
                        #endif
                }
            }
    }
}
