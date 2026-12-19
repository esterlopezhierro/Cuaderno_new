import SwiftUI
import PencilKit
import Combine

// MARK: - Zona de la hoja con scroll y zoom

struct PageStageView: View {
    /// Todas las hojas de la pestaña actual, en orden.
    let pages: [NotePage]
    let layout: PageLayout
    /// Hoja actual (en vista de libro, cualquiera de las dos de la pareja).
    let currentPageID: UUID
    /// Se llama con la primera hoja de la fila que queda a la vista al hacer scroll.
    let onVisiblePage: (UUID) -> Void
    let pageSize: CGSize
    let mode: EditorMode
    let zoom: ZoomLevel
    /// Zoom libre (pellizco). Si es nil se usa `zoom`.
    @Binding var customScale: CGFloat?
    let tools: DrawingTools

    @State private var offset: CGPoint = .zero
    @State private var scrollPosition = ScrollPosition()
    @State private var pinch: PinchState?
    /// Factor de zoom en vivo durante el pellizco (1 = ninguno). Se aplica como transformación
    /// visual, sin recalcular la maquetación, y al soltar se convierte en la escala real.
    @State private var liveZoom: CGFloat = 1
    @State private var skipNextScaleScroll = false
    /// Mientras sea futuro, los cambios de desplazamiento no cambian la hoja actual
    /// (los provocamos nosotros: zoom, saltos desde el panel…).
    @State private var quietUntil = Date.distantPast

    private struct PinchState {
        let scale: CGFloat
        let offset: CGPoint
        /// Punto del pellizco en la zona visible.
        let anchor: CGPoint
    }

    /// Medidas de todo el contenido. Márgenes, huecos y hojas crecen a la vez con el zoom,
    /// así el desplazamiento se puede recalcular exactamente para mantener fijo el punto del pellizco.
    private struct Metrics {
        let scale: CGFloat
        let totalWidth: CGFloat   // ancho de una fila a escala 1
        let pad: CGFloat
        let gap: CGFloat
        let rowHeight: CGFloat
        var step: CGFloat { rowHeight + gap }
        /// Ancho del contenido (con márgenes) a esta escala.
        var innerWidth: CGFloat { scale * (totalWidth + 2 * Self.basePadding) }
        static let basePadding: CGFloat = 24
    }

    private func metrics(scale: CGFloat) -> Metrics {
        Metrics(
            scale: scale,
            totalWidth: pageSize.width * CGFloat(layout == .double ? 2 : 1),
            pad: Metrics.basePadding * scale,
            gap: Metrics.basePadding * scale,
            rowHeight: pageSize.height * scale
        )
    }

    private func fitScale(width: CGFloat) -> CGFloat {
        let total = pageSize.width * CGFloat(layout == .double ? 2 : 1)
        return min(1, max(0.3, width / (total + 2 * Metrics.basePadding)))
    }

    /// Filas de hojas: una por fila, o parejas (con las portadas solas).
    private var rows: [[NotePage]] { layout.rows(pages) }

    private var slots: Int { layout == .double ? 2 : 1 }

    private func rowIndex(containing pageID: UUID) -> Int? {
        rows.firstIndex { $0.contains { $0.id == pageID } }
    }

