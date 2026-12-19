import SwiftUI
import Combine
import PencilKit
import CryptoKit
import UniformTypeIdentifiers

// MARK: - Sincronización manual a través de la carpeta de iCloud Drive
//
// Nada ocurre solo: el botón de la nube guarda y «Sincronizar» enseña las diferencias para que el
// usuario decida. Para saber QUIÉN cambió se compara cada versión con la última que este dispositivo
// guardó o trajo (`SyncState`).

/// Huella del contenido de un cuaderno, entera y por hoja. No depende de la categoría (es de cada
/// dispositivo) ni de cómo se codifique la tinta, solo de lo que se ve.
struct NotebookFingerprint: Codable, Equatable {
    var whole: String
    var pages: [UUID: String]
    /// Hojas en orden, para decir «hoja 3».
    var order: [UUID]

    static func == (a: NotebookFingerprint, b: NotebookFingerprint) -> Bool { a.whole == b.whole }

    init(_ notebook: Notebook, drawing: (UUID) -> PKDrawing) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

        var pages: [UUID: String] = [:]
        var order: [UUID] = []
        for page in notebook.sections.flatMap(\.pages) {
            var data = (try? encoder.encode(page)) ?? Data()
            data.append(Data(Self.describe(drawing(page.id)).utf8))
            pages[page.id] = hash(data)
            order.append(page.id)
        }

        var shell = notebook
        shell.categoryID = nil
        for i in shell.sections.indices { shell.sections[i].pages = [] }
        var all = (try? encoder.encode(shell)) ?? Data()
        for section in notebook.sections {
            all.append(Data(section.pages.map { "\($0.id)\(pages[$0.id] ?? "")" }.joined().utf8))
            all.append(0)
        }
        self.whole = hash(all)
        self.pages = pages
        self.order = order
    }

    private static func describe(_ drawing: PKDrawing) -> String {
        drawing.strokes.map { stroke in
            let box = stroke.renderBounds
            let points = stroke.path.map { "\(Int($0.location.x.rounded())),\(Int($0.location.y.rounded()))" }
            let color = stroke.ink.color.cgColor.components?.map { String(Int(($0 * 255).rounded())) } ?? []
            return "\(stroke.ink.inkType.rawValue)\(color)\(Int(box.minX)),\(Int(box.minY)),\(Int(box.width)),\(Int(box.height))"
                + "\(stroke.maskedPathRanges.count)\(points.joined(separator: ";"))"
        }.joined(separator: "|")
    }

    /// Qué cambia al pasar de `old` a esta versión, en palabras.
    func changes(since old: NotebookFingerprint) -> String {
        let added = order.filter { old.pages[$0] == nil }.count
        let removed = old.order.filter { pages[$0] == nil }.count
        let edited = order.enumerated().filter { old.pages[$0.element] != nil && old.pages[$0.element] != pages[$0.element] }
            .map { $0.offset + 1 }

        var parts: [String] = []
        if edited.count == 1 { parts.append("hoja \(edited[0]) cambiada") }
        if edited.count > 1 {
            let shown = edited.prefix(6).map(String.init).joined(separator: ", ")
            parts.append("hojas \(shown)\(edited.count > 6 ? "…" : "") cambiadas")
        }
        if added > 0 { parts.append(added == 1 ? "1 hoja nueva" : "\(added) hojas nuevas") }
        if removed > 0 { parts.append(removed == 1 ? "1 hoja borrada" : "\(removed) hojas borradas") }
        if parts.isEmpty { return "cambios en el título, las pestañas, el orden o la contraseña" }
        return parts.joined(separator: " · ")
    }
}

enum SyncStatus: Equatable {
    case upToDate
    /// Alguien guardó una versión nueva y aquí no se ha tocado.
    case cloudNewer
    /// Hay cambios aquí sin guardar en iCloud.
    case localNewer
    /// Cambió en los dos sitios (o no se sabe cuál es la buena).
    case conflict
    case onlyCloud
    case onlyLocal

    static func compare(local: NotebookFingerprint?, cloud: NotebookFingerprint?, base: NotebookFingerprint?) -> SyncStatus {
        guard let local else { return .onlyCloud }
        guard let cloud else { return .onlyLocal }
        if local == cloud { return .upToDate }
        if cloud == base { return .localNewer }
        if local == base { return .cloudNewer }
        return .conflict
    }
}

/// Última versión de cada cuaderno que este dispositivo guardó en iCloud o trajo de allí.
struct SyncState {
    private let url: URL

    init(folder: URL) { url = folder.appendingPathComponent("sync-state.json") }

    private func load() -> [UUID: NotebookFingerprint] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([UUID: NotebookFingerprint].self, from: data)) ?? [:]
    }

    func base(_ notebook: UUID) -> NotebookFingerprint? { load()[notebook] }

    func set(_ fingerprint: NotebookFingerprint, for notebook: UUID) {
        var all = load()
        all[notebook] = fingerprint
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: url, options: .atomic) }
    }
}

