import SwiftUI
import PencilKit
import UIKit
import PDFKit
import AVFoundation
import Combine

/// Guarda y gestiona todos los cuadernos.
/// - La estructura (cuadernos, pestañas, hojas, cuadros de texto) va en `library.json`.
/// - El dibujo de cada hoja va en `drawings/<id>.drawing`.
/// - Las imágenes de plantilla van en `templates/`.
/// Todo vive en la carpeta Documentos de la app.
@MainActor
final class LibraryStore: ObservableObject {

    enum TemplateScope {
        case page(UUID)
        case notebook
    }

    @Published var notebooks: [Notebook] = [] {
        didSet { scheduleSave() }
    }
    /// Se incrementa cada vez que cambia el dibujo de una hoja (para refrescar miniaturas).
    @Published private(set) var revisions: [UUID: Int] = [:]

    /// Colección de plantillas guardadas por el usuario (sobreviven aunque ninguna hoja las use).
    @Published private(set) var savedTemplates: [SavedTemplate] = []
    @Published private(set) var templateFolders: [TemplateFolder] = []
    /// Hoja que hay que abrir (viene de una búsqueda). El editor la consume al abrirse.
    @Published var openRequest: OpenRequest?
    /// Cuadernos con contraseña abiertos ahora. Solo en memoria: al salir se vuelven a cerrar.
    @Published var unlocked: Set<UUID> = []
    /// Categorías de la estantería (los cuadernos guardan su `categoryID`).
    @Published private(set) var categories: [NotebookCategory] = []

    /// Carpeta donde está todo.
    let folder: URL
    private let libraryURL: URL
    private let savedTemplatesURL: URL
    private let templateFoldersURL: URL
    private let categoriesURL: URL
    private let drawingsURL: URL
    private let templatesURL: URL
    private let mediaFolderURL: URL
    private let mediaCache = NSCache<NSString, UIImage>()
    /// Ficheros recién copiados que aún no están en ninguna hoja: la limpieza no debe borrarlos.
    private var pendingMedia = Set<String>()

    private var isLoading = false
    private var saveTask: Task<Void, Never>?
    private let ioQueue = DispatchQueue(label: "cuadernos.io", qos: .utility)
    private var drawingCache: [UUID: PKDrawing] = [:]
    private let templateCache = NSCache<NSString, UIImage>()
    private let templateThumbCache = NSCache<NSString, UIImage>()