    var body: some View {
        GeometryReader { geo in
            let scale = customScale ?? zoom.factor ?? fitScale(width: geo.size.width)
            let m = metrics(scale: scale)
            ZStack {
                Color(.systemGray5)
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(spacing: m.gap) {
                        ForEach(rows, id: \.first!.id) { row in
                            rowView(row, metrics: m)
                        }
                    }
                    .padding(m.pad)
                    .frame(minWidth: geo.size.width)
                    // Ajusta el scroll del sistema: solo se mueve con el dedo y pellizca con el dedo.
                    .background(
                        FingerScrollSetup(
                            onPinchBegan: { anchor in
                                pinch = PinchState(scale: scale, offset: offset, anchor: anchor)
                                quietUntil = Date().addingTimeInterval(1)
                            },
                            onPinchChanged: { magnification in
                                guard let start = pinch else { return }
                                quietUntil = Date().addingTimeInterval(1)
                                liveZoom = clampedFactor(magnification, from: start.scale)
                            },
                            onPinchEnded: { magnification in
                                endPinch(magnification, viewport: geo.size)
                            }
                        )
                    )
                }
                // La hoja no rebota ni se balancea si ya cabe entera.
                .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: CGPoint.self) { $0.contentOffset } action: { _, new in
                    offset = new
                    reportVisibleRow(metrics: m, viewport: geo.size)
                }
                // Durante el pellizco solo se transforma la imagen: es fluido y el punto
                // que tocas se queda bajo los dedos.
                .scaleEffect(liveZoom, anchor: liveAnchor(in: geo.size))
            }
            .clipped()
            // Zoom desde el menú: nos quedamos en la hoja actual.
            .onChange(of: scale) { _, _ in
                if skipNextScaleScroll { skipNextScaleScroll = false; return }
                guard pinch == nil else { return }
                scrollToCurrentRow(metrics: metrics(scale: scale))
            }
            .onAppear { scrollToCurrentRow(metrics: m) }
            // Cambio de hoja desde fuera (panel, flechas): saltamos a ella.
            .onChange(of: currentPageID) { _, id in
                guard let index = rowIndex(containing: id),
                      index != topRowIndex(metrics: m, viewport: geo.size) else { return }
                scrollToRow(index, metrics: m)
            }
        }
    }

    private func endPinch(_ magnification: CGFloat, viewport: CGSize) {
        guard let start = pinch else { return }
        let newScale = start.scale * clampedFactor(magnification, from: start.scale)
        let target = anchoredOffset(start, newScale: newScale, viewport: viewport)
        quietUntil = Date().addingTimeInterval(1)
        skipNextScaleScroll = newScale != (customScale ?? start.scale)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            customScale = newScale
            liveZoom = 1
            pinch = nil
        }
        // Una vez con la nueva maquetación (el contenido ya mide lo que toca).
        scrollPosition.scrollTo(x: target.x, y: target.y)
        DispatchQueue.main.async {
            scrollPosition.scrollTo(x: target.x, y: target.y)
        }
    }

    /// Mantiene la escala final entre 25 % y 300 %.
    private func clampedFactor(_ magnification: CGFloat, from base: CGFloat) -> CGFloat {
        min(3, max(0.25, base * magnification)) / base
    }

    private func liveAnchor(in size: CGSize) -> UnitPoint {
        guard let pinch, size.width > 0, size.height > 0 else { return .center }
        return UnitPoint(x: pinch.anchor.x / size.width, y: pinch.anchor.y / size.height)
    }

    // MARK: Desplazamiento

    /// Desplazamiento que deja bajo el mismo punto de la pantalla lo que había bajo los dedos al empezar.
    private func anchoredOffset(_ start: PinchState, newScale: CGFloat, viewport: CGSize) -> CGPoint {
        let m0 = metrics(scale: start.scale)
        let m1 = metrics(scale: newScale)
        // Si el contenido es más estrecho que la pantalla, queda centrado: hay margen a los lados.
        let side0 = max(0, (viewport.width - m0.innerWidth) / 2)
        let side1 = max(0, (viewport.width - m1.innerWidth) / 2)
        // Posición del punto en "unidades de hoja" (independiente del zoom).
        let u = (start.offset.x + start.anchor.x - side0) / start.scale
        let v = (start.offset.y + start.anchor.y) / start.scale

        let x = u * newScale + side1 - start.anchor.x
        let y = v * newScale - start.anchor.y
        return CGPoint(
            x: min(max(0, x), max(0, m1.innerWidth - viewport.width)),
            y: max(0, y)
        )
    }

    private func scrollToRow(_ index: Int, metrics m: Metrics) {
        quietUntil = Date().addingTimeInterval(0.5)
        scrollPosition.scrollTo(y: CGFloat(index) * m.step)
    }

    private func scrollToCurrentRow(metrics m: Metrics) {
        guard let index = rowIndex(containing: currentPageID) else { return }
        scrollToRow(index, metrics: m)
    }

    /// Fila que queda arriba en la zona visible.
    private func topRowIndex(metrics m: Metrics, viewport: CGSize) -> Int {
        let count = rows.count
        guard count > 0 else { return 0 }
        let contentHeight = 2 * m.pad + CGFloat(count) * m.rowHeight + CGFloat(count - 1) * m.gap
        // Abajo del todo, la última fila (aunque no llegue a quedar arriba).
        if contentHeight > viewport.height, offset.y >= contentHeight - viewport.height - 2 { return count - 1 }
        let index = Int(floor((offset.y + viewport.height * 0.2 - m.pad) / m.step))
        return min(count - 1, max(0, index))
    }

    private func reportVisibleRow(metrics m: Metrics, viewport: CGSize) {
        guard pinch == nil, Date() > quietUntil, !rows.isEmpty else { return }
        let index = topRowIndex(metrics: m, viewport: viewport)
        guard let first = rows[index].first, rowIndex(containing: currentPageID) != index else { return }
        onVisiblePage(first.id)
    }

    // MARK: Fila

    private func rowView(_ row: [NotePage], metrics m: Metrics) -> some View {
        let isCover = slots == 2 && row.count == 1 && row[0].isCover
        let width = pageSize.width * m.scale
        return HStack(spacing: 0) {
            // Las portadas se centran en el ancho de la vista de libro.
            if isCover { Color.clear.frame(width: width / 2, height: m.rowHeight) }
            ForEach(row) { page in
                PageView(
                    page: page,
                    pageSize: pageSize,
                    scale: m.scale,
                    mode: mode,
                    tools: tools
                )
                .id(page.id)
            }
            if isCover {
                Color.clear.frame(width: width / 2, height: m.rowHeight)
            } else if row.count < slots {
                Color(.systemGray6)
                    .frame(width: width, height: m.rowHeight)
            }
        }
        // Sombra suave en el lomo cuando se ven dos hojas.
        .overlay {
            if slots == 2 && !isCover {
                LinearGradient(
                    colors: [.clear, .black.opacity(0.18), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 24 * m.scale)
                .allowsHitTesting(false)
            }
        }
        .shadow(color: .black.opacity(0.25), radius: 8 * m.scale, y: 2 * m.scale)
        .frame(width: m.totalWidth * m.scale, height: m.rowHeight, alignment: .topLeading)
    }
}

