import SwiftUI
import PencilKit

extension Notification.Name {
    /// Pide a una hoja que añada trazos a su lienzo. `userInfo`: `pageID` (UUID) y `strokes` ([PKStroke]).
    static let appendInk = Notification.Name("cuadernos.appendInk")
}

/// Aprende cómo escribes cada carácter y lo reproduce para escribir resultados con tu letra.
///
/// Se aprende solo de líneas que el usuario ha aceptado (así sabemos qué dice cada trazo). Cada carácter
/// guarda unos pocos ejemplos reales; si falta alguno, se usa un trazo sencillo con el mismo grosor y color.
@MainActor
final class HandwritingGlyphs {
    static let shared = HandwritingGlyphs()

    /// Un carácter tal y como lo escribiste, con su posición respecto a la línea en la que estaba.
    private struct Glyph: Codable {
        var drawing: Data
        /// Zona que ocupa la tinta, en puntos de la hoja.
        var box: CGRect
        /// Línea base y altura típica de un carácter de la fila donde se escribió (`MathInkLayout.Metrics`).
        var lineBottom: Double
        var lineHeight: Double
    }

    private var glyphs: [String: [Glyph]] = [:]
    private let maxVariants = 6

    private let fileURL: URL

    /// `folder` permite que las pruebas usen una carpeta temporal.
    init(folder: URL? = nil) {
        // v2: medidas por altura de carácter (la v1 usaba la caja de Vision y no llegó a aprender nada).
        fileURL = (folder ?? LibraryStore.defaultFolder).appendingPathComponent("glyphs-v2.json")
        if let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([String: [Glyph]].self, from: data) {
            glyphs = saved
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(glyphs) { try? data.write(to: fileURL, options: .atomic) }
    }

    /// Cuántos caracteres distintos conoce de tu letra.
    var knownCount: Int { glyphs.count }

    // MARK: Aprender

    /// Aprende de una fila aceptada: cada carácter con sus trazos (ya emparejados por
    /// `HandwritingRecognizer.mathRows`, sin los exponentes) y las medidas de la fila.
    func learn(_ pairs: [(character: Character, strokes: [PKStroke])], metrics: MathInkLayout.Metrics) {
        guard !pairs.isEmpty, metrics.unit > 1 else { return }
        for pair in pairs where !pair.character.isWhitespace && !pair.strokes.isEmpty && pair.strokes.count <= 4 {
            let box = pair.strokes.dropFirst().reduce(pair.strokes[0].renderBounds) { $0.union($1.renderBounds) }
            let glyph = Glyph(
                drawing: PKDrawing(strokes: pair.strokes).dataRepresentation(),
                box: box,
                lineBottom: Double(metrics.baseline),
                lineHeight: Double(metrics.unit)
            )
            let key = String(pair.character)
            var list = glyphs[key, default: []]
            list.append(glyph)
            if list.count > maxVariants { list.removeFirst() }
            glyphs[key] = list
        }
        persist()
    }

    // MARK: Escribir

    /// Trazos que escriben `text` a la derecha de `lineRect` (o debajo si no cabe), con tu letra y al
    /// tamaño de la fila (`metrics`). Devuelve nil si falta algún carácter y no hay forma de dibujarlo.
    func strokes(
        for text: String,
        after lineRect: CGRect,
        metrics: MathInkLayout.Metrics,
        pageSize: CGSize,
        like sample: PKStroke?
    ) -> [PKStroke]? {
        let height = max(metrics.unit, 12)
        let ink = sample?.ink ?? PKInk(.pen, color: .black)
        let width = max(sample?.path.first?.size.width ?? 2.5, 1.5)

        // Primero se resuelve qué dibujo usar para cada carácter y cuánto mide.
        struct Piece { let character: Character; let glyph: Glyph?; let advance: CGFloat }
        var pieces: [Piece] = []
        for character in text {
            if character == " " {
                pieces.append(Piece(character: character, glyph: nil, advance: height * 0.35))
                continue
            }
            if let glyph = glyphs[String(character)]?.randomElement() {
                let scale = height / CGFloat(glyph.lineHeight)
                pieces.append(Piece(character: character, glyph: glyph, advance: glyph.box.width * scale + height * 0.12))
            } else if let fallback = Fallback.shapes[character] {
                pieces.append(Piece(character: character, glyph: nil, advance: fallback.width * height + height * 0.12))
            } else {
                return nil
            }
        }

        let total = pieces.reduce(0) { $0 + $1.advance }
        var cursor = lineRect.maxX + height * 0.6
        var baseline = metrics.baseline
        if cursor + total > pageSize.width - 16 {
            cursor = lineRect.minX
            baseline = lineRect.maxY + height * 1.3
            guard baseline < pageSize.height - 8, cursor + total <= pageSize.width - 8 else { return nil }
        }

        var result: [PKStroke] = []
        for piece in pieces {
            if let glyph = piece.glyph, let drawing = try? PKDrawing(data: glyph.drawing) {
                let s = height / CGFloat(glyph.lineHeight)
                let transform = CGAffineTransform.identity
                    .translatedBy(x: cursor, y: baseline)
                    .scaledBy(x: s, y: s)
                    .translatedBy(x: -glyph.box.minX, y: -CGFloat(glyph.lineBottom))
                result.append(contentsOf: drawing.transformed(using: transform).strokes)
            } else if let shape = Fallback.shapes[piece.character] {
                let unit = height
                for points in shape.strokes {
                    let mapped = points.map { CGPoint(x: cursor + $0.x * unit, y: baseline - $0.y * unit) }
                    result.append(Self.stroke(through: mapped, ink: ink, width: width))
                }
            }
            cursor += piece.advance
        }
        return result
    }

    private static func stroke(through points: [CGPoint], ink: PKInk, width: CGFloat) -> PKStroke {
        let controls = points.enumerated().map { i, p in
            PKStrokePoint(
                location: p,
                timeOffset: Double(i) * 0.008,
                size: CGSize(width: width, height: width),
                opacity: 1,
                force: 1,
                azimuth: 0,
                altitude: .pi / 2
            )
        }
        return PKStroke(ink: ink, path: PKStrokePath(controlPoints: controls, creationDate: Date()))
    }

    // MARK: Trazos de reserva

    /// Formas sencillas de un solo trazo para los caracteres que aún no has escrito.
    /// Coordenadas en «alturas»: x a la derecha, y hacia arriba desde la línea base (0...1).
    private enum Fallback {
        struct Shape {
            let strokes: [[CGPoint]]
            var width: CGFloat { (strokes.joined().map(\.x).max() ?? 0.5) }
        }

        static let shapes: [Character: Shape] = [
            "0": Shape(strokes: [ellipse()]),
            "1": Shape(strokes: [poly([(0.08, 0.78), (0.32, 1.0), (0.32, 0.0)])]),
            "2": Shape(strokes: [smooth([(0.03, 0.78), (0.15, 0.95), (0.35, 1.0), (0.52, 0.9), (0.55, 0.72), (0.4, 0.5), (0.03, 0.0)]) + poly([(0.03, 0.0), (0.58, 0.0)])]),
            "3": Shape(strokes: [smooth([(0.05, 0.85), (0.25, 1.0), (0.5, 0.92), (0.5, 0.7), (0.25, 0.53), (0.5, 0.4), (0.55, 0.15), (0.35, 0.0), (0.05, 0.1)])]),
            "4": Shape(strokes: [poly([(0.42, 0.0), (0.42, 1.0), (0.0, 0.3), (0.58, 0.3)])]),
            "5": Shape(strokes: [smooth([(0.5, 1.0), (0.1, 1.0), (0.05, 0.55), (0.3, 0.62), (0.52, 0.45), (0.52, 0.15), (0.3, 0.0), (0.02, 0.1)])]),
            "6": Shape(strokes: [smooth([(0.5, 0.95), (0.25, 0.85), (0.07, 0.55), (0.05, 0.25), (0.2, 0.02), (0.42, 0.02), (0.55, 0.22), (0.45, 0.45), (0.22, 0.5), (0.07, 0.35)])]),
            "7": Shape(strokes: [poly([(0.0, 1.0), (0.58, 1.0), (0.2, 0.0)])]),
            "8": Shape(strokes: [smooth([(0.3, 0.5), (0.08, 0.72), (0.2, 0.97), (0.4, 0.97), (0.52, 0.72), (0.3, 0.5), (0.05, 0.25), (0.15, 0.03), (0.4, 0.03), (0.55, 0.25), (0.3, 0.5)])]),
            "9": Shape(strokes: [smooth([(0.5, 0.65), (0.3, 0.5), (0.08, 0.62), (0.12, 0.9), (0.32, 1.0), (0.5, 0.88), (0.52, 0.6), (0.45, 0.3), (0.3, 0.0)])]),
            "-": Shape(strokes: [poly([(0.0, 0.4), (0.5, 0.4)])]),
            ".": Shape(strokes: [poly([(0.04, 0.03), (0.06, 0.05)])]),
            ",": Shape(strokes: [poly([(0.09, 0.07), (0.06, 0.0), (0.0, -0.14)])]),
            "=": Shape(strokes: [poly([(0.0, 0.55), (0.5, 0.55)]), poly([(0.0, 0.25), (0.5, 0.25)])]),
            "x": Shape(strokes: [poly([(0.0, 0.7), (0.5, 0.0)]), poly([(0.5, 0.7), (0.0, 0.0)])])
        ]

        /// Recta entre puntos, con puntos intermedios para que el trazo sea uniforme.
        static func poly(_ pairs: [(CGFloat, CGFloat)]) -> [CGPoint] {
            var out: [CGPoint] = []
            for (a, b) in zip(pairs, pairs.dropFirst()) {
                for t in stride(from: 0.0, to: 1.0, by: 0.2) {
                    out.append(CGPoint(x: a.0 + (b.0 - a.0) * t, y: a.1 + (b.1 - a.1) * t))
                }
            }
            if let last = pairs.last { out.append(CGPoint(x: last.0, y: last.1)) }
            return out
        }

        /// Curva suave (Catmull-Rom) que pasa por los puntos.
        static func smooth(_ pairs: [(CGFloat, CGFloat)]) -> [CGPoint] {
            let p = pairs.map { CGPoint(x: $0.0, y: $0.1) }
            guard p.count > 2 else { return p }
            var out: [CGPoint] = []
            for i in 0..<(p.count - 1) {
                let p0 = p[max(i - 1, 0)], p1 = p[i], p2 = p[i + 1], p3 = p[min(i + 2, p.count - 1)]
                for t in stride(from: 0.0, to: 1.0, by: 0.2) {
                    let t2 = t * t, t3 = t2 * t
                    func c(_ a: CGFloat, _ b: CGFloat, _ cc: CGFloat, _ d: CGFloat) -> CGFloat {
                        0.5 * ((2 * b) + (-a + cc) * t + (2 * a - 5 * b + 4 * cc - d) * t2 + (-a + 3 * b - 3 * cc + d) * t3)
                    }
                    out.append(CGPoint(x: c(p0.x, p1.x, p2.x, p3.x), y: c(p0.y, p1.y, p2.y, p3.y)))
                }
            }
            out.append(p[p.count - 1])
            return out
        }

        static func ellipse() -> [CGPoint] {
            stride(from: 100.0, through: 470.0, by: 15.0).map { degrees in
                let a = degrees * .pi / 180
                return CGPoint(x: 0.28 + 0.28 * cos(a), y: 0.5 + 0.5 * sin(a))
            }
        }
    }
}
