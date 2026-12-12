import SwiftUI
import Combine
import PencilKit

// MARK: - Pestañas (secciones)

struct SectionTabsBar: View {
    let sections: [NotebookSection]
    let selectedID: UUID
    let onSelect: (UUID) -> Void
    let onAdd: () -> Void
    let onRename: (NotebookSection) -> Void
    let onColor: (UUID, Int) -> Void
    let onDelete: (UUID) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(sections) { section in
                        tab(section)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            Divider().frame(height: 24)
            Button(action: onAdd) {
                Image(systemName: "plus")
                    .frame(width: 44, height: 40)
            }
        }
        .background(.bar)
    }

    private func tab(_ section: NotebookSection) -> some View {
        let color = Palette.color(section.colorIndex)
        let selected = section.id == selectedID
        return Button { onSelect(section.id) } label: {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 10, height: 10)
                Text(section.title).lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(selected ? color.opacity(0.22) : Color(.secondarySystemFill)))
            .overlay(Capsule().stroke(selected ? color : Color.clear, lineWidth: 1.5))
            .foregroundStyle(Color.primary)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Renombrar", systemImage: "pencil") { onRename(section) }
            Menu("Color", systemImage: "paintpalette") {
                ForEach(Palette.colors.indices, id: \.self) { i in
                    Button(Palette.names[i]) { onColor(section.id, i) }
                }
            }
            Divider()
            Button("Eliminar pestaña", systemImage: "trash", role: .destructive) {
                onDelete(section.id)
            }
            .disabled(sections.count <= 1)
        }
    }
}

// MARK: - Panel izquierdo de hojas

struct PagePanel: View {
    @EnvironmentObject private var store: LibraryStore

    let notebook: Notebook
    let section: NotebookSection
    /// Hojas que se están viendo (una, o dos en la vista de libro).
    let selectedPageIDs: Set<UUID>
    let pageSize: CGSize
    let onSelect: (UUID) -> Void
    let onAdd: () -> Void
    let onDuplicate: (UUID) -> Void
    let onDelete: (UUID) -> Void
    let onToggleCover: (NotePage) -> Void
    let onMoveToSection: (UUID, UUID) -> Void

    @State private var editMode: EditMode = .inactive

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Hojas (\(section.pages.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button(editMode == .active ? "Listo" : "Ordenar") {
                    withAnimation { editMode = (editMode == .active) ? .inactive : .active }
                }
                .font(.subheadline)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            List {
                ForEach(Array(section.pages.enumerated()), id: \.element.id) { index, page in
                    row(index: index, page: page)
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                .onMove { from, to in
                    store.movePages(notebook: notebook.id, section: section.id, from: from, to: to)
                }
            }
            .listStyle(.plain)
            .environment(\.editMode, $editMode)

            Divider()

            Button(action: onAdd) {
                Label("Añadir hoja", systemImage: "plus.square")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
        }
        .background(Color(.secondarySystemBackground))
    }

    private func row(index: Int, page: NotePage) -> some View {
        let selected = selectedPageIDs.contains(page.id)
        let otherSections = notebook.sections.filter { $0.id != section.id }
        return VStack(spacing: 4) {
            PageThumbnailView(page: page, pageSize: pageSize)
                .frame(maxWidth: 120)
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(selected ? Color.accentColor : Color.gray.opacity(0.4), lineWidth: selected ? 3 : 1)
                )
                .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
            HStack(spacing: 4) {
                if page.isCover { Image(systemName: "book.closed.fill") }
                Text("\(index + 1)")
            }
            .font(.caption)
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { onSelect(page.id) }
        .contextMenu {
            Button(page.isCover ? "Quitar portada" : "Poner como portada (hoja sola)",
                   systemImage: page.isCover ? "book.closed.fill" : "book.closed") {
                onToggleCover(page)
            }
            Button("Duplicar hoja", systemImage: "plus.square.on.square") { onDuplicate(page.id) }
            if !otherSections.isEmpty {
                Menu("Mover a otra pestaña", systemImage: "arrow.right.square") {
                    ForEach(otherSections) { target in
                        Button(target.title) { onMoveToSection(page.id, target.id) }
                    }
                }
            }
            Divider()
            Button("Eliminar hoja", systemImage: "trash", role: .destructive) { onDelete(page.id) }
        }
    }
}

// MARK: - Miniatura

struct PageThumbnailView: View {
    @EnvironmentObject private var store: LibraryStore

    let page: NotePage
    let pageSize: CGSize

    @State private var image: UIImage?

    private var taskKey: String {
        "\(page.hashValue)-\(store.revisions[page.id, default: 0])-\(Int(pageSize.width))x\(Int(pageSize.height))"
    }

    var body: some View {
        ZStack {
            Color.white
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            }
        }
        .aspectRatio(pageSize.width / pageSize.height, contentMode: .fit)
        .task(id: taskKey) {
            await Task.yield()
            let drawing = store.loadDrawing(page.id)
            let template = page.templateFile.flatMap { store.templateThumbnail($0) }
            let media = page.mediaItems.compactMap { item in store.mediaImage(item).map { (item, $0) } }
            image = PageRenderer.image(page: page, size: pageSize, drawing: drawing, template: template, media: media, width: 240)
        }
    }
}

// MARK: - Render de una hoja a imagen

enum PageRenderer {
    /// Dibuja la hoja (plantilla + imágenes + tinta + texto) en una imagen de `width` puntos de ancho.
    static func image(
        page: NotePage, size: CGSize, drawing: PKDrawing, template: UIImage?,
        media: [(MediaItem, UIImage)], width: CGFloat
    ) -> UIImage {
        let scale = width / size.width
        let outSize = CGSize(width: width, height: size.height * scale)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true

        return UIGraphicsImageRenderer(size: outSize, format: format).image { ctx in
            draw(page: page, size: size, drawing: drawing, template: template, media: media,
                 in: ctx.cgContext, rect: CGRect(origin: .zero, size: outSize), inkQuality: 2)
        }
    }