extension LibraryStore {
    func fingerprint(of notebook: Notebook) -> NotebookFingerprint {
        NotebookFingerprint(notebook) { loadDrawing($0) }
    }
}

extension NotebookArchive {
    var fingerprint: NotebookFingerprint {
        NotebookFingerprint(notebook) { id in
            drawings[id.uuidString].flatMap { try? PKDrawing(data: $0) } ?? PKDrawing()
        }
    }
}

/// Compara los cuadernos de aquí con los de la carpeta y hace lo que el usuario pida.
@MainActor
final class CloudSync: ObservableObject {
    struct Item: Identifiable {
        let id: UUID
        let title: String
        let status: SyncStatus
        /// La versión de iCloud, si la hay.
        let file: URL?
        let savedAt: Date?
        let savedBy: String?
        let detail: String
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var isScanning = false
    @Published var message: String?

    private let store: LibraryStore
    private let cloud: CloudFolder
    private let state: SyncState

    init(store: LibraryStore, cloud: CloudFolder) {
        self.store = store
        self.cloud = cloud
        self.state = SyncState(folder: store.folder)
    }

    /// Mira la carpeta. No cambia ningún cuaderno.
    func scan() async {
        isScanning = true
        defer { isScanning = false }
        let found: [CloudFolder.Found]
        do {
            found = try await cloud.archives()
        } catch {
            message = error.localizedDescription
            items = []
            return
        }

        // Si hay varios ficheros del mismo cuaderno (se renombró), manda el guardado más tarde.
        var newest: [UUID: CloudFolder.Found] = [:]
        for entry in found {
            let id = entry.archive.notebook.id
            if let other = newest[id], other.savedAt >= entry.savedAt { continue }
            newest[id] = entry
        }

        var result: [Item] = []
        for (id, entry) in newest {
            let local = store.notebooks.first { $0.id == id }
            let mine = local.map { store.fingerprint(of: $0) }
            let theirs = entry.archive.fingerprint
            let base = state.base(id)
            let status = SyncStatus.compare(local: mine, cloud: theirs, base: base)
            if status == .upToDate { state.set(theirs, for: id) }

            let detail: String
            switch status {
            case .upToDate: detail = "Igual en los dos sitios"
            case .cloudNewer: detail = "En iCloud: \(theirs.changes(since: mine!))"
            case .localNewer: detail = "Aquí, sin guardar: \(mine!.changes(since: theirs))"
            case .conflict:
                if let base {
                    detail = "Aquí: \(mine!.changes(since: base))\nEn iCloud: \(theirs.changes(since: base))"
                } else {
                    detail = "Diferencias: \(theirs.changes(since: mine!))"
                }
            case .onlyCloud:
                detail = base == nil ? "No está en este dispositivo" : "Lo borraste de este dispositivo"
            case .onlyLocal: detail = ""
            }
            result.append(Item(
                id: id, title: local?.title ?? entry.archive.notebook.title, status: status,
                file: entry.url, savedAt: entry.savedAt, savedBy: entry.archive.savedBy, detail: detail
            ))
        }
        for nb in store.notebooks where newest[nb.id] == nil {
            result.append(Item(
                id: nb.id, title: nb.title, status: .onlyLocal, file: nil, savedAt: nil, savedBy: nil,
                detail: "Todavía no está en iCloud"
            ))
        }
        items = result.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// Trae la versión de iCloud: sustituye la de aquí o, con `asCopy`, la añade aparte.
    func pull(_ item: Item, asCopy: Bool = false) async {
        guard let file = item.file, let archive = await cloud.read(file) else {
            message = "No se pudo leer «\(item.title)». Puede que iCloud aún lo esté descargando."
            return
        }
        store.importArchive(archive, asCopy: asCopy)
        if !asCopy { state.set(archive.fingerprint, for: item.id) }
        message = "«\(item.title)» traído de iCloud"
        await scan()
    }

    /// Guarda en iCloud la versión de este dispositivo.
    func push(_ item: Item) async {
        guard let nb = store.notebooks.first(where: { $0.id == item.id }) else { return }
        do {
            let name = try save(nb)
            message = "«\(name)» guardado en iCloud"
        } catch {
            message = error.localizedDescription
        }
        await scan()
    }

    /// Escribe el `.cuaderno` y el PDF, y apunta que esta es la versión compartida.
    @discardableResult
    func save(_ nb: Notebook) throws -> String {
        var pdf: URL?
        if nb.lock == nil {
            pdf = PDFExporter.export(nb, store: store)
            if pdf == nil { throw CloudFolder.SaveError.write("no se pudo crear el PDF") }
        }
        let name = try cloud.save(store.archive(nb), pdf: pdf)
        state.set(store.fingerprint(of: nb), for: nb.id)
        return name
    }

    /// Si guardar `nb` pisaría cambios hechos desde otro sitio, devuelve quién y cuándo.
    func newerVersion(than nb: Notebook) async -> String? {
        guard let entry = try? await cloud.archives()
            .filter({ $0.archive.notebook.id == nb.id })
            .max(by: { $0.savedAt < $1.savedAt }) else { return nil }
        let status = SyncStatus.compare(
            local: store.fingerprint(of: nb), cloud: entry.archive.fingerprint, base: state.base(nb.id)
        )
        guard status == .cloudNewer || status == .conflict else { return nil }
        return Self.stamp(entry.savedAt, entry.archive.savedBy)
    }

    static func stamp(_ date: Date, _ device: String?) -> String {
        let when = date.formatted(date: .abbreviated, time: .shortened)
        return device.map { "\(when) desde \($0)" } ?? when
    }
}

// MARK: - Pantalla

struct SyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var cloud = CloudFolder.shared
    @StateObject private var sync: CloudSync

