import SwiftUI
import AppKit
import FleetMateCore

/// Pick a library command or type one, see its trust, and run it on the
/// selected online machines. Caution and destructive commands confirm
/// first; placeholders prompt for their values.
/// A run waiting on the operator's confirmation. It holds everything confirmed, so nothing
/// is read again from the selection or the typed text when it runs.
struct PendingRun: Identifiable {
    let id = UUID()
    let confirmed: ConfirmedRun
    /// The machines changed after the operator last saw them.
    let reconfirm: Bool
    /// Why a run that was ready to start did not, shown when the sheet opens.
    var notice: String? = nil
}

struct CommandToolbar: View {
    @ObservedObject var manage: ManageState
    @State private var showAddSheet = false
    @State private var showEditSheet = false
    @State private var showHistoryPopover = false
    @State private var placeholderTemplate: PlaceholderTemplate?
    /// The trust level of the command the sheet was opened for, fixed when it opened.
    @State private var placeholderTrust: CommandTrustLevel = .destructive
    /// The machines that were selected when the sheet opened.
    @State private var placeholderTargets: TargetSnapshot?
    @State private var pendingRun: PendingRun?
    /// A confirmation to show once the values sheet has finished closing.
    @State private var pendingAfterSheet: PendingRun?

    private var selectedCount: Int { manage.selectedComputerIDs.count }
    private var selectedOnlineCount: Int { manage.onlineSelectedComputers.count }

    private var canRun: Bool {
        !manage.isRunning && CommandSelection.commandToRun(custom: manage.customCommand, selected: manage.selectedCommand) != nil && selectedOnlineCount > 0
    }

    private var runDisabledReason: String {
        if CommandSelection.commandToRun(custom: manage.customCommand, selected: manage.selectedCommand) == nil { return "Choose a command or type one." }
        if selectedCount == 0 { return "Select at least one machine." }
        if selectedOnlineCount == 0 { return "The selected machines are offline." }
        if manage.isRunning { return "A run is already in progress." }
        return "Run on the selected online machines"
    }

