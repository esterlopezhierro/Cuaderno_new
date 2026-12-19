import SwiftUI
import Combine
import UniformTypeIdentifiers
import CoreSpotlight
import PhotosUI

/// Pantalla principal: estantería con todos los cuadernos.
struct LibraryView: View {
    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var searchIndex: SearchIndex

    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    /// El de esta ventana (no el de la app entera).
    @Environment(\.scenePhase) private var scenePhase
    @State private var windowID = UUID()
    @State private var windowRejected = false
    @State private var path: [UUID]
    @State private var query = ""

    @State private var showNewSheet = false
    @State private var showNewAgenda = false
    @State private var coverTarget: UUID?
    @State private var showCoverPicker = false
    @State private var coverItem: PhotosPickerItem?
    @State private var createdAgenda: UUID?
    @State private var showPDFImporter = false
    @State private var showArchiveImporter = false
    @State private var showCategoryOrder = false
    @State private var splitPair: SplitPair?
    @State private var showSync = false
    @State private var isImportingPDF = false
    @State private var showPDFError = false
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @State private var deletingID: UUID?
    @State private var passwordRequest: PasswordRequest?

    private enum Filter: Hashable {
        case all, none, category(UUID)
    }

    /// Cuadro de texto pendiente (nombre de categoría).
    private enum Prompt: Identifiable {
        case newCategory(moving: UUID?)
        case renameCategory(UUID)

        var id: String {
            switch self {
            case .newCategory(let nb): return "new-\(nb?.uuidString ?? "")"
            case .renameCategory(let c): return "rename-\(c)"
            }
        }

        var title: String {
            switch self {
            case .newCategory: return "Nueva categoría"
            case .renameCategory: return "Renombrar categoría"
            }
        }
    }

    @State private var filter: Filter = .all
    @State private var prompt: Prompt?
    @State private var promptText = ""

    private let columns = [GridItem(.adaptive(minimum: 200, maximum: 260), spacing: 28)]

