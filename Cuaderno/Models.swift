import SwiftUI

// MARK: - Tamaños de hoja

/// Tamaños de hoja. Las medidas están en puntos de pantalla (equivalen a 96 ppp),
/// así una A4 vertical mide 794 × 1123 y cabe cómoda en un iPad.
enum PageSize: String, Codable, CaseIterable, Identifiable {
    case a4, a5, a6, b5, letter, square

    var id: String { rawValue }

    var label: String {
        switch self {
        case .a4: return "A4"
        case .a5: return "A5"
        case .a6: return "A6"
        case .b5: return "B5"
        case .letter: return "Carta (US Letter)"
        case .square: return "Cuadrada"
        }
    }

    /// Tamaño en vertical.
    var portrait: CGSize {
        switch self {
        case .a4: return CGSize(width: 794, height: 1123)
        case .a5: return CGSize(width: 559, height: 794)
        case .a6: return CGSize(width: 397, height: 559)
        case .b5: return CGSize(width: 665, height: 945)
        case .letter: return CGSize(width: 816, height: 1056)
        case .square: return CGSize(width: 800, height: 800)
        }
    }
}

/// Cómo se muestra el cuaderno en el editor.
enum PageLayout: String, Codable, CaseIterable, Identifiable {
    case single, double

    var id: String { rawValue }

    var label: String {
        switch self {
        case .single: return "Una hoja"
        case .double: return "Dos hojas"
        }
    }

    var symbol: String {
        switch self {
        case .single: return "doc"
        case .double: return "book"
        }
    }
}

extension PageLayout {
    /// Agrupa las hojas en filas según la vista: una por fila, o en parejas (1-2, 3-4…) donde
    /// las portadas van siempre solas.
    func rows(_ pages: [NotePage]) -> [[NotePage]] {
        guard self == .double else { return pages.map { [$0] } }
        var rows: [[NotePage]] = []
        var i = 0
        while i < pages.count {
            let page = pages[i]
            if !page.isCover, i + 1 < pages.count, !pages[i + 1].isCover {
                rows.append([page, pages[i + 1]])
                i += 2
            } else {
                rows.append([page])
                i += 1
            }
        }
        return rows
    }
}

// MARK: - Modelo

/// Cuadro de texto escrito con el teclado, colocado libremente sobre la hoja.
struct TextBox: Identifiable, Codable, Hashable {
    var id = UUID()
    var x: Double
    var y: Double
    var width: Double = 360
    var fontSize: Double = 20
    var text: String = ""
}

/// Imagen o vídeo colocado sobre la hoja. El fichero vive en `media/`.
struct MediaItem: Identifiable, Codable, Hashable {
    var id = UUID()
    var file: String
    var isVideo = false
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    /// Fotograma de portada de un vídeo (para la hoja, miniaturas y PDF).
    static func posterName(_ file: String) -> String { file + ".poster.jpg" }
    var imageFile: String { isVideo ? Self.posterName(file) : file }
}

/// Una hoja. El dibujo del Apple Pencil se guarda aparte, en un fichero con el id de la hoja.
struct NotePage: Identifiable, Codable, Hashable {
    var id = UUID()
    var templateFile: String?
    var textBoxes: [TextBox] = []
    /// Portada: en la vista de dos hojas se muestra sola, centrada. Opcional por compatibilidad con `library.json` antiguos.
    var coverRaw: Bool?
    /// Imágenes y vídeos. Opcional por compatibilidad con `library.json` antiguos.
    var media: [MediaItem]?
    /// Si la hoja es de una agenda: de qué mes es y qué lado. Opcional por compatibilidad.
    var agenda: AgendaPageInfo?
    /// Entradas de la agenda ya enviadas al calendario desde lo escrito en esta hoja.
    var agendaLinks: [AgendaLink]?

    var mediaItems: [MediaItem] { media ?? [] }
    var isCover: Bool { coverRaw ?? false }
}

