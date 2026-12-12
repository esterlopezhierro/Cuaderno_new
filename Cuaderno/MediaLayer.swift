import SwiftUI
import Combine
import AVKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Imágenes y vídeos sobre la hoja
//
// Orden en la hoja: papel → plantilla → imágenes/vídeos → tinta → texto. Así se puede escribir encima
// de una foto. En modo «Teclado» se mueven, se cambian de tamaño y se borran (`MediaEditor`); los
// vídeos se reproducen a pantalla completa desde su botón.

/// Las imágenes (o el fotograma de cada vídeo), debajo de la tinta. No reciben toques.
struct MediaImagesLayer: View {
    @EnvironmentObject private var store: LibraryStore
    let items: [MediaItem]
    let size: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(items) { item in
                Group {
                    if let image = store.mediaImage(item) {
                        Image(uiImage: image).resizable()
                    } else {
                        Color.gray.opacity(0.2)
                    }
                }
                .frame(width: item.width, height: item.height)
                .offset(x: item.x, y: item.y)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}

/// Botón de reproducir de un vídeo.
struct PlayButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(.white, .black.opacity(0.55))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reproducir vídeo")
    }
}

/// Botones de reproducir cuando no se están editando los objetos (lápiz o escuchar).
struct MediaPlayLayer: View {
    let items: [MediaItem]
    let size: CGSize
    let onPlay: (MediaItem) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(items.filter(\.isVideo)) { item in
                PlayButton { onPlay(item) }
                    .frame(width: item.width, height: item.height)
                    .offset(x: item.x, y: item.y)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

/// Marco de una imagen en modo «Teclado»: arrastrar para mover, esquina para el tamaño, papelera.
struct MediaEditor: View {
    let item: MediaItem
    let pageSize: CGSize
    /// Posición mientras se arrastra (la usan también las imágenes de debajo).
    @Binding var live: MediaItem?
    let onCommit: (MediaItem) -> Void
    let onDelete: () -> Void
    let onPlay: () -> Void

    /// Cómo estaba al empezar el gesto.
    @State private var start: MediaItem?

    private var shown: MediaItem { live?.id == item.id ? live! : item }

    var body: some View {
        let current = shown
        ZStack {
            Rectangle()
                .fill(Color.blue.opacity(0.001))
                .overlay(Rectangle().stroke(Color.blue.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
                .gesture(move)
            if item.isVideo { PlayButton(action: onPlay) }
        }
        .frame(width: current.width, height: current.height)
        .overlay(alignment: .topTrailing) {
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white, .red)
            }
            .buttonStyle(.plain)
            .padding(4)
            .accessibilityLabel("Eliminar")
        }
        .overlay(alignment: .bottomTrailing) {
            Image(systemName: "arrow.up.left.and.arrow.down.right.circle.fill")
                .font(.system(size: 30))
                .foregroundStyle(.white, .blue)
                .padding(4)
                .contentShape(Rectangle())
                .gesture(resize)
                .accessibilityLabel("Cambiar tamaño")
        }
        .offset(x: current.x, y: current.y)
    }

    private var move: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("page"))
            .onChanged { value in
                var next = start ?? item
                start = next
                // Siempre queda un trozo dentro de la hoja.
                let dx = Double(value.translation.width), dy = Double(value.translation.height)
                let maxX = Double(pageSize.width) - 40, maxY = Double(pageSize.height) - 40
                next.x = min(max(next.x + dx, 40 - next.width), maxX)
                next.y = min(max(next.y + dy, 40 - next.height), maxY)
                live = next
            }
            .onEnded { _ in finish() }
    }

    private var resize: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("page"))
            .onChanged { value in
                var next = start ?? item
                start = next
                let aspect = next.height / max(next.width, 1)
                let wider: Double = next.width + Double(value.translation.width)
                next.width = min(max(wider, 80), Double(pageSize.width) * 1.2)
                next.height = next.width * aspect
                live = next
            }
            .onEnded { _ in finish() }
    }

    private func finish() {
        if let live, live.id == item.id { onCommit(live) }
        start = nil
        live = nil
    }
}

/// Reproductor a pantalla completa.
struct VideoSheet: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            VideoPlayer(player: player)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.white, .black.opacity(0.6))
            }
            .padding()
            .accessibilityLabel("Cerrar vídeo")
        }
        .onAppear {
            // Que suene aunque el iPad esté en silencio.
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let player = AVPlayer(url: url)
            self.player = player
            player.play()
        }
        .onDisappear { player?.pause() }
    }
}

// MARK: - Insertar

/// Copia temporal de un vídeo elegido en Fotos.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// Selectores de Fotos y Archivos para meter imágenes y vídeos en una hoja.
struct MediaInsertModifier: ViewModifier {
    @EnvironmentObject private var store: LibraryStore
    @Binding var showPhotos: Bool
    @Binding var showFiles: Bool
    let pageID: UUID
    let pageSize: CGSize
    let onInserted: () -> Void

    @State private var picked: PhotosPickerItem?
    @State private var busy = false
    @State private var failed = false
    /// Hoja que se estaba viendo al abrir el selector.
    @State private var target: UUID?

    func body(content: Content) -> some View {
        content
            .background(
                Color.clear.photosPicker(
                    isPresented: $showPhotos,
                    selection: $picked,
                    matching: .any(of: [.images, .videos])
                )
            )
            .background(
                Color.clear.fileImporter(isPresented: $showFiles, allowedContentTypes: [.image, .movie]) { result in
                    guard case .success(let url) = result else { return }
                    insertFile(url, into: target ?? pageID)
                }
            )
            .background(
                Color.clear.alert("No se pudo insertar", isPresented: $failed) {
                    Button("Vale", role: .cancel) {}
                }
            )
            .onChange(of: showPhotos) { _, show in if show { target = pageID } }
            .onChange(of: showFiles) { _, show in if show { target = pageID } }
            .onChange(of: picked) { _, item in
                guard let item else { return }
                picked = nil
                insertPicked(item, into: target ?? pageID)
            }
            .overlay {
                if busy {
                    ProgressView("Insertando…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
    }

    private func insertPicked(_ item: PhotosPickerItem, into page: UUID) {
        busy = true
        Task {
            defer { busy = false }
            if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
                guard let movie = try? await item.loadTransferable(type: PickedMovie.self) else {
                    failed = true
                    return
                }
                await addVideo(movie.url, to: page)
                try? FileManager.default.removeItem(at: movie.url)
            } else if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                addImage(image, to: page)
            } else {
                failed = true
            }
        }
    }

    private func insertFile(_ url: URL, into page: UUID) {
        busy = true
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
                busy = false
            }
            if UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
                await addVideo(url, to: page)
            } else if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                addImage(image, to: page)
            } else {
                failed = true
            }
        }
    }

    private func addImage(_ image: UIImage, to page: UUID) {
        if store.addImage(image, page: page, pageSize: pageSize) { onInserted() } else { failed = true }
    }

    private func addVideo(_ url: URL, to page: UUID) async {
        if await store.addVideo(url, page: page, pageSize: pageSize) { onInserted() } else { failed = true }
    }
}