    /// `opening`: cuaderno con el que arranca una ventana nueva.
    init(opening: UUID? = nil) {
        _path = State(initialValue: opening.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
            .navigationTitle("Mis cuadernos")
            .searchable(text: $query, prompt: "Buscar en tus cuadernos")
            // Una búsqueda (de Spotlight o de aquí) pide abrir una hoja concreta.
            .onChange(of: store.openRequest) { _, request in
                guard let request, request.windowID == windowID else { return }
                NotificationCenter.default.post(name: .flushInk, object: nil)
                splitPair = nil
                path = [request.notebookID]
            }
            .navigationDestination(for: UUID.self) { id in
                LockGate(notebookID: id) { NotebookEditorView(notebookID: id) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Nueva agenda", systemImage: "calendar.badge.plus") { showNewAgenda = true }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Sincronizar", systemImage: "arrow.triangle.2.circlepath.icloud") { showSync = true }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Nuevo cuaderno", systemImage: "plus") { showNewSheet = true }
                        Button("Importar cuaderno (.cuaderno)…", systemImage: "icloud.and.arrow.down") { showArchiveImporter = true }
                        Button("Importar PDF…", systemImage: "arrow.down.doc") { showPDFImporter = true }
                        if supportsMultipleWindows {
                            Button("Nueva ventana", systemImage: "macwindow.badge.plus") {
                                openWindow(id: WindowGroups.library)
                                checkWindowOpened()
                            }
                        }
                        Divider()
                        Button("Reconstruir índice de búsqueda", systemImage: "arrow.triangle.2.circlepath") {
                            searchIndex.rebuild()
                        }
                    } label: {
                        Label("Nuevo cuaderno", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $showNewSheet) {
                NewNotebookSheet(initialCategory: currentCategory)
            }
            .photosPicker(isPresented: $showCoverPicker, selection: $coverItem, matching: .images)
            .onChange(of: coverItem) { _, item in
                guard let item, let id = coverTarget else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        store.setCoverPhoto(image, notebook: id)
                    }
                    coverItem = nil
                    coverTarget = nil
                }
            }
            // El cuaderno nuevo se abre en `onDismiss`, cuando la hoja ya se ha cerrado del todo:
            // abrirlo mientras se cierra la dejaba colgada en pantalla.
            .sheet(isPresented: $showNewAgenda, onDismiss: {
                if let id = createdAgenda {
                    createdAgenda = nil
                    path = [id]
                }
            }) {
                NewAgendaSheet(category: currentCategory) { id in createdAgenda = id }
            }
            .fileImporter(isPresented: $showPDFImporter, allowedContentTypes: [.pdf]) { result in
                guard case .success(let url) = result else { return }
                isImportingPDF = true
                Task {
                    let id = await store.importPDF(url)
                    isImportingPDF = false
                    if let id {
                        store.setCategory(currentCategory, notebook: id)
                    } else {
                        showPDFError = true
                    }
                }
            }
            .modifier(ArchiveImportModifier(showImporter: $showArchiveImporter, category: currentCategory))
            .sheet(isPresented: $showCategoryOrder) { CategoryOrderSheet() }
            .sheet(isPresented: $showSync) { SyncSheet(store: store) }
            .fullScreenCover(item: $splitPair) { pair in
                SplitNotebooksView(pair: pair) { remaining in
                    let stillOpen = store.unlocked.intersection([remaining])
                    splitPair = nil
                    afterTransition {
                        store.unlocked.formUnion(stillOpen)
                        path = [remaining]
                    }
                }
            }
            .overlay {
                if isImportingPDF {
                    ProgressView("Importando PDF…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .alert("No se pudo importar el PDF", isPresented: $showPDFError) {
                Button("Vale", role: .cancel) {}
            }
            .alert(
                prompt?.title ?? "",
                isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }),
                presenting: prompt
            ) { current in
                TextField("Nombre", text: $promptText)
                Button("Guardar") { apply(current) }
                Button("Cancelar", role: .cancel) {}
            }
            .alert(
                "Renombrar cuaderno",
                isPresented: Binding(get: { renamingID != nil }, set: { if !$0 { renamingID = nil } }),
                presenting: renamingID
            ) { id in
                TextField("Título", text: $renameText)
                Button("Guardar") { store.renameNotebook(id, to: renameText) }
                Button("Cancelar", role: .cancel) {}
            }
            .confirmationDialog(
                "¿Eliminar este cuaderno?",
                isPresented: Binding(get: { deletingID != nil }, set: { if !$0 { deletingID = nil } }),
                titleVisibility: .visible,
                presenting: deletingID
            ) { id in
                Button("Eliminar", role: .destructive) { store.deleteNotebook(id) }
                Button("Cancelar", role: .cancel) {}
            } message: { _ in
                Text("Se borrarán todas sus hojas y dibujos. No se puede deshacer.")
            }
        }
        .environment(\.openBeside, { openBeside($0, $1) })
        .environment(\.windowID, windowID)
        // Al tocar un resultado de Spotlight se abre esa hoja en la ventana que lo recibe.
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  var request = OpenRequest(identifier: id) else { return }
            request.windowID = windowID
            store.openRequest = request
        }
        // Al volver a la estantería, o al dejar de verse la ventana, se cierran los cuadernos
        // con contraseña que no estén en ninguna otra.
        .onChange(of: path) { _, open in
            store.show(Set(open), in: windowID)
            // Si se volvió sin llegar a escribir la contraseña, la búsqueda pendiente se olvida.
            if open.isEmpty && store.openRequest?.windowID == windowID { store.openRequest = nil }
        }
        .onChange(of: splitPair?.id) { _, _ in
            store.show(splitPair.map { [$0.first, $0.second] } ?? Set(path), in: windowID)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background {
                NotificationCenter.default.post(name: .flushInk, object: nil)
                store.show([], in: windowID)
            } else if phase == .active {
                store.show(splitPair.map { [$0.first, $0.second] } ?? Set(path), in: windowID)
            }
        }
        .modifier(PasswordSheetModifier(request: $passwordRequest))
        .modifier(WindowRejectedAlert(isPresented: $windowRejected))
        // Si se pone la contraseña desde la estantería, el cuaderno queda ya cerrado.
        .onChange(of: passwordRequest?.id) { _, id in
            if id == nil && path.isEmpty && splitPair == nil { store.relock() }
        }
    }

    private func checkWindowOpened() {
        Task { windowRejected = await WindowRequest.wasRejected() }
    }

    // MARK: Dos cuadernos a la vez

    /// Cierra el editor que hubiera (guardando la tinta) y abre los dos cuadernos en pantalla partida:
    /// así ningún cuaderno queda abierto dos veces.
    private func openBeside(_ first: UUID, _ second: UUID) {
        NotificationCenter.default.post(name: .flushInk, object: nil)
        // Lo que ya estaba abierto con su contraseña no la vuelve a pedir.
        let stillOpen = store.unlocked.intersection([first, second])
        path = []
        afterTransition {
            store.unlocked.formUnion(stillOpen)
            splitPair = SplitPair(first: first, second: second)
        }
    }

    /// Espera a que termine la animación de navegación antes de abrir lo siguiente.
    private func afterTransition(_ action: @escaping () -> Void) {
        Task {
            try? await Task.sleep(nanoseconds: 550_000_000)
            action()
        }
    }

    // MARK: Búsqueda

    @ViewBuilder
    private var content: some View {
        if query.trimmingCharacters(in: .whitespaces).isEmpty {
            shelf
        } else {
            searchResults
        }
    }

    private var searchResults: some View {
        let hits = searchIndex.search(query, in: store.notebooks)
        return List {
            if case .indexing(let done, let total) = searchIndex.status {
                Label("Leyendo tus cuadernos para la búsqueda… \(done)/\(total)", systemImage: "text.viewfinder")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if hits.isEmpty {
                ContentUnavailableView.search(text: query)
            }
            ForEach(hits) { hit in
                Button {
                    store.openRequest = OpenRequest(notebookID: hit.notebookID, pageID: hit.pageID, windowID: windowID)
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Palette.color(hit.colorIndex))
                            .frame(width: 10, height: 44)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(hit.notebookTitle) · Hoja \(hit.pageNumber)")
                                .font(.headline)
                                .foregroundStyle(Color.primary)
                            Text(hit.snippet)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Label(hit.source.label, systemImage: hit.source.symbol)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    // MARK: Estantería

    @ViewBuilder
    private var shelf: some View {
        if store.notebooks.isEmpty {
            ContentUnavailableView {
                Label("Aún no tienes cuadernos", systemImage: "books.vertical")
            } description: {
                Text("Crea tu primer cuaderno para empezar a escribir.")
            } actions: {
                Button("Nuevo cuaderno") { showNewSheet = true }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    filterBar
                    shelfContent
                }
                .padding(28)
            }
        }
    }

    private func notebooks(in categoryID: UUID?) -> [Notebook] {
        store.notebooks.filter { $0.categoryID == categoryID }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("Todos", count: store.notebooks.count, filter: .all)
                if !store.categories.isEmpty {
                    chip("Sin categoría", count: notebooks(in: nil).count, filter: .none)
                }
                ForEach(store.categories) { category in
                    chip(category.name, count: notebooks(in: category.id).count, filter: .category(category.id), icon: "tag")
                        .contextMenu {
                            Button("Renombrar categoría", systemImage: "pencil") {
                                promptText = category.name
                                prompt = .renameCategory(category.id)
                            }
                            if store.categories.count > 1 {
                                Button("Ordenar categorías…", systemImage: "arrow.up.arrow.down") { showCategoryOrder = true }
                            }
                            Button("Eliminar categoría", systemImage: "trash", role: .destructive) {
                                if filter == .category(category.id) { filter = .all }
                                store.deleteCategory(category.id)
                            }
                        }
                }
                if store.categories.count > 1 {
                    Button {
                        showCategoryOrder = true
                    } label: {
                        Label("Ordenar", systemImage: "arrow.up.arrow.down")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().stroke(Color.accentColor, lineWidth: 1))
                    }
                }
                Button {
                    promptText = ""
                    prompt = .newCategory(moving: nil)
                } label: {
                    Label("Categoría", systemImage: "tag.fill")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                }
            }
        }
    }

    private func chip(_ title: String, count: Int, filter value: Filter, icon: String? = nil) -> some View {
        let selected = filter == value
        return Button { filter = value } label: {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon) }
                Text(title).lineLimit(1)
                Text("\(count)").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(selected ? Color.accentColor.opacity(0.22) : Color(.secondarySystemFill)))
            .overlay(Capsule().stroke(selected ? Color.accentColor : Color.clear, lineWidth: 1.5))
            .foregroundStyle(Color.primary)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var shelfContent: some View {
        switch filter {
        case .all:
            // Agrupados por categoría.
            group(title: store.categories.isEmpty ? nil : "Sin categoría", items: notebooks(in: nil))
            ForEach(store.categories) { category in
                group(title: category.name, items: notebooks(in: category.id))
            }
        case .none:
            group(title: nil, items: notebooks(in: nil))
        case .category(let id):
            let items = notebooks(in: id)
            if items.isEmpty {
                Text("Esta categoría está vacía. Mantén pulsado un cuaderno y elige «Mover a categoría».")
                    .foregroundStyle(.secondary)
            } else {
                group(title: nil, items: items)
            }
        }
    }

    @ViewBuilder
    private func group(title: String?, items: [Notebook]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                if let title {
                    Label(title, systemImage: "tag").font(.title3.weight(.semibold))
                }
                LazyVGrid(columns: columns, spacing: 32) {
                    ForEach(items) { nb in cell(nb) }
                }
            }
        }
    }

    private func cell(_ nb: Notebook) -> some View {
        NavigationLink(value: nb.id) {
            NotebookCoverView(notebook: nb)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Renombrar", systemImage: "pencil") {
                renameText = nb.title
                renamingID = nb.id
            }
            if supportsMultipleWindows {
                Button("Abrir en otra ventana", systemImage: "macwindow.badge.plus") {
                    openWindow(id: WindowGroups.notebook, value: nb.id)
                    checkWindowOpened()
                }
            }
            if store.notebooks.count > 1 {
                Menu("Ver junto a…", systemImage: "rectangle.split.2x1") {
                    ForEach(store.notebooks.filter { $0.id != nb.id }) { other in
                        Button(other.title) { openBeside(nb.id, other.id) }
                    }
                }
            }
            Menu("Mover a categoría", systemImage: "tag") {
                if nb.categoryID != nil {
                    Button("Sin categoría") { store.setCategory(nil, notebook: nb.id) }
                }
                ForEach(store.categories.filter { $0.id != nb.categoryID }) { category in
                    Button(category.name) { store.setCategory(category.id, notebook: nb.id) }
                }
                Button("Nueva categoría…", systemImage: "plus") {
                    promptText = ""
                    prompt = .newCategory(moving: nb.id)
                }
            }
            Button("Poner foto en la portada…", systemImage: "photo") {
                coverTarget = nb.id
                showCoverPicker = true
            }
            if nb.coverImage != nil {
                Button("Quitar la foto de la portada", systemImage: "photo.badge.minus") {
                    store.setCoverPhoto(nil, notebook: nb.id)
                }
            }
            Menu("Color de portada", systemImage: "paintpalette") {
                ForEach(Palette.colors.indices, id: \.self) { i in
                    Button(Palette.names[i]) { store.setNotebookColor(nb.id, i) }
                }
            }
            if nb.lock == nil {
                Button("Proteger con contraseña…", systemImage: "lock") {
                    passwordRequest = PasswordRequest(notebookID: nb.id, kind: .set)
                }
            } else {
                Button("Cambiar contraseña…", systemImage: "key") {
                    passwordRequest = PasswordRequest(notebookID: nb.id, kind: .set)
                }
                Button("Quitar contraseña…", systemImage: "lock.open") {
                    passwordRequest = PasswordRequest(notebookID: nb.id, kind: .remove)
                }
            }
            Divider()
            Button("Eliminar", systemImage: "trash", role: .destructive) {
                if nb.lock == nil {
                    deletingID = nb.id
                } else {
                    passwordRequest = PasswordRequest(notebookID: nb.id, kind: .deleteNotebook)
                }
            }
        }
    }

    /// Los cuadernos nuevos van a la categoría que se está viendo.
    private var currentCategory: UUID? {
        if case .category(let id) = filter { return id }
        return nil
    }

    private func apply(_ current: Prompt) {
        switch current {
        case .newCategory(let moving):
            guard let id = store.addCategory(promptText) else { return }
            if let moving { store.setCategory(id, notebook: moving) }
            filter = .category(id)
        case .renameCategory(let id):
            store.renameCategory(id, to: promptText)
        }
    }
}

