import SwiftUI
import PencilKit

/// Capa de matemáticas de una hoja: lee lo escrito a mano, resuelve las operaciones y pone el
/// resultado junto a cada línea. Las variables y funciones valen para toda la hoja, de arriba abajo.
///
/// Si el valor es correcto, el botón ✓ lo escribe en la hoja con tu propia letra. Las rectas y
/// funciones se pueden desplegar como gráfica.
struct MathResultsLayer: View {
    let pageID: UUID
    let size: CGSize
    /// Sube cada vez que cambia la tinta de la hoja.
    let revision: Int
    let loadDrawing: () -> PKDrawing

    private struct Item: Identifiable {
        let id = UUID()
        let row: HandwritingRecognizer.MathRow
        let outcome: MathOutcome

        var text: String { row.text }
        var rect: CGRect { row.rect }
    }

    @State private var items: [Item] = []
    @State private var expanded: UUID?
    @State private var notice: (id: UUID, text: String)?

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(items) { item in
                chip(item)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        // Cuando dejas de escribir un momento, se recalcula.
        .task(id: revision) {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            let rows = await HandwritingRecognizer.mathRows(loadDrawing())
            guard !Task.isCancelled else { return }
            var session = MathSession()
            items = rows.compactMap { row in
                session.run(row.text).map { Item(row: row, outcome: $0) }
            }
        }
    }

    // MARK: Etiqueta de cada línea

    private func chip(_ item: Item) -> some View {
        let look = appearance(item.outcome)
        let fontSize = min(max(item.row.metrics.unit * 0.9, 15), 34)
        // A la derecha de lo escrito; si no cabe, justo debajo.
        let fitsRight = item.rect.maxX + 150 < size.width
        let x = fitsRight ? item.rect.maxX + 10 : item.rect.minX
        let y = fitsRight ? item.rect.midY - fontSize * 0.8 : item.rect.maxY + 2

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(look.label)
                    .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                    .foregroundStyle(look.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.white.opacity(0.85)))
                    .overlay(Capsule().stroke(look.color.opacity(0.35)))
                    .onTapGesture { expanded = expanded == item.id ? nil : item.id }

                if let writable = look.writable {
                    Button {
                        accept(item, text: writable)
                    } label: {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: fontSize + 4))
                            .foregroundStyle(.green)
                            .background(Circle().fill(Color.white))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Estoy de acuerdo: escribirlo en la hoja")
                }
            }

            if expanded == item.id {
                if case .graph(let graph) = item.outcome {
                    GraphPanel(graph: graph)
                }
                // Para ver qué ha leído la app (y corregir la letra si hace falta).
                Text(["Leí: «\(MathText.pretty(item.text))»", look.detail].compactMap { $0 }.joined(separator: "\n"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.92)))
            }
            if let notice, notice.id == item.id {
                Text(notice.text)
                    .font(.system(size: 13))
                    .foregroundStyle(.orange)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.92)))
            }
        }
        .fixedSize()
        .offset(x: x, y: y)
    }

    private struct Look {
        let label: String
        let color: Color
        let detail: String?
        /// Texto que se puede escribir en la hoja con tu letra, si procede.
        let writable: String?
    }

    private func appearance(_ outcome: MathOutcome) -> Look {
        switch outcome {
        case .value(let s): return Look(label: s, color: .blue, detail: nil, writable: s)
        case .solved(let s): return Look(label: s, color: .blue, detail: nil, writable: s)
        case .defined(let s): return Look(label: "✓ \(s)", color: .green, detail: nil, writable: nil)
        case .check(let ok, let shown): return Look(label: ok ? "✓" : "✗ \(shown)", color: ok ? .green : .red, detail: nil, writable: nil)
        case .failure(let message): return Look(label: "?", color: .red, detail: message, writable: nil)
        case .graph(let graph): return Look(label: "📈 \(graph.label)", color: .blue, detail: "Toca para ver la gráfica", writable: nil)
        }
    }

    // MARK: Escribirlo con tu letra

    private func accept(_ item: Item, text: String) {
        let row = item.row
        // Lo que aceptas es la prueba de qué dice tu letra: de aquí aprende los caracteres.
        if let pairs = row.glyphs { HandwritingGlyphs.shared.learn(pairs, metrics: row.metrics) }

        guard let strokes = HandwritingGlyphs.shared.strokes(
            for: text, after: row.rect, metrics: row.metrics, pageSize: size, like: row.sample
        ) else {
            notice = (item.id, "No puedo escribir todavía «\(text)»: me faltan caracteres de tu letra o no cabe en la hoja.")
            return
        }
        notice = nil
        NotificationCenter.default.post(name: .appendInk, object: InkClaim(), userInfo: ["pageID": pageID, "strokes": strokes])
    }
}