// MARK: - La hoja

/// Una hoja, de abajo arriba: papel blanco → plantilla → tinta (Apple Pencil) → cuadros de texto.
struct PageView: View {
    @EnvironmentObject private var store: LibraryStore

    let page: NotePage
    let pageSize: CGSize
    /// Zoom con el que se ve la hoja.
    let scale: CGFloat
    let mode: EditorMode
    let tools: DrawingTools

    @FocusState private var focusedBox: UUID?
    /// Imagen que se está arrastrando o redimensionando.
    @State private var liveMedia: MediaItem?
    @State private var playing: MediaItem?
    @Environment(\.speakText) private var speak
    @Environment(\.notebookLanguage) private var language
    @AppStorage("mathMode") private var mathOn = false
    /// Palabras tocables en el modo «Escuchar»: tinta reconocida e imagen de plantilla.
    @State private var listenWords: [ListenGroup] = []

    var body: some View {
        // El lienzo del lápiz NO se escala con `scaleEffect`: eso descuadraba la zona que
        // responde al lápiz. Mide lo que se ve y hace el zoom por dentro; el resto de capas sí se escala.
        ZStack(alignment: .topLeading) {
            scaled {
                ZStack(alignment: .topLeading) {
                    Color.white

                    if let name = page.templateFile, let image = store.templateImage(name) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: pageSize.width, height: pageSize.height)
                            .clipped()
                    }

                    // Agenda: eventos del calendario escritos en su casilla.
                    if let info = page.agenda, info.side != .cover {
                        AgendaEventsLayer(page: page, info: info, pageSize: pageSize)
                    }

                    MediaImagesLayer(
                        items: page.mediaItems.map { $0.id == liveMedia?.id ? liveMedia! : $0 },
                        size: pageSize
                    )
                }
            }
            .allowsHitTesting(false)

