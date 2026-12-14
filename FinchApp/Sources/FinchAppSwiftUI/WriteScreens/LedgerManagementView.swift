import SwiftUI
import FinchCore

/// Layer 1 of the Ledger tab: every ledger with its base + net worth and an
/// active marker. Tapping a row drills into `LedgerDetailView`; `+` adds; swipe
/// deletes (gated). Reuses the AddLedgerSheet/EditLedgerSheet below.
struct LedgerListView: View {
    @EnvironmentObject private var store: FinchStore
    @EnvironmentObject private var gate: BiometricGate
    /// Non-nil → three-column selection mode (rows select and the shell renders
    /// the detail column); nil → compact push mode. Same convention as
    /// `AccountsTab`/`BudgetsTab` (remediation #23).
    var selection: Binding<String?>? = nil
    @State private var showingAdd = false
    @State private var errorMessage: String?
    @State private var pendingDelete: Ledger?   // ledger awaiting delete confirmation

    var body: some View {
        Group {
            if let selection {
                List(selection: selection) { rows }
            } else {
                List { rows }
            }
        }
        .navigationTitle("Ledgers")
        .errorAlert($errorMessage)
        // A centered ALERT, not a row-anchored confirmationDialog — see
        // ActivityTab (window-level survives swipe collapse / recycling).
        .alert("Delete this ledger?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete) { ledger in
            // Just "Delete" — the message below already names the ledger, and both
            // ledger detail screens have always said plain Delete. See LedgersVC.
            Button("Delete", role: .destructive) { delete(ledger) }
            Button("Cancel", role: .cancel) {}
        } message: { ledger in
            Text("This permanently deletes \(ledger.name) and all its data.")
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showingAdd = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Add Ledger")
            }
        }
        .sheet(isPresented: $showingAdd) { AddLedgerSheet() }
    }

    /// Drag to reorder, persisted as one `setLedgerOrder`.
    ///
    /// This screen is the macOS ledger list (iOS runs `LedgersVC`, which puts the same
    /// write behind a Reorder mode in the ⋯ overflow — a Mac list drags without one).
    /// The move is computed against `store.ledgers`, which is already in the stored
    /// order, so the written list is the whole order rather than a diff.
    private func move(from source: IndexSet, to destination: Int) {
        var ids = store.ledgers.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        do { try store.apply(.setLedgerOrder, Args(["ledgerIds": .array(ids.map { .string($0) })])) }
        catch { errorMessage = i18nMessage(error) }
    }

    @ViewBuilder private var rows: some View {
        ForEach(store.ledgers) { ledger in
            Group {
                if selection != nil {
                    rowContent(ledger).tag(ledger.id)
                } else {
                    // A view-destination link, NOT NavigationLink(value:) + a
                    // .navigationDestination(for: String.self): this list is hosted in
                    // the Ledger cover's own NavigationStack (see TabBarShell), and the
                    // Accounts/Budgets stacks use a typed [String] path — there SwiftUI
                    // ignores non-root destinations ("Only root-level navigation
                    // destinations are effective for a navigation stack with a
                    // homogeneous path"), so a value link would resolve against the
                    // TAB's String destination and push a blank page.
                    NavigationLink { LedgerDetailView(ledgerId: ledger.id) } label: { rowContent(ledger) }
                        .listRowInsets(EdgeInsets(top: 2, leading: 20, bottom: 2, trailing: 20))   // TxRow density
                }
            }
            .swipeActions(edge: .trailing) {
                // Not role: .destructive — see ActivityTab (fake removal
                // animation kills the row-anchored popout).
                Button { requestDelete(ledger) } label: { Label("Delete", systemImage: "trash") }.tint(.red)
                    .disabled(store.ledgers.count <= 1)
            }
            .contextMenu {
                Button(role: .destructive) { requestDelete(ledger) } label: { Label("Delete", systemImage: "trash") }
            }
        }
        .onMove(perform: move)
    }

    private func rowContent(_ ledger: Ledger) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(ledger.name).foregroundStyle(.primary)
                Text(ledger.base).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if ledger.id == store.activeLedgerId {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
            }
            Text(store.displayMoney(store.netWorth(forLedger: ledger.id), forLedger: ledger.id))
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    /// A ledger linked to others by transfers can't be deleted (#874): say so
    /// instead of asking to confirm a delete that would only be refused.
    private func requestDelete(_ ledger: Ledger) {
        if let refusal = store.ledgerDeleteRefusal(ledger.id) {
            errorMessage = i18nMessage(refusal)
        } else {
            pendingDelete = ledger
        }
    }

    private func delete(_ ledger: Ledger) {
        errorMessage = nil
        Task {
            guard await gate.confirmSensitive() else { return }
            do {
                try store.apply(.deleteLedger, Args(["id": .string(ledger.id)]))
                if store.activeLedgerId == ledger.id {   // deleted the active ledger → switch to a remaining one
                    store.activeLedgerId = store.defaultLedgerId
                }
            } catch { errorMessage = i18nMessage(error) }
        }
    }
}

/// Create a ledger (createLedger requires a client-minted id).
struct AddLedgerSheet: View {
    @EnvironmentObject private var store: FinchStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var base = "USD"
    @State private var startFrom: String? = nil
    @State private var errorMessage: String?

