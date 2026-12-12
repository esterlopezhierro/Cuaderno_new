import SwiftUI
import Combine
import UniformTypeIdentifiers

/// «Traer de iCloud» dentro de un cuaderno: busca su versión en la carpeta, dice qué cambia y
/// pregunta antes de tocar nada. Se pone en marcha poniendo `start` a true.
struct CloudPullModifier: ViewModifier {
    @EnvironmentObject private var store: LibraryStore
    @ObservedObject private var cloud = CloudFolder.shared

    let notebookID: UUID
    @Binding var start: Bool

    @State private var busy = false
    @State private var showFolderPicker = false
    @State private var found: Found?
    @State private var message: String?

    /// La versión de iCloud que se puede traer.
    @MainActor
    private struct Found {
        let sync: CloudSync
        let item: CloudSync.Item

        var explanation: String {
            let saved = item.savedAt.map { "Guardada en iCloud: \(CloudSync.stamp($0, item.savedBy))\n" } ?? ""
            let warning: String
            switch item.status {
            case .localNewer: warning = "\nOjo: lo de aquí es más nuevo. Si lo sustituyes, se pierde."
            case .conflict: warning = "\nOjo: ha cambiado en los dos sitios."
            default: warning = ""
            }
            return saved + item.detail + warning
        }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: start) { _, go in
                guard go else { return }
                start = false
                if cloud.isSet { Task { await look() } } else { showFolderPicker = true }
            }
            .overlay {
                if busy {
                    ProgressView("Mirando en iCloud…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .background(
                Color.clear.fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result, cloud.remember(url) { Task { await look() } }
                }
            )
            .background(
                Color.clear.confirmationDialog(
                    "Traer de iCloud",
                    isPresented: Binding(get: { found != nil }, set: { if !$0 { found = nil } }),
                    titleVisibility: .visible,
                    presenting: found
                ) { current in
                    Button("Sustituir lo de aquí", role: .destructive) { pull(current, asCopy: false) }
                    Button("Traer como copia aparte") { pull(current, asCopy: true) }
                    Button("Cancelar", role: .cancel) {}
                } message: { current in
                    Text(current.explanation)
                }
            )
            .background(
                Color.clear.alert(
                    "iCloud",
                    isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })
                ) {
                    Button("Vale", role: .cancel) {}
                } message: {
                    Text(message ?? "")
                }
            )
    }

    private func look() async {
        // Lo recién escrito cuenta al comparar.
        NotificationCenter.default.post(name: .flushInk, object: nil)
        busy = true
        defer { busy = false }
        let sync = CloudSync(store: store, cloud: cloud)
        await sync.scan()
        if let error = sync.message {
            message = error
            return
        }
        guard let item = sync.items.first(where: { $0.id == notebookID }), item.file != nil else {
            message = "Este cuaderno todavía no está en la carpeta de iCloud."
            return
        }
        if item.status == .upToDate {
            message = "Ya está al día: aquí y en iCloud es igual."
        } else {
            found = Found(sync: sync, item: item)
        }
    }

    private func pull(_ current: Found, asCopy: Bool) {
        NotificationCenter.default.post(name: .flushInk, object: nil)
        Task {
            busy = true
            await current.sync.pull(current.item, asCopy: asCopy)
            busy = false
            message = asCopy ? "La versión de iCloud está en la estantería como copia." : current.sync.message
        }
    }
}
