import SwiftUI
import Combine

@main
struct CuadernosApp: App {
    @StateObject private var store = LibraryStore()
    @StateObject private var agenda = AgendaStore()
    @StateObject private var searchIndex = SearchIndex()
    @Environment(\.scenePhase) private var scenePhase

    /// Al ejecutar las pruebas, la app anfitriona no abre ni indexa los cuadernos reales.
    private let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    var body: some Scene {
        WindowGroup(id: WindowGroups.library) { window(opening: nil) }
        // Una ventana que arranca directamente en un cuaderno.
        WindowGroup(id: WindowGroups.notebook, for: UUID.self) { $notebook in window(opening: notebook) }
    }

    @ViewBuilder
    private func window(opening notebook: UUID?) -> some View {
        if isTesting {
            Text("Ejecutando pruebas…")
        } else {
            LibraryView(opening: notebook)
                .environmentObject(store)
                .environmentObject(agenda)
                .environmentObject(searchIndex)
                .task { searchIndex.attach(store) }
                .onChange(of: scenePhase) { _, phase in
                    // Al salir de la app guardamos todo al instante.
                    if phase != .active { store.flushNow() }
                }
        }
    }
}
