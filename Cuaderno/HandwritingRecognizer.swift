import SwiftUI
import PencilKit
import Vision

/// Convierte lo escrito a mano con el Apple Pencil en texto (reconocimiento de Vision, en el dispositivo).
enum HandwritingRecognizer {

    /// Tinta negra sobre fondo blanco, con margen, sea cual sea el modo claro/oscuro.
    /// Devuelve la imagen y la zona del dibujo que cubre.
    private static func flatten(_ drawing: PKDrawing) -> (CGImage, CGRect)? {
        guard !drawing.bounds.isEmpty else { return nil }
        let area = drawing.bounds.insetBy(dx: -24, dy: -24)
        var ink: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: area, scale: 2)
        }
        guard let ink else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let flattened = UIGraphicsImageRenderer(size: ink.size, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: ink.size))
            ink.draw(at: .zero)
        }
        guard let cgImage = flattened.cgImage else { return nil }
        return (cgImage, area)
    }

    /// Devuelve una línea de texto por cada renglón reconocido, de arriba abajo.
    static func recognize(_ drawing: PKDrawing, language: String? = nil) async -> [String] {
        guard let (cgImage, _) = flatten(drawing) else { return [] }
        return await recognize(cgImage: cgImage, language: language)
    }

    /// Una palabra reconocida y dónde está. `rect` va normalizado (0...1) con el origen arriba a la izquierda.
    struct Word {
        let text: String
        let rect: CGRect
    }

    /// Una línea reconocida y su caja en coordenadas de la hoja.
    struct Line {
        let text: String
        let rect: CGRect
    }

    /// Líneas del dibujo, de arriba abajo, pensadas para operaciones: sin corrección de idioma,
    /// que estropea símbolos y cifras.
    static func lines(_ drawing: PKDrawing) async -> [Line] {
        guard let (cgImage, area) = flatten(drawing) else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let found = mathRequest(cgImage)
                    .sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
                    .compactMap { observation -> Line? in
                        guard let text = observation.topCandidates(1).first?.string else { return nil }
                        let b = observation.boundingBox
                        return Line(text: text, rect: CGRect(
                            x: area.minX + b.minX * area.width,
                            y: area.minY + (1 - b.maxY) * area.height,
                            width: b.width * area.width,
                            height: b.height * area.height
                        ))
                    }
                continuation.resume(returning: found)
            }
        }
    }

    /// Reconocimiento para operaciones: sin corrección de idioma (estropea cifras y símbolos).
    nonisolated private static func mathRequest(_ cgImage: CGImage) -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["es-ES", "en-US"]
        try? VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])
        return request.results ?? []
    }

    // MARK: - Filas de operaciones

    /// Una fila de operaciones lista para el motor de cálculo.
    struct MathRow {
        /// Texto con los exponentes ya marcados: «y=4x^(2)».
        let text: String
        /// Caja de toda la tinta de la fila.
        let rect: CGRect
        /// Altura típica de un carácter y línea base, para escribir el resultado a su medida.
        let metrics: MathInkLayout.Metrics
        /// Cada carácter (sin los exponentes) con sus trazos, para aprender tu letra; nil si no cuadra.
        let glyphs: [(character: Character, strokes: [PKStroke])]?
        /// Un trazo de la fila, para copiar su tinta (tipo, color y grosor).
        let sample: PKStroke?
    }

    /// Filas de operaciones del dibujo, de arriba abajo.
    ///
    /// Vision no sabe que un número pequeño y elevado es un exponente: lee «4x²» como «4x2» (o «4x=»).
    /// Por eso cada fila se trocea en caracteres con la geometría de los trazos (`MathInkLayout`); si hay
    /// exponentes, se vuelve a leer la fila con ellos «bajados» a tamaño normal y, para saber qué texto
    /// es cada uno, también sin él: lo que sobra es el exponente.
    static func mathRows(_ drawing: PKDrawing) async -> [MathRow] {
        let rows = await lines(drawing)
        guard !rows.isEmpty else { return [] }

        // Cada trazo va a la fila más cercana en vertical (los exponentes asoman por encima).
        var buckets = Array(repeating: [PKStroke](), count: rows.count)
        for stroke in drawing.strokes {
            let center = CGPoint(x: stroke.renderBounds.midX, y: stroke.renderBounds.midY)
            var best: Int?
            var bestDistance = CGFloat.infinity
            for (i, row) in rows.enumerated() {
                let h = row.rect.height
                guard row.rect.insetBy(dx: -0.6 * h, dy: -0.45 * h).contains(center) else { continue }
                let distance = max(row.rect.minY - center.y, center.y - row.rect.maxY, 0)
                if distance < bestDistance { bestDistance = distance; best = i }
            }
            if let best { buckets[best].append(stroke) }
        }

        var result: [MathRow] = []
        for (i, row) in rows.enumerated() {
            let strokes = buckets[i]
            guard !strokes.isEmpty else {
                let metrics = MathInkLayout.Metrics(unit: row.rect.height * 0.7, baseline: row.rect.maxY)
                result.append(MathRow(text: row.text, rect: row.rect, metrics: metrics, glyphs: nil, sample: nil))
                continue
            }
            let boxes = strokes.map(\.renderBounds)
            let clusters = MathInkLayout.clusters(boxes)
            let clusterStrokes = clusters.map { $0.map { strokes[$0] } }
            let clusterBoxes = clusters.map { $0.map { boxes[$0] }.reduce(CGRect.null) { $0.union($1) } }
            // Solo las filas con «=» son operaciones (el resto el motor las ignora): así no se lee dos veces el texto normal.
            let groups = row.text.contains("=") ? MathInkLayout.exponentGroups(clusterBoxes) : []
            let metrics = MathInkLayout.metrics(clusterBoxes, exponents: groups)

            var text = row.text
            var reading = row.text
            if !groups.isEmpty,
               let full = await readRow(lowered(clusterStrokes, clusterBoxes, groups, metrics, omitting: nil)) {
                var withouts: [String?] = []
                for k in groups.indices {
                    withouts.append(await readRow(lowered(clusterStrokes, clusterBoxes, groups, metrics, omitting: k)))
                }
                text = MathInkLayout.compose(full: full, withouts: withouts, groups: groups, characterCount: clusterBoxes.count)
                reading = full
            }

            // Para aprender tu letra: carácter i ↔ grupo de trazos i, solo si hay tantos de uno como de otro.
            let chars = Array(MathText.latinize(reading).filter { !$0.isWhitespace })
            var glyphs: [(character: Character, strokes: [PKStroke])]?
            if chars.count == clusterStrokes.count {
                glyphs = chars.indices
                    .filter { index in !groups.contains { $0.contains(index) } }
                    .map { (character: chars[$0], strokes: clusterStrokes[$0]) }
            }

            result.append(MathRow(
                text: text,
                rect: clusterBoxes.reduce(CGRect.null) { $0.union($1) },
                metrics: metrics,
                glyphs: glyphs,
                sample: strokes.first
            ))
        }
        return result
    }

    /// La fila con los exponentes a tamaño normal y sobre la línea base (y, si se pide, sin uno de ellos).
    private static func lowered(
        _ clusters: [[PKStroke]],
        _ boxes: [CGRect],
        _ groups: [ClosedRange<Int>],
        _ metrics: MathInkLayout.Metrics,
        omitting omitted: Int?
    ) -> PKDrawing {
        var strokes: [PKStroke] = []
        var shift: CGFloat = 0
        let gap = 0.15 * metrics.unit
        var current: (index: Int, transform: CGAffineTransform)?

        for i in clusters.indices {
            if let g = groups.firstIndex(where: { $0.contains(i) }) {
                if g == omitted { continue }
                if current?.index != g {
                    // Todo el exponente con la misma escala, apoyado en la línea base.
                    let box = groups[g].map { boxes[$0] }.reduce(CGRect.null) { $0.union($1) }
                    let scale = min(max(metrics.unit / max(box.height, 1), 1), 3)
                    let transform = CGAffineTransform.identity
                        .translatedBy(x: box.minX + shift + gap, y: metrics.baseline)
                        .scaledBy(x: scale, y: scale)
                        .translatedBy(x: -box.minX, y: -box.maxY)
                    current = (g, transform)
                    shift += box.width * (scale - 1) + 2 * gap
                }
                if let transform = current?.transform {
                    strokes += clusters[i].map { moved($0, by: transform) }
                }
            } else {
                strokes += clusters[i].map { moved($0, by: CGAffineTransform(translationX: shift, y: 0)) }
            }
        }
        return PKDrawing(strokes: strokes)
    }

    private static func moved(_ stroke: PKStroke, by transform: CGAffineTransform) -> PKStroke {
        var copy = stroke
        copy.transform = stroke.transform.concatenating(transform)
        return copy
    }

    /// Lee una sola fila; nil si no se reconoce nada.
    private static func readRow(_ drawing: PKDrawing) async -> String? {
        guard let (cgImage, _) = flatten(drawing) else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let text = mathRequest(cgImage)
                    .sorted { $0.boundingBox.minX < $1.boundingBox.minX }
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: " ")
                continuation.resume(returning: text.isEmpty ? nil : text)
            }
        }
    }

    // MARK: - Palabras

    /// Palabras del dibujo con su posición en coordenadas de la hoja.
    static func words(_ drawing: PKDrawing, language: String? = nil) async -> [Word] {
        guard let (cgImage, area) = flatten(drawing) else { return [] }
        return await words(cgImage: cgImage, language: language).map { word in
            Word(text: word.text, rect: CGRect(
                x: area.minX + word.rect.minX * area.width,
                y: area.minY + word.rect.minY * area.height,
                width: word.rect.width * area.width,
                height: word.rect.height * area.height
            ))
        }
    }

    /// Palabras de una imagen con su posición normalizada, de arriba abajo.
    static func words(cgImage: CGImage, language: String? = nil) async -> [Word] {
        let config = NotebookLanguage.recognition(language)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = config.correction
                request.recognitionLanguages = config.languages
                try? VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([request])

                var result: [Word] = []
                let lines = (request.results ?? []).sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
                for line in lines {
                    guard let candidate = line.topCandidates(1).first else { continue }
                    let string = candidate.string
                    string.enumerateSubstrings(in: string.startIndex..<string.endIndex, options: .byWords) { word, range, _, _ in
                        guard let word, let box = try? candidate.boundingBox(for: range) else { return }
                        let r = box.boundingBox
                        result.append(Word(text: word, rect: CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)))
                    }
                }
                continuation.resume(returning: result)
            }
        }
    }

    /// Lee el texto de cualquier imagen (escrito a mano o impreso), de arriba abajo.
    static func recognize(cgImage: CGImage, language: String? = nil) async -> [String] {
        let config = NotebookLanguage.recognition(language)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = config.correction
                request.recognitionLanguages = config.languages

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try? handler.perform([request])

                let observations = (request.results ?? [])
                    // Vision usa origen abajo-izquierda: ordenamos de arriba abajo.
                    .sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
                let lines = observations
                    .compactMap { $0.topCandidates(1).first?.string }
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                continuation.resume(returning: lines)
            }
        }
    }
}