            InkCanvas(
                pageID: page.id,
                size: pageSize,
                isActive: mode == .pencil,
                tools: tools,
                loadDrawing: { store.loadDrawing(page.id) },
                onChange: { store.saveDrawing($0, pageID: page.id) }
            )
            .frame(width: pageSize.width * scale, height: pageSize.height * scale)

            scaled {
                ZStack(alignment: .topLeading) {
                    if mathOn {
                        MathResultsLayer(
                            pageID: page.id,
                            size: pageSize,
                            revision: store.revisions[page.id] ?? 0,
                            loadDrawing: { store.loadDrawing(page.id) }
                        )
                    }

                    if mode == .listen {
                        ListenWordsLayer(pageID: page.id, groups: listenWords, size: pageSize)
                    }

                    textLayer

                    if mode != .text {
                        MediaPlayLayer(items: page.mediaItems, size: pageSize) { playing = $0 }
                    }

                    // Agenda: cuadradito «+» junto a lo escrito en cada casilla.
                    if let info = page.agenda, info.side != .cover {
                        AgendaMarkersLayer(page: page, info: info, pageSize: pageSize)
                    }
                }
            }
        }
        .frame(width: pageSize.width * scale, height: pageSize.height * scale, alignment: .topLeading)
        .clipped()
        .fullScreenCover(item: $playing) { VideoSheet(url: store.mediaURL($0.file)) }
        .task(id: ListenKey(listening: mode == .listen, revision: store.revisions[page.id] ?? 0, template: page.templateFile, language: language)) {
            guard mode == .listen else { return }
            listenWords = await loadListenWords()
        }
        // La hoja es siempre blanca: forzamos modo claro para que el texto no se invierta.
        .environment(\.colorScheme, .light)
        .onChange(of: mode) { _, newMode in
            if newMode == .pencil { focusedBox = nil }
        }
        .onChange(of: focusedBox) { oldValue, _ in
            // Al salir de un cuadro de texto vacío, se elimina.
            if let oldValue { store.removeTextBoxIfEmpty(page: page.id, box: oldValue) }
        }
    }

    /// Una capa maquetada a tamaño de hoja y mostrada con el zoom actual.
    private func scaled<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
            .clipped()
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: pageSize.width * scale, height: pageSize.height * scale, alignment: .topLeading)
    }

    private var textLayer: some View {
        ZStack(alignment: .topLeading) {
            if mode == .text {
                // Toca en cualquier hueco para crear un cuadro de texto nuevo.
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture().onEnded { value in
                            if focusedBox != nil {
                                focusedBox = nil
                            } else {
                                addBox(at: value.location)
                            }
                        }
                    )
            }

            // Debajo de los cuadros de texto, para poder escribir sobre una imagen.
            if mode == .text {
                ForEach(page.mediaItems) { item in
                    MediaEditor(
                        item: item,
                        pageSize: pageSize,
                        live: $liveMedia,
                        onCommit: { store.updateMedia($0, page: page.id) },
                        onDelete: { store.removeMedia(item.id, page: page.id) },
                        onPlay: { playing = item }
                    )
                }
            }

            ForEach(page.textBoxes) { box in
                if mode == .listen {
                    ListenTextBox(pageID: page.id, box: box)
                } else {
                TextBoxView(
                    box: box,
                    pageSize: pageSize,
                    isEditable: mode == .text,
                    focus: $focusedBox,
                    onText: { text in
                        store.updateTextBox(page: page.id, box: box.id) { $0.text = text }
                    },
                    onMove: { x, y in
                        store.updateTextBox(page: page.id, box: box.id) {
                            $0.x = Double(x)
                            $0.y = Double(y)
                        }
                    },
                    onFontSize: { size in
                        store.updateTextBox(page: page.id, box: box.id) { $0.fontSize = size }
                    },
                    onWidth: { width in
                        store.updateTextBox(page: page.id, box: box.id) { $0.width = width }
                    },
                    onDelete: {
                        focusedBox = nil
                        store.removeTextBox(page: page.id, box: box.id)
                    }
                )
                }
            }
        }
        .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
        .coordinateSpace(.named("page"))
        .allowsHitTesting(mode != .pencil)
    }

    private struct ListenKey: Hashable {
        let listening: Bool
        let revision: Int
        let template: String?
        let language: String?
    }

    /// Palabras de la tinta y de la imagen de plantilla, ya en coordenadas de la hoja.
    private func loadListenWords() async -> [ListenGroup] {
        var groups: [ListenGroup] = []
        let ink = await HandwritingRecognizer.words(store.loadDrawing(page.id), language: language)
        if !ink.isEmpty { groups.append(ListenGroup(source: .handwriting, words: ink.map { ListenWord(text: $0.text, rect: $0.rect) })) }

        if let name = page.templateFile, let image = store.templateImage(name), let cg = image.cgImage {
            let words: [HandwritingRecognizer.Word]
            let key = "\(name)|\(language ?? "")"
            if let cached = ListenCache.template[key] {
                words = cached
            } else {
                words = await HandwritingRecognizer.words(cgImage: cg, language: language)
                ListenCache.template[key] = words
            }
            // La plantilla se pinta «scaledToFill» y centrada.
            let iw = CGFloat(cg.width), ih = CGFloat(cg.height)
            let scale = max(pageSize.width / iw, pageSize.height / ih)
            let ox = (pageSize.width - iw * scale) / 2
            let oy = (pageSize.height - ih * scale) / 2
            let mapped = words.map { w in
                ListenWord(text: w.text, rect: CGRect(
                    x: ox + w.rect.minX * iw * scale,
                    y: oy + w.rect.minY * ih * scale,
                    width: w.rect.width * iw * scale,
                    height: w.rect.height * ih * scale
                ))
            }
            if !mapped.isEmpty { groups.append(ListenGroup(source: .image, words: mapped)) }
        }
        return groups
    }

    private func addBox(at point: CGPoint) {
        let x = min(max(point.x - 6, 8), max(8, pageSize.width - 140))
        let y = min(max(point.y - 16, 8), max(8, pageSize.height - 60))
        let id = store.addTextBox(page: page.id, x: x, y: y, pageWidth: pageSize.width)
        Task {
            // Esperamos un instante a que exista el campo antes de darle el foco.
            try? await Task.sleep(nanoseconds: 120_000_000)
            focusedBox = id
        }
    }
}