    @State private var showFolderPicker = false
    @State private var confirm: Confirmation?

    private struct Confirmation {
        let item: CloudSync.Item
        /// true = traer pisando lo de aquí; false = guardar pisando lo de iCloud.
        let pulls: Bool
    }

    init(store: LibraryStore) {
        _sync = StateObject(wrappedValue: CloudSync(store: store, cloud: .shared))
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Sincronizar")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cerrar") { dismiss() } }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Volver a mirar", systemImage: "arrow.clockwise") { Task { await sync.scan() } }
                            .disabled(!cloud.isSet || sync.isScanning)
                    }
                }
                .task { if cloud.isSet { await sync.scan() } }
                .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result, cloud.remember(url) { Task { await sync.scan() } }
                }
                .confirmationDialog(
                    confirm.map { "«\($0.item.title)»" } ?? "",
                    isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                    titleVisibility: .visible,
                    presenting: confirm
                ) { current in
                    Button(current.pulls ? "Sustituir lo de aquí" : "Pisar lo de iCloud", role: .destructive) {
                        Task {
                            if current.pulls { await sync.pull(current.item) } else { await sync.push(current.item) }
                        }
                    }
                    Button("Cancelar", role: .cancel) {}
                } message: { current in
                    Text(current.pulls
                        ? "Se perderán los cambios hechos en este dispositivo."
                        : "Se perderán los cambios guardados en iCloud desde otro dispositivo.")
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !cloud.isSet {
            ContentUnavailableView {
                Label("Elige la carpeta de iCloud Drive", systemImage: "icloud")
            } description: {
                Text("La misma en todos tus dispositivos.")
            } actions: {
                Button("Elegir carpeta…") { showFolderPicker = true }.buttonStyle(.borderedProminent)
            }
        } else {
            List {
                Section {
                    LabeledContent("Carpeta", value: cloud.displayName ?? "")
                    Button("Cambiar carpeta…") { showFolderPicker = true }
                    if sync.isScanning { ProgressView("Mirando en iCloud…") }
                    if let message = sync.message {
                        Label(message, systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Nada cambia hasta que tocas un botón.")
                }
                section("Cambió en los dos sitios", [.conflict])
                section("Novedades en iCloud", [.cloudNewer, .onlyCloud])
                section("Sin guardar en iCloud", [.localNewer, .onlyLocal])
                section("Al día", [.upToDate])
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ statuses: [SyncStatus]) -> some View {
        let items = sync.items.filter { statuses.contains($0.status) }
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { row($0) }
            }
        }
    }

    private func row(_ item: CloudSync.Item) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.headline)
                Text(item.detail).font(.subheadline)
                if let date = item.savedAt {
                    Text("En iCloud: \(CloudSync.stamp(date, item.savedBy))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            switch item.status {
            case .cloudNewer, .onlyCloud:
                Button("Traer", systemImage: "icloud.and.arrow.down") { Task { await sync.pull(item) } }
                    .buttonStyle(.borderedProminent)
            case .localNewer, .onlyLocal:
                Button("Guardar", systemImage: "icloud.and.arrow.up") { Task { await sync.push(item) } }
                    .buttonStyle(.bordered)
            case .conflict:
                Menu("Elegir…") {
                    Button("Traer como copia (no se pierde nada)", systemImage: "plus.square.on.square") {
                        Task { await sync.pull(item, asCopy: true) }
                    }
                    Button("Traer y sustituir lo de aquí", systemImage: "icloud.and.arrow.down") {
                        confirm = Confirmation(item: item, pulls: true)
                    }
                    Button("Guardar lo de aquí en iCloud", systemImage: "icloud.and.arrow.up") {
                        confirm = Confirmation(item: item, pulls: false)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            case .upToDate:
                // Igual en los dos sitios, pero se puede volver a escribir (p. ej. para que la web vea la letra a mano).
                HStack(spacing: 10) {
                    Button("Guardar otra vez", systemImage: "icloud.and.arrow.up") { Task { await sync.push(item) } }
                        .buttonStyle(.bordered)
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
        }
        .disabled(sync.isScanning)
    }
}