/// Plantilla guardada en la colección del usuario (el fichero vive en `templates/`).
struct SavedTemplate: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var file: String
    /// Carpeta de la colección; nil = sin carpeta. Opcional por compatibilidad con datos anteriores.
    var folderID: UUID?
}

/// Categoría para ordenar los cuadernos en la estantería.
struct NotebookCategory: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
}

/// Carpeta (categoría) para ordenar las plantillas guardadas.
struct TemplateFolder: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
}

/// Una "pestaña" del cuaderno.
struct NotebookSection: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var colorIndex: Int
    var pages: [NotePage]
}

struct Notebook: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var colorIndex: Int
    var pageSize: PageSize = .a4
    var landscape = false
    /// Plantilla que se aplica a las hojas nuevas.
    var defaultTemplate: String?
    var sections: [NotebookSection]
    /// Opcional para que los `library.json` antiguos (sin este campo) sigan decodificándose.
    var pageLayoutRaw: PageLayout?
    /// Categoría de la estantería; nil = sin categoría. Opcional por compatibilidad con `library.json` antiguos.
    var categoryID: UUID?
    /// Idioma del cuaderno («es-ES», «en-GB»…) para leerlo y reconocer la escritura; nil = automático.
    var languageCode: String?
    /// Contraseña del cuaderno; nil = sin proteger.
    var lock: NotebookLock?
    /// Foto de la portada (fichero en la carpeta `covers`); nil = solo color. Opcional por compatibilidad.
    var coverImage: String?

    var pageLayout: PageLayout { pageLayoutRaw ?? .single }

    var pageDimension: CGSize {
        let p = pageSize.portrait
        return landscape ? CGSize(width: p.height, height: p.width) : p
    }

    var pageCount: Int { sections.reduce(0) { $0 + $1.pages.count } }
}

// MARK: - Idiomas

/// Idiomas que se pueden fijar en un cuaderno.
enum NotebookLanguage {
    static let all: [(code: String, name: String)] = [
        ("es-ES", "Español (España)"), ("es-MX", "Español (México)"),
        ("en-GB", "Inglés (Reino Unido)"), ("en-US", "Inglés (EE. UU.)"),
        ("ca-ES", "Catalán"), ("gl-ES", "Gallego"), ("eu-ES", "Euskera"),
        ("fr-FR", "Francés"), ("de-DE", "Alemán"), ("it-IT", "Italiano"),
        ("pt-PT", "Portugués (Portugal)"), ("pt-BR", "Portugués (Brasil)"),
        ("nl-NL", "Neerlandés")
    ]

    /// Cómo reconocer texto (escrito o en imágenes) en ese idioma. Sin idioma, como siempre:
    /// español e inglés. Vision no conoce el catalán, gallego ni euskera: se leen sin autocorrector,
    /// para que no cambie sus palabras por otras en español.
    nonisolated static func recognition(_ code: String?) -> (languages: [String], correction: Bool) {
        let automatic = ["es-ES", "en-US"]
        guard let code else { return (automatic, true) }
        switch code.prefix(2) {
        case "es": return (["es-ES"], true)
        case "en": return (["en-US"], true)
        case "pt": return (["pt-BR"], true)
        case "fr", "de", "it", "nl": return ([code], true)
        default: return (automatic, false)
        }
    }
}

// MARK: - Colores

enum Palette {
    static let colors: [Color] = [
        Color.blue, Color.red, Color.green, Color.orange, Color.purple,
        Color.pink, Color.teal, Color.indigo, Color.brown, Color.gray
    ]
    static let names = [
        "Azul", "Rojo", "Verde", "Naranja", "Morado",
        "Rosa", "Turquesa", "Índigo", "Marrón", "Gris"
    ]

    static func color(_ index: Int) -> Color {
        let n = colors.count
        return colors[((index % n) + n) % n]
    }
}

extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
