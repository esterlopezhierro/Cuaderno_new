import SwiftUI
import Combine

// MARK: - Dos cuadernos a la vez

extension Notification.Name {
    /// Pide a todos los lienzos que guarden ya su dibujo (antes de abrir o cerrar la vista dividida,
    /// para que la vista que se abre lea la tinta al día).
    static let flushInk = Notification.Name("cuadernos.flushInk")
}

/// Lo que necesita un editor cuando ocupa media pantalla.
struct SplitContext {
    /// Herramienta de dibujo común a las dos mitades.
    let tools: DrawingTools
    let onChangeNotebook: () -> Void
    /// Cierra esta mitad y deja la otra a pantalla completa.
    let onClose: () -> Void
}

/// Acción para abrir otro cuaderno junto al actual; la pone la estantería.
private struct OpenBesideKey: EnvironmentKey {
    static let defaultValue: ((UUID, UUID) -> Void)? = nil
}

extension EnvironmentValues {
    var openBeside: ((UUID, UUID) -> Void)? {
        get { self[OpenBesideKey.self] }
        set { self[OpenBesideKey.self] = newValue }
    }
}

/// Pareja de cuadernos abiertos en la vista dividida.
struct SplitPair: Identifiable {
    let id = UUID()
    let first: UUID
    let second: UUID
}

/// Pantalla partida por la mitad: en horizontal, un cuaderno a cada lado; en vertical, uno encima de otro.
/// Cada mitad es un editor completo.
struct SplitNotebooksView: View {
    private enum Side: String, Identifiable {
        case first, second
        var id: String { rawValue }
    }

    @State private var first: UUID
    @State private var second: UUID
    /// Se llama al salir, con el cuaderno que debe quedar abierto.
    private let onExit: (UUID) -> Void

    @EnvironmentObject private var store: LibraryStore
    @Environment(\.windowID) private var windowID
    @StateObject private var tools = DrawingTools()
    @State private var changing: Side?

    init(pair: SplitPair, onExit: @escaping (UUID) -> Void) {
        _first = State(initialValue: pair.first)
        _second = State(initialValue: pair.second)
        self.onExit = onExit
    }

    var body: some View {
        GeometryReader { geometry in
            let sideBySide = geometry.size.width > geometry.size.height
            // `AnyLayout` mantiene las dos mitades al girar el iPad.
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                half(.first)
                Rectangle()
                    .fill(Color(.separator))
                    .frame(width: sideBySide ? 3 : nil, height: sideBySide ? nil : 3)
                half(.second)
            }
        }
        // El teclado no debe cambiar la forma de partir la pantalla.
        .ignoresSafeArea(.keyboard)
        .background(Color(.systemBackground))
        .sheet(item: $changing) { side in
            NotebookPickerSheet(excluding: [first, second]) { chosen in
                NotificationCenter.default.post(name: .flushInk, object: nil)
                if side == .first { first = chosen } else { second = chosen }
                if let windowID { store.show([first, second], in: windowID) }
            }
        }
    }

    private func half(_ side: Side) -> some View {
        let id = side == .first ? first : second
        let other = side == .first ? second : first
        let context = SplitContext(
            tools: tools,
            onChangeNotebook: { changing = side },
            onClose: { onExit(other) }
        )
        return NavigationStack {
            LockGate(notebookID: id, split: context) {
                NotebookEditorView(notebookID: id, split: context)
            }
        }
        // Al cambiar de cuaderno, el editor empieza de cero.
        .id(id)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

/// Lista para elegir qué cuaderno poner al lado.
struct NotebookPickerSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    /// Cuadernos ya abiertos: no se puede abrir dos veces el mismo.
    let excluding: [UUID]
    let onPick: (UUID) -> Void

    var body: some View {
        let options = store.notebooks.filter { !excluding.contains($0.id) }
        NavigationStack {
            List(options) { nb in
                Button {
                    onPick(nb.id)
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Palette.color(nb.colorIndex))
                            .frame(width: 10, height: 36)
                        VStack(alignment: .leading) {
                            Text(nb.lock == nil ? nb.title : "🔒 \(nb.title)").foregroundStyle(Color.primary)
                            Text(nb.pageCount == 1 ? "1 hoja" : "\(nb.pageCount) hojas")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .overlay {
                if options.isEmpty {
                    ContentUnavailableView(
                        "No hay otro cuaderno",
                        systemImage: "books.vertical",
                        description: Text("Crea otro cuaderno desde la estantería para verlos a la vez.")
                    )
                }
            }
            .navigationTitle("Elegir cuaderno")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
            }
        }
    }
}