// MARK: - Cuadro de texto

struct TextBoxView: View {
    let box: TextBox
    let pageSize: CGSize
    let isEditable: Bool
    var focus: FocusState<UUID?>.Binding
    let onText: (String) -> Void
    let onMove: (CGFloat, CGFloat) -> Void
    let onFontSize: (Double) -> Void
    let onWidth: (Double) -> Void
    let onDelete: () -> Void

    @State private var dragOffset: CGSize = .zero

    private var isFocused: Bool { focus.wrappedValue == box.id }
    private var controlsAbove: Bool { box.y > 56 }

    var body: some View {
        TextField(
            "Escribe aquí…",
            text: Binding(get: { box.text }, set: { onText($0) }),
            axis: .vertical
        )
        .font(.system(size: box.fontSize))
        .foregroundStyle(Color.black)
        .tint(.blue)
        .lineLimit(1...500)
        .focused(focus, equals: box.id)
        .padding(6)
        .frame(width: box.width, alignment: .topLeading)
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(
                    isEditable ? Color.blue.opacity(isFocused ? 0.85 : 0.3) : Color.clear,
                    style: StrokeStyle(lineWidth: 1, dash: isFocused ? [] : [4, 3])
                )
        )
        .overlay(alignment: controlsAbove ? .topLeading : .bottomLeading) {
            if isEditable && isFocused {
                controls
                    .fixedSize()
                    .offset(y: controlsAbove ? -46 : 46)
            }
        }
        .offset(x: CGFloat(box.x) + dragOffset.width, y: CGFloat(box.y) + dragOffset.height)
    }

    private var controls: some View {
        HStack(spacing: 2) {
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                .frame(width: 40, height: 34)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("page"))
                        .onChanged { dragOffset = $0.translation }
                        .onEnded { value in
                            let nx = clamp(CGFloat(box.x) + value.translation.width, 0, pageSize.width - 60)
                            let ny = clamp(CGFloat(box.y) + value.translation.height, 0, pageSize.height - 40)
                            onMove(nx, ny)
                            dragOffset = .zero
                        }
                )

            Divider().frame(height: 20)
            controlButton("textformat.size.smaller") { onFontSize(max(10, box.fontSize - 2)) }
            controlButton("textformat.size.larger") { onFontSize(min(96, box.fontSize + 2)) }
            Divider().frame(height: 20)
            controlButton("rectangle.arrowtriangle.2.inward") { onWidth(max(100, box.width - 40)) }
            controlButton("rectangle.arrowtriangle.2.outward") {
                onWidth(min(Double(pageSize.width) - box.x - 8, box.width + 40))
            }
            Divider().frame(height: 20)
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")
                    .frame(width: 40, height: 34)
            }
        }
        .padding(.horizontal, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.gray.opacity(0.3)))
    }

    private func controlButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 40, height: 34)
        }
    }

    private func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        min(max(value, low), max(low, high))
    }
}

