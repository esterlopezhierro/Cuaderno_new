import SwiftUI
import Combine
import CoreSpotlight
import CryptoKit
import PencilKit
import UniformTypeIdentifiers

/// Dónde abrir un cuaderno al venir de una búsqueda (de Spotlight o de la estantería).
struct OpenRequest: Equatable {
    let notebookID: UUID
    let pageID: UUID
    /// Ventana que debe abrirlo.
    var windowID: UUID?

    init(notebookID: UUID, pageID: UUID, windowID: UUID? = nil) {
        self.notebookID = notebookID
        self.pageID = pageID
        self.windowID = windowID
    }

    /// Identificador de Spotlight: "<cuaderno>/<hoja>".
    var identifier: String { "\(notebookID.uuidString)/\(pageID.uuidString)" }

    init?(identifier: String) {
        let parts = identifier.split(separator: "/")
        guard parts.count == 2, let nb = UUID(uuidString: String(parts[0])), let page = UUID(uuidString: String(parts[1])) else {
            return nil
        }
        self.init(notebookID: nb, pageID: page)
    }
}

/// Un resultado de búsqueda.
struct SearchHit: Identifiable {
    enum Source {
        case typed, handwriting, image

        var symbol: String {
            switch self {
            case .typed: return "keyboard"
            case .handwriting: return "pencil.tip"
            case .image: return "photo"
            }
        }

        var label: String {
            switch self {
            case .typed: return "Texto escrito"
            case .handwriting: return "A mano"
            case .image: return "En una imagen"
            }
        }
    }

    let notebookID: UUID
    let pageID: UUID
    let notebookTitle: String
    let colorIndex: Int
    let sectionTitle: String
    let pageNumber: Int
    let source: Source
    let snippet: String

    var id: UUID { pageID }
}

/// Índice de búsqueda de todos los cuadernos: texto de los cuadros de texto, lo escrito a mano
/// (reconocido con Vision) y el texto que aparece en las imágenes de plantilla o en páginas de PDF.
/// Se guarda en `search-index.json` y se publica en Spotlight para la búsqueda del sistema.
@MainActor
final class SearchIndex: ObservableObject {

    enum Status: Equatable {
        case idle
        case indexing(done: Int, total: Int)
    }

    @Published private(set) var status: Status = .idle

    private struct Entry: Codable {
        var notebookID: UUID
        /// Texto reconocido de la tinta y huella del dibujo con el que se reconoció.
        var inkText = ""
        var inkHash: String?
        /// Idioma del cuaderno con el que se reconoció (nil = automático).
        var inkLanguage: String?
        /// Huella de lo último que se publicó en Spotlight para esta hoja.
        var signature: String?
    }

    private struct Disk: Codable {
        var pages: [UUID: Entry] = [:]
        /// Texto de cada imagen de plantilla, por `templateKey` (el fichero nunca cambia de contenido).
        var templates: [String: String] = [:]
    }

    private var disk = Disk()
    private weak var store: LibraryStore?
    private var cancellables = Set<AnyCancellable>()
    private var lastRevisions: [UUID: Int] = [:]
    private var inkDirty = Set<UUID>()
    private var syncTask: Task<Void, Never>?
    private var isSyncing = false
    private var resync = false
    private let fileURL: URL
    /// nil = no publicar en Spotlight (pruebas).
    private let searchableIndex: CSSearchableIndex?

    init(folder: URL? = nil, spotlight: Bool = true) {
        searchableIndex = spotlight ? CSSearchableIndex.default() : nil
        let base = folder ?? LibraryStore.defaultFolder
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("search-index.json")
        if let data = try? Data(contentsOf: fileURL), let loaded = try? JSONDecoder().decode(Disk.self, from: data) {
            disk = loaded
        }
    }

