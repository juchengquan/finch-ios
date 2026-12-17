import SwiftUI
import FinchCore
import UniformTypeIdentifiers

/// System file picker → FinchStore.stageImport → (the overwrite warning) → commitImport.
/// Accepts `.finch` (the custom UTI)
/// and `.zip` (a `.finch` IS a zip; some share sheets re-type it). Surfaces
/// PackError to an alert; an audit failure points at the iOS-only override.
struct ImportButton: View {
    @EnvironmentObject private var store: FinchStore
    @State private var isPresentingFilePicker = false
    @State private var importError: ImportError?
    @State private var pendingOverwrite: FinchStore.StagedImport?   // the overwrite warning (§7.5)

    var body: some View {
        Button {
            isPresentingFilePicker = true
        } label: {
            Label("Import .finch", systemImage: "square.and.arrow.down")
        }
        .fileImporter(
            isPresented: $isPresentingFilePicker,
            allowedContentTypes: [UTType("com.juchengquan.finch") ?? .data, .zip],
            onCompletion: handlePicked
        )
        .alert(item: $importError) { err in
            Alert(title: Text("Import failed"), message: Text(err.message),
                  dismissButton: .default(Text("OK")))
        }
        .overwriteAlert($pendingOverwrite, store: store) { await commit($0) }
    }

    private func handlePicked(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            // Read the bytes inside the security scope, then do the async import
            // inside a Task with a do/catch that surfaces PackError to the alert.
            // Reading starts the import, so it lets go of a pack held for Force
            // import, even when the file can't be read (#897).
            guard let data = store.importFileBytes(at: url) else {
                importError = ImportError(message: "Could not read the file."); return
            }
            Task { @MainActor in
                // Stage and judge it first: an import that would lose changes the file
                // doesn't have asks before anything is backed up or swapped (§7.5).
                do {
                    let staged = try await store.stageImport(from: data)
                    if case .warn = staged.verdict { pendingOverwrite = staged; return }
                    await commit(staged)
                } catch PackError.auditFailed(let problems) {
                    importError = ImportError(
                        message: "\(problems.count) audit problem(s). Use Settings › About › Force import to override (iOS only).")
                } catch let e as PackError {
                    importError = ImportError(message: RestoreWording.failure(e))
                } catch {
                    importError = ImportError(message: error.localizedDescription)
                }
            }
        case .failure(let error):
            importError = ImportError(message: error.localizedDescription)
        }
    }

    /// Snapshot what is about to be replaced, as restore does, then swap. Without the
    /// snapshot the only copy was a hidden .bak the next import overwrites, and the local
    /// backup could be a day old: import the wrong file, lose a day.
    @MainActor private func commit(_ staged: FinchStore.StagedImport) async {
        await AutoBackupManager.shared.flush()
        do { try store.commitImport(staged) }
        catch { importError = ImportError(message: RestoreWording.failure(error)) }
    }
}

struct ImportError: Identifiable {
    let id = UUID()
    let message: String
}