// MARK: - Lienzo de PencilKit

/// Lienzo para el Apple Pencil. Su fondo es transparente: la plantilla se ve por debajo.
///
/// Solo escribe el Pencil; el dedo mueve la hoja. Mide en pantalla lo que se ve de la hoja y usa el
/// zoom propio de `PKCanvasView`, así los trazos se guardan siempre en puntos de la hoja.
struct InkCanvas: UIViewRepresentable {
    /// Hoja a la que pertenece: permite añadirle trazos desde fuera (`Notification.Name.appendInk`).
    var pageID: UUID? = nil
    /// Tamaño de la hoja sin zoom.
    let size: CGSize
    let isActive: Bool
    /// Herramienta de la barra fija: al cambiar se actualizan todos los lienzos.
    @ObservedObject var tools: DrawingTools
    let loadDrawing: () -> PKDrawing
    let onChange: (PKDrawing) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Canvas: PKCanvasView {
        var pageSize: CGSize = .zero {
            didSet { if pageSize != oldValue { setNeedsLayout() } }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard pageSize.width > 0, bounds.width > 0 else { return }
            let scale = bounds.width / pageSize.width
            if abs(zoomScale - scale) > 0.0001 {
                minimumZoomScale = min(scale, minimumZoomScale)
                maximumZoomScale = max(scale, maximumZoomScale)
                zoomScale = scale
                minimumZoomScale = scale
                maximumZoomScale = scale
            }
            let content = CGSize(width: pageSize.width * scale, height: pageSize.height * scale)
            if contentSize != content { contentSize = content }
            if contentOffset != .zero { contentOffset = .zero }
        }
    }

