import SwiftUI
import Combine
import PhotosUI
import PencilKit
import UniformTypeIdentifiers

// MARK: - Tipos auxiliares

enum EditorMode: String, CaseIterable, Identifiable {
    case pencil, text, listen
    var id: String { rawValue }
}

enum ZoomLevel: String, CaseIterable, Identifiable {
    case fit, z50, z75, z100, z125, z150

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fit: return "Ajustar al ancho"
        case .z50: return "50 %"
        case .z75: return "75 %"
        case .z100: return "100 %"
        case .z125: return "125 %"
        case .z150: return "150 %"
        }
    }

    /// nil = ajustar al ancho disponible.
    var factor: CGFloat? {
        switch self {
        case .fit: return nil
        case .z50: return 0.5
        case .z75: return 0.75
        case .z100: return 1.0
        case .z125: return 1.25
        case .z150: return 1.5
        }
    }
}

private enum RenameTarget: Hashable {
    case notebook
    case section(UUID)
}

private enum DeleteTarget: Hashable {
    case page(UUID)
    case section(UUID)
}

/// Lector en voz alta: hoja del lector, barra de control mientras suena y seguimiento de la hoja que se lee.
private struct ReaderModifier: ViewModifier {
    @ObservedObject var reader: SpeechReader
    @Binding var showReader: Bool
    @AppStorage("followReading") private var followReading = true
    let notebook: Notebook
    let currentPageID: UUID
    let onBegin: () -> Void
    let onFollow: (UUID) -> Void

    func body(content: Content) -> some View {
        content
            .environment(\.speakText, { reader.speakSelection($0) })
            .environment(\.notebookLanguage, notebook.languageCode)
            .onChange(of: notebook.languageCode, initial: true) { _, code in reader.language = code }
            .environmentObject(reader)
            .onChange(of: reader.isActive) { _, active in
                // Para ver la palabra que suena sobre la hoja hace falta el modo «Escuchar».
                if active { onBegin() }
            }
            .sheet(isPresented: $showReader) {
                ReaderSheet(notebook: notebook, startPageID: currentPageID, followReading: $followReading)
                    .environmentObject(reader)
            }
            .overlay(alignment: .bottom) {
                if reader.isActive && !showReader { miniBar }
            }
            .onChange(of: reader.currentSegment?.pageID) { _, pageID in
                if followReading, let pageID { onFollow(pageID) }
            }
            .onDisappear { reader.stop() }
    }

    private var miniBar: some View {
        HStack(spacing: 18) {
            Image(systemName: "speaker.wave.2.fill")
            Text(reader.currentSegment.map { "Hoja \($0.pageNumber)" } ?? "Leyendo…")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button { reader.previous() } label: { Image(systemName: "backward.fill") }
            Button {
                if reader.state == .speaking { reader.pause() } else { reader.resume() }
            } label: {
                Image(systemName: reader.state == .speaking ? "pause.fill" : "play.fill")
            }
            Button { reader.next() } label: { Image(systemName: "forward.fill") }
            Button { reader.stop() } label: { Image(systemName: "stop.fill") }
            Button { showReader = true } label: { Image(systemName: "text.alignleft") }
        }
        .font(.title3)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.gray.opacity(0.3)))
        .padding(.bottom, 18)
        .padding(.horizontal, 24)
    }
}

/// Si venimos de una búsqueda, salta a la hoja pedida (al abrirse o si ya estaba abierto este cuaderno).
private struct OpenRequestModifier: ViewModifier {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.windowID) private var windowID
    let notebookID: UUID
    let onOpen: (UUID) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear(perform: consume)
            .onChange(of: store.openRequest) { _, _ in consume() }
    }

    private func consume() {
        guard let request = store.openRequest, request.notebookID == notebookID, request.windowID == windowID else { return }
        onOpen(request.pageID)
        store.openRequest = nil
    }
}

/// Diálogos, selector de archivos y hoja de compartir de la importación/exportación de PDF.
private struct PDFUIModifier: ViewModifier {
    @Binding var showExportError: Bool
    @Binding var showImporter: Bool
    @Binding var showImportError: Bool
    @Binding var shared: SharedFile?
    let busyText: String?
    let onImport: (Result<URL, Error>) -> Void

