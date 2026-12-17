import SwiftUI
import FinchCore

/// The overwrite warning (contract design §7.4, §7.5), as SwiftUI shows it: an import or
/// restore that would lose changes the backup doesn't have asks before anything is backed
/// up or swapped. Cancel lets the staged copy go; Replace anyway hands it back to `replace`,
/// which backs up the current data and swaps it in.
extension View {
    func overwriteAlert(_ staged: Binding<FinchStore.StagedImport?>, store: FinchStore,
                        replace: @escaping (FinchStore.StagedImport) async -> Void) -> some View {
        alert(RestoreWording.overwriteTitle,
              isPresented: Binding(get: { staged.wrappedValue != nil }, set: { if !$0 { staged.wrappedValue = nil } }),
              presenting: staged.wrappedValue) { s in
            Button("Cancel", role: .cancel) { store.discardImport(s) }
            Button(RestoreWording.overwriteConfirm, role: .destructive) { Task { await replace(s) } }
        } message: { s in
            if case .warn(let count) = s.verdict { Text(verbatim: RestoreWording.overwriteMessage(count: count)) }
        }
    }
}
