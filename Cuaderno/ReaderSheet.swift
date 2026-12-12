import SwiftUI
import Combine
import AVFoundation

/// Lector en voz alta: muestra todo el texto del cuaderno (escrito, a mano y de imágenes),
/// deja elegir dónde empezar y leer solo las palabras seleccionadas.
struct ReaderSheet: View {
    @EnvironmentObject private var reader: SpeechReader
    @EnvironmentObject private var searchIndex: SearchIndex
    @Environment(\.dismiss) private var dismiss

    let notebook: Notebook
    /// Hoja desde la que empezar a mostrar/leer (la que estás viendo).
    let startPageID: UUID
    /// Se avisa de la hoja que se está leyendo para que el cuaderno la muestre.
    @Binding var followReading: Bool

    @State private var scrollTarget: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                content
                Divider()
                controls
            }
            .navigationTitle("Leer en voz alta")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
            .task { await refresh() }
        }
        .presentationDetents([.medium, .large])
        // El cuaderno de detrás sigue siendo usable mientras suena.
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
    }

    // MARK: Texto

    @ViewBuilder
    private var content: some View {
        if reader.segments.isEmpty {
            ContentUnavailableView(
                "No hay texto que leer",
                systemImage: "text.badge.xmark",
                description: Text(indexing
                    ? "Todavía estoy leyendo tus cuadernos (lo escrito a mano y las imágenes). Vuelve en un momento."
                    : "Escribe con el teclado o a mano, o añade una imagen con texto, y aparecerá aquí.")
            )
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if indexing {
                            Label("Aún estoy leyendo lo escrito a mano y las imágenes; puede faltar texto.", systemImage: "hourglass")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Text("Toca una palabra para oírla, escrita a máquina o a mano. Para varias, mantén y arrastra: «Leer selección» o «Leer desde aquí».")
                            .font(.footnote)
                            .foregroundStyle(.secondary)

                        ForEach(Array(reader.segments.enumerated()), id: \.element.id) { index, segment in
                            if index == 0 || reader.segments[index - 1].pageID != segment.pageID {
                                Text("Hoja \(segment.pageNumber) · \(segment.sectionTitle)")
                                    .font(.headline)
                                    .padding(.top, index == 0 ? 0 : 10)
                            }
                            card(segment, index: index)
                                .id(segment.id)
                        }
                    }
                    .padding(16)
                }
                .onChange(of: reader.currentIndex) { _, index in
                    guard let index, reader.segments.indices.contains(index) else { return }
                    withAnimation { proxy.scrollTo(reader.segments[index].id, anchor: .center) }
                }
                .onAppear {
                    // Al abrir, se muestra la hoja que estabas viendo.
                    if let first = reader.segments.first(where: { $0.pageID == startPageID }) {
                        proxy.scrollTo(first.id, anchor: .top)
                    }
                }
            }
        }
    }

    private var indexing: Bool {
        if case .indexing = searchIndex.status { return true }
        return false
    }

    private func card(_ segment: SpeechSegment, index: Int) -> some View {
        let active = reader.currentIndex == index
        return HStack(alignment: .top, spacing: 10) {
            Button {
                reader.play(from: index)
            } label: {
                Image(systemName: active && reader.state == .speaking ? "speaker.wave.2.fill" : "play.circle")
                    .font(.title2)
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel("Leer desde aquí")

            VStack(alignment: .leading, spacing: 4) {
                Label(segment.source.label, systemImage: segment.source.symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SelectableText(
                    text: segment.text,
                    highlight: active ? reader.highlight : nil,
                    onReadWord: { reader.speakSelection($0) },
                    onReadSelection: { reader.speakSelection($0) },
                    onReadFromHere: { reader.play(from: index, offset: $0) }
                )
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(active ? Color.accentColor.opacity(0.12) : Color(.secondarySystemBackground))
        )
    }

    // MARK: Controles

    private var controls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 22) {
                Button { reader.previous() } label: { Image(systemName: "backward.fill") }
                    .disabled(reader.currentIndex == nil)
                Button { togglePlay() } label: {
                    Image(systemName: reader.state == .speaking ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 44))
                }
                .disabled(reader.segments.isEmpty)
                Button { reader.next() } label: { Image(systemName: "forward.fill") }
                    .disabled(reader.currentIndex == nil)
                Button { reader.stop() } label: { Image(systemName: "stop.fill") }
                    .disabled(!reader.isActive)
            }
            .font(.title2)

            HStack(spacing: 8) {
                Image(systemName: "tortoise")
                Slider(
                    value: Binding(get: { Double(reader.rate) }, set: { reader.rate = Float($0) }),
                    in: Double(AVSpeechUtteranceMinimumSpeechRate + 0.05)...Double(AVSpeechUtteranceMaximumSpeechRate * 0.7)
                )
                Image(systemName: "hare")
                voiceMenu
            }

            Toggle("Mostrar en el cuaderno la hoja que se lee", isOn: $followReading)
                .font(.subheadline)

            if reader.onlyBasicVoices {
                Label("Para una voz más natural, descarga una «Mejorada» o «Premium» en Ajustes › Accesibilidad › Leer y hablar (o Contenido leído) › Voces.", systemImage: "sparkles")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .background(.bar)
    }

    private var voiceMenu: some View {
        Menu {
            Picker("Voz", selection: Binding(
                get: { reader.availableVoices.contains { $0.identifier == reader.voiceID } ? reader.voiceID ?? "" : "" },
                set: { id in
                    reader.voiceID = id.isEmpty ? nil : id
                    // Parado, se escucha una muestra de la voz elegida.
                    if !reader.isActive, let voice = reader.availableVoices.first(where: { $0.identifier == id }) {
                        reader.speakSelection(voice.language.hasPrefix("en")
                            ? "This is how I sound reading your notebook."
                            : "Así sueno cuando leo tu cuaderno.")
                    }
                }
            )) {
                Text("Automática (la mejor instalada)").tag("")
                ForEach(reader.availableVoices, id: \.identifier) { voice in
                    Text("\(voice.name) (\(voice.language))\(voice.quality == .premium ? " · premium" : voice.quality == .enhanced ? " · mejorada" : "")")
                        .tag(voice.identifier)
                }
            }
        } label: {
            Label("Voz", systemImage: "person.wave.2")
                .labelStyle(.iconOnly)
        }
    }

    // MARK: Acciones

    private func togglePlay() {
        switch reader.state {
        case .speaking: reader.pause()
        case .paused: reader.resume()
        case .stopped:
            // Desde la hoja que estás viendo.
            let start = reader.segments.firstIndex { $0.pageID == startPageID } ?? 0
            reader.play(from: start)
        }
    }

    private func refresh() async {
        NotificationCenter.default.post(name: .flushInk, object: nil)
        await searchIndex.refreshNow(reading: notebook, current: startPageID)
        reader.load(searchIndex.speechSegments(for: notebook))
    }
}