    func body(content: Content) -> some View {
        content
            .background(
                Color.clear.alert("No se pudo crear el PDF", isPresented: $showExportError) {
                    Button("Vale", role: .cancel) {}
                }
            )
            .background(
                Color.clear.fileImporter(isPresented: $showImporter, allowedContentTypes: [.pdf], onCompletion: onImport)
            )
            .background(
                Color.clear.alert("No se pudo importar el PDF", isPresented: $showImportError) {
                    Button("Vale", role: .cancel) {}
                }
            )
            .sheet(item: $shared) { file in
                ActivityView(url: file.url)
            }
            .overlay {
                if let busyText {
                    ProgressView(busyText)
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
    }
}

/// Selector de la carpeta de iCloud Drive y aviso breve tras guardar.
private struct CloudSaveModifier: ViewModifier {
    @Binding var showFolderPicker: Bool
    @Binding var message: String?
    @Binding var newerInCloud: String?
    let onFolder: (URL) -> Void
    let onOverwrite: () -> Void

    func body(content: Content) -> some View {
        content
            .background(
                Color.clear.confirmationDialog(
                    "En iCloud hay una versión más nueva",
                    isPresented: Binding(get: { newerInCloud != nil }, set: { if !$0 { newerInCloud = nil } }),
                    titleVisibility: .visible,
                    presenting: newerInCloud
                ) { _ in
                    Button("Guardar la mía y pisar la de iCloud", role: .destructive, action: onOverwrite)
                    Button("Cancelar", role: .cancel) {}
                } message: { stamp in
                    Text("Se guardó el \(stamp). Para traerla en vez de pisarla, cancela y toca «Traer de iCloud».")
                }
            )
            .background(
                Color.clear.fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result { onFolder(url) }
                }
            )
            .overlay(alignment: .top) {
                if let message {
                    Label(message, systemImage: "icloud.and.arrow.up")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .task(id: message) {
                            try? await Task.sleep(nanoseconds: 3_500_000_000)
                            withAnimation { self.message = nil }
                        }
                }
            }
            .animation(.default, value: message)
    }
}

// MARK: - Editor de un cuaderno

struct NotebookEditorView: View {
    let notebookID: UUID
    /// No nil cuando el editor ocupa media pantalla (vista de dos cuadernos).
    let split: SplitContext?

    init(notebookID: UUID, split: SplitContext? = nil) {
        self.notebookID = notebookID
        self.split = split
        _tools = StateObject(wrappedValue: split?.tools ?? DrawingTools())
        _showPanel = State(initialValue: split == nil)
    }

    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mathMode") private var mathOn = false
    @StateObject private var tools: DrawingTools
    @Environment(\.openBeside) private var openBeside
    @State private var showBesidePicker = false
    @State private var showMediaPhotos = false
    @State private var showMediaFiles = false

    @State private var selectedSectionID: UUID?
    @State private var selectedPageID: UUID?
    /// Entrada de la agenda abierta en el panel de la derecha.
    @State private var agendaRequest: AgendaEntryRequest?
    @State private var mode: EditorMode = .pencil
    @State private var zoom: ZoomLevel = .fit
    /// Zoom libre con el pellizco; al elegir un nivel del menú se descarta.
    @State private var customScale: CGFloat?
    @State private var showPanel: Bool

    @State private var renameTarget: RenameTarget?
    @State private var renameText = ""
    @State private var deleteTarget: DeleteTarget?

    @State private var showPhotoPicker = false
    @State private var photoItem: PhotosPickerItem?
    @State private var showFileImporter = false
    @State private var pendingTemplate: String?
    @State private var showScopeDialog = false
    @State private var showImportError = false
    @AppStorage("autoSaveTemplates") private var autoSaveTemplates = true
    @EnvironmentObject private var searchIndex: SearchIndex
    @StateObject private var reader = SpeechReader()
    @State private var showReader = false
    /// Preparación de la lectura en marcha (leer la tinta y las imágenes puede tardar).
    @State private var readingTask: Task<Void, Never>?
    @State private var showGallery = false
    @State private var galleryPick: String?
    @State private var showPDFImporter = false
    @State private var isImportingPDF = false
    @State private var showPDFImportError = false
    @State private var sharedPDF: SharedFile?
    @State private var isExporting = false
    @State private var showExportError = false
    @ObservedObject private var cloud = CloudFolder.shared
    @State private var showCloudFolderPicker = false
    @State private var saveAfterPickingFolder = false
    @State private var isSavingToCloud = false
    @State private var cloudMessage: String?
    /// Versión de iCloud más nueva que se iba a pisar («7 dic, 13:20 desde iPhone»).
    @State private var newerInCloud: String?
    @State private var passwordRequest: PasswordRequest?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var windowRejected = false
    @State private var pullFromCloud = false

    private var notebook: Notebook? {
        store.notebooks.first { $0.id == notebookID }
    }