    /// Conecta el índice con la biblioteca y lo mantiene al día mientras se usa la app.
    func attach(_ store: LibraryStore) {
        guard self.store == nil else { return }
        self.store = store
        store.recognizedText = { [weak self] notebook, page in
            guard let self else { return ("", "") }
            return (
                self.disk.pages[page.id]?.inkText ?? "",
                page.templateFile.flatMap { self.disk.templates[Self.templateKey($0, notebook.languageCode)] } ?? ""
            )
        }

        // Cambios de estructura o de texto: se sincroniza cuando se deja de escribir un momento.
        store.$notebooks
            .dropFirst()
            .sink { [weak self] _ in self?.requestSync() }
            .store(in: &cancellables)

        // Cada vez que cambia el dibujo de una hoja, esa hoja se vuelve a leer.
        store.$revisions
            .sink { [weak self] revisions in
                guard let self else { return }
                for (id, revision) in revisions where self.lastRevisions[id] != revision {
                    self.lastRevisions[id] = revision
                    self.inkDirty.insert(id)
                }
                if !self.inkDirty.isEmpty { self.requestSync(after: 3) }
            }
            .store(in: &cancellables)

        requestSync(after: 1)
    }

    /// Pone el índice al día ya (por ejemplo, antes de leer en voz alta lo último que se escribió).
    ///
    /// Con `notebook` se comprueba además la tinta de todas sus hojas, y la hoja `current` se vuelve a
    /// leer entera: lo guardado en el índice puede haberse quedado antiguo o vacío.
    func refreshNow(reading notebook: Notebook? = nil, current: UUID? = nil) async {
        syncTask?.cancel()
        // Si ya hay una lectura en marcha hay que esperarla: `sync` volvería al momento sin el texto.
        while isSyncing {
            // Cancelada, la espera no duerme: sin esta salida giraría sin parar y bloquearía la app.
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        if let notebook {
            for page in notebook.sections.flatMap(\.pages) {
                inkDirty.insert(page.id)
                if page.id == current || disk.pages[page.id]?.inkText.isEmpty == true {
                    disk.pages[page.id]?.inkHash = nil
                }
            }
        }
        await sync()
    }

    /// Todo el texto del cuaderno en orden de lectura: por hoja, primero el de las imágenes,
    /// luego lo escrito a mano y por último los cuadros de texto (de arriba abajo), que suelen ser
    /// apuntes sueltos o enlaces.
    func speechSegments(for nb: Notebook) -> [SpeechSegment] {
        var result: [SpeechSegment] = []
        var number = 0
        for section in nb.sections {
            for page in section.pages {
                number += 1
                func add(_ source: SearchHit.Source, _ text: String, _ key: String) {
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { return }
                    result.append(SpeechSegment(
                        id: "\(page.id.uuidString)-\(key)",
                        pageID: page.id,
                        pageNumber: number,
                        sectionTitle: section.title,
                        source: source,
                        text: clean
                    ))
                }
                add(.image, page.templateFile.flatMap { disk.templates[Self.templateKey($0, nb.languageCode)] } ?? "", "image")
                add(.handwriting, disk.pages[page.id]?.inkText ?? "", "ink")
                let boxes = page.textBoxes.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
                for box in boxes { add(.typed, box.text, "box-\(box.id.uuidString)") }
            }
        }
        return result
    }

    /// Borra el índice y lo reconstruye desde cero (también el de Spotlight).
    func rebuild() {
        disk = Disk()
        lastRevisions = [:]
        inkDirty = []
        persist()
        guard let searchableIndex else { return requestSync(after: 0) }
        searchableIndex.deleteAllSearchableItems { [weak self] _ in
            Task { @MainActor in self?.requestSync(after: 0) }
        }
    }

    // MARK: Sincronización

    private func requestSync(after seconds: Double = 2.5) {
        syncTask?.cancel()
        syncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    /// Una misma imagen puede estar en cuadernos de idiomas distintos.
    private static func templateKey(_ file: String, _ language: String?) -> String {
        language.map { "\(file)|\($0)" } ?? file
    }

    /// Texto de las imágenes de la hoja: plantilla e imágenes insertadas.
    private func imageText(_ page: NotePage, _ language: String?) -> String {
        ([page.templateFile].compactMap { $0 } + page.mediaItems.filter { !$0.isVideo }.map(\.file))
            .compactMap { disk.templates[Self.templateKey($0, language)] }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private func typedText(_ page: NotePage) -> String {
        page.textBoxes.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func sync() async {
        guard let store else { return }
        if isSyncing { resync = true; return }
        isSyncing = true
        defer { isSyncing = false; status = .idle }

        repeat {
            resync = false
            let notebooks = store.notebooks

            // 1. Hojas que ya no existen.
            let live = Set(notebooks.flatMap { $0.sections.flatMap { $0.pages.map(\.id) } })
            let stale = disk.pages.filter { !live.contains($0.key) }
            if !stale.isEmpty {
                let ids = stale.map { "\($0.value.notebookID.uuidString)/\($0.key.uuidString)" }
                try? await searchableIndex?.deleteSearchableItems(withIdentifiers: ids)
                for key in stale.keys { disk.pages[key] = nil; inkDirty.remove(key) }
            }

            // 2. Qué hay que leer: imágenes sin leer y hojas con tinta nueva.
            var templateKeys: [String: (file: String, language: String?, isMedia: Bool)] = [:]
            var inkTodo: [UUID] = []
            for nb in notebooks {
                for page in nb.sections.flatMap(\.pages) {
                    if let file = page.templateFile {
                        templateKeys[Self.templateKey(file, nb.languageCode)] = (file, nb.languageCode, false)
                    }
                    for item in page.mediaItems where !item.isVideo {
                        templateKeys[Self.templateKey(item.file, nb.languageCode)] = (item.file, nb.languageCode, true)
                    }
                    let entry = disk.pages[page.id]
                    if entry?.inkHash == nil || entry?.inkLanguage != nb.languageCode || inkDirty.contains(page.id) {
                        inkTodo.append(page.id)
                    }
                }
            }
            for key in disk.templates.keys where templateKeys[key] == nil { disk.templates[key] = nil }
            let templatesTodo = templateKeys.keys.filter { disk.templates[$0] == nil }.sorted()

            let total = templatesTodo.count + inkTodo.count
            var done = 0
            if total > 0 { status = .indexing(done: 0, total: total) }

            for key in templatesTodo {
                if let template = templateKeys[key],
                   let image = (template.isMedia
                       ? UIImage(contentsOfFile: store.mediaURL(template.file).path)
                       : store.templateImage(template.file))?.cgImage {
                    disk.templates[key] = await HandwritingRecognizer.recognize(cgImage: image, language: template.language)
                        .joined(separator: "\n")
                } else {
                    disk.templates[key] = ""
                }
                done += 1
                status = .indexing(done: done, total: total)
                await Task.yield()
            }

            for pageID in inkTodo {
                guard let notebook = notebooks.first(where: { nb in
                    nb.sections.contains { $0.pages.contains { $0.id == pageID } }
                }) else { continue }
                let notebookID = notebook.id
                let language = notebook.languageCode
                let drawing = store.loadDrawing(pageID)
                let hash = Self.hash(drawing.dataRepresentation())
                var entry = disk.pages[pageID] ?? Entry(notebookID: notebookID)
                entry.notebookID = notebookID
                if entry.inkHash != hash || entry.inkLanguage != language {
                    entry.inkText = drawing.bounds.isEmpty
                        ? ""
                        : await HandwritingRecognizer.recognize(drawing, language: language).joined(separator: "\n")
                    entry.inkHash = hash
                    entry.inkLanguage = language
                }
                disk.pages[pageID] = entry
                inkDirty.remove(pageID)
                done += 1
                status = .indexing(done: done, total: total)
                await Task.yield()
            }

            // 3. Publicar en Spotlight lo que haya cambiado.
            await publish(notebooks)
            persist()
        } while resync
    }

    private func publish(_ notebooks: [Notebook]) async {
        var items: [CSSearchableItem] = []
        var removals: [String] = []

        for nb in notebooks {
            var number = 0
            for section in nb.sections {
                for page in section.pages {
                    number += 1
                    guard var entry = disk.pages[page.id] else { continue }
                    // Lo protegido con contraseña no sale en la búsqueda del sistema.
                    if nb.lock != nil {
                        if entry.signature != "locked" {
                            removals.append("\(nb.id.uuidString)/\(page.id.uuidString)")
                            entry.signature = "locked"
                            disk.pages[page.id] = entry
                        }
                        continue
                    }
                    let typed = typedText(page)
                    let image = imageText(page, nb.languageCode)
                    let signature = Self.hash(Data("\(nb.title)|\(section.title)|\(number)|\(typed)|\(entry.inkText)|\(image)".utf8))
                    guard entry.signature != signature else { continue }

                    let identifier = "\(nb.id.uuidString)/\(page.id.uuidString)"
                    let all = [typed, entry.inkText, image].filter { !$0.isEmpty }.joined(separator: "\n")
                    if all.isEmpty {
                        if entry.signature != nil { removals.append(identifier) }
                    } else {
                        let attributes = CSSearchableItemAttributeSet(contentType: .text)
                        attributes.title = "\(nb.title) · Hoja \(number)"
                        attributes.displayName = attributes.title
                        attributes.textContent = all
                        attributes.contentDescription = String(all.prefix(200)).replacingOccurrences(of: "\n", with: " ")
                        attributes.keywords = [nb.title, section.title]
                        let item = CSSearchableItem(uniqueIdentifier: identifier, domainIdentifier: nb.id.uuidString, attributeSet: attributes)
                        item.expirationDate = .distantFuture
                        items.append(item)
                    }
                    entry.signature = signature
                    disk.pages[page.id] = entry
                }
            }
        }

        if !removals.isEmpty { try? await searchableIndex?.deleteSearchableItems(withIdentifiers: removals) }
        if !items.isEmpty { try? await searchableIndex?.indexSearchableItems(items) }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(disk) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Búsqueda dentro de la app

    /// Hojas que contienen todas las palabras de `query` (sin distinguir mayúsculas ni tildes).
    func search(_ query: String, in notebooks: [Notebook], limit: Int = 100) -> [SearchHit] {
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

        var hits: [SearchHit] = []
        for nb in notebooks where nb.lock == nil {
            var number = 0
            for section in nb.sections {
                for page in section.pages {
                    number += 1
                    let sources: [(SearchHit.Source, String)] = [
                        (.typed, typedText(page)),
                        (.handwriting, disk.pages[page.id]?.inkText ?? ""),
                        (.image, imageText(page, nb.languageCode))
                    ]
                    let combined = sources.map(\.1).joined(separator: "\n")
                    guard tokens.allSatisfy({ combined.range(of: $0, options: options) != nil }) else { continue }

                    // El fragmento sale de la primera fuente que contenga alguna palabra buscada.
                    let first = sources.first { source in
                        tokens.contains { source.1.range(of: $0, options: options) != nil }
                    } ?? sources[0]
                    hits.append(SearchHit(
                        notebookID: nb.id,
                        pageID: page.id,
                        notebookTitle: nb.title,
                        colorIndex: nb.colorIndex,
                        sectionTitle: section.title,
                        pageNumber: number,
                        source: first.0,
                        snippet: Self.snippet(in: first.1, token: tokens[0], options: options)
                    ))
                    if hits.count >= limit { return hits }
                }
            }
        }
        return hits
    }

    private static func snippet(in text: String, token: String, options: String.CompareOptions) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        guard let range = flat.range(of: token, options: options) else { return String(flat.prefix(90)) }
        let start = flat.index(range.lowerBound, offsetBy: -40, limitedBy: flat.startIndex) ?? flat.startIndex
        let end = flat.index(range.upperBound, offsetBy: 60, limitedBy: flat.endIndex) ?? flat.endIndex
        return (start > flat.startIndex ? "…" : "") + flat[start..<end] + (end < flat.endIndex ? "…" : "")
    }
}