    var body: some View {
        VStack(spacing: 8) {
            pickersRow
            commandRow
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .sheet(isPresented: $showEditSheet) {
            if let categoryID = manage.selectedCategoryID, let command = manage.selectedCommand {
                CommandEditorSheet(manage: manage, mode: .edit(categoryID: categoryID, command: command), isPresented: $showEditSheet)
            }
        }
        .sheet(isPresented: $showAddSheet) {
            CommandEditorSheet(manage: manage, mode: .add(defaultCategoryID: manage.selectedCategoryID), isPresented: $showAddSheet)
        }
        .sheet(item: $placeholderTemplate, onDismiss: {
            if let next = pendingAfterSheet { pendingAfterSheet = nil; pendingRun = next }
        }) { template in
            PlaceholderSheet(template: template) { filled in
                requestRun(payload: .filled(filled), label: template.label, trust: placeholderTrust,
                           recordHistory: !template.hasMasked, seenTargets: placeholderTargets, afterSheet: true)
            }
        }
        .sheet(item: $pendingRun) { run in
            RunConfirmationSheet(manage: manage, initial: run).id(run.id)
        }
    }

    // MARK: - Rows

    private var pickersRow: some View {
        HStack(spacing: 8) {
            Picker("", selection: Binding(
                get: { manage.selectedCategoryID },
                set: { manage.selectedCategoryID = $0; manage.selectedCommandID = nil; manage.customCommand = "" }
            )) {
                Text("Category").tag(nil as UUID?)
                ForEach(manage.commandCategories) { category in
                    Text(category.name).tag(category.id as UUID?)
                }
            }
            .frame(width: 160)
            .disabled(manage.commandCategories.isEmpty)

            Picker("", selection: Binding(
                get: { manage.selectedCommandID },
                set: { manage.selectedCommandID = $0; manage.customCommand = "" }
            )) {
                Text("Command").tag(nil as UUID?)
                if let category = manage.selectedCategory {
                    ForEach(category.commands) { command in
                        Text(command.label).tag(command.id as UUID?)
                    }
                }
            }
            .frame(minWidth: 180, maxWidth: 280)
            .disabled(manage.selectedCategory == nil)

            if let command = manage.selectedCommand {
                TrustBadge(level: command.effectiveTrust, stated: command.trustWasStated)
                Text(command.command)
                    .appFont(.footnote, design: .monospaced)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(command.command)
            } else {
                Spacer()
            }

            Button { showEditSheet = true } label: { Image(systemName: "pencil") }
                .buttonStyle(.borderless)
                .disabled(manage.selectedCommand == nil)
                .help("Edit the selected command")
            Button { showAddSheet = true } label: { Image(systemName: "plus") }
                .buttonStyle(.borderless)
                .help("Add a command to the library")
        }
    }

    private var commandRow: some View {
        HStack(spacing: 8) {
            TextEditor(text: $manage.customCommand)
                .appFont(.subheadline, design: .monospaced)
                .frame(minHeight: 42, idealHeight: 54, maxHeight: 72)
                .scrollContentBackground(.hidden)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.72))
                .overlay(alignment: .topLeading) {
                    if manage.customCommand.isEmpty {
                        Text("or type a command…")
                            .appFont(.subheadline, design: .monospaced)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                .onChange(of: manage.customCommand) { _, value in
                    if !value.isEmpty { manage.selectedCommandID = nil }
                }

            Button { showHistoryPopover = true } label: { Image(systemName: "clock") }
                .buttonStyle(.borderless)
                .help("Command history")
                .autoClosingPopover(isPresented: $showHistoryPopover, arrowEdge: .bottom) {
                    CommandHistoryPopover(manage: manage, isPresented: $showHistoryPopover) { confirmed in
                        showHistoryPopover = false
                        DispatchQueue.main.async { pendingRun = PendingRun(confirmed: confirmed, reconfirm: false) }
                    }
                }

            if manage.isRunning {
                Button {
                    manage.killCommand()
                } label: {
                    Label("Kill", systemImage: "stop.fill").frame(minWidth: 60)
                }
                .buttonStyle(.borderedProminent)
                .tint(.manageFailure)
            }

            Button {
                runRequested()
            } label: {
                Label("Run", systemImage: "play.fill").frame(minWidth: 70)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canRun)
            .help(canRun ? "Run on the selected online machines" : runDisabledReason)
            .keyboardShortcut(.return, modifiers: .command)

            if selectedCount == 0 {
                Text("Select machines").appFont(.caption2).foregroundStyle(.secondary)
            } else {
                Text("\(selectedOnlineCount)/\(selectedCount) online")
                    .appFont(.caption2)
                    .foregroundStyle(selectedOnlineCount == selectedCount ? Color.secondary : Color.manageWarning)
            }
        }
    }

    // MARK: - Run flow

    private func runRequested() {
        guard let run = CommandSelection.commandToRun(custom: manage.customCommand, selected: manage.selectedCommand) else { return }
        if let template = PlaceholderTemplate.detect(label: run.label, command: run.script) {
            placeholderTrust = run.trust
            placeholderTargets = manage.currentSnapshot()
            placeholderTemplate = template
            return
        }
        requestRun(payload: .typed(run.script), label: run.label, trust: run.trust, recordHistory: true, seenTargets: nil, basis: run.basis)
    }

    private func requestRun(payload: ConfirmedRun.Payload, label: String, trust: CommandTrustLevel, recordHistory: Bool,
                            seenTargets: TargetSnapshot?, afterSheet: Bool = false, basis: ConfirmedRun.RatingBasis = .text) {
        let now = manage.currentSnapshot()
        let confirmed: ConfirmedRun
        switch payload {
        case .typed(let script): confirmed = ConfirmedRun(typed: script, label: label, trust: trust, recordHistory: recordHistory, targets: now.targets, basis: basis).listing(unresolved: now.unresolved, offline: now.offline)
        case .filled(let command): confirmed = ConfirmedRun(filled: command, label: label, trust: trust, recordHistory: recordHistory, targets: now.targets, basis: basis).listing(unresolved: now.unresolved, offline: now.offline)
        case .package: return
        }
        let decision = RunDecision.decide(trust: trust, filled: confirmed.isFilled, seen: seenTargets, current: now)
        switch decision {
        case .runNow:
            let attempt = manage.run(confirmed)
            if attempt != .ready {
                // Nothing started. Say why, with the full details, instead of dropping it.
                let next = PendingRun(confirmed: confirmed, reconfirm: attempt == .machinesChanged, notice: attempt.message)
                if afterSheet { pendingAfterSheet = next } else { pendingRun = next }
            }
        case .confirm, .reconfirm:
            let next = PendingRun(confirmed: confirmed, reconfirm: decision == .reconfirm)
            if afterSheet { pendingAfterSheet = next } else { pendingRun = next }
        }
    }
}

struct TrustBadge: View {
    let level: CommandTrustLevel
    /// False when nobody set a rating on the library entry; the level shown is then at least caution.
    var stated: Bool = true

