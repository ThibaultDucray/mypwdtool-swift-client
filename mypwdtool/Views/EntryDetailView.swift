import SwiftUI

struct EntryDetailView: View {

    @StateObject private var viewModel: EntryDetailViewModel
    var onSaved: ((UUID) -> Void)?
    var onDirtyChanged: ((Bool) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var showPasswordGenerator = false
    @State private var showHistory = false
    @State private var isDirty = false

    init(mode: EntryDetailViewModel.Mode,
         onSaved: ((UUID) -> Void)? = nil,
         onDirtyChanged: ((Bool) -> Void)? = nil) {
        _viewModel = StateObject(wrappedValue: EntryDetailViewModel(mode: mode))
        self.onSaved = onSaved
        self.onDirtyChanged = onDirtyChanged
    }

    var body: some View {
        Form {
            // Entry type picker
            Section {
                Picker("Type", selection: $viewModel.entryType) {
                    Label("Login", systemImage: "key.fill").tag(EntryType.login)
                    Label("Credit Card", systemImage: "creditcard.fill").tag(EntryType.card)
                }
                .pickerStyle(.segmented)
            }

            // Common fields
            Section("General") {
                LabeledContent {
                    TextField("", text: $viewModel.name)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Text("Entry name").fieldLabel()
                }
                if viewModel.entryType == .login {
                    copyableField(label: "Username", text: $viewModel.username, placeholder: "") {
                        viewModel.copyUsername()
                    }
                    copyableField(label: "Website", text: $viewModel.website, placeholder: "") {
                        viewModel.copyWebsite()
                    }
                }
            }

            // Login-specific
            if viewModel.entryType == .login {
                Section("Password") {
                    HStack {
                        if viewModel.showPassword {
                            TextField("", text: $viewModel.password)
                        } else {
                            SecureField("", text: $viewModel.password)
                        }
                        Spacer()
                        Button {
                            if !viewModel.showPassword {
                                SecurityEventLogger.shared.log(.passwordRevealed,
                                                               detail: viewModel.name)
                            }
                            viewModel.showPassword.toggle()
                        } label: {
                            Image(systemName: viewModel.showPassword ? "eye.slash" : "eye")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            viewModel.copyPassword()
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)

                        Button {
                            showPasswordGenerator = true
                        } label: {
                            Image(systemName: "dice")
                                .foregroundColor(.accentColor)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section("Note") {
                    TextEditor(text: $viewModel.note)
                        .frame(minHeight: 80)
                }

                if !viewModel.passwordHistory.isEmpty {
                    Section {
                        Button {
                            showHistory.toggle()
                        } label: {
                            Label("Password history (\(viewModel.passwordHistory.count))",
                                  systemImage: "clock.arrow.circlepath")
                        }
                    }
                }
            }

            // Card-specific
            if viewModel.entryType == .card {
                Section("Credit Card") {
                    copyableField(label: "Number", text: $viewModel.cardNumber, placeholder: "") {
                        viewModel.copyCardNumber()
                    }
                    LabeledContent {
                        TextField("", text: $viewModel.cardExpiry)
                            .multilineTextAlignment(.trailing)
                    } label: {
                        Text("Expires").fieldLabel()
                    }
                    HStack {
                        Text("CVV").fieldLabel()
                        Spacer()
                        if viewModel.showCVV {
                            TextField("", text: $viewModel.cardCVV)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 60)
                        } else {
                            SecureField("", text: $viewModel.cardCVV)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 60)
                        }
                        Button {
                            viewModel.showCVV.toggle()
                        } label: {
                            Image(systemName: viewModel.showCVV ? "eye.slash" : "eye")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Password health (edit mode, login entries only)
            if !viewModel.isNewEntry, viewModel.entryType == .login,
               let audit = viewModel.auditRecord, audit.strength != nil {
                Section {
                    if !audit.hasAnyIssue {
                        // All good
                        HStack {
                            Image(systemName: "checkmark.shield.fill")
                                .foregroundStyle(.green)
                            Text(audit.strength!.label)
                                .font(.subheadline)
                            Spacer()
                            Text(audit.strength!.label)
                                .font(.caption)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(audit.strength!.color.opacity(0.15), in: Capsule())
                                .foregroundStyle(audit.strength!.color)
                        }
                    } else {
                        if audit.isWeak, let s = audit.strength {
                            HStack {
                                Image(systemName: "exclamationmark.shield")
                                    .foregroundStyle(.red)
                                Text("Weak password")
                                    .font(.subheadline)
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
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .foregroundStyle(.orange)
                                    Text("Reused in \(audit.reuseCount + 1) entries")
                                        .font(.subheadline)
                                }
                                if !audit.reusedWith.isEmpty {
                                    Text(audit.reusedWith.map { $0.name }.joined(separator: ", "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        if audit.isOutdated, let days = audit.daysSinceRotation {
                            HStack {
                                Image(systemName: "clock.badge.exclamationmark")
                                    .foregroundStyle(.yellow)
                                Text("Not rotated in \(days / 365)y \(days % 365 / 30)m")
                                    .font(.subheadline)
                            }
                        }
                    }
                } header: {
                    Label("Password health", systemImage: "checkmark.shield")
                }
            }

            // Metadata (edit mode)
            if !viewModel.isNewEntry {
                Section("Details") {
                    if let entry = (viewModel as AnyObject) as? EntryDetailViewModel {
                        let unknown = String(localized: "unknown")
                        Text("Created at: \(entry.createdAt?.formatted(.dateTime.day().month().year()) ?? unknown)")
                        Text("Updated at: \(entry.updatedAt?.formatted(.dateTime.day().month().year()) ?? unknown)")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(viewModel.isNewEntry ? "New" : viewModel.name)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    viewModel.save()
                }
                .disabled(viewModel.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if viewModel.isNewEntry {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        // Dirty tracking — only data fields, not UI toggles like showPassword
        .onChange(of: viewModel.name)       { _, _ in markDirty() }
        .onChange(of: viewModel.username)   { _, _ in markDirty() }
        .onChange(of: viewModel.website)    { _, _ in markDirty() }
        .onChange(of: viewModel.password)   { _, _ in markDirty() }
        .onChange(of: viewModel.note)       { _, _ in markDirty() }
        .onChange(of: viewModel.cardNumber) { _, _ in markDirty() }
        .onChange(of: viewModel.cardExpiry) { _, _ in markDirty() }
        .onChange(of: viewModel.cardCVV)    { _, _ in markDirty() }
        .onChange(of: viewModel.entryType)  { _, _ in markDirty() }
        // Save completed
        .onChange(of: viewModel.isSaved) { _, saved in
            if saved, let id = viewModel.savedEntryID {
                isDirty = false
                onDirtyChanged?(false)
                onSaved?(id)
                dismiss()
            }
        }
        .alert("Error", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("OK") { viewModel.errorMessage = nil }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .sheet(isPresented: $showPasswordGenerator) {
            PasswordGeneratorSheet(password: $viewModel.password)
        }
        .sheet(isPresented: $showHistory) {
            PasswordHistoryView(history: viewModel.passwordHistory)
                #if os(macOS)
                .frame(minWidth: 400, minHeight: 300)
                #endif
        }
    }

    // MARK: - Dirty tracking

    private func markDirty() {
        guard !isDirty else { return }
        isDirty = true
        onDirtyChanged?(true)
    }

    // MARK: - Copyable field helper

    @ViewBuilder
    private func copyableField(
        label: LocalizedStringKey,
        text: Binding<String>,
        placeholder: String,
        onCopy: @escaping () -> Void
    ) -> some View {
        HStack {
            Text(label).fieldLabel()
            Spacer()
            TextField(placeholder, text: text)
                .multilineTextAlignment(.trailing)
            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .foregroundColor(.secondary)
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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Text("Password created")
                    .font(.headline)

                Text(generated.isEmpty ? "—" : generated)
                    .font(.system(.title3, design: .monospaced))
                    .padding()
                    .background(Color.secondary.opacity(0.15))
                    .cornerRadius(8)
                    .textSelection(.enabled)

                HStack(spacing: 16) {
                    Button("Create") {
                        generated = PasswordGenerator.generate()
                    }
                    .buttonStyle(.bordered)

                    Button("Use this password") {
                        password = generated
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(generated.isEmpty)
                }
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
            .onAppear { generated = PasswordGenerator.generate() }
        }
    }
}

// MARK: - PasswordHistoryView

struct PasswordHistoryView: View {
    let history: [(date: Date, password: String)]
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
        }
    }
}
