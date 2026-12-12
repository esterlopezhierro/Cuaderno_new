import Foundation
import CoreGraphics

/// Geometría de una fila de operaciones escrita a mano. Solo usa Foundation y CoreGraphics (se prueba con `swiftc`).
///
/// Vision no da la posición de cada carácter manuscrito (todas las letras de una palabra comparten caja)
/// y lee un exponente pequeño y elevado como una cifra más («4x²» → «4x2») o incluso como «=». Por eso los
/// exponentes se buscan en los trazos: se agrupan en caracteres y se miran tamaños y alturas.
enum MathInkLayout {

    /// Medidas de la fila: altura típica de un carácter y línea base (en coordenadas de la hoja, y hacia abajo).
    struct Metrics: Equatable {
        var unit: CGFloat
        var baseline: CGFloat
    }

    // MARK: Caracteres

    /// Agrupa los trazos (por su caja) en caracteres, de izquierda a derecha. Van juntos los trazos que se
    /// solapan en horizontal («=», «+», «4», «x»), salvo un trazo pequeño y elevado a la derecha de otro
    /// grande: es un exponente pegado a su base.
    static func clusters(_ boxes: [CGRect]) -> [[Int]] {
        guard !boxes.isEmpty else { return [] }
        let reference = referenceHeight(boxes)
        let order = boxes.indices.sorted { boxes[$0].minX < boxes[$1].minX }

        var groups: [[Int]] = []
        var unions: [CGRect] = []
        for index in order {
            let box = boxes[index]
            // Se mira el último grupo y el anterior (un trazo puede empezar algo a la izquierda).
            var target: Int?
            for g in stride(from: unions.count - 1, through: max(0, unions.count - 2), by: -1) {
                if belongTogether(box, unions[g], reference: reference) { target = g; break }
            }
            if let g = target {
                groups[g].append(index)
                unions[g] = unions[g].union(box)
            } else {
                groups.append([index])
                unions.append(box)
            }
        }
        return groups
    }

    private static func belongTogether(_ a: CGRect, _ b: CGRect, reference: CGFloat) -> Bool {
        let overlap = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        let narrow = max(min(a.width, b.width), 1)
        guard overlap >= 0.3 * narrow else { return false }
        // Exponente pegado: no se une a su base.
        let (small, big) = a.height < b.height ? (a, b) : (b, a)
        // El exponente suele medir casi lo mismo que una minúscula («x²»): manda la posición.
        let isExponent = big.height > 0.5 * reference
            && small.height > 0.25 * reference
            && small.height <= 0.9 * big.height
            && small.maxY < big.midY + 0.1 * big.height
            && small.midX > big.midX
        return !isExponent
    }

    /// Altura de un carácter normal: mediana de los que no son rayas ni puntos.
    static func referenceHeight(_ boxes: [CGRect]) -> CGFloat {
        let tallest = boxes.map(\.height).max() ?? 0
        let heights = boxes.map(\.height).filter { $0 >= 0.3 * tallest }.sorted()
        guard !heights.isEmpty else { return max(tallest, 1) }
        return max(heights[heights.count / 2], 1)
    }

    // MARK: Exponentes

    /// Grupos de caracteres seguidos que van pequeños y elevados respecto al carácter anterior.
    /// Recibe la caja de cada carácter (en orden) y devuelve rangos de índices.
    static func exponentGroups(_ boxes: [CGRect]) -> [ClosedRange<Int>] {
        guard boxes.count > 1 else { return [] }
        let reference = referenceHeight(boxes)
        func thin(_ b: CGRect) -> Bool { b.height < 0.25 * reference }
        func raised(_ b: CGRect, over base: CGRect) -> Bool {
            // Lo decisivo es que quede por encima de la mitad de su base; de tamaño basta con
            // que no sea mayor que ella (un 2 pequeño mide casi lo que una x minúscula).
            !thin(b)
                && b.height <= 0.9 * max(base.height, reference)
                && b.maxY < base.midY + 0.12 * base.height
                && b.midY < base.midY - 0.15 * base.height
        }

        var flags = Array(repeating: false, count: boxes.count)
        var base: CGRect?
        for i in boxes.indices {
            let box = boxes[i]
            if let b = base {
                if raised(box, over: b) { flags[i] = true; continue }
                // Exponente negativo: una raya elevada seguida de una cifra elevada.
                if thin(box), box.midY < b.midY, i + 1 < boxes.count, raised(boxes[i + 1], over: b) {
                    flags[i] = true
                    continue
                }
            }
            // Solo un carácter de verdad (no una raya) sirve de base.
            if !thin(box), box.height >= 0.5 * reference { base = box }
        }

        var groups: [ClosedRange<Int>] = []
        var start: Int?
        for i in flags.indices {
            if flags[i], start == nil { start = i }
            if !flags[i], let s = start { groups.append(s...(i - 1)); start = nil }
        }
        if let s = start { groups.append(s...(flags.count - 1)) }
        return groups
    }