    var body: some View {
        if let nb = notebook {
            editor(nb)
        } else {
            ContentUnavailableView("Cuaderno no encontrado", systemImage: "questionmark.folder")
                .onAppear { dismiss() }
        }
    }

    // MARK: Contenido

    private func editor(_ nb: Notebook) -> some View {
        // Si la selección ya no existe (hoja borrada, etc.) se usa la primera.
        let section = nb.sections.first(where: { $0.id == selectedSectionID }) ?? nb.sections[0]
        let page = section.pages.first(where: { $0.id == selectedPageID }) ?? section.pages[0]
        let size = nb.pageDimension
        let visible = visiblePages(nb.pageLayout, section: section, current: page)

        return HStack(spacing: 0) {
            if showPanel {
                PagePanel(
                    notebook: nb,
                    section: section,
                    selectedPageIDs: Set(visible.map(\.id)),
                    pageSize: size,
                    onSelect: { selectedPageID = $0 },
                    onAdd: {
                        if let id = store.addPage(notebook: nb.id, section: section.id, after: page.id) {
                            selectedPageID = id
                        }
                    },
                    onDuplicate: { id in
                        if let new = store.duplicatePage(notebook: nb.id, page: id) {
                            selectedPageID = new
                        }
                    },
                    onDelete: { deleteTarget = .page($0) },
                    onToggleCover: { store.setCover(!$0.isCover, page: $0.id) },
                    onMoveToSection: { pageID, targetSection in
                        store.movePage(notebook: nb.id, page: pageID, toSection: targetSection)
                        selectedSectionID = targetSection
                        selectedPageID = pageID
                    }
                )
                .frame(width: 190)
                .transition(.move(edge: .leading))

                Divider()
            }

            VStack(spacing: 0) {
                SectionTabsBar(
                    sections: nb.sections,
                    selectedID: section.id,
                    onSelect: { id in
                        selectedSectionID = id
                        selectedPageID = nil
                    },
                    onAdd: {
                        if let id = store.addSection(to: nb.id) {
                            selectedSectionID = id
                            selectedPageID = nil
                        }
                    },
                    onRename: { s in
                        renameText = s.title
                        renameTarget = .section(s.id)
                    },
                    onColor: { id, index in
                        store.setSectionColor(notebook: nb.id, section: id, index)
                    },
                    onDelete: { deleteTarget = .section($0) }
                )
                Divider()
                // Barra del lápiz: siempre en el mismo sitio.
                if mode == .pencil {
                    DrawingToolbar(tools: tools, pageIDs: visible.map(\.id))
                    Divider()
                }
                PageStageView(
                    pages: section.pages,
                    layout: nb.pageLayout,
                    currentPageID: page.id,
                    onVisiblePage: { selectedPageID = $0 },
                    pageSize: size,
                    mode: mode,
                    zoom: zoom,
                    customScale: $customScale,
                    tools: tools
                )
                .id(section.id)
            }

            // Panel de la agenda (a la derecha): solo existe mientras hay una entrada abierta.
            if let request = agendaRequest {
                Divider()
                AgendaEntryPanel(request: request, onClose: { agendaRequest = nil })
                    .id(request.id)
                    .frame(width: 400)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.default, value: showPanel)
        .animation(.default, value: agendaRequest?.id)
        .environment(\.openAgendaEntry, { agendaRequest = $0 })
        .onChange(of: zoom) { _, _ in customScale = nil }
        .navigationTitle(nb.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let split {
                splitToolbarItems(nb, page, split)
            } else {
                toolbarItems(nb, page)
            }
        }
        .modifier(MediaInsertModifier(
            showPhotos: $showMediaPhotos,
            showFiles: $showMediaFiles,
            pageID: page.id,
            pageSize: size,
            // En «Teclado» se puede mover y cambiar de tamaño lo recién insertado.
            onInserted: { mode = .text }
        ))
        .background(
            Color.clear.sheet(isPresented: $showBesidePicker) {
                NotebookPickerSheet(excluding: [nb.id]) { openBeside?(nb.id, $0) }
            }
        )
        // Selectores de imagen en vistas distintas para que no se pisen entre sí.
        .background(
            Color.clear.photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
        )
        .background(
            Color.clear.fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.image]) { result in
                handleFile(result)
            }
        )
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task { await importPhoto(item) }
        }
        .alert(
            "Renombrar",
            isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }),
            presenting: renameTarget
        ) { target in
            TextField("Nombre", text: $renameText)
            Button("Guardar") { applyRename(target) }
            Button("Cancelar", role: .cancel) {}
        }
        .confirmationDialog(
            "¿Dónde quieres aplicar la plantilla?",
            isPresented: $showScopeDialog,
            titleVisibility: .visible
        ) {
            Button("Solo esta hoja") {
                store.applyTemplate(pendingTemplate, notebook: nb.id, scope: .page(page.id))
                pendingTemplate = nil
            }
            Button("Todas las hojas del cuaderno") {
                store.applyTemplate(pendingTemplate, notebook: nb.id, scope: .notebook)
                pendingTemplate = nil
            }
            Button("Cancelar", role: .cancel) { pendingTemplate = nil }
        } message: {
            Text("Las hojas nuevas usarán la plantilla si eliges todo el cuaderno.")
        }
        .background(
            // Un aviso en el centro de la pantalla: el cuadro emergente de confirmación salía arriba, fuera de vista.
            Color.clear.alert(
                deleteTitle,
                isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
                presenting: deleteTarget
            ) { target in
                Button("Eliminar", role: .destructive) {
                    delete(target, in: nb, currentPage: page.id)
                }
                Button("Cancelar", role: .cancel) {}
            } message: { _ in
                Text("No se puede deshacer.")
            }
        )
        .background(
            Color.clear.alert("No se pudo cargar la imagen", isPresented: $showImportError) {
                Button("Vale", role: .cancel) {}
            }
        )
        .sheet(isPresented: $showGallery, onDismiss: {
            // El diálogo de "dónde aplicar" se muestra cuando la galería ya se ha cerrado.
            if let file = galleryPick {
                pendingTemplate = file
                showScopeDialog = true
                galleryPick = nil
            }
        }) {
            TemplateGallerySheet { galleryPick = $0 }
        }
        .modifier(ReaderModifier(
            reader: reader,
            showReader: $showReader,
            notebook: nb,
            currentPageID: page.id,
            onBegin: { if mode != .listen { mode = .listen } },
            onFollow: { pageID in
                guard let section = nb.sections.first(where: { $0.pages.contains { $0.id == pageID } }) else { return }
                selectedSectionID = section.id
                selectedPageID = pageID
            }
        ))
        .overlay {
            if readingTask != nil { preparingReading }
        }
        // Si se sale del cuaderno, no debe ponerse a leer después.
        .onDisappear { cancelReading() }
        .modifier(OpenRequestModifier(notebookID: nb.id) { pageID in
            guard let section = nb.sections.first(where: { $0.pages.contains { $0.id == pageID } }) else { return }
            selectedSectionID = section.id
            selectedPageID = pageID
        })
        .modifier(PDFUIModifier(
            showExportError: $showExportError,
            showImporter: $showPDFImporter,
            showImportError: $showPDFImportError,
            shared: $sharedPDF,
            busyText: isImportingPDF ? "Importando PDF…"
                : isExporting ? "Creando PDF…"
                : isSavingToCloud ? "Guardando en iCloud…" : nil,
            onImport: { importPDF($0, into: nb, section: section.id, after: page.id) }
        ))
        .modifier(PasswordSheetModifier(request: $passwordRequest))
        .modifier(WindowRejectedAlert(isPresented: $windowRejected))
        .modifier(CloudPullModifier(notebookID: nb.id, start: $pullFromCloud))
        .modifier(CloudSaveModifier(
            showFolderPicker: $showCloudFolderPicker,
            message: $cloudMessage,
            newerInCloud: $newerInCloud,
            onFolder: { url in
                guard cloud.remember(url) else {
                    cloudMessage = "No se pudo usar esa carpeta"
                    return
                }
                if saveAfterPickingFolder {
                    saveAfterPickingFolder = false
                    saveToCloud(nb)
                } else {
                    cloudMessage = "Se guardará en \(cloud.displayName ?? url.lastPathComponent)"
                }
            },
            onOverwrite: { saveToCloud(nb, overwrite: true) }
        ))
    }

    // MARK: Barra de herramientas

    @ToolbarContentBuilder
    private func toolbarItems(_ nb: Notebook, _ page: NotePage) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showPanel.toggle()
            } label: {
                Label("Panel de hojas", systemImage: "sidebar.left")
            }
        }

        // iCloud, siempre a la vista: traer (importar) y guardar (exportar).
        ToolbarItemGroup(placement: .topBarLeading) {
            Button("Traer de iCloud", systemImage: "icloud.and.arrow.down") { pullFromCloud = true }
                .disabled(isSavingToCloud)
            Button("Guardar en iCloud", systemImage: "icloud.and.arrow.up") { saveToCloud(nb) }
                .disabled(isSavingToCloud)
        }

        ToolbarItem(placement: .principal) {
            Button {
                renameText = nb.title
                renameTarget = .notebook
            } label: {
                HStack(spacing: 6) {
                    Text(nb.title).font(.headline)
                    Image(systemName: "pencil").font(.caption)
                }
            }
            .buttonStyle(.plain)
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            // Navegación entre hojas
            Button {
                step(-1, in: nb, current: page.id)
            } label: {
                Label("Hoja anterior", systemImage: "chevron.left")
            }
            Text(positionText(nb, visible: visiblePages(nb.pageLayout, section: section(of: page.id, in: nb), current: page)))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            Button {
                step(1, in: nb, current: page.id)
            } label: {
                Label("Hoja siguiente", systemImage: "chevron.right")
            }

            // Lápiz o teclado
            Picker("Modo", selection: $mode) {
                Text("Lápiz").tag(EditorMode.pencil)
                Text("Teclado").tag(EditorMode.text)
                Text("Escuchar").tag(EditorMode.listen)
            }
            .pickerStyle(.segmented)
            .frame(width: 260)

            // Imágenes y vídeos
            Menu {
                insertItems
            } label: {
                Label("Insertar imagen o vídeo", systemImage: "photo.badge.plus")
            }

            // Resolver operaciones escritas a mano
            Button {
                mathOn.toggle()
            } label: {
                Label(
                    mathOn ? "Matemáticas: sí" : "Matemáticas: no",
                    systemImage: mathOn ? "function" : "x.squareroot"
                )
            }

            // Leer en voz alta
            Menu {
                readingItems(nb, page)
            } label: {
                Label("Leer en voz alta", systemImage: reader.isActive ? "speaker.wave.2.fill" : "speaker.wave.2")
            }

            // Una hoja o dos hojas (vista de libro)
            Menu {
                Picker("Vista", selection: layoutBinding) {
                    ForEach(PageLayout.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
            } label: {
                Label("Vista", systemImage: nb.pageLayout.symbol)
            }

            Menu {
                Picker("Zoom", selection: $zoom) {
                    ForEach(ZoomLevel.allCases) { Text($0.label).tag($0) }
                }
            } label: {
                Label("Zoom", systemImage: "magnifyingglass")
            }

            // Otro cuaderno al lado
            if openBeside != nil {
                Button {
                    showBesidePicker = true
                } label: {
                    Label("Ver otro cuaderno al lado", systemImage: "rectangle.split.2x1")
                }
            }

            Menu {
                moreItems(nb, page)
            } label: {
                Label("Más", systemImage: "ellipsis.circle")
            }
        }
    }

    /// Barra reducida para media pantalla: lo menos usado va dentro del menú.
    @ToolbarContentBuilder
    private func splitToolbarItems(_ nb: Notebook, _ page: NotePage, _ split: SplitContext) -> some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button {
                showPanel.toggle()
            } label: {
                Label("Panel de hojas", systemImage: "sidebar.left")
            }
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                step(-1, in: nb, current: page.id)
            } label: {
                Label("Hoja anterior", systemImage: "chevron.left")
            }
            Button {
                step(1, in: nb, current: page.id)
            } label: {
                Label("Hoja siguiente", systemImage: "chevron.right")
            }

            Menu {
                Picker("Modo", selection: $mode) {
                    Label("Lápiz", systemImage: "pencil.tip").tag(EditorMode.pencil)
                    Label("Teclado", systemImage: "keyboard").tag(EditorMode.text)
                    Label("Escuchar", systemImage: "ear").tag(EditorMode.listen)
                }
            } label: {
                Label("Modo", systemImage: mode == .pencil ? "pencil.tip" : mode == .text ? "keyboard" : "ear")
            }

            Menu {
                Section(positionText(nb, visible: visiblePages(nb.pageLayout, section: section(of: page.id, in: nb), current: page))) {
                    Toggle("Matemáticas", systemImage: "function", isOn: $mathOn)
                    Menu("Leer en voz alta", systemImage: "speaker.wave.2") {
                        readingItems(nb, page)
                    }
                    Picker("Vista", selection: layoutBinding) {
                        ForEach(PageLayout.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Picker("Zoom", selection: $zoom) {
                        ForEach(ZoomLevel.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Button("Traer de iCloud", systemImage: "icloud.and.arrow.down") { pullFromCloud = true }
                    Button("Guardar en iCloud", systemImage: "icloud.and.arrow.up") { saveToCloud(nb) }
                        .disabled(isSavingToCloud)
                }
                Section {
                    Menu("Insertar imagen o vídeo", systemImage: "photo.badge.plus") { insertItems }
                    moreItems(nb, page)
                }
            } label: {
                Label("Más", systemImage: "ellipsis.circle")
            }

            Button("Cambiar de cuaderno", systemImage: "books.vertical", action: split.onChangeNotebook)
            Button("Cerrar este cuaderno", systemImage: "xmark") {
                NotificationCenter.default.post(name: .flushInk, object: nil)
                split.onClose()
            }
        }
    }

    @ViewBuilder
    private var insertItems: some View {
        Button("De Fotos…", systemImage: "photo.on.rectangle") { showMediaPhotos = true }
        Button("De Archivos…", systemImage: "folder") { showMediaFiles = true }
    }

    @ViewBuilder
    private func readingItems(_ nb: Notebook, _ page: NotePage) -> some View {
                Button("Abrir lector…", systemImage: "text.alignleft") { showReader = true }
                Button("Leer desde esta hoja", systemImage: "play") {
                    startReading(nb, from: page.id)
                }
                Button("Leer todo el cuaderno", systemImage: "play.circle") {
                    startReading(nb, from: nil)
                }
                if reader.isActive {
                    Button("Detener lectura", systemImage: "stop.fill", role: .destructive) { reader.stop() }
                }
    }

    @ViewBuilder
    private func moreItems(_ nb: Notebook, _ page: NotePage) -> some View {
                Menu("Tamaño de hoja", systemImage: "doc") {
                    Picker("Tamaño", selection: sizeBinding) {
                        ForEach(PageSize.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Horizontal", isOn: landscapeBinding)
                }
                Menu("Plantilla", systemImage: "photo") {
                    Button("Elegir de Fotos…", systemImage: "photo.on.rectangle") { showPhotoPicker = true }
                    Button("Elegir de Archivos…", systemImage: "folder") { showFileImporter = true }
                    Button("Mis plantillas…", systemImage: "square.grid.2x2") { showGallery = true }
                    Button("Guardar plantilla de esta hoja", systemImage: "square.and.arrow.down") {
                        if let file = page.templateFile { store.saveTemplate(file) }
                    }
                    .disabled(page.templateFile == nil || page.templateFile.map(store.isSaved) == true)
                    Button("Quitar de esta hoja", systemImage: "xmark.rectangle", role: .destructive) {
                        store.applyTemplate(nil, notebook: nb.id, scope: .page(page.id))
                    }
                    Button("Quitar de todo el cuaderno", systemImage: "xmark.rectangle.fill", role: .destructive) {
                        store.applyTemplate(nil, notebook: nb.id, scope: .notebook)
                    }
                }
                Button("Importar PDF a este cuaderno…", systemImage: "arrow.down.doc") { showPDFImporter = true }
                Button("Exportar a PDF…", systemImage: "square.and.arrow.up") { exportPDF(nb) }
                Menu("iCloud", systemImage: "icloud") {
                    if let folder = cloud.displayName {
                        Text("Carpeta: \(folder)")
                    }
                    Button(cloud.isSet ? "Cambiar carpeta…" : "Elegir carpeta…", systemImage: "folder") {
                        saveAfterPickingFolder = false
                        showCloudFolderPicker = true
                    }
                    if cloud.isSet {
                        Button("Olvidar carpeta", systemImage: "xmark.circle", role: .destructive) { cloud.forget() }
                    }
                }
                Menu("Idioma del cuaderno", systemImage: "globe") {
                    Picker("Idioma", selection: languageBinding) {
                        Text("Automático").tag(String?.none)
                        ForEach(NotebookLanguage.all, id: \.code) { Text($0.name).tag(String?.some($0.code)) }
                    }
                }
                Button("Renombrar cuaderno", systemImage: "pencil") {
                    renameText = nb.title
                    renameTarget = .notebook
                }
                passwordItems(nb)
                if supportsMultipleWindows && split == nil {
                    Button("Abrir en otra ventana", systemImage: "macwindow.badge.plus") {
                        NotificationCenter.default.post(name: .flushInk, object: nil)
                        openWindow(id: WindowGroups.notebook, value: nb.id)
                        Task { windowRejected = await WindowRequest.wasRejected() }
                    }
                }
    }

    @ViewBuilder
    private func passwordItems(_ nb: Notebook) -> some View {
        if nb.lock == nil {
            Button("Proteger con contraseña…", systemImage: "lock") {
                passwordRequest = PasswordRequest(notebookID: nb.id, kind: .set)
            }
        } else {
            Menu("Contraseña", systemImage: "lock.fill") {
                Button("Bloquear ahora", systemImage: "lock") {
                    NotificationCenter.default.post(name: .flushInk, object: nil)
                    store.unlocked.remove(nb.id)
                }
                Button("Cambiar contraseña…", systemImage: "key") {
                    passwordRequest = PasswordRequest(notebookID: nb.id, kind: .set)
                }
                Button("Quitar contraseña…", systemImage: "lock.open") {
                    passwordRequest = PasswordRequest(notebookID: nb.id, kind: .remove)
                }
            }
        }
    }

    // MARK: Bindings

    private var sizeBinding: Binding<PageSize> {
        Binding(
            get: { notebook?.pageSize ?? .a4 },
            set: { store.setPageSize($0, notebook: notebookID) }
        )
    }

    private var languageBinding: Binding<String?> {
        Binding(
            get: { notebook?.languageCode },
            set: { store.setLanguage($0, notebook: notebookID) }
        )
    }

    private var layoutBinding: Binding<PageLayout> {
        Binding(
            get: { notebook?.pageLayout ?? .single },
            set: { store.setPageLayout($0, notebook: notebookID) }
        )
    }

    private var landscapeBinding: Binding<Bool> {
        Binding(
            get: { notebook?.landscape ?? false },
            set: { store.setLandscape($0, notebook: notebookID) }
        )
    }

    // MARK: Acciones

    private func applyRename(_ target: RenameTarget) {
        switch target {
        case .notebook:
            store.renameNotebook(notebookID, to: renameText)
        case .section(let id):
            store.renameSection(notebook: notebookID, section: id, to: renameText)
        }
    }

    private var deleteTitle: String {
        switch deleteTarget {
        case .page: return "¿Eliminar esta hoja?"
        case .section: return "¿Eliminar esta pestaña y todas sus hojas?"
        case nil: return "¿Eliminar?"
        }
    }

    private func delete(_ target: DeleteTarget, in nb: Notebook, currentPage: UUID) {
        switch target {
        case .page(let id):
            if id == currentPage,
               let section = nb.sections.first(where: { $0.pages.contains { $0.id == id } }),
               let index = section.pages.firstIndex(where: { $0.id == id }) {
                // Tras borrar la hoja actual, pasamos a la siguiente (o a la anterior).
                let neighbor = section.pages[safe: index + 1]?.id ?? section.pages[safe: index - 1]?.id
                selectedSectionID = section.id
                selectedPageID = neighbor
            }
            store.deletePage(notebook: nb.id, page: id)
        case .section(let id):
            store.deleteSection(notebook: nb.id, section: id)
            selectedSectionID = nil
            selectedPageID = nil
        }
    }

    /// Hojas que se ven a la vez: la fila (una, o pareja en vista de libro) que contiene la hoja actual.
    private func visiblePages(_ layout: PageLayout, section: NotebookSection, current: NotePage) -> [NotePage] {
        layout.rows(section.pages).first { $0.contains { $0.id == current.id } } ?? [current]
    }

    private func section(of pageID: UUID, in nb: Notebook) -> NotebookSection {
        nb.sections.first { $0.pages.contains { $0.id == pageID } } ?? nb.sections[0]
    }

    /// Salta a la hoja (o pareja de hojas) anterior/siguiente, cruzando pestañas si hace falta.
    private func step(_ delta: Int, in nb: Notebook, current: UUID) {
        // Cada "vista" es una fila de hojas; avanzamos de fila en fila.
        let views: [(section: UUID, pages: [UUID])] = nb.sections.flatMap { s in
            nb.pageLayout.rows(s.pages).map { (section: s.id, pages: $0.map(\.id)) }
        }
        guard let i = views.firstIndex(where: { $0.pages.contains(current) }) else { return }
        let j = i + delta
        guard views.indices.contains(j) else { return }
        selectedSectionID = views[j].section
        selectedPageID = views[j].pages[0]
    }

    private func positionText(_ nb: Notebook, visible: [NotePage]) -> String {
        let ids = nb.sections.flatMap { $0.pages.map { $0.id } }
        guard let first = visible.first, let firstIndex = ids.firstIndex(of: first.id) else { return "" }
        let total = ids.count
        if visible.count == 2 { return "\(firstIndex + 1)-\(firstIndex + 2) / \(total)" }
        return "\(firstIndex + 1) / \(total)"
    }

    // MARK: Leer en voz alta

    /// Empieza a leer desde la hoja `pageID` (o desde el principio si es nil), con el texto ya al día.
    private func startReading(_ nb: Notebook, from pageID: UUID?) {
        cancelReading()
        readingTask = Task {
            // Que lo recién escrito esté guardado antes de leerlo.
            NotificationCenter.default.post(name: .flushInk, object: nil)
            await searchIndex.refreshNow(reading: nb, current: pageID ?? selectedPageID)
            guard !Task.isCancelled else { return }
            readingTask = nil
            reader.load(searchIndex.speechSegments(for: nb))
            let index = pageID.flatMap { id in reader.segments.firstIndex { $0.pageID == id } }
            // Si la hoja no tiene texto, se empieza por la siguiente que sí lo tenga.
            let fallback = pageID.flatMap { id in firstSegment(after: id, in: nb) }
            reader.play(from: index ?? fallback ?? 0)
        }
    }

    private func cancelReading() {
        readingTask?.cancel()
        readingTask = nil
    }

    private var preparingReading: some View {
        VStack(spacing: 12) {
            ProgressView()
            if case .indexing(let done, let total) = searchIndex.status {
                Text("Preparando la lectura… \(done) de \(total)")
                    .monospacedDigit()
            } else {
                Text("Preparando la lectura…")
            }
            Button("Cancelar", role: .cancel) { cancelReading() }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func firstSegment(after pageID: UUID, in nb: Notebook) -> Int? {
        let order = nb.sections.flatMap { $0.pages.map(\.id) }
        guard let position = order.firstIndex(of: pageID) else { return nil }
        let later = Set(order[position...])
        return reader.segments.firstIndex { later.contains($0.pageID) }
    }

    // MARK: Importar PDF

    /// Las páginas del PDF se insertan tras la hoja actual y se salta a la primera.
    private func importPDF(_ result: Result<URL, Error>, into nb: Notebook, section: UUID, after page: UUID) {
        guard case .success(let url) = result else { return }
        isImportingPDF = true
        Task {
            let first = await store.importPDF(url, into: nb.id, section: section, after: page)
            isImportingPDF = false
            if let first {
                selectedSectionID = section
                selectedPageID = first
            } else {
                showPDFImportError = true
            }
        }
    }

    // MARK: Exportar a PDF

    private func exportPDF(_ nb: Notebook) {
        isExporting = true
        Task {
            // Un instante para que se vea el indicador antes de la tarea pesada.
            await Task.yield()
            let url = PDFExporter.export(nb, store: store)
            isExporting = false
            if let url { sharedPDF = SharedFile(url: url) } else { showExportError = true }
        }
    }

    // MARK: Guardar en iCloud Drive

    /// Deja el cuaderno (editable y en PDF) en la carpeta elegida (la primera vez se pide).
    private func saveToCloud(_ nb: Notebook, overwrite: Bool = false) {
        guard cloud.isSet else {
            saveAfterPickingFolder = true
            showCloudFolderPicker = true
            return
        }
        // Que la tinta recién escrita entre en lo que se guarda.
        NotificationCenter.default.post(name: .flushInk, object: nil)
        isSavingToCloud = true
        Task {
            await Task.yield()
            defer { isSavingToCloud = false }
            let sync = CloudSync(store: store, cloud: cloud)
            // `nb` puede ser una foto antigua: se guarda lo que hay ahora.
            let current = store.notebooks.first { $0.id == nb.id } ?? nb
            if !overwrite, let stamp = await sync.newerVersion(than: current) {
                newerInCloud = stamp
                return
            }
            do {
                let name = try sync.save(current)
                let what = current.lock == nil ? "editable y PDF" : "solo editable: sin PDF porque tiene contraseña"
                cloudMessage = "«\(name)» (\(what)) guardado en \(cloud.displayName ?? "la carpeta")"
            } catch CloudFolder.SaveError.noFolder {
                cloud.forget()
                saveAfterPickingFolder = true
                showCloudFolderPicker = true
            } catch {
                cloudMessage = error.localizedDescription
            }
        }
    }

    // MARK: Importar plantillas

    private func importPhoto(_ item: PhotosPickerItem) async {
        defer { photoItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let image = UIImage(data: data) else {
            showImportError = true
            return
        }
        stageTemplate(image)
    }

    private func handleFile(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else {
            showImportError = true
            return
        }
        stageTemplate(image)
    }

    private func stageTemplate(_ image: UIImage) {
        if let file = store.importTemplate(image) {
            if autoSaveTemplates { store.saveTemplate(file) }
            pendingTemplate = file
            showScopeDialog = true
        } else {
            showImportError = true
        }
    }
}
