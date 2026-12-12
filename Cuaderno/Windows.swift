import SwiftUI
import PencilKit
import UIKit

// MARK: - Varias ventanas
//
// Todas las ventanas comparten la misma biblioteca. Lo que es de cada una (a qué hoja ir desde una
// búsqueda, qué cuadernos tiene a la vista) se distingue con `\.windowID`.

enum WindowGroups {
    static let library = "estanteria"
    static let notebook = "cuaderno"
}

private struct WindowIDKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    var windowID: UUID? {
        get { self[WindowIDKey.self] }
        set { self[WindowIDKey.self] = newValue }
    }
}

extension Notification.Name {
    /// Se ha guardado el dibujo de una hoja: otras ventanas que la muestren deben ponerse al día.
    static let inkSaved = Notification.Name("cuadernos.inkSaved")
}

/// Con «Apps a pantalla completa» el sistema rechaza abrir otra ventana sin decir nada.
@MainActor
enum WindowRequest {
    /// true si, tras pedir una ventana, sigue habiendo solo una.
    static func wasRejected() async -> Bool {
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        return UIApplication.shared.connectedScenes.filter { $0.session.role == .windowApplication }.count < 2
    }
}

struct WindowRejectedAlert: ViewModifier {
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.background(
            Color.clear.alert("El iPad no deja abrir otra ventana", isPresented: $isPresented) {
                Button("Vale", role: .cancel) {}
            } message: {
                Text("Ve a Ajustes › Multitarea y gestos y elige «Apps en ventanas» (u «Organizador Visual»).")
            }
        )
    }
}

/// Para que un resultado escrito por la app se añada una sola vez aunque la hoja esté en dos ventanas.
final class InkClaim {
    var taken = false
}

/// Junta los cambios de dos lienzos de la misma hoja.
enum InkMerge {
    /// `theirs` es lo recién guardado por otro; `base`, lo último que este lienzo tenía guardado;
    /// `mine`, lo que tiene ahora. Se conservan los trazos nuevos y los borrados de los dos.
    static func merge(base: PKDrawing, mine: PKDrawing, theirs: PKDrawing) -> PKDrawing {
        if mine == base { return theirs }
        let before = Set(base.strokes.map(key))
        let now = Set(mine.strokes.map(key))
        let erased = before.subtracting(now)
        var strokes = theirs.strokes.filter { !erased.contains(key($0)) }
        let present = Set(strokes.map(key))
        strokes += mine.strokes.filter { !before.contains(key($0)) && !present.contains(key($0)) }
        return PKDrawing(strokes: strokes)
    }

    private static func key(_ stroke: PKStroke) -> String {
        let box = stroke.renderBounds
        return "\(stroke.path.creationDate.timeIntervalSinceReferenceDate)|\(Int(box.minX)),\(Int(box.minY)),\(Int(box.width)),\(Int(box.height))"
    }
}
