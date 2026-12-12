import SwiftUI

// MARK: - Leer palabras directamente sobre la hoja

/// Acción para leer un texto en voz alta; la pone el editor. Es un cierre (no el lector entero)
/// para que las hojas no se redibujen mientras suena.
private struct SpeakTextKey: EnvironmentKey {
    static let defaultValue: (String) -> Void = { _ in }
}

/// Idioma del cuaderno abierto (nil = automático); lo pone el editor.
private struct NotebookLanguageKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var notebookLanguage: String? {
        get { self[NotebookLanguageKey.self] }
        set { self[NotebookLanguageKey.self] = newValue }
    }

    var speakText: (String) -> Void {
        get { self[SpeakTextKey.self] }
        set { self[SpeakTextKey.self] = newValue }
    }
}

/// Palabras de imágenes ya reconocidas, para no repetir el OCR cada vez.
@MainActor
enum ListenCache {
    static var template: [String: [HandwritingRecognizer.Word]] = [:]
}

/// Una palabra reconocida en la hoja y su caja, en puntos de la hoja.
struct ListenWord: Identifiable {
    let id = UUID()
    let text: String
    let rect: CGRect
}

/// Palabras de una misma fuente (tinta o imagen), en orden de lectura.
struct ListenGroup {
    let source: SearchHit.Source
    let words: [ListenWord]
}

/// Cuadro de texto en modo «Escuchar»: seleccionable y con la palabra que suena marcada.
struct ListenTextBox: View {
    @EnvironmentObject private var reader: SpeechReader
    @Environment(\.speakText) private var speak
    let pageID: UUID
    let box: TextBox

    private var highlight: NSRange? {
        guard let segment = reader.currentSegment,
              segment.id == "\(pageID.uuidString)-box-\(box.id.uuidString)",
              let spoken = reader.highlight else { return nil }
        // El segmento va sin espacios al principio: se recoloca dentro del texto original.
        let base = (box.text as NSString).range(of: segment.text)
        return NSRange(location: spoken.location + (base.location == NSNotFound ? 0 : base.location), length: spoken.length)
    }

    var body: some View {
        let length = (box.text as NSString).length
        SelectableText(
            text: box.text,
            fontSize: CGFloat(box.fontSize),
            color: .black,
            highlight: highlight,
            onReadWord: { speak($0) },
            onReadSelection: { speak($0) },
            onReadFromHere: { speak((box.text as NSString).substring(from: min($0, length))) }
        )
        .padding(6)
        .frame(width: box.width, alignment: .topLeading)
        .offset(x: box.x, y: box.y)
    }
}

/// Capa del modo «Escuchar»: marca las palabras de la tinta y de las imágenes.
/// Un toque lee una palabra; mantener y arrastrar lee varias seguidas.
struct ListenWordsLayer: View {
    /// Cada grupo (tinta, imagen) va en orden de lectura; la selección no cruza grupos.
    let pageID: UUID
    let groups: [ListenGroup]
    let size: CGSize

    @EnvironmentObject private var reader: SpeechReader
    @Environment(\.speakText) private var speak
    @State private var selected: Set<UUID> = []
    @State private var anchor: (group: Int, index: Int)?

    /// Palabra de la hoja que suena ahora. Las palabras de la hoja y las del texto leído salen del
    /// mismo reconocimiento, así que la n-ésima palabra del texto es la n-ésima de la capa.
    private var spokenID: UUID? {
        guard let segment = reader.currentSegment, segment.pageID == pageID,
              segment.source != .typed, let spoken = reader.highlight,
              let group = groups.first(where: { $0.source == segment.source }) else { return nil }
        let text = segment.text as NSString
        let end = min(spoken.location, text.length)
        var before = 0
        text.enumerateSubstrings(in: NSRange(location: 0, length: end), options: .byWords) { _, _, _, _ in before += 1 }
        guard group.words.indices.contains(before) else { return nil }
        let word = group.words[before]
        // Si no coincide la palabra, el reconocimiento ha cambiado: mejor no marcar nada que marcar mal.
        let expected = text.substring(with: NSRange(location: spoken.location, length: min(spoken.length, text.length - spoken.location)))
        return word.text.caseInsensitiveCompare(expected.trimmingCharacters(in: .punctuationCharacters)) == .orderedSame ? word.id : nil
    }

    var body: some View {
        let spokenID = spokenID
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(groups.indices, id: \.self) { g in
                ForEach(groups[g].words) { word in
                    RoundedRectangle(cornerRadius: 4)
                        .fill(word.id == spokenID ? Color.orange.opacity(0.6)
                              : selected.contains(word.id) ? Color.yellow.opacity(0.55) : Color.blue.opacity(0.07))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.blue.opacity(selected.contains(word.id) ? 0.0 : 0.25), lineWidth: 1)
                        )
                        .frame(width: word.rect.width + 4, height: word.rect.height + 4)
                        .offset(x: word.rect.minX - 2, y: word.rect.minY - 2)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .gesture(
            LongPressGesture(minimumDuration: 0.3)
                .sequenced(before: DragGesture(minimumDistance: 0))
                .onChanged { value in
                    guard case .second(true, let drag?) = value else { return }
                    extend(to: drag.location)
                }
                .onEnded { value in
                    guard case .second(true, let drag?) = value else { return }
                    extend(to: drag.location)
                    finishSelection()
                }
        )
        .simultaneousGesture(
            SpatialTapGesture().onEnded { value in
                guard let hit = word(at: value.location) else { return }
                let tapped = groups[hit.group].words[hit.index]
                selected = [tapped.id]
                speak(tapped.text)
                clearSoon()
            }
        )
    }

    private func word(at point: CGPoint) -> (group: Int, index: Int)? {
        var best: (group: Int, index: Int, distance: CGFloat)?
        for g in groups.indices {
            for i in groups[g].words.indices {
                let rect = groups[g].words[i].rect.insetBy(dx: -8, dy: -8)
                guard rect.contains(point) else { continue }
                let d = hypot(rect.midX - point.x, rect.midY - point.y)
                if best == nil || d < best!.distance { best = (g, i, d) }
            }
        }
        return best.map { ($0.group, $0.index) }
    }

    private func extend(to point: CGPoint) {
        if anchor == nil {
            guard let hit = word(at: point) else { return }
            anchor = hit
        }
        guard let anchor else { return }
        let words = groups[anchor.group].words
        // Si el dedo sale de las palabras, se conserva lo seleccionado hasta ahora.
        guard let current = word(at: point), current.group == anchor.group else { return }
        let range = min(anchor.index, current.index)...max(anchor.index, current.index)
        selected = Set(words[range].map(\.id))
    }

    private func finishSelection() {
        defer { anchor = nil }
        guard let anchor else { return }
        let text = groups[anchor.group].words
            .filter { selected.contains($0.id) }
            .map(\.text)
            .joined(separator: " ")
        if !text.isEmpty { speak(text) }
        clearSoon()
    }

    private func clearSoon() {
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            selected = []
        }
    }
}