    /// Effective activated set — the explicit tracked list, else the seeded default.
    private var activated: [String] {
        fxEffectiveTracked(stored: store.trackedCurrencies,
                           fallback: RateAutoUpdater.currenciesInUse(store: store))
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                CurrencyPickerRow(title: "Base currency", glyph: .currency, code: $base, activated: activated)
                Picker("Start from", selection: $startFrom) {
                    Text("None").tag(String?.none)
                    ForEach(store.ledgers) { l in Text(l.name).tag(Optional(l.id)) }
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red).font(.footnote) }
            }
            .navigationTitle("New Ledger")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: create) { Image(systemName: "checkmark") }
                        .accessibilityLabel("Create")
                        .confirmCheckmarkStyle()
                }
            }
        }
    }

    private func create() {
        errorMessage = nil
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { errorMessage = String(localized: "Enter a name."); return }
        let id = "ledger_" + UUID().uuidString.prefix(8).lowercased()
        let baseCode = base.trimmingCharacters(in: .whitespaces).uppercased()
        // Snapshot the activation BEFORE any write: createLedger reprojects, and
        // the new base would then land in the currenciesInUse fallback and mask
        // whether an explicit tracked-set write was still owed.
        let activation = fxTrackedAfterActivating(baseCode, tracked: activated)
        do {
            try store.apply(.createLedger, Args([
                "id": .string(id), "name": .string(trimmed),
                "base": .string(baseCode),
            ]))
            // Activate the picked base (nil when it's USD or already tracked). After
            // the ledger exists, so a failure here can't strand a half-made ledger.
            if let codes = activation {
                try? store.apply(.setTrackedCurrencies, Args(["codes": .array(codes.map { .string($0) })]))
            }
            if let from = startFrom {
                try? store.apply(.copyCategories, Args(["fromLedgerId": .string(from), "toLedgerId": .string(id)]))
                try? store.apply(.copyTags, Args(["fromLedgerId": .string(from), "toLedgerId": .string(id)]))
            }
            dismiss()
        } catch { errorMessage = i18nMessage(error) }
    }
}

/// Edit a ledger: rename, change base currency (re-derives every entry's
/// amount_base), and make it the active/default ledger.
struct EditLedgerSheet: View {
    @EnvironmentObject private var store: FinchStore
    @EnvironmentObject private var gate: BiometricGate
    @Environment(\.dismiss) private var dismiss
    let ledger: Ledger
    @State private var name: String
    @State private var base: String
    @State private var errorMessage: String?
    /// A base change refused for want of a rate — offers to enter it, as the
    /// transaction sheets do under the same refusal.
    @State private var noRate: FxNoRateRefusal?

    init(ledger: Ledger) {
        self.ledger = ledger
        _name = State(initialValue: ledger.name)
        _base = State(initialValue: ledger.base)
    }

    private var baseChanged: Bool {
        base.trimmingCharacters(in: .whitespaces).uppercased() != ledger.base
    }

    /// Effective activated set — the explicit tracked list, else the seeded default.
    private var activated: [String] {
        fxEffectiveTracked(stored: store.trackedCurrencies,
                           fallback: RateAutoUpdater.currenciesInUse(store: store))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    CurrencyPickerRow(title: "Base currency", glyph: .currency, code: $base, activated: activated)
                        .accessibilityIdentifier("editLedger.base")
                } footer: {
                    if baseChanged {
                        Text("Changing the base currency re-derives every entry's base amount.")
                    }
                }
                Section {
                    Button("Make active ledger") {
                        run(.setDefaultLedger, ["id": .string(ledger.id)]) { store.activeLedgerId = ledger.id }
                    }.disabled(ledger.id == store.activeLedgerId)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red).font(.footnote)
                        // Re-deriving every entry needs the new base's rate (or an
                        // account currency's): offer to enter it here.
                        if let noRate, noRate.isShowing(errorMessage) {
                            NoRateFixButton(currency: noRate.currency) { self.errorMessage = nil }
                        }
                    }
                }
            }
            .navigationTitle("Edit Ledger")
            .finchSectionSpacing()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { Task { await save() } } label: { Image(systemName: "checkmark") }
                        .accessibilityLabel("Save")
                        .confirmCheckmarkStyle()
                }
            }
        }
    }

    private func save() async {
        errorMessage = nil
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { errorMessage = String(localized: "Enter a name."); return }
        // Changing the base re-derives every entry — a sensitive action (Phase 6.3).
        if baseChanged, await !gate.confirmSensitive() { return }
        let newBase = base.trimmingCharacters(in: .whitespaces).uppercased()
        // Snapshot before any write — changeLedgerBase reprojects, after which the
        // new base sits in the currenciesInUse fallback and masks whether an
        // explicit tracked-set write was still owed.
        let activation = baseChanged ? fxTrackedAfterActivating(newBase, tracked: activated) : nil
        do {
            if trimmed != ledger.name {
                try store.apply(.updateLedger, Args(["id": .string(ledger.id), "patch": .object(["name": .string(trimmed)])]))
            }
            if baseChanged {
                try store.apply(.changeLedgerBase, Args([
                    "ledgerId": .string(ledger.id),
                    "newBase": .string(newBase),
                ]))
                // Activate the picked base (nil when it's USD or already tracked).
                if let codes = activation {
                    try? store.apply(.setTrackedCurrencies, Args(["codes": .array(codes.map { .string($0) })]))
                }
            }
            dismiss()
        } catch {
            errorMessage = i18nMessage(error)
            noRate = FxNoRateRefusal(error, shown: errorMessage ?? "")
        }
    }

    private func run(_ action: ActionName, _ args: [String: JSONValue], then: () -> Void) {
        errorMessage = nil
        do { try store.apply(action, Args(args)); then(); dismiss() }
        catch { errorMessage = i18nMessage(error) }
    }
}