    /// Altura y línea base de la fila, sin contar exponentes ni rayas.
    static func metrics(_ boxes: [CGRect], exponents: [ClosedRange<Int>]) -> Metrics {
        let reference = referenceHeight(boxes)
        let body = boxes.indices
            .filter { i in !exponents.contains { $0.contains(i) } && boxes[i].height >= 0.5 * reference }
            .map { boxes[$0] }
        guard !body.isEmpty else {
            let all = boxes.reduce(CGRect.null) { $0.union($1) }
            return Metrics(unit: max(all.height, 1), baseline: all.maxY)
        }
        let heights = body.map(\.height).sorted()
        let bottoms = body.map(\.maxY).sorted()
        return Metrics(unit: heights[heights.count / 2], baseline: bottoms[bottoms.count / 2])
    }

    // MARK: Texto final

    /// Une la lectura de la fila con los exponentes ya «bajados» a tamaño normal (`full`) y las
    /// lecturas sin cada exponente (`withouts[k]`, nil si no se pudo leer). Lo que aparece de más en
    /// `full` es el exponente y se marca con «^(…)». Si alguna comparación falla pero hay tantas letras
    /// como caracteres (`characterCount`), se usa la posición del carácter.
    static func compose(
        full: String,
        withouts: [String?],
        groups: [ClosedRange<Int>],
        characterCount: Int
    ) -> String {
        let f = Array(MathText.latinize(full).filter { !$0.isWhitespace })
        var ranges: [Range<Int>] = []
        for (k, group) in groups.enumerated() {
            if k < withouts.count, let w = withouts[k],
               let r = insertion(full: f, without: Array(MathText.latinize(w).filter { !$0.isWhitespace })),
               plausible(f[r]) {
                ranges.append(r)
            } else if f.count == characterCount, group.upperBound < f.count, plausible(f[group]) {
                ranges.append(group.lowerBound..<(group.upperBound + 1))
            }
        }
        // De derecha a izquierda, sin solapes.
        var out = f
        var lastStart = Int.max
        for r in ranges.sorted(by: { $0.lowerBound > $1.lowerBound }) where r.upperBound <= lastStart {
            let piece = String(out[r])
            if ["o", "O", "0", "°", "º"].contains(piece) {
                out.replaceSubrange(r, with: ["°"])       // grados: sen(30°)
            } else {
                out.replaceSubrange(r, with: Array("^(\(piece))"))
            }
            lastStart = r.lowerBound
        }
        return String(out)
    }

    /// Lo que hay en `full` y no en `without`, si es exactamente un trozo insertado.
    static func insertion(full f: [Character], without w: [Character]) -> Range<Int>? {
        guard f.count > w.count else { return nil }
        func same(_ a: Character, _ b: Character) -> Bool { a.lowercased() == b.lowercased() }
        var prefix = 0
        while prefix < w.count, same(f[prefix], w[prefix]) { prefix += 1 }
        var suffix = 0
        while suffix < w.count - prefix, same(f[f.count - 1 - suffix], w[w.count - 1 - suffix]) { suffix += 1 }
        guard prefix + suffix == w.count else { return nil }
        return prefix..<(f.count - suffix)
    }

    private static func plausible(_ piece: ArraySlice<Character>) -> Bool {
        !piece.isEmpty && piece.count <= 4
            && piece.allSatisfy { $0.isNumber || $0.isLetter || $0 == "-" || $0 == "°" || $0 == "º" }
    }
}