    func makeUIView(context: Context) -> Canvas {
        let canvas = Canvas(frame: .zero)
        // Sin esto, en modo oscuro la tinta negra se vería blanca sobre el papel blanco.
        canvas.overrideUserInterfaceStyle = .light
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.bounces = false
        canvas.bouncesZoom = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.pinchGestureRecognizer?.isEnabled = false
        canvas.showsVerticalScrollIndicator = false
        canvas.showsHorizontalScrollIndicator = false
        canvas.pageSize = size
        #if targetEnvironment(simulator)
        canvas.drawingPolicy = .anyInput // En el simulador no hay Apple Pencil.
        #else
        canvas.drawingPolicy = .pencilOnly
        #endif
        canvas.drawing = loadDrawing()

        let coordinator = context.coordinator
        coordinator.saved = canvas.drawing
        coordinator.canvas = canvas
        coordinator.pageID = pageID
        coordinator.tools = tools
        coordinator.onChange = onChange
        canvas.delegate = coordinator
        canvas.drawingGestureRecognizer.addTarget(coordinator, action: #selector(Coordinator.strokeGesture(_:)))
        return canvas
    }

    func updateUIView(_ canvas: Canvas, context: Context) {
        let coordinator = context.coordinator
        coordinator.onChange = onChange
        coordinator.tools = tools
        canvas.pageSize = size
        // Solo se toca lo que cambia: reasignar en cada redibujo podía cortar un trazo.
        if coordinator.appliedTool != tools.state {
            coordinator.appliedTool = tools.state
            canvas.tool = tools.tool
        }
        let ruler = isActive && pageID != nil && tools.rulerPageID == pageID
        if canvas.isRulerActive != ruler { canvas.isRulerActive = ruler }
        if canvas.isUserInteractionEnabled != isActive { canvas.isUserInteractionEnabled = isActive }
        if !isActive {
            coordinator.lockScroll(false)
            if canvas.isFirstResponder { canvas.resignFirstResponder() }
        }
    }

    static func dismantleUIView(_ canvas: Canvas, coordinator: Coordinator) {
        coordinator.lockScroll(false)
        coordinator.flush()
    }

    @MainActor
    final class Coordinator: NSObject, PKCanvasViewDelegate {
        weak var canvas: PKCanvasView?
        var pageID: UUID?
        var tools: DrawingTools?
        var appliedTool: DrawingTools.Selection?
        var onChange: (PKDrawing) -> Void = { _ in }

        private var dirty = false
        /// Último dibujo que este lienzo sabe que está guardado.
        var saved = PKDrawing()
        private var saveTask: Task<Void, Never>?
        /// Scroll de las hojas que está parado mientras se escribe.
        private weak var lockedScroll: UIScrollView?

        override init() {
            super.init()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(appWillResign),
                name: UIApplication.willResignActiveNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(self, selector: #selector(appendInk(_:)), name: .appendInk, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(appWillResign), name: .flushInk, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(inkSaved(_:)), name: .inkSaved, object: nil)
        }

        /// Mientras el Pencil está escribiendo, la hoja no se mueve aunque apoyes la mano.
        @objc func strokeGesture(_ gesture: UIGestureRecognizer) {
            switch gesture.state {
            case .began:
                lockScroll(true)
                if let canvas {
                    // Deshacer actúa sobre el último lienzo en el que se ha escrito.
                    tools?.lastCanvas = canvas
                    tools?.lastPageID = pageID
                    if !canvas.isFirstResponder { canvas.becomeFirstResponder() }
                }
            case .ended, .cancelled, .failed:
                lockScroll(false)
            default:
                break
            }
        }

        func lockScroll(_ locked: Bool) {
            if locked {
                var view = canvas?.superview
                while let current = view, !(current is UIScrollView) { view = current.superview }
                lockedScroll = view as? UIScrollView
            }
            guard let scroll = lockedScroll else { return }
            scroll.panGestureRecognizer.isEnabled = !locked
            scroll.gestureRecognizers?
                .filter { $0.name == FingerScrollSetup.pinchName }
                .forEach { $0.isEnabled = !locked }
            if !locked { lockedScroll = nil }
        }

        @objc private func appWillResign() { flush() }

        /// Añade trazos creados por la app (por ejemplo, el resultado de una operación escrito con tu letra).
        @objc private func appendInk(_ note: Notification) {
            guard let id = note.userInfo?["pageID"] as? UUID, id == pageID,
                  let strokes = note.userInfo?["strokes"] as? [PKStroke], let canvas,
                  let claim = note.object as? InkClaim, !claim.taken else { return }
            claim.taken = true
            var drawing = canvas.drawing
            drawing.strokes.append(contentsOf: strokes)
            canvas.drawing = drawing
            canvasViewDrawingDidChange(canvas)
        }

        /// La misma hoja se ha guardado desde otra ventana (o al traerla de iCloud).
        @objc private func inkSaved(_ note: Notification) {
            guard let id = note.userInfo?["pageID"] as? UUID, id == pageID,
                  let theirs = note.userInfo?["drawing"] as? PKDrawing, let canvas else { return }
            if theirs == canvas.drawing {
                saved = theirs
                return
            }
            let merged = InkMerge.merge(base: saved, mine: canvas.drawing, theirs: theirs)
            saved = theirs
            canvas.drawing = merged
        }

        // Guardado con pequeña pausa para no escribir en disco a cada trazo.
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            dirty = true
            saveTask?.cancel()
            saveTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled else { return }
                self?.flush()
            }
        }

        func flush() {
            saveTask?.cancel()
            saveTask = nil
            guard dirty, let canvas else { return }
            dirty = false
            // Lo que ha llegado de otra ventana no se vuelve a guardar.
            guard canvas.drawing != saved else { return }
            saved = canvas.drawing
            onChange(canvas.drawing)
        }
    }
}