// MARK: - Gráfica

/// Dibujo pequeño de y = f(x) con ejes y cuadrícula.
private struct GraphPanel: View {
    let graph: MathGraph

    private let width: CGFloat = 260
    private let height: CGFloat = 200

    var body: some View {
        let range = verticalRange()
        Canvas { context, canvasSize in
            let xs = -10.0...10.0
            func point(_ x: Double, _ y: Double) -> CGPoint {
                CGPoint(
                    x: (x - xs.lowerBound) / (xs.upperBound - xs.lowerBound) * canvasSize.width,
                    y: canvasSize.height - (y - range.lowerBound) / (range.upperBound - range.lowerBound) * canvasSize.height
                )
            }

            // Cuadrícula cada unidad en x y cada «paso» en y.
            var grid = Path()
            for x in stride(from: -10.0, through: 10.0, by: 2.0) {
                grid.move(to: point(x, range.lowerBound)); grid.addLine(to: point(x, range.upperBound))
            }
            let step = niceStep(range.upperBound - range.lowerBound)
            var y = (range.lowerBound / step).rounded(.up) * step
            while y <= range.upperBound {
                grid.move(to: point(xs.lowerBound, y)); grid.addLine(to: point(xs.upperBound, y))
                y += step
            }
            context.stroke(grid, with: .color(.gray.opacity(0.2)), lineWidth: 0.5)

            // Ejes.
            var axes = Path()
            if range.contains(0) { axes.move(to: point(xs.lowerBound, 0)); axes.addLine(to: point(xs.upperBound, 0)) }
            axes.move(to: point(0, range.lowerBound)); axes.addLine(to: point(0, range.upperBound))
            context.stroke(axes, with: .color(.gray), lineWidth: 1)

            // Curva (se corta donde no existe o se sale del cuadro).
            var curve = Path()
            var drawing = false
            for x in stride(from: xs.lowerBound, through: xs.upperBound, by: 0.1) {
                if let value = graph.sample(x), value.isFinite, value >= range.lowerBound - 1, value <= range.upperBound + 1 {
                    let p = point(x, value)
                    if drawing { curve.addLine(to: p) } else { curve.move(to: p); drawing = true }
                } else {
                    drawing = false
                }
            }
            context.stroke(curve, with: .color(.blue), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
        }
        .frame(width: width, height: height)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.blue.opacity(0.3)))
        .overlay(alignment: .bottomTrailing) {
            Text("x: −10 a 10 · y: \(MathText.format(range.lowerBound)) a \(MathText.format(range.upperBound))")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(4)
        }
    }

    /// Margen vertical que muestra la curva y, si se puede, el eje x.
    private func verticalRange() -> ClosedRange<Double> {
        let values = stride(from: -10.0, through: 10.0, by: 0.25).compactMap { graph.sample($0) }.filter(\.isFinite)
        guard var low = values.min(), var high = values.max() else { return -10...10 }
        // Si hay valores enormes (1/x, x³…) se recorta a lo razonable.
        low = max(low, -50); high = min(high, 50)
        if high - low < 1e-6 { low -= 1; high += 1 }
        let pad = (high - low) * 0.1
        low -= pad; high += pad
        // Mantén el origen a la vista si queda cerca.
        if low > 0, low < (high - low) { low = -pad }
        if high < 0, -high < (high - low) { high = pad }
        return low...high
    }

    private func niceStep(_ span: Double) -> Double {
        let raw = span / 6
        let magnitude = pow(10, floor(log10(raw)))
        for factor in [1.0, 2.0, 5.0, 10.0] where raw <= factor * magnitude { return factor * magnitude }
        return magnitude * 10
    }
}