    /// Pinta la hoja en `rect` (esquina superior izquierda como origen) de cualquier contexto,
    /// sea de imagen o de PDF. `inkQuality` son píxeles de tinta por punto de salida.
    /// Debe coincidir con cómo se pinta la hoja en pantalla (`PageView`).
    static func draw(
        page: NotePage, size: CGSize, drawing: PKDrawing, template: UIImage?, media: [(MediaItem, UIImage)],
        in cg: CGContext, rect outRect: CGRect, inkQuality: CGFloat
    ) {
        let scale = outRect.width / size.width
        let outSize = outRect.size

        UIGraphicsPushContext(cg)
        defer { UIGraphicsPopContext() }

        UIColor.white.setFill()
        cg.fill(outRect)

        // Plantilla, rellenando la hoja (igual que en pantalla).
        if let template, template.size.width > 0, template.size.height > 0 {
            let imageAspect = template.size.width / template.size.height
            let pageAspect = outSize.width / outSize.height
            let fill: CGRect
            if imageAspect > pageAspect {
                let w = outSize.height * imageAspect
                fill = CGRect(x: outRect.minX + (outSize.width - w) / 2, y: outRect.minY, width: w, height: outSize.height)
            } else {
                let h = outSize.width / imageAspect
                fill = CGRect(x: outRect.minX, y: outRect.minY + (outSize.height - h) / 2, width: outSize.width, height: h)
            }
            cg.saveGState()
            cg.clip(to: outRect)
            template.draw(in: fill)
            cg.restoreGState()
        }

        // Imágenes y vídeos (de estos, su fotograma con el símbolo de reproducir).
        cg.saveGState()
        cg.clip(to: outRect)
        for (item, picture) in media {
            let frame = CGRect(
                x: outRect.minX + CGFloat(item.x) * scale, y: outRect.minY + CGFloat(item.y) * scale,
                width: CGFloat(item.width) * scale, height: CGFloat(item.height) * scale
            )
            picture.draw(in: frame)
            if item.isVideo {
                let side = min(52 * scale, frame.height * 0.6)
                let circle = CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
                UIColor.black.withAlphaComponent(0.55).setFill()
                UIBezierPath(ovalIn: circle).fill()
                let triangle = UIBezierPath()
                triangle.move(to: CGPoint(x: circle.minX + side * 0.38, y: circle.minY + side * 0.28))
                triangle.addLine(to: CGPoint(x: circle.minX + side * 0.76, y: circle.midY))
                triangle.addLine(to: CGPoint(x: circle.minX + side * 0.38, y: circle.maxY - side * 0.28))
                triangle.close()
                UIColor.white.setFill()
                triangle.fill()
            }
        }
        cg.restoreGState()

        // Tinta (en modo claro, para que el negro no salga blanco).
        var ink: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            ink = drawing.image(from: CGRect(origin: .zero, size: size), scale: scale * inkQuality)
        }
        ink?.draw(in: outRect)

        // Texto escrito a máquina.
        cg.saveGState()
        cg.translateBy(x: outRect.minX, y: outRect.minY)
        cg.scaleBy(x: scale, y: scale)
        for box in page.textBoxes where !box.text.isEmpty {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: box.fontSize),
                .foregroundColor: UIColor.black
            ]
            let rect = CGRect(
                x: CGFloat(box.x) + 6, y: CGFloat(box.y) + 6,
                width: max(10, CGFloat(box.width) - 12), height: size.height
            )
            (box.text as NSString).draw(in: rect, withAttributes: attributes)
        }
        cg.restoreGState()
    }
}
