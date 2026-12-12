import SwiftUI
import Combine
import UniformTypeIdentifiers

/// Un cuaderno completo en un solo fichero `.cuaderno` (plist binario): estructura y textos, tinta de
/// cada hoja e imágenes de plantilla. A diferencia del PDF, al importarlo se puede seguir editando.
struct NotebookArchive: Codable {
    static let fileExtension = "cuaderno"
    // 2: imágenes y vídeos.
    static let currentVersion = 2

    var version = NotebookArchive.currentVersion
    var notebook: Notebook
    /// Tinta (`PKDrawing`) por id de hoja.
    var drawings: [String: Data]
    /// Imágenes de plantilla por nombre de fichero.
    var templates: [String: Data]
    /// Imágenes, vídeos y fotogramas por nombre de fichero.
    var media: [String: Data]? = nil
    /// Copia de la tinta y del texto reconocido en formato abierto, por id de hoja, para que la versión
    /// web (que no sabe leer `PKDrawing`) pueda enseñarla, buscarla y leerla. Es solo de lectura: la
    /// tinta de verdad sigue en `drawings`. Opcional: los ficheros sin esto se abren igual.
    var web: [String: WebPage]? = nil
    /// Cuándo y desde qué aparato se guardó en iCloud.
    var savedAt: Date? = nil
    var savedBy: String? = nil

    func encoded() -> Data? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(self)
    }

    /// Lee un fichero elegido en Archivos (descargándolo de iCloud si hace falta).
    /// Devuelve nil si no es un cuaderno o es de una versión más nueva de la app.
    static func read(_ url: URL) -> NotebookArchive? {
        decode(data(of: url))
    }

    static func decode(_ data: Data?) -> NotebookArchive? {
        guard let data,
              let archive = try? PropertyListDecoder().decode(NotebookArchive.self, from: data),
              archive.version <= currentVersion else { return nil }
        return archive
    }

    /// Lectura coordinada; se puede llamar fuera del hilo principal mientras iCloud descarga.
    nonisolated static func data(of url: URL) -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var data: Data?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            data = try? Data(contentsOf: readable)
        }
        return data
    }
}

/// Lo que la web necesita de una hoja: sus trazos y el texto que la app reconoció.
/// La lectura es tolerante: un fallo aquí nunca debe impedir abrir el cuaderno.
struct WebPage: Codable {
    var strokes: [WebStroke] = []
    /// Lo escrito a mano, reconocido por la app (vacío si no se ha reconocido todavía).
    var ink: String = ""
    /// Texto de la imagen de plantilla (OCR).
    var image: String = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        strokes = (try? c.decodeIfPresent([WebStroke].self, forKey: .strokes)) ?? []
        ink = (try? c.decodeIfPresent(String.self, forKey: .ink)) ?? ""
        image = (try? c.decodeIfPresent(String.self, forKey: .image)) ?? ""
    }
}

/// Un trazo: tipo de tinta, color RGBA (0...1) y puntos planos [x, y, grosor, x, y, grosor…].
struct WebStroke: Codable {
    var ink: String = "pen"
    var color: [Double] = [0, 0, 0, 1]
    var points: [Double] = []

    init(ink: String, color: [Double], points: [Double]) {
        self.ink = ink
        self.color = color
        self.points = points
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ink = (try? c.decodeIfPresent(String.self, forKey: .ink)) ?? "pen"
        color = (try? c.decodeIfPresent([Double].self, forKey: .color)) ?? [0, 0, 0, 1]
        points = (try? c.decodeIfPresent([Double].self, forKey: .points)) ?? []
    }
}

/// Importar un `.cuaderno` desde la estantería. Si ese cuaderno ya está, pregunta qué hacer.
struct ArchiveImportModifier: ViewModifier {
    @EnvironmentObject private var store: LibraryStore
    @Binding var showImporter: Bool
    /// Categoría que se está viendo: ahí cae un cuaderno que no traiga una conocida.
    let category: UUID?

    @State private var pending: NotebookArchive?
    @State private var failed = false

    func body(content: Content) -> some View {
        content
            // En una vista aparte para que no se pise con el selector de PDF.
            .background(
                Color.clear.fileImporter(isPresented: $showImporter, allowedContentTypes: [.data]) { result in
                    guard case .success(let url) = result else { return }
                    guard let archive = NotebookArchive.read(url) else {
                        failed = true
                        return
                    }
                    if store.notebooks.contains(where: { $0.id == archive.notebook.id }) {
                        pending = archive
                    } else {
                        finish(archive, asCopy: false)
                    }
                }
            )
            .background(
                Color.clear.alert("No se pudo abrir el cuaderno", isPresented: $failed) {
                    Button("Vale", role: .cancel) {}
                } message: {
                    Text("Elige un fichero .cuaderno guardado con el botón de la nube.")
                }
            )
            .background(
                Color.clear.confirmationDialog(
                    "Ya tienes «\(pending?.notebook.title ?? "")»",
                    isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                    titleVisibility: .visible,
                    presenting: pending
                ) { archive in
                    Button("Guardar como copia") { finish(archive, asCopy: true) }
                    Button("Sustituir el que tengo", role: .destructive) { finish(archive, asCopy: false) }
                    Button("Cancelar", role: .cancel) {}
                } message: { _ in
                    Text("Si lo sustituyes, se pierden los cambios que hayas hecho aquí desde que se guardó el fichero.")
                }
            )
    }

    private func finish(_ archive: NotebookArchive, asCopy: Bool) {
        let isNew = asCopy || !store.notebooks.contains { $0.id == archive.notebook.id }
        let id = store.importArchive(archive, asCopy: asCopy)
        if !asCopy { SyncState(folder: store.folder).set(archive.fingerprint, for: id) }
        if isNew, let category, store.notebooks.first(where: { $0.id == id })?.categoryID == nil {
            store.setCategory(category, notebook: id)
        }
    }
}