// MARK: - Texto seleccionable

/// Texto de solo lectura que se puede seleccionar. Al seleccionar aparecen
/// «Leer selección» y «Leer desde aquí» en el menú de edición.
struct SelectableText: UIViewRepresentable {
    let text: String
    /// Tamaño de letra; nil = el del sistema.
    var fontSize: CGFloat? = nil
    var color: UIColor = .label
    /// Palabra que suena ahora, para resaltarla.
    let highlight: NSRange?
    /// Se toca una sola palabra: se lee al momento.
    let onReadWord: (String) -> Void
    let onReadSelection: (String) -> Void
    /// Recibe la posición (en caracteres) donde empieza la selección.
    let onReadFromHere: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = fontSize == nil
        view.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: fontSize.map { UIFont.systemFont(ofSize: $0) } ?? UIFont.preferredFont(forTextStyle: .body),
                .foregroundColor: color
            ]
        )
        if let highlight, NSMaxRange(highlight) <= attributed.length {
            attributed.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.55), range: highlight)
        }
        // Reasignar el texto quita la selección: solo se hace si algo cambió.
        if view.attributedText != attributed { view.attributedText = attributed }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 600
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: size.height)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: SelectableText?

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        /// Un toque sobre una palabra la lee (y la deja marcada).
        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let textView = gesture.view as? UITextView, textView.selectedRange.length == 0 else { return }
            let point = gesture.location(in: textView)
            guard let position = textView.closestPosition(to: point) else { return }
            let index = textView.offset(from: textView.beginningOfDocument, to: position)
            let text = textView.text as NSString
            guard text.length > 0 else { return }

            var found: NSRange?
            text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byWords) { _, range, _, stop in
                if index >= range.location && index <= NSMaxRange(range) { found = range; stop.pointee = true }
            }
            guard let range = found,
                  let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
                  let end = textView.position(from: start, offset: range.length),
                  let textRange = textView.textRange(from: start, to: end),
                  textView.firstRect(for: textRange).insetBy(dx: -8, dy: -8).contains(point) else { return }

            textView.selectedRange = range
            parent?.onReadWord(text.substring(with: range))
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0 else { return UIMenu(children: suggestedActions) }
            let selected = (textView.text as NSString).substring(with: range)
            let read = UIAction(title: "Leer selección", image: UIImage(systemName: "speaker.wave.2")) { [weak self] _ in
                self?.parent?.onReadSelection(selected)
            }
            let from = UIAction(title: "Leer desde aquí", image: UIImage(systemName: "play")) { [weak self] _ in
                self?.parent?.onReadFromHere(range.location)
            }
            return UIMenu(children: [read, from] + suggestedActions)
        }
    }
}