    private var detail: String {
        stated ? level.warningMessage : "No rating was set on this entry, so it is treated as at least caution. \(level.warningMessage)"
    }

    var body: some View {
        StatusCapsule(text: stated ? level.label : "\(level.label), unrated", systemImage: icon, tint: tint)
            .help(detail)
            .accessibilityLabel(stated ? "Rated \(level.label)" : "Not rated, treated as \(level.label)")
            .accessibilityHint(detail)
    }

    private var icon: String {
        switch level {
        case .safe: "checkmark.shield"
        case .caution: "exclamationmark.triangle"
        case .destructive: "exclamationmark.octagon"
        }
    }

    private var tint: Color {
        switch level {
        case .safe: .manageSuccess
        case .caution: .manageWarning
        case .destructive: .manageFailure
        }
    }
}

// MARK: - Confirmation

/// Shows exactly what will run and where, and runs exactly that. The command text, the
/// label, the trust level and the machines with their addresses are all taken from one saved
/// value (`confirmed`), and both what is shown and what runs read it, so a replaced or reopened
/// sheet cannot show one command and run another. If the machines change while it is open,
/// nothing runs and the new list is shown to confirm again, in this same sheet.
struct RunConfirmationSheet: View {
    @ObservedObject var manage: ManageState
    @State private var confirmed: ConfirmedRun
    @State private var reconfirm: Bool
    @State private var notice: String?
    @State private var armed = false
    @Environment(\.dismiss) private var dismiss

    init(manage: ManageState, initial: PendingRun) {
        self.manage = manage
        _confirmed = State(initialValue: initial.confirmed)
        _reconfirm = State(initialValue: initial.reconfirm)
        _notice = State(initialValue: initial.notice)
    }

    var body: some View {
        ConfirmationSheetContent(confirmed: confirmed, reconfirm: reconfirm, notice: notice, armed: armed,
                                 onCancel: { dismiss() }, onRun: { runConfirmed() })
            .onExitCommand { dismiss() }
            .task {
                // A key held down when the sheet opens cannot press anything: Run waits until it has been up a moment.
                try? await Task.sleep(nanoseconds: UInt64(ConfirmationDisplay.armDelay * 1_000_000_000))
                armed = true
            }
    }

    private func runConfirmed() {
        let attempt = manage.run(confirmed)
        switch attempt {
        case .ready:
            dismiss()
        case .machinesChanged:
            confirmed = confirmed.retargeted(to: manage.currentSnapshot())
            reconfirm = true
            notice = nil
            armed = false
            Task {
                try? await Task.sleep(nanoseconds: UInt64(ConfirmationDisplay.armDelay * 1_000_000_000))
                armed = true
            }
        case .alreadyRunning, .refused:
            notice = attempt.message
        }
    }
}

// MARK: - Placeholders

struct PlaceholderSheet: View {
    let template: PlaceholderTemplate
    let onRun: (PlaceholderCommand) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Command Values").appFont(.headline)
            Text(template.label).appFont(.subheadline, weight: .medium).foregroundStyle(.secondary)

