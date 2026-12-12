import SwiftUI
import Combine

/// Colección de plantillas guardadas, ordenadas en carpetas. Al tocar una se elige y el editor
/// pregunta dónde aplicarla.
struct TemplateGallerySheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("autoSaveTemplates") private var autoSave = true

    let onPick: (String) -> Void

    private enum Filter: Hashable {
        case all, none, folder(UUID)
    }

    /// Cuadro de texto pendiente (nombre de carpeta o de plantilla).
    private enum Prompt: Identifiable {
        case newFolder(moving: UUID?)
        case renameFolder(UUID)
        case renameTemplate(UUID)

        var id: String {
            switch self {
            case .newFolder(let t): return "new-\(t?.uuidString ?? "")"
            case .renameFolder(let f): return "folder-\(f)"
            case .renameTemplate(let t): return "template-\(t)"
            }
        }

        var title: String {
            switch self {
            case .newFolder: return "Nueva carpeta"
            case .renameFolder: return "Renombrar carpeta"
            case .renameTemplate: return "Renombrar plantilla"
            }
        }
    }

    @State private var filter: Filter = .all
    @State private var prompt: Prompt?
    @State private var promptText = ""

    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 20)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    settingsBox
                    if !store.savedTemplates.isEmpty || !store.templateFolders.isEmpty {
                        filterBar
                    }
                    content
                }
                .padding(20)
            }
            .navigationTitle("Mis plantillas")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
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
        }
        .presentationDetents([.large])
    }

    // MARK: Ajustes

    private var settingsBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Guardar automáticamente las plantillas que importe", isOn: $autoSave)
            Text("Si lo desactivas, solo se guardan las que elijas con «Guardar plantilla de esta hoja». Las páginas de un PDF importado nunca se guardan solas.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: Carpetas

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("Todas", count: store.savedTemplates.count, filter: .all)
                if !store.templateFolders.isEmpty {
                    chip("Sin carpeta", count: templates(in: nil).count, filter: .none)
                }
                ForEach(store.templateFolders) { folder in
                    chip(folder.name, count: templates(in: folder.id).count, filter: .folder(folder.id), icon: "folder")
                        .contextMenu {
                            Button("Renombrar carpeta", systemImage: "pencil") {
                                promptText = folder.name
                                prompt = .renameFolder(folder.id)
                            }
                            Button("Eliminar carpeta", systemImage: "trash", role: .destructive) {
                                if filter == .folder(folder.id) { filter = .all }
                                store.deleteTemplateFolder(folder.id)
                            }
                        }
                }
                Button {
                    promptText = ""
                    prompt = .newFolder(moving: nil)
                } label: {
                    Label("Carpeta", systemImage: "folder.badge.plus")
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

    private func templates(in folderID: UUID?) -> [SavedTemplate] {
        store.savedTemplates.filter { $0.folderID == folderID }
    }

    // MARK: Contenido

    @ViewBuilder
    private var content: some View {
        if store.savedTemplates.isEmpty {
            ContentUnavailableView(
                "Aún no hay plantillas guardadas",
                systemImage: "photo.on.rectangle",
                description: Text("Las plantillas que importes aparecerán aquí para reutilizarlas en cualquier cuaderno.")
            )
            Button("Crear una carpeta", systemImage: "folder.badge.plus") {
                promptText = ""
                prompt = .newFolder(moving: nil)
            }
            .frame(maxWidth: .infinity)
        } else {
            switch filter {
            case .all:
                // Agrupadas por carpeta.
                section(title: store.templateFolders.isEmpty ? nil : "Sin carpeta", items: templates(in: nil))
                ForEach(store.templateFolders) { folder in
                    section(title: folder.name, items: templates(in: folder.id))
                }
            case .none:
                section(title: nil, items: templates(in: nil))
            case .folder(let id):
                let items = templates(in: id)
                if items.isEmpty {
                    Text("Esta carpeta está vacía. Mantén pulsada una plantilla y elige «Mover a carpeta».")
                        .foregroundStyle(.secondary)
                } else {
                    section(title: nil, items: items)
                }
            }
        }
    }

    @ViewBuilder
    private func section(title: String?, items: [SavedTemplate]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                if let title {
                    Label(title, systemImage: "folder")
                        .font(.headline)
                }
                LazyVGrid(columns: columns, spacing: 20) {
                    ForEach(items) { card($0) }
                }
            }
        }
    }

    private func card(_ template: SavedTemplate) -> some View {
        Button {
            onPick(template.file)
            dismiss()
        } label: {
            VStack(spacing: 6) {
                ZStack {
                    Color.white
                    if let image = store.templateThumbnail(template.file) {
                        Image(uiImage: image).resizable().scaledToFit()
                    }
                }
                .frame(height: 180)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.4)))
                .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                Text(template.name)
                    .font(.caption)
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Renombrar", systemImage: "pencil") {
                promptText = template.name
                prompt = .renameTemplate(template.id)
            }
            Menu("Mover a carpeta", systemImage: "folder") {
                if template.folderID != nil {
                    Button("Sin carpeta") { store.moveSavedTemplate(template.id, to: nil) }
                }
                ForEach(store.templateFolders.filter { $0.id != template.folderID }) { folder in
                    Button(folder.name) { store.moveSavedTemplate(template.id, to: folder.id) }
                }
                Button("Nueva carpeta…", systemImage: "folder.badge.plus") {
                    promptText = ""
                    prompt = .newFolder(moving: template.id)
                }
            }
            Button("Quitar de mis plantillas", systemImage: "trash", role: .destructive) {
                store.removeSavedTemplate(template.id)
            }
        }
    }

    private func apply(_ current: Prompt) {
        switch current {
        case .newFolder(let moving):
            guard let id = store.addTemplateFolder(promptText) else { return }
            if let moving { store.moveSavedTemplate(moving, to: id) }
            filter = .folder(id)
        case .renameFolder(let id):
            store.renameTemplateFolder(id, to: promptText)
        case .renameTemplate(let id):
            store.renameSavedTemplate(id, to: promptText)
        }
    }
}