// MARK: - Portada

struct NotebookCoverView: View {
    @EnvironmentObject private var store: LibraryStore
    let notebook: Notebook

    var body: some View {
        let color = Palette.color(notebook.colorIndex)
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .leading) {
                LinearGradient(
                    colors: [color, color.opacity(0.7)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                // Foto de la galería: llena la portada y se oscurece abajo para que se lea el título.
                if let name = notebook.coverImage, let photo = store.coverPhoto(name) {
                    GeometryReader { proxy in
                        Image(uiImage: photo)
                            .resizable()
                            .scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                    }
                    LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)
                }
                Rectangle()
                    .fill(Color.black.opacity(0.18))
                    .frame(width: 16)
                Text(notebook.title)
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)
                    .lineLimit(5)
                    .padding(.leading, 30)
                    .padding(.trailing, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .aspectRatio(3.0 / 4.0, contentMode: .fit)
            .overlay(alignment: .bottomTrailing) {
                if notebook.lock != nil {
                    Image(systemName: "lock.fill")
                        .font(.title3)
                        .foregroundStyle(.white)
                        .padding(12)
                        .accessibilityLabel("Protegido con contraseña")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 3)

            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var subtitle: String {
        let orientation = notebook.landscape ? " horizontal" : ""
        let pages = notebook.pageCount == 1 ? "1 hoja" : "\(notebook.pageCount) hojas"
        return "\(notebook.pageSize.label)\(orientation) · \(pages)"
    }
}

// MARK: - Nuevo cuaderno

struct NewNotebookSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var size: PageSize = .a4
    @State private var landscape = false
    @State private var colorIndex = 0
    @State private var category: UUID?

    init(initialCategory: UUID? = nil) {
        _category = State(initialValue: initialCategory)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Título") {
                    TextField("Nombre del cuaderno", text: $title)
                }
                if !store.categories.isEmpty {
                    Section("Categoría") {
                        Picker("Categoría", selection: $category) {
                            Text("Sin categoría").tag(UUID?.none)
                            ForEach(store.categories) { Text($0.name).tag(UUID?.some($0.id)) }
                        }
                    }
                }
                Section("Hoja") {
                    Picker("Tamaño", selection: $size) {
                        ForEach(PageSize.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Horizontal", isOn: $landscape)
                }
                Section("Color de portada") {
                    HStack(spacing: 10) {
                        ForEach(Palette.colors.indices, id: \.self) { i in
                            Circle()
                                .fill(Palette.color(i))
                                .frame(width: 30, height: 30)
                                .overlay(
                                    Circle().stroke(Color.primary, lineWidth: colorIndex == i ? 3 : 0)
                                )
                                .onTapGesture { colorIndex = i }
                        }
                    }
                }
            }
            .navigationTitle("Nuevo cuaderno")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Crear") {
                        store.addNotebook(title: title, size: size, landscape: landscape, colorIndex: colorIndex, category: category)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Ordenar categorías

/// Lista de categorías que se arrastran por el asa para cambiar su orden. Se guarda al momento.
struct CategoryOrderSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.categories) { category in
                        Label(category.name, systemImage: "tag")
                    }
                    .onMove { store.moveCategories(from: $0, to: $1) }
                } footer: {
                    Text("Arrastra por las tres rayas para cambiar el orden.")
                }
            }
            // Siempre en modo edición: las asas para arrastrar están a la vista.
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Ordenar categorías")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
        }
    }
}