            if let refusal = template.refusal {
                Text(refusal.errorDescription ?? "This command can't take values.")
                    .appFont(.footnote)
                    .foregroundStyle(Color.manageFailure)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(template.placeholders, id: \.self) { placeholder in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(PlaceholderTemplate.fieldLabel(placeholder)).appFont(.caption).foregroundStyle(.secondary)
                        if template.isMasked(placeholder) {
                            SecureField(placeholder, text: binding(placeholder)).textFieldStyle(.roundedBorder)
                        } else {
                            TextField(placeholder, text: binding(placeholder)).textFieldStyle(.roundedBorder)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Resolved command").appFont(.caption).foregroundStyle(.secondary)
                    Text(previewText)
                        .appFont(.footnote, design: .monospaced)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.secondary.opacity(0.08))
                        .cornerRadius(6)
                        .accessibilityLabel("Resolved command: \(ConfirmationDisplay.spoken(previewText))")
                    if let reason = runBlockedReason {
                        Label(reason, systemImage: "xmark.octagon")
                            .appFont(.caption)
                            .foregroundStyle(ConfirmationColor.failure)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Run") {
                    guard let resolved = try? template.resolve(values) else { return }
                    onRun(resolved)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled((try? template.resolve(values)) == nil)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    /// Why Run is disabled, in words that hold no value, or nil when it is not.
    private var runBlockedReason: String? {
        do { _ = try template.resolve(values); return nil } catch {
            return (error as? PlaceholderRefusal)?.errorDescription ?? "The values cannot be used."
        }
    }

    private var previewText: String {
        switch template.preview(values) {
        case .success(let preview): preview.text
        case .failure(let refusal): refusal.errorDescription ?? ""
        }
    }

    private func binding(_ placeholder: String) -> Binding<String> {
        Binding(get: { values[placeholder] ?? "" }, set: { values[placeholder] = $0 })
    }
}

// MARK: - Editor

enum CommandEditorMode {
    case add(defaultCategoryID: UUID?)
    case edit(categoryID: UUID, command: ManageCommand)
}

struct CommandEditorSheet: View {
    @ObservedObject var manage: ManageState
    let mode: CommandEditorMode
    @Binding var isPresented: Bool

    @State private var label = ""
    @State private var commandText = ""
    @State private var trustLevel: CommandTrustLevel = .safe
    /// Whether the person used the picker, as opposed to the value it was filled in with.
    @State private var trustTouched = false
    @State private var selectedCategoryID: UUID?
    @State private var newCategoryName = ""
    @State private var isCreatingCategory = false
    @State private var confirmDelete = false

    private static let newCategorySentinel = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Whether saving now, with the picker untouched, would leave the command without a level.
    private var leavesUnrated: Bool {
        switch mode {
        case .add: return true
        case .edit(_, let command): return !command.trustWasStated
        }
    }

    private var isAddMode: Bool { if case .add = mode { return true }; return false }

    private var canSave: Bool {
        guard !label.trimmingCharacters(in: .whitespaces).isEmpty,
              !commandText.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if isAddMode {
            if isCreatingCategory { return !newCategoryName.trimmingCharacters(in: .whitespaces).isEmpty }
            return selectedCategoryID != nil && selectedCategoryID != Self.newCategorySentinel
        }
        return true
    }

    private var inferred: CommandTrustLevel { CommandTrustLevel.inferred(from: commandText) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isAddMode ? "Add Command" : "Edit Command").appFont(.headline)

            if isAddMode {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Category").appFont(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Picker("", selection: $selectedCategoryID) {
                            ForEach(manage.commandCategories) { category in
                                Text(category.name).tag(category.id as UUID?)
                            }
                            Divider()
                            Text("New category…").tag(Self.newCategorySentinel as UUID?)
                        }
                        .frame(minWidth: 180)
                        .onChange(of: selectedCategoryID) { _, value in
                            isCreatingCategory = value == Self.newCategorySentinel
                        }
                        if isCreatingCategory {
                            TextField("Category name", text: $newCategoryName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 160)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Label").appFont(.caption).foregroundStyle(.secondary)
                TextField("e.g. Restart Munki", text: $label).textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Command").appFont(.caption).foregroundStyle(.secondary)
                TextEditor(text: $commandText)
                    .appFont(.subheadline, design: .monospaced)
                    .frame(minHeight: 72, maxHeight: 140)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                Text("Text with <PLACEHOLDER> tokens cannot run yet; no command has been approved to take values.")
                    .appFont(.caption2)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Trust level").appFont(.caption).foregroundStyle(.secondary)
                Picker("Trust level", selection: Binding(get: { trustLevel }, set: { trustLevel = $0; trustTouched = true })) {
                    ForEach(CommandTrustLevel.allCases, id: \.self) { level in
                        Text(level.label).tag(level)
                    }
                }
                .pickerStyle(.segmented)
                if !trustTouched && trustLevel.rank <= inferred.rank && leavesUnrated {
                    Text("No level chosen. It is saved without one, and runs as at least caution until you pick a level.")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if trustLevel.rank > inferred.rank && !trustTouched, case .edit(_, let command) = mode, !command.trustWasStated {
                    Text("The text now reads as \(inferred.label.lowercased()), but this entry will keep the \(trustLevel.label.lowercased()) level it showed. It is stored as the entry's level, not as one you chose.")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if trustLevel.rank < inferred.rank {
                    Label("The command reads as \(inferred.label.lowercased()); it will be confirmed at that level.", systemImage: "exclamationmark.triangle")
                        .appFont(.caption)
                        .foregroundStyle(Color.manageWarning)
                }
            }

            HStack {
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                if case .edit = mode {
                    Button("Delete", role: .destructive) { confirmDelete = true }
                }
                Spacer()
                Button(isAddMode ? "Add" : "Save") {
                    save()
                    isPresented = false
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear(perform: prefill)
        .confirmationDialog("Delete this command from the library?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if case .edit(let categoryID, let command) = mode {
                    manage.deleteCommand(id: command.id, fromCategoryID: categoryID)
                }
                isPresented = false
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func prefill() {
        switch mode {
        case .add(let defaultCategoryID):
            selectedCategoryID = defaultCategoryID ?? manage.commandCategories.first?.id
        case .edit(_, let command):
            label = command.label
            commandText = command.command
            trustLevel = command.trustLevel
        }
    }

    private func save() {
        let trimmedLabel = label.trimmingCharacters(in: .whitespaces)
        let trimmedCommand = commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .add:
            let categoryID: UUID
            if isCreatingCategory {
                let name = newCategoryName.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return }
                categoryID = manage.addCategory(name: name)
            } else {
                guard let id = selectedCategoryID else { return }
                categoryID = id
            }
            manage.addCommand(toCategoryID: categoryID, label: trimmedLabel, command: trimmedCommand, picked: trustLevel, touched: trustTouched)
        case .edit(let categoryID, let command):
            manage.editCommand(id: command.id, inCategoryID: categoryID, label: trimmedLabel, command: trimmedCommand, picked: trustLevel, touched: trustTouched)
        }
    }
}

// MARK: - History

struct CommandHistoryPopover: View {
    @ObservedObject var manage: ManageState
    @Binding var isPresented: Bool
    /// Hands a rerun to the confirmation: the command, label, trust level and machines are fixed here.
    let onRerun: (ConfirmedRun) -> Void
    @State private var rerunNotice: String?
    @State private var confirmingClear = false

    private var targetCount: Int { manage.onlineSelectedComputers.count }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("History").appFont(.headline)
                Spacer()
                if !manage.commandHistory.isEmpty {
                    Button("Clear History") { confirmingClear = true }
                        .buttonStyle(.borderless)
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            if let notice = rerunNotice {
                Text(notice)
                    .appFont(.footnote)
                    .foregroundStyle(Color.manageFailure)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }

            Divider()

            if manage.commandHistory.isEmpty {
                Text("No history yet")
                    .foregroundStyle(.secondary)
                    .appFont(.callout)
                    .frame(maxWidth: .infinity)
                    .padding(24)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(manage.commandHistory) { entry in
                            HistoryRow(
                                entry: entry,
                                canRerun: targetCount > 0 && !manage.isRunning,
                                onLoad: { load(entry) },
                                onRerun: { chooseRerun(entry) }
                            )
                            Divider().padding(.leading, 12)
                        }
                    }
                }
                .frame(maxHeight: 340)
            }
        }
        .frame(width: 520)
        .confirmationDialog("Clear the command history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { manage.clearHistory() }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// Checks the entry right before it can run, including entries loaded from disk or imported,
    /// and locks what was chosen. A refused entry runs nothing and says why; history is left as it is.
    private func chooseRerun(_ entry: CommandHistoryEntry) {
        if let reason = RunText.refusal(for: entry.command) {
            rerunNotice = reason
            return
        }
        rerunNotice = nil
        // A history line keeps no rating, so it is rated here as at least caution, and no less than the
        // text or any library entry with the same text.
        let snapshot = manage.currentSnapshot()
        onRerun(ConfirmedRun(typed: entry.command, label: entry.label, trust: HistoryRerun.trust(for: entry.command, library: manage.commandCategories),
                             recordHistory: true, targets: snapshot.targets, basis: .history)
            .listing(unresolved: snapshot.unresolved, offline: snapshot.offline))
    }

    private func load(_ entry: CommandHistoryEntry) {
        manage.customCommand = entry.command
        manage.selectedCommandID = nil
        isPresented = false
    }
}

struct HistoryRow: View {
    let entry: CommandHistoryEntry
    let canRerun: Bool
    let onLoad: () -> Void
    let onRerun: () -> Void
    @State private var isHovered = false

    private var relativeTime: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: entry.date, relativeTo: Date())
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.label).appFont(.subheadline, weight: .medium).lineLimit(1)
                Text(entry.command)
                    .appFont(.footnote, design: .monospaced)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text(relativeTime).appFont(.caption2).foregroundStyle(.secondary)
            Button("Load into Runner", action: onLoad)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Put this command in the box; Run confirms it as usual")
            Button("Rerun", action: onRerun)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canRerun)
                .help(canRerun ? "Run this command again on the selected online machines" : "Select at least one online machine first")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isHovered ? Color.primary.opacity(0.05) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onLoad)
        .onHover { isHovered = $0 }
    }
}
