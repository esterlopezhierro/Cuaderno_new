import SwiftUI
import PDFKit
import UIKit

// MARK: - Exportar a PDF

enum PDFExporter {
    /// Los puntos de pantalla de la app son a 96 ppp; los de PDF, a 72.
    private static let pdfScale: CGFloat = 72.0 / 96.0

    /// Genera un PDF con todas las hojas del cuaderno (pestañas en orden) y devuelve su ruta temporal.
    @MainActor
    static func export(_ notebook: Notebook, store: LibraryStore) -> URL? {
        let pageSize = notebook.pageDimension
        let outSize = CGSize(width: pageSize.width * pdfScale, height: pageSize.height * pdfScale)
        let outRect = CGRect(origin: .zero, size: outSize)

        let name = fileName(for: notebook.title)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).pdf")

        let meta = [kCGPDFContextTitle as String: notebook.title]
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = meta
        let renderer = UIGraphicsPDFRenderer(bounds: outRect, format: format)

        do {
            try renderer.writePDF(to: url) { ctx in
                for section in notebook.sections {
                    for page in section.pages {
                        ctx.beginPage()
                        let template = page.templateFile.flatMap { store.templateImage($0) }
                        PageRenderer.draw(
                            page: page,
                            size: pageSize,
                            drawing: store.loadDrawing(page.id),
                            template: template,
                            media: page.mediaItems.compactMap { item in store.mediaImage(item).map { (item, $0) } },
                            in: ctx.cgContext,
                            rect: outRect,
                            inkQuality: 4
                        )
                    }
                }
            }
            return url
        } catch {
            return nil
        }
    }

    private static func fileName(for title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters)
        let clean = title.components(separatedBy: forbidden).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "Cuaderno" : clean
    }
}

// MARK: - Importar PDF

enum PDFImporter {
    struct Result {
        let title: String
        let size: PageSize
        let landscape: Bool
        /// Una imagen por página del PDF, ya ajustada a la proporción de la hoja.
        let pages: [UIImage]
    }

    /// Lado largo (px) de la imagen de cada página.
    private static let longSide: CGFloat = 2480

    /// Abre el PDF y elige el tamaño de hoja más parecido al de su primera página.
    @MainActor
    static func open(_ url: URL) -> PDFDocument? {
        guard let doc = PDFDocument(url: url), doc.pageCount > 0 else { return nil }
        return doc
    }

    static func layout(of doc: PDFDocument) -> (size: PageSize, landscape: Bool) {
        guard let first = doc.page(at: 0) else { return (.a4, false) }
        let b = displayBounds(first)
        let landscape = b.width > b.height
        let ratio = min(b.width, b.height) / max(b.width, b.height)
        let best = PageSize.allCases.min { a, c in
            abs(ratio - aspect(a)) < abs(ratio - aspect(c))
        } ?? .a4
        return (best, landscape)
    }

    private static func aspect(_ size: PageSize) -> CGFloat {
        let p = size.portrait
        return min(p.width, p.height) / max(p.width, p.height)
    }

    /// Tamaño visible de la página (teniendo en cuenta su rotación).
    private static func displayBounds(_ page: PDFPage) -> CGRect {
        let b = page.bounds(for: .cropBox)
        return (page.rotation % 180 == 0) ? b : CGRect(x: 0, y: 0, width: b.height, height: b.width)
    }

    /// Renderiza la página `index` dentro de un lienzo con la proporción de la hoja, sin recortar nada
    /// (si la proporción no coincide, quedan márgenes blancos).
    @MainActor
    static func image(of doc: PDFDocument, index: Int, size: PageSize, landscape: Bool) -> UIImage? {
        guard let page = doc.page(at: index) else { return nil }
        let target = landscape ? CGSize(width: size.portrait.height, height: size.portrait.width) : size.portrait
        let k = longSide / max(target.width, target.height)
        let canvas = CGSize(width: (target.width * k).rounded(), height: (target.height * k).rounded())

        let b = displayBounds(page)
        let fit = min(canvas.width / b.width, canvas.height / b.height)
        let drawSize = CGSize(width: b.width * fit, height: b.height * fit)
        let drawRect = CGRect(
            x: (canvas.width - drawSize.width) / 2,
            y: (canvas.height - drawSize.height) / 2,
            width: drawSize.width,
            height: drawSize.height
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: canvas, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: canvas))
            page.thumbnail(of: drawSize, for: .cropBox).draw(in: drawRect)
        }
    }
}

// MARK: - Hoja para compartir

struct SharedFile: Identifiable {
    let url: URL
    var id: URL { url }
}

/// Hoja de compartir del sistema (guardar en Archivos, AirDrop, Mail…).
struct ActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