// MARK: - Scroll solo con el dedo

/// Se coloca dentro del `ScrollView` de las hojas y configura el scroll de UIKit que hay debajo:
/// el Apple Pencil nunca lo mueve y el pellizco para el zoom solo cuenta dedos.
struct FingerScrollSetup: UIViewRepresentable {
    static let pinchName = "cuadernos.pellizco"

    /// Punto del pellizco dentro de la zona visible.
    let onPinchBegan: (CGPoint) -> Void
    let onPinchChanged: (CGFloat) -> Void
    /// También si el sistema cancela el gesto, para no dejar el zoom a medias.
    let onPinchEnded: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.coordinator = context.coordinator
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        context.coordinator.setup = self
        probe.attach()
    }

    static func dismantleUIView(_ probe: Probe, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Probe: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attach()
        }

        func attach() {
            var view = superview
            while let current = view, !(current is UIScrollView) { view = current.superview }
            if let scroll = view as? UIScrollView { coordinator?.attach(to: scroll) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var setup: FingerScrollSetup?
        private weak var scroll: UIScrollView?
        private var pinch: UIPinchGestureRecognizer?

        func attach(to scrollView: UIScrollView) {
            guard scroll !== scrollView else { return }
            detach()
            scroll = scrollView
            let fingers = [UITouch.TouchType.direct, .indirectPointer].map { NSNumber(value: $0.rawValue) }
            scrollView.panGestureRecognizer.allowedTouchTypes = fingers
            // Sin retraso: el primer trazo empieza en cuanto el Pencil toca.
            scrollView.delaysContentTouches = false
            scrollView.isDirectionalLockEnabled = true

            let recognizer = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            recognizer.name = FingerScrollSetup.pinchName
            recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            recognizer.delegate = self
            scrollView.addGestureRecognizer(recognizer)
            pinch = recognizer
        }

        func detach() {
            if let pinch { scroll?.removeGestureRecognizer(pinch) }
            pinch = nil
            scroll = nil
        }

        @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
            guard let scroll else { return }
            switch gesture.state {
            case .began:
                let location = gesture.location(in: scroll)
                setup?.onPinchBegan(CGPoint(x: location.x - scroll.bounds.minX, y: location.y - scroll.bounds.minY))
            case .changed:
                setup?.onPinchChanged(gesture.scale)
            case .ended, .cancelled, .failed:
                setup?.onPinchEnded(gesture.scale)
            default:
                break
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
