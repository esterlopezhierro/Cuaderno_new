import SwiftUI
import Combine
import UIKit

/// Carpeta de iCloud Drive (o de cualquier sitio de Archivos) donde se guardan los cuadernos con un
/// solo toque: como `.cuaderno` (editable al importarlo) y en PDF (para verlo en el iPhone).
///
/// No usa iCloud de la app (CloudKit / contenedor propio): eso exige una cuenta de desarrollador de
/// pago. Se guarda un marcador (bookmark) de la carpeta que eligió el usuario y se escribe ahí.
@MainActor
final class CloudFolder: ObservableObject {
    static let shared = CloudFolder()

    /// Nombre para mostrar: «iCloud Drive › Cuadernos».
    @Published private(set) var displayName: String?

    private let key = "cloudFolderBookmark"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let url = resolve() { displayName = Self.describe(url) }
    }

    var isSet: Bool { defaults.data(forKey: key) != nil }

    enum SaveError: LocalizedError {
        case noFolder
        case write(String)

        var errorDescription: String? {
            switch self {
            case .noFolder: return "Ya no encuentro la carpeta elegida. Elige otra."
            case .write(let reason): return "No se pudo guardar: \(reason)"
            }
        }
    }

    /// Recuerda la carpeta elegida en el selector de Archivos.
    @discardableResult
    func remember(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return false
        }
        defaults.set(data, forKey: key)
        displayName = Self.describe(url)
        return true
    }

    func forget() {
        defaults.removeObject(forKey: key)
        displayName = nil
    }

    private func resolve() -> URL? {
        guard let data = defaults.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return nil
        }
        if stale {
            // El sistema movió la carpeta: se renueva el marcador.
            let scoped = url.startAccessingSecurityScopedResource()
            if let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                defaults.set(fresh, forKey: key)
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        return url
    }

    /// Guarda en la carpeta el `.cuaderno` (editable) y el PDF (para verlo en el iPhone), sustituyendo
    /// la versión anterior de este mismo cuaderno. Devuelve el nombre sin extensión.
    /// Sin `pdf` (cuaderno con contraseña) se borra el PDF anterior: se podría leer sin ella.
    func save(_ archive: NotebookArchive, pdf: URL?) throws -> String {
        guard let folder = resolve() else { throw SaveError.noFolder }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

        var archive = archive
        archive.savedAt = Date()
        archive.savedBy = UIDevice.current.model
        guard let data = archive.encoded() else { throw SaveError.write("no se pudo preparar el fichero") }
        let name = freeName(for: archive.notebook, in: folder)
        let file = folder.appendingPathComponent("\(name).\(NotebookArchive.fileExtension)")
        // Solo se borra un PDF si es de una versión anterior de este cuaderno.
        let existed = FileManager.default.fileExists(atPath: file.path)
        try replace(file) { target in
            try data.write(to: target, options: .atomic)
        }
        let pdfTarget = folder.appendingPathComponent("\(name).pdf")
        if pdf != nil || (existed && FileManager.default.fileExists(atPath: pdfTarget.path)) {
            try replace(pdfTarget) { target in
                if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                if let pdf { try FileManager.default.copyItem(at: pdf, to: target) }
            }
        }
        return name
    }

    /// Un `.cuaderno` de la carpeta.
    struct Found {
        let url: URL
        let archive: NotebookArchive
        let savedAt: Date
    }

    /// Lee todos los cuadernos de la carpeta (iCloud descarga los que falten).
    func archives() async throws -> [Found] {
        guard let folder = resolve() else { throw SaveError.noFolder }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            throw SaveError.noFolder
        }

        var result: [Found] = []
        for var name in names {
            // Aún sin descargar: «.Nombre.cuaderno.icloud».
            if name.hasPrefix("."), name.hasSuffix(".icloud") { name = String(name.dropFirst().dropLast(7)) }
            guard (name as NSString).pathExtension == NotebookArchive.fileExtension else { continue }
            let url = folder.appendingPathComponent(name)
            guard let archive = await read(url) else { continue }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            result.append(Found(url: url, archive: archive, savedAt: archive.savedAt ?? modified ?? .distantPast))
        }
        return result
    }

    /// Lee un fichero de la carpeta sin bloquear la pantalla mientras se descarga.
    func read(_ url: URL) async -> NotebookArchive? {
        let folder = resolve()
        let scoped = folder?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { folder?.stopAccessingSecurityScopedResource() } }
        let data = await Task.detached { NotebookArchive.data(of: url) }.value
        return NotebookArchive.decode(data)
    }

    /// Escritura coordinada, para que iCloud Drive vea un cambio limpio y lo suba.
    private func replace(_ destination: URL, write: (URL) throws -> Void) throws {
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: destination, options: .forReplacing, error: &coordinationError) { target in
            do { try write(target) } catch { writeError = error }
        }
        if let error = coordinationError ?? writeError {
            throw SaveError.write(error.localizedDescription)
        }
    }

    // MARK: Nombres

    /// El título del cuaderno; si ese nombre ya lo usa OTRO cuaderno, «Título 2», «Título 3»…
    private func freeName(for notebook: Notebook, in folder: URL) -> String {
        let cleaned = notebook.title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? "Cuaderno" : cleaned

        var name = base
        var number = 2
        while true {
            let file = folder.appendingPathComponent("\(name).\(NotebookArchive.fileExtension)")
            // Libre, o es una versión anterior de este mismo cuaderno.
            if !FileManager.default.fileExists(atPath: file.path)
                || NotebookArchive.read(file)?.notebook.id == notebook.id { return name }
            name = "\(base) \(number)"
            number += 1
        }
    }

    private static func describe(_ url: URL) -> String {
        // Las carpetas de iCloud Drive viven bajo «Mobile Documents».
        url.path.contains("Mobile Documents") ? "iCloud Drive › \(url.lastPathComponent)" : url.lastPathComponent
    }
}