    /// Dónde vive todo en la app: `Documentos/Cuadernos`.
    static var defaultFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cuadernos", isDirectory: true)
    }

    /// `folder` permite que las pruebas usen una carpeta temporal.
    init(folder: URL? = nil) {
        let fm = FileManager.default
        let base = folder ?? Self.defaultFolder
        self.folder = base
        libraryURL = base.appendingPathComponent("library.json")
        savedTemplatesURL = base.appendingPathComponent("saved-templates.json")
        templateFoldersURL = base.appendingPathComponent("template-folders.json")
        categoriesURL = base.appendingPathComponent("categories.json")
        drawingsURL = base.appendingPathComponent("drawings", isDirectory: true)
        templatesURL = base.appendingPathComponent("templates", isDirectory: true)
        mediaFolderURL = base.appendingPathComponent("media", isDirectory: true)
        try? fm.createDirectory(at: mediaFolderURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: drawingsURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: templatesURL, withIntermediateDirectories: true)
        // Si algún día se apartó un fichero dañado, no se borra ninguna imagen «sin usar».
        keepsOrphans = ((try? fm.contentsOfDirectory(atPath: base.path)) ?? []).contains { $0.contains(Self.damagedMark) }
        load()
        savedTemplates = read([SavedTemplate].self, from: savedTemplatesURL) ?? []
        templateFolders = read([TemplateFolder].self, from: templateFoldersURL) ?? []
        categories = read([NotebookCategory].self, from: categoriesURL) ?? []
    }

    private static let damagedMark = "-dañada-"
    /// Hubo un fichero ilegible: no se puede saber qué imágenes se usan, así que no se limpia nada.
    private var keepsOrphans = false

    /// Lee un JSON. Si existe pero no se entiende, aparta una copia antes de que se sobrescriba.
    private func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let value = try? JSONDecoder().decode(type, from: data) { return value }
        let name = url.deletingPathExtension().lastPathComponent + Self.damagedMark
            + String(Int(Date().timeIntervalSince1970)) + ".json"
        try? data.write(to: url.deletingLastPathComponent().appendingPathComponent(name), options: .atomic)
        keepsOrphans = true
        return nil
    }

    // MARK: Persistencia

    private func load() {
        guard let decoded = read([Notebook].self, from: libraryURL) else { return }
        isLoading = true
        notebooks = sanitized(decoded)
        isLoading = false
    }

    /// Garantiza que todo cuaderno tiene al menos una pestaña y toda pestaña al menos una hoja.
    private func sanitized(_ list: [Notebook]) -> [Notebook] {
        list.map { original in
            var nb = original
            if nb.sections.isEmpty {
                nb.sections = [NotebookSection(title: "General", colorIndex: nb.colorIndex, pages: [])]
            }
            for i in nb.sections.indices where nb.sections[i].pages.isEmpty {
                nb.sections[i].pages = [NotePage(templateFile: nb.defaultTemplate)]
            }
            return nb
        }
    }

    private func scheduleSave() {
        guard !isLoading else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            self?.flushNow()
        }
    }

    /// Escribe la biblioteca en disco ahora mismo.
    func flushNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let data = try? JSONEncoder().encode(notebooks) else { return }
        let url = libraryURL
        ioQueue.async { try? data.write(to: url, options: .atomic) }
    }

    /// Espera a que terminen las escrituras pendientes en disco (para las pruebas).
    func waitForDiskWrites() {
        ioQueue.sync {}
    }

    // MARK: Dibujos (Apple Pencil)

    private func drawingURL(_ pageID: UUID) -> URL {
        drawingsURL.appendingPathComponent("\(pageID.uuidString).drawing")
    }

    func loadDrawing(_ pageID: UUID) -> PKDrawing {
        if let cached = drawingCache[pageID] { return cached }
        guard let data = try? Data(contentsOf: drawingURL(pageID)),
              let drawing = try? PKDrawing(data: data) else { return PKDrawing() }
        drawingCache[pageID] = drawing
        return drawing
    }

    func saveDrawing(_ drawing: PKDrawing, pageID: UUID) {
        drawingCache[pageID] = drawing
        let data = drawing.dataRepresentation()
        let url = drawingURL(pageID)
        ioQueue.async { try? data.write(to: url, options: .atomic) }
        revisions[pageID, default: 0] += 1
        NotificationCenter.default.post(name: .inkSaved, object: self, userInfo: ["pageID": pageID, "drawing": drawing])
    }

    private func removeDrawings(for ids: [UUID]) {
        for id in ids {
            drawingCache[id] = nil
            revisions[id] = nil
            // En la misma cola que las escrituras: una pendiente no puede resucitar el fichero.
            let url = drawingURL(id)
            ioQueue.sync { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Plantillas (imágenes)

    func templateImage(_ name: String) -> UIImage? {
        if let cached = templateCache.object(forKey: name as NSString) { return cached }
        let path = templatesURL.appendingPathComponent(name).path
        guard let raw = UIImage(contentsOfFile: path) else { return nil }
        let image = raw.preparingForDisplay() ?? raw
        templateCache.setObject(image, forKey: name as NSString)
        return image
    }

    func templateThumbnail(_ name: String) -> UIImage? {
        if let cached = templateThumbCache.object(forKey: name as NSString) { return cached }
        guard let full = templateImage(name) else { return nil }
        let thumb = full.preparingThumbnail(of: CGSize(width: 700, height: 700)) ?? full
        templateThumbCache.setObject(thumb, forKey: name as NSString)
        return thumb
    }

    /// Guarda una imagen como plantilla (reducida a un máximo de 2480 px) y devuelve su nombre de fichero.
    func importTemplate(_ image: UIImage, maxDimension: CGFloat = 2480) -> String? {
        let resized = image.downscaled(maxDimension: maxDimension)
        guard let data = resized.jpegData(compressionQuality: 0.9) else { return nil }
        let name = UUID().uuidString + ".jpg"
        do {
            try data.write(to: templatesURL.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    /// Aplica (o quita, si `file` es nil) una plantilla a una hoja o a todo el cuaderno.
    func applyTemplate(_ file: String?, notebook nbID: UUID, scope: TemplateScope) {
        updateNotebook(nbID) { nb in
            switch scope {
            case .page(let pageID):
                for si in nb.sections.indices {
                    for pi in nb.sections[si].pages.indices where nb.sections[si].pages[pi].id == pageID {
                        nb.sections[si].pages[pi].templateFile = file
                    }
                }
            case .notebook:
                nb.defaultTemplate = file
                for si in nb.sections.indices {
                    for pi in nb.sections[si].pages.indices {
                        nb.sections[si].pages[pi].templateFile = file
                    }
                }
            }
        }
        cleanTemplates()
    }

    // MARK: Colección de plantillas

    func isSaved(_ file: String) -> Bool {
        savedTemplates.contains { $0.file == file }
    }

    /// Guarda una plantilla en la colección (si ya estaba, no hace nada).
    func saveTemplate(_ file: String, name: String? = nil) {
        guard !isSaved(file) else { return }
        let clean = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = clean.isEmpty ? "Plantilla \(savedTemplates.count + 1)" : clean
        savedTemplates.append(SavedTemplate(name: title, file: file))
        persistSavedTemplates()
    }

    func renameSavedTemplate(_ id: UUID, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let i = savedTemplates.firstIndex(where: { $0.id == id }) else { return }
        savedTemplates[i].name = clean
        persistSavedTemplates()
    }

    /// Quita una plantilla de la colección. Su imagen se borra si ninguna hoja la usa.
    func removeSavedTemplate(_ id: UUID) {
        savedTemplates.removeAll { $0.id == id }
        persistSavedTemplates()
        cleanTemplates()
    }

    private func persistSavedTemplates() {
        let encoder = JSONEncoder()
        guard let templates = try? encoder.encode(savedTemplates),
              let folders = try? encoder.encode(templateFolders) else { return }
        let templatesURL = savedTemplatesURL
        let foldersURL = templateFoldersURL
        ioQueue.async {
            try? templates.write(to: templatesURL, options: .atomic)
            try? folders.write(to: foldersURL, options: .atomic)
        }
    }

    // MARK: Carpetas de plantillas

    @discardableResult
    func addTemplateFolder(_ name: String) -> UUID? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let folder = TemplateFolder(name: clean)
        templateFolders.append(folder)
        persistSavedTemplates()
        return folder.id
    }

    func renameTemplateFolder(_ id: UUID, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let i = templateFolders.firstIndex(where: { $0.id == id }) else { return }
        templateFolders[i].name = clean
        persistSavedTemplates()
    }

    /// Borra la carpeta; sus plantillas pasan a "Sin carpeta" (no se pierde ninguna).
    func deleteTemplateFolder(_ id: UUID) {
        for i in savedTemplates.indices where savedTemplates[i].folderID == id {
            savedTemplates[i].folderID = nil
        }
        templateFolders.removeAll { $0.id == id }
        persistSavedTemplates()
    }

    func moveSavedTemplate(_ id: UUID, to folderID: UUID?) {
        guard let i = savedTemplates.firstIndex(where: { $0.id == id }) else { return }
        savedTemplates[i].folderID = folderID
        persistSavedTemplates()
    }

    /// Borra los ficheros de plantilla que ya no usa ninguna hoja ni está en la colección.
    private func cleanTemplates() {
        guard !keepsOrphans else { return }
        cleanMedia()
        var used = Set(savedTemplates.map(\.file))
        for nb in notebooks {
            if let d = nb.defaultTemplate { used.insert(d) }
            for s in nb.sections {
                for p in s.pages {
                    if let t = p.templateFile { used.insert(t) }
                }
            }
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: templatesURL.path)) ?? []
        for file in files where !used.contains(file) {
            try? FileManager.default.removeItem(at: templatesURL.appendingPathComponent(file))
            templateCache.removeObject(forKey: file as NSString)
            templateThumbCache.removeObject(forKey: file as NSString)
        }
    }

    // MARK: Imágenes y vídeos

    func mediaURL(_ file: String) -> URL { mediaFolderURL.appendingPathComponent(file) }

    /// La imagen que se ve en la hoja (en un vídeo, su fotograma).
    func mediaImage(_ item: MediaItem) -> UIImage? {
        let name = item.imageFile
        if let cached = mediaCache.object(forKey: name as NSString) { return cached }
        guard let image = UIImage(contentsOfFile: mediaURL(name).path) else { return nil }
        mediaCache.setObject(image, forKey: name as NSString)
        return image
    }

    /// Guarda la imagen (reducida a 2000 px como mucho) y la coloca en la hoja.
    func addImage(_ image: UIImage, page: UUID, pageSize: CGSize) -> Bool {
        let longest = max(image.size.width, image.size.height) * image.scale
        guard longest > 0 else { return false }
        let ratio = min(1, 2000 / longest)
        let pixels = CGSize(width: image.size.width * image.scale * ratio, height: image.size.height * image.scale * ratio)
        let alpha = image.cgImage.map { ![.none, .noneSkipFirst, .noneSkipLast].contains($0.alphaInfo) } ?? false
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !alpha
        let resized = UIGraphicsImageRenderer(size: pixels, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: pixels))
        }
        // PNG si tiene transparencia (pegatinas, recortes); JPEG si es una foto.
        guard let data = alpha ? resized.pngData() : resized.jpegData(compressionQuality: 0.85) else { return false }
        let file = UUID().uuidString + (alpha ? ".png" : ".jpg")
        do { try data.write(to: mediaURL(file), options: .atomic) } catch { return false }
        place(file, isVideo: false, pixels: pixels, page: page, pageSize: pageSize)
        return true
    }

    /// Copia el vídeo, saca su primer fotograma y lo coloca en la hoja.
    func addVideo(_ source: URL, page: UUID, pageSize: CGSize) async -> Bool {
        let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension
        let file = "\(UUID().uuidString).\(ext)"
        let poster = MediaItem.posterName(file)
        pendingMedia.formUnion([file, poster])
        defer { pendingMedia.subtract([file, poster]) }
        do {
            try FileManager.default.copyItem(at: source, to: mediaURL(file))
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: mediaURL(file)))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1600, height: 1600)
            let frame = try await generator.image(at: .zero).image
            guard let data = UIImage(cgImage: frame).jpegData(compressionQuality: 0.8) else { throw CocoaError(.fileWriteUnknown) }
            try data.write(to: mediaURL(poster), options: .atomic)
            place(file, isVideo: true, pixels: CGSize(width: frame.width, height: frame.height), page: page, pageSize: pageSize)
            return true
        } catch {
            try? FileManager.default.removeItem(at: mediaURL(file))
            return false
        }
    }

    /// Centrada, al 60 % del ancho de la hoja como mucho; cada nueva, un poco desplazada.
    private func place(_ file: String, isVideo: Bool, pixels: CGSize, page: UUID, pageSize: CGSize) {
        let fit = min(pageSize.width * 0.6 / pixels.width, pageSize.height * 0.5 / pixels.height, 1)
        let width = pixels.width * fit
        let height = pixels.height * fit
        updatePage(page) { p in
            let shift = Double(p.mediaItems.count % 6) * 24
            let x: Double = Double(pageSize.width - width) / 2 + shift
            let y: Double = Double(pageSize.height - height) / 3 + shift
            let item = MediaItem(
                file: file, isVideo: isVideo,
                x: x, y: y,
                width: Double(width), height: Double(height)
            )
            p.media = p.mediaItems + [item]
        }
    }

    func updateMedia(_ item: MediaItem, page: UUID) {
        updatePage(page) { p in
            guard let i = p.media?.firstIndex(where: { $0.id == item.id }) else { return }
            p.media?[i] = item
        }
    }

    func removeMedia(_ id: UUID, page: UUID) {
        updatePage(page) { p in p.media?.removeAll { $0.id == id } }
        cleanMedia()
    }

    private func cleanMedia() {
        guard !keepsOrphans else { return }
        var used = pendingMedia
        for item in notebooks.flatMap({ $0.sections.flatMap { $0.pages.flatMap(\.mediaItems) } }) {
            used.insert(item.file)
            used.insert(item.imageFile)
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: mediaFolderURL.path)) ?? []
        for file in files where !used.contains(file) {
            try? FileManager.default.removeItem(at: mediaURL(file))
            mediaCache.removeObject(forKey: file as NSString)
        }
    }

    // MARK: Categorías de cuadernos

    private func persistCategories() {
        guard let data = try? JSONEncoder().encode(categories) else { return }
        let url = categoriesURL
        ioQueue.async { try? data.write(to: url, options: .atomic) }
    }

    @discardableResult
    func addCategory(_ name: String) -> UUID? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        let category = NotebookCategory(name: clean)
        categories.append(category)
        persistCategories()
        return category.id
    }

    func renameCategory(_ id: UUID, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let i = categories.firstIndex(where: { $0.id == id }) else { return }
        categories[i].name = clean
        persistCategories()
    }

    /// Cambia el orden de las categorías (el de las etiquetas y los grupos de la estantería).
    func moveCategories(from source: IndexSet, to destination: Int) {
        categories.move(fromOffsets: source, toOffset: destination)
        persistCategories()
    }

    /// Borra la categoría; sus cuadernos pasan a "Sin categoría" (no se borra ninguno).
    func deleteCategory(_ id: UUID) {
        for i in notebooks.indices where notebooks[i].categoryID == id {
            notebooks[i].categoryID = nil
        }
        categories.removeAll { $0.id == id }
        persistCategories()
    }

    func setCategory(_ categoryID: UUID?, notebook id: UUID) {
        updateNotebook(id) { $0.categoryID = categoryID }
    }

    // MARK: Cuadernos

    // MARK: Contraseña

    /// Pone, cambia o (con nil) quita la contraseña. Quien la pone sigue dentro del cuaderno.
    func setLock(_ lock: NotebookLock?, notebook id: UUID) {
        if lock == nil { unlocked.remove(id) } else { unlocked.insert(id) }
        updateNotebook(id) { $0.lock = lock }
    }

    @discardableResult
    func unlock(_ id: UUID, password: String) -> Bool {
        guard notebooks.first(where: { $0.id == id })?.lock?.opens(password) == true else { return false }
        unlocked.insert(id)
        return true
    }

    /// Tras confirmar la identidad con Face ID / Touch ID.
    func unlockAuthenticated(_ id: UUID) { unlocked.insert(id) }

    /// Cuadernos a la vista en cada ventana.
    private var shownByWindow: [UUID: Set<UUID>] = [:]

    /// Una ventana dice qué cuadernos enseña (ninguno si está en la estantería o ya no se ve).
    func show(_ notebooks: Set<UUID>, in window: UUID) {
        shownByWindow[window] = notebooks
        relock()
    }

    /// Vuelve a cerrar todos menos los que siguen a la vista en alguna ventana.
    func relock() {
        unlocked.formIntersection(shownByWindow.values.reduce(into: Set<UUID>()) { $0.formUnion($1) })
    }

    private func updateNotebook(_ id: UUID, _ body: (inout Notebook) -> Void) {
        guard let i = notebooks.firstIndex(where: { $0.id == id }) else { return }
        body(&notebooks[i])
    }

    @discardableResult
    func addNotebook(title: String, size: PageSize, landscape: Bool, colorIndex: Int, category: UUID? = nil) -> UUID {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let nb = Notebook(
            title: clean.isEmpty ? "Sin título" : clean,
            colorIndex: colorIndex,
            pageSize: size,
            landscape: landscape,
            sections: [NotebookSection(title: "General", colorIndex: colorIndex, pages: [NotePage()])],
            categoryID: category
        )
        notebooks.append(nb)
        return nb.id
    }

    /// Renderiza cada página del PDF como plantilla de una hoja nueva.
    private func pdfPages(_ doc: PDFDocument, size: PageSize, landscape: Bool) async -> [NotePage] {
        var pages: [NotePage] = []
        for index in 0..<doc.pageCount {
            // Dejamos respirar a la interfaz entre página y página.
            await Task.yield()
            guard let image = PDFImporter.image(of: doc, index: index, size: size, landscape: landscape),
                  let file = importTemplate(image, maxDimension: 2480) else { continue }
            pages.append(NotePage(templateFile: file))
        }
        return pages
    }

    /// Crea un cuaderno nuevo con una hoja por cada página del PDF (la página va como plantilla,
    /// así se puede escribir y dibujar encima). Devuelve nil si el PDF no se puede leer.
    func importPDF(_ url: URL) async -> UUID? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let doc = PDFImporter.open(url) else { return nil }

        let (size, landscape) = PDFImporter.layout(of: doc)
        let pages = await pdfPages(doc, size: size, landscape: landscape)
        guard !pages.isEmpty else { return nil }

        let title = url.deletingPathExtension().lastPathComponent
        let color = notebooks.count % Palette.colors.count
        let nb = Notebook(
            title: title.isEmpty ? "PDF importado" : title,
            colorIndex: color,
            pageSize: size,
            landscape: landscape,
            sections: [NotebookSection(title: "General", colorIndex: color, pages: pages)]
        )
        notebooks.append(nb)
        return nb.id
    }

    /// Añade las páginas del PDF a un cuaderno que ya existe, tras la hoja `pageID` de la pestaña
    /// `sectionID`. Se ajustan al tamaño de hoja del cuaderno (con márgenes blancos si no coincide).
    /// Devuelve el id de la primera hoja nueva, o nil si no se pudo importar.
    func importPDF(_ url: URL, into nbID: UUID, section sID: UUID, after pageID: UUID?) async -> UUID? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let doc = PDFImporter.open(url),
              let nb = notebooks.first(where: { $0.id == nbID }) else { return nil }

        let pages = await pdfPages(doc, size: nb.pageSize, landscape: nb.landscape)
        guard let first = pages.first else { return nil }

        // El cuaderno pudo cambiar mientras se renderizaba: se busca la posición ahora.
        var inserted = false
        updateNotebook(nbID) { nb in
            guard let si = nb.sections.firstIndex(where: { $0.id == sID }) else { return }
            let at = nb.sections[si].pages.firstIndex(where: { $0.id == pageID }).map { $0 + 1 }
                ?? nb.sections[si].pages.count
            nb.sections[si].pages.insert(contentsOf: pages, at: at)
            inserted = true
        }
        if !inserted {
            // Pestaña borrada durante la importación: no dejamos plantillas huérfanas.
            cleanTemplates()
            return nil
        }
        return first.id
    }

    // MARK: Ficheros .cuaderno

    /// Texto reconocido de una hoja (lo conecta `SearchIndex`): lo escrito a mano y el de la imagen.
    var recognizedText: ((_ notebook: Notebook, _ page: NotePage) -> (ink: String, image: String))?

    /// Trazos de una hoja en formato abierto para la versión web.
    private func webStrokes(_ drawing: PKDrawing) -> [WebStroke] {
        let light = UITraitCollection(userInterfaceStyle: .light)
        var result: [WebStroke] = []
        for stroke in drawing.strokes {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            stroke.ink.color.resolvedColor(with: light).getRed(&r, green: &g, blue: &b, alpha: &a)
            var points: [Double] = []
            for point in stroke.path.interpolatedPoints(by: .distance(3)) {
                let location = point.location.applying(stroke.transform)
                points.append((Double(location.x) * 10).rounded() / 10)
                points.append((Double(location.y) * 10).rounded() / 10)
                points.append((Double(point.size.width) * 10).rounded() / 10)
            }
            guard !points.isEmpty else { continue }
            result.append(WebStroke(
                ink: stroke.ink.inkType.rawValue,
                color: [Double(r), Double(g), Double(b), Double(a)],
                points: points
            ))
        }
        return result
    }

    /// Empaqueta un cuaderno entero (editable) en un `.cuaderno`.
    func archive(_ nb: Notebook) -> NotebookArchive {
        let pages = nb.sections.flatMap(\.pages)

        var drawings: [String: Data] = [:]
        for page in pages {
            let drawing = loadDrawing(page.id)
            if !drawing.strokes.isEmpty { drawings[page.id.uuidString] = drawing.dataRepresentation() }
        }

        var templates: [String: Data] = [:]
        for name in Set(pages.compactMap(\.templateFile) + [nb.defaultTemplate].compactMap { $0 }) {
            templates[name] = try? Data(contentsOf: templatesURL.appendingPathComponent(name))
        }
        var media: [String: Data] = [:]
        for item in pages.flatMap(\.mediaItems) {
            media[item.file] = try? Data(contentsOf: mediaURL(item.file))
            media[item.imageFile] = try? Data(contentsOf: mediaURL(item.imageFile))
        }
        var web: [String: WebPage] = [:]
        for page in pages {
            var entry = WebPage()
            if drawings[page.id.uuidString] != nil { entry.strokes = webStrokes(loadDrawing(page.id)) }
            if let text = recognizedText?(nb, page) {
                entry.ink = text.ink
                entry.image = text.image
            }
            if !entry.strokes.isEmpty || !entry.ink.isEmpty || !entry.image.isEmpty { web[page.id.uuidString] = entry }
        }
        return NotebookArchive(notebook: nb, drawings: drawings, templates: templates, media: media, web: web)
    }

    /// Mete en la biblioteca un cuaderno leído de un fichero. Con `asCopy` entra con ids nuevos
    /// (no toca el que ya hay); sin él, sustituye al cuaderno con el mismo id si existe.
    @discardableResult
    func importArchive(_ archive: NotebookArchive, asCopy: Bool) -> UUID {
        // Plantillas: los nombres son únicos, así que solo se escriben las que faltan.
        for (name, data) in archive.templates where name == (name as NSString).lastPathComponent && !name.hasPrefix(".") {
            let url = templatesURL.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) { try? data.write(to: url, options: .atomic) }
        }

        for (name, data) in archive.media ?? [:] where name == (name as NSString).lastPathComponent && !name.hasPrefix(".") {
            let url = mediaURL(name)
            if !FileManager.default.fileExists(atPath: url.path) { try? data.write(to: url, options: .atomic) }
        }

        var nb = archive.notebook
        var drawings: [UUID: PKDrawing] = [:]
        if asCopy {
            nb.id = UUID()
            nb.title += " (copia)"
        }
        for s in nb.sections.indices {
            if asCopy { nb.sections[s].id = UUID() }
            for p in nb.sections[s].pages.indices {
                let data = archive.drawings[nb.sections[s].pages[p].id.uuidString]
                if asCopy { nb.sections[s].pages[p].id = UUID() }
                if let data, let drawing = try? PKDrawing(data: data) {
                    drawings[nb.sections[s].pages[p].id] = drawing
                }
            }
        }
        nb = sanitized([nb])[0]

        let existing = notebooks.firstIndex { $0.id == nb.id }
        if let existing {
            nb.categoryID = notebooks[existing].categoryID
        } else if !categories.contains(where: { $0.id == nb.categoryID }) {
            nb.categoryID = nil
        }

        let newPages = nb.sections.flatMap { $0.pages.map(\.id) }
        if let existing {
            let oldPages = notebooks[existing].sections.flatMap { $0.pages.map(\.id) }
            removeDrawings(for: oldPages.filter { !newPages.contains($0) })
        }
        // `saveDrawing` sube la revisión: así se refrescan miniaturas y búsqueda.
        for page in newPages {
            if let drawing = drawings[page] {
                saveDrawing(drawing, pageID: page)
            } else if existing != nil, !loadDrawing(page).strokes.isEmpty {
                saveDrawing(PKDrawing(), pageID: page)
            }
        }

        if let existing {
            notebooks[existing] = nb
        } else {
            notebooks.append(nb)
        }
        cleanTemplates()
        flushNow()
        return nb.id
    }

    func deleteNotebook(_ id: UUID) {
        guard let nb = notebooks.first(where: { $0.id == id }) else { return }
        removeDrawings(for: nb.sections.flatMap { $0.pages.map { $0.id } })
        notebooks.removeAll { $0.id == id }
        cleanTemplates()
    }

    func renameNotebook(_ id: UUID, to title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        updateNotebook(id) { $0.title = clean }
    }

    func setNotebookColor(_ id: UUID, _ index: Int) {
        updateNotebook(id) { $0.colorIndex = index }
    }

    func setPageSize(_ size: PageSize, notebook id: UUID) {
        updateNotebook(id) { $0.pageSize = size }
    }

    func setLandscape(_ value: Bool, notebook id: UUID) {
        updateNotebook(id) { $0.landscape = value }
    }

    func setLanguage(_ code: String?, notebook id: UUID) {
        updateNotebook(id) { $0.languageCode = code }
    }

    func setPageLayout(_ value: PageLayout, notebook id: UUID) {
        updateNotebook(id) { $0.pageLayoutRaw = value }
    }

    // MARK: Pestañas

    @discardableResult
    func addSection(to nbID: UUID) -> UUID? {
        var newID: UUID?
        updateNotebook(nbID) { nb in
            let color = (nb.sections.last?.colorIndex ?? nb.colorIndex) + 1
            let section = NotebookSection(
                title: "Pestaña \(nb.sections.count + 1)",
                colorIndex: color,
                pages: [NotePage(templateFile: nb.defaultTemplate)]
            )
            nb.sections.append(section)
            newID = section.id
        }
        return newID
    }

    func renameSection(notebook nbID: UUID, section sID: UUID, to title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        updateNotebook(nbID) { nb in
            if let si = nb.sections.firstIndex(where: { $0.id == sID }) {
                nb.sections[si].title = clean
            }
        }
    }

    func setSectionColor(notebook nbID: UUID, section sID: UUID, _ index: Int) {
        updateNotebook(nbID) { nb in
            if let si = nb.sections.firstIndex(where: { $0.id == sID }) {
                nb.sections[si].colorIndex = index
            }
        }
    }

    func deleteSection(notebook nbID: UUID, section sID: UUID) {
        var removed: [UUID] = []
        updateNotebook(nbID) { nb in
            guard nb.sections.count > 1,
                  let si = nb.sections.firstIndex(where: { $0.id == sID }) else { return }
            removed = nb.sections[si].pages.map { $0.id }
            nb.sections.remove(at: si)
        }
        removeDrawings(for: removed)
        cleanTemplates()
    }

    // MARK: Hojas

    @discardableResult
    func addPage(notebook nbID: UUID, section sID: UUID, after pageID: UUID?) -> UUID? {
        var newID: UUID?
        updateNotebook(nbID) { nb in
            guard let si = nb.sections.firstIndex(where: { $0.id == sID }) else { return }
            let page = NotePage(templateFile: nb.defaultTemplate)
            if let pageID, let pi = nb.sections[si].pages.firstIndex(where: { $0.id == pageID }) {
                nb.sections[si].pages.insert(page, at: pi + 1)
            } else {
                nb.sections[si].pages.append(page)
            }
            newID = page.id
        }
        return newID
    }

    @discardableResult
    func duplicatePage(notebook nbID: UUID, page pageID: UUID) -> UUID? {
        var newID: UUID?
        updateNotebook(nbID) { nb in
            for si in nb.sections.indices {
                if let pi = nb.sections[si].pages.firstIndex(where: { $0.id == pageID }) {
                    var copy = nb.sections[si].pages[pi]
                    copy.id = UUID()
                    copy.textBoxes = copy.textBoxes.map { box in
                        var b = box
                        b.id = UUID()
                        return b
                    }
                    nb.sections[si].pages.insert(copy, at: pi + 1)
                    newID = copy.id
                    return
                }
            }
        }
        if let newID {
            saveDrawing(loadDrawing(pageID), pageID: newID)
        }
        return newID
    }

    func deletePage(notebook nbID: UUID, page pageID: UUID) {
        updateNotebook(nbID) { nb in
            for si in nb.sections.indices {
                if let pi = nb.sections[si].pages.firstIndex(where: { $0.id == pageID }) {
                    nb.sections[si].pages.remove(at: pi)
                    if nb.sections[si].pages.isEmpty {
                        nb.sections[si].pages.append(NotePage(templateFile: nb.defaultTemplate))
                    }
                    return
                }
            }
        }
        removeDrawings(for: [pageID])
        cleanTemplates()
    }

    /// Reordena las hojas dentro de una pestaña.
    func movePages(notebook nbID: UUID, section sID: UUID, from: IndexSet, to: Int) {
        updateNotebook(nbID) { nb in
            if let si = nb.sections.firstIndex(where: { $0.id == sID }) {
                nb.sections[si].pages.move(fromOffsets: from, toOffset: to)
            }
        }
    }

    /// Mueve una hoja a otra pestaña (al final).
    func movePage(notebook nbID: UUID, page pageID: UUID, toSection target: UUID) {
        updateNotebook(nbID) { nb in
            guard let ti = nb.sections.firstIndex(where: { $0.id == target }) else { return }
            for si in nb.sections.indices where si != ti {
                if let pi = nb.sections[si].pages.firstIndex(where: { $0.id == pageID }) {
                    let page = nb.sections[si].pages.remove(at: pi)
                    nb.sections[ti].pages.append(page)
                    if nb.sections[si].pages.isEmpty {
                        nb.sections[si].pages.append(NotePage(templateFile: nb.defaultTemplate))
                    }
                    return
                }
            }
        }
    }

    // MARK: Cuadros de texto

    func setCover(_ value: Bool, page pageID: UUID) {
        updatePage(pageID) { $0.coverRaw = value }
    }

    private func updatePage(_ pageID: UUID, _ body: (inout NotePage) -> Void) {
        for ni in notebooks.indices {
            for si in notebooks[ni].sections.indices {
                if let pi = notebooks[ni].sections[si].pages.firstIndex(where: { $0.id == pageID }) {
                    body(&notebooks[ni].sections[si].pages[pi])
                    return
                }
            }
        }
    }

    @discardableResult
    func addTextBox(page pageID: UUID, x: CGFloat, y: CGFloat, pageWidth: CGFloat) -> UUID {
        let width = min(360, max(140, pageWidth - x - 16))
        let box = TextBox(x: Double(x), y: Double(y), width: Double(width))
        updatePage(pageID) { $0.textBoxes.append(box) }
        return box.id
    }

    func updateTextBox(page pageID: UUID, box boxID: UUID, _ body: (inout TextBox) -> Void) {
        updatePage(pageID) { page in
            if let i = page.textBoxes.firstIndex(where: { $0.id == boxID }) {
                body(&page.textBoxes[i])
            }
        }
    }

    func removeTextBox(page pageID: UUID, box boxID: UUID) {
        updatePage(pageID) { $0.textBoxes.removeAll { $0.id == boxID } }
    }

    func removeTextBoxIfEmpty(page pageID: UUID, box boxID: UUID) {
        updatePage(pageID) { page in
            page.textBoxes.removeAll {
                $0.id == boxID && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }
}

// MARK: - Utilidades de imagen

extension UIImage {
    /// Reduce la imagen para que su lado mayor no pase de `maxDimension` y la aplana sobre blanco.
    func downscaled(maxDimension: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        let ratio = min(1, maxDimension / longest)
        let newSize = CGSize(width: (size.width * ratio).rounded(), height: (size.height * ratio).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: newSize, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: newSize))
            self.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
