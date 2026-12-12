import SwiftUI
import PencilKit
import UIKit
import Combine

// MARK: - Herramientas de dibujo

/// Herramienta, color y grosor elegidos. Son los mismos para todas las hojas y se recuerdan
/// al cerrar la app.
@MainActor
final class DrawingTools: ObservableObject {
    enum Kind: String, CaseIterable, Identifiable, Codable {
        case pen, pencil, marker, strokeEraser, areaEraser, lasso
        // Los del boli comodín.
        case monoline, fountainPen, watercolor, crayon

        var id: String { rawValue }
        /// Estilos que salen al tocar el boli comodín.
        static let extraPens: [Kind] = [.monoline, .fountainPen, .watercolor, .crayon]

        var inkType: PKInkingTool.InkType? {
            switch self {
            case .pen: return .pen
            case .pencil: return .pencil
            case .marker: return .marker
            case .monoline: return .monoline
            case .fountainPen: return .fountainPen
            case .watercolor: return .watercolor
            case .crayon: return .crayon
            case .strokeEraser, .areaEraser, .lasso: return nil
            }
        }

        var isInk: Bool { inkType != nil }
        var isEraser: Bool { self == .strokeEraser || self == .areaEraser }

        var name: String {
            switch self {
            case .pen: return "Bolígrafo"
            case .pencil: return "Lápiz"
            case .marker: return "Subrayador"
            case .strokeEraser: return "Goma de trazo entero"
            case .areaEraser: return "Goma por zona"
            case .lasso: return "Lazo para seleccionar"
            case .monoline: return "Rotulador fino"
            case .fountainPen: return "Pluma"
            case .watercolor: return "Acuarela"
            case .crayon: return "Cera"
            }
        }

        var symbol: String {
            switch self {
            case .pen: return "pencil.tip"
            case .pencil: return "pencil"
            case .marker: return "highlighter"
            case .strokeEraser: return "eraser"
            case .areaEraser: return "eraser.line.dashed"
            case .lasso: return "lasso"
            case .monoline: return "scribble"
            case .fountainPen: return "paintbrush.pointed"
            case .watercolor: return "paintbrush"
            case .crayon: return "pencil.and.outline"
            }
        }

        /// Fino, medio y grueso.
        var widths: [Double] {
            switch self {
            case .pen: return [2, 4, 8]
            case .pencil: return [3, 6, 12]
            case .marker: return [12, 22, 36]
            case .areaEraser: return [12, 28, 56]
            case .strokeEraser, .lasso: return []
            case .monoline, .fountainPen, .watercolor, .crayon:
                let range = widthRange
                return [0.08, 0.25, 0.55].map { range.lowerBound + (range.upperBound - range.lowerBound) * $0 }
            }
        }

        /// Grosores posibles (para el deslizador).
        var widthRange: ClosedRange<Double> {
            if let inkType {
                let range = inkType.validWidthRange
                return Double(range.lowerBound)...Double(range.upperBound)
            }
            return 6...80
        }
    }

    /// Color en componentes, para poder guardarlo.
    struct Ink: Codable, Equatable {
        var red, green, blue: Double

        var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }
        var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: 1) }

        init(_ red: Double, _ green: Double, _ blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        init(_ color: Color) {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
            self.init(Double(r), Double(g), Double(b))
        }

        static let black = Ink(0, 0, 0)
        static let blue = Ink(0.05, 0.3, 0.85)
        static let red = Ink(0.85, 0.1, 0.1)
        static let green = Ink(0.1, 0.55, 0.2)
        static let yellow = Ink(1, 0.85, 0)
        static let presets: [Ink] = [.black, .blue, .red, .green, .yellow]
    }

    struct Selection: Codable, Equatable {
        var kind: Kind = .pen
        /// Color, grosor (en puntos) y opacidad de cada herramienta.
        var inks: [String: Ink] = [Kind.marker.rawValue: .yellow]
        var widths: [String: Double] = [:]
        var opacities: [String: Double] = [:]
    }

    @Published private(set) var state: Selection {
        didSet { defaults.set(try? JSONEncoder().encode(state), forKey: Self.key) }
    }

    /// Último lienzo en el que se ha escrito: sobre él actúan deshacer y rehacer.
    weak var lastCanvas: PKCanvasView?
    /// Hoja en la que se ha escrito por última vez.
    var lastPageID: UUID?
    /// Hoja que tiene la regla puesta (nil = sin regla).
    @Published private(set) var rulerPageID: UUID?

    private static let key = "drawingTools.v2"
    private let defaults: UserDefaults
    /// Herramienta a la que se vuelve al quitar la goma.
    private var beforeEraser: Kind = .pen
    private var lastToggle = Date.distantPast

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let data = defaults.data(forKey: Self.key)
        state = data.flatMap { try? JSONDecoder().decode(Selection.self, from: $0) } ?? Selection()
    }

    var kind: Kind { state.kind }
    var ink: Ink { state.inks[kind.rawValue] ?? .black }
    var opacity: Double { state.opacities[kind.rawValue] ?? 1 }

    var width: Double {
        let presets = kind.widths
        guard !presets.isEmpty else { return 0 }
        return state.widths[kind.rawValue] ?? presets[1]
    }

    var tool: PKTool {
        if let inkType = kind.inkType {
            return PKInkingTool(inkType, color: ink.uiColor.withAlphaComponent(CGFloat(opacity)), width: CGFloat(width))
        }
        switch kind {
        case .areaEraser: return PKEraserTool(.bitmap, width: CGFloat(width))
        case .lasso: return PKLassoTool()
        default: return PKEraserTool(.vector)
        }
    }

    func select(_ kind: Kind) {
        if kind.isEraser && !state.kind.isEraser { beforeEraser = state.kind }
        state.kind = kind
    }

    func setInk(_ ink: Ink) {
        guard kind.isInk else { return }
        state.inks[kind.rawValue] = ink
    }

    func setWidth(_ width: Double) { state.widths[kind.rawValue] = width }

    func setOpacity(_ opacity: Double) { state.opacities[kind.rawValue] = opacity }

    /// Doble toque del Pencil: goma ↔ herramienta anterior.
    func toggleEraser() {
        // En pantalla partida hay dos barras y las dos reciben el mismo doble toque.
        guard Date().timeIntervalSince(lastToggle) > 0.3 else { return }
        lastToggle = Date()
        select(kind.isEraser ? beforeEraser : .strokeEraser)
    }

    /// true si la regla está en alguna de las hojas a la vista.
    func hasRuler(on pages: [UUID]) -> Bool {
        rulerPageID.map(pages.contains) ?? false
    }

    /// Pone la regla en la hoja a la vista en la que se estaba escribiendo (o la primera), o la quita.
    func setRuler(_ on: Bool, visible pages: [UUID]) {
        rulerPageID = on ? (lastPageID.flatMap { pages.contains($0) ? $0 : nil } ?? pages.first) : nil
    }

    func undo() { lastCanvas?.undoManager?.undo() }
    func redo() { lastCanvas?.undoManager?.redo() }
}

// MARK: - Barra fija

/// Barra de herramientas anclada encima de la hoja. A diferencia de la del sistema, no flota,
/// no se encoge ni se aparta al escribir.
struct DrawingToolbar: View {
    @ObservedObject var tools: DrawingTools
    /// Hojas a la vista (para saber dónde poner la regla).
    let pageIDs: [UUID]
    @Environment(\.preferredPencilDoubleTapAction) private var doubleTapAction
    @State private var showExtras = false
    @State private var showErasers = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                button("Deshacer", "arrow.uturn.backward") { tools.undo() }
                button("Rehacer", "arrow.uturn.forward") { tools.redo() }
                separator

                ForEach([DrawingTools.Kind.pen, .pencil, .marker]) { kind in
                    button(kind.name, kind.symbol, selected: tools.kind == kind) { tools.select(kind) }
                }
                eraserButton
                extrasButton
                button(DrawingTools.Kind.lasso.name, DrawingTools.Kind.lasso.symbol, selected: tools.kind == .lasso) {
                    tools.select(.lasso)
                }

                if tools.kind.isInk {
                    separator
                    ForEach(DrawingTools.Ink.presets.indices, id: \.self) { index in
                        swatch(DrawingTools.Ink.presets[index])
                    }
                    ColorPicker(
                        "Otro color",
                        selection: Binding(get: { tools.ink.color }, set: { tools.setInk(DrawingTools.Ink($0)) }),
                        supportsOpacity: false
                    )
                    .labelsHidden()
                    .padding(.horizontal, 6)
                }

                if !tools.kind.widths.isEmpty {
                    separator
                    ForEach(0..<3, id: \.self) { widthButton($0) }
                }
            }
            .padding(.horizontal, 10)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: 48)
        .background(Color(.systemBackground))
        .onPencilDoubleTap { _ in
            if doubleTapAction != .ignore { tools.toggleEraser() }
        }
    }

    /// Un solo botón para las gomas: un toque coge la de trazo entero; otro toque, ya con la goma
    /// puesta, deja elegir cuál.
    private var eraserButton: some View {
        let active = tools.kind.isEraser
        return button("Goma", active ? tools.kind.symbol : DrawingTools.Kind.strokeEraser.symbol, selected: active) {
            if tools.kind.isEraser {
                showErasers = true
            } else {
                tools.select(.strokeEraser)
            }
        }
        .popover(isPresented: $showErasers) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach([DrawingTools.Kind.strokeEraser, .areaEraser]) { kind in
                    Button {
                        tools.select(kind)
                        showErasers = false
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: kind.symbol).frame(width: 28)
                            Text(kind.name)
                            Spacer()
                            if tools.kind == kind { Image(systemName: "checkmark") }
                        }
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            .frame(width: 280)
            .presentationCompactAdaptation(.popover)
        }
    }

    /// Boli comodín: el resto de estilos, grosor, opacidad y regla.
    private var extrasButton: some View {
        let extra = DrawingTools.Kind.extraPens.contains(tools.kind)
        return button("Más bolis", extra ? tools.kind.symbol : "pencil.and.scribble", selected: extra) {
            showExtras = true
        }
        .popover(isPresented: $showExtras) {
            extrasPanel
                .presentationCompactAdaptation(.popover)
        }
    }

    private var extrasPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(DrawingTools.Kind.extraPens) { kind in
                Button { tools.select(kind) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: kind.symbol).frame(width: 28)
                        Text(kind.name)
                        Spacer()
                        if tools.kind == kind { Image(systemName: "checkmark") }
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if !tools.kind.widths.isEmpty {
                Divider().padding(.vertical, 6)
                Text("Grosor de «\(tools.kind.name)»").font(.footnote).foregroundStyle(.secondary)
                Slider(
                    value: Binding(get: { tools.width }, set: { tools.setWidth($0) }),
                    in: tools.kind.widthRange
                )
                .accessibilityLabel("Grosor")
            }
            if tools.kind.isInk {
                Text("Opacidad").font(.footnote).foregroundStyle(.secondary)
                Slider(
                    value: Binding(get: { tools.opacity }, set: { tools.setOpacity($0) }),
                    in: 0.1...1
                )
                .accessibilityLabel("Opacidad")
            }

            Divider().padding(.vertical, 6)
            Toggle("Regla", systemImage: "ruler", isOn: Binding(
                get: { tools.hasRuler(on: pageIDs) },
                set: { tools.setRuler($0, visible: pageIDs) }
            ))
        }
        .padding(16)
        .frame(width: 280)
    }

    private var separator: some View {
        Divider().frame(height: 24).padding(.horizontal, 6)
    }

    private func icon(_ symbol: String, selected: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 20))
            .frame(width: 42, height: 38)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.18) : .clear))
            .foregroundStyle(selected ? Color.accentColor : Color.primary)
            .contentShape(Rectangle())
    }

    private func button(_ name: String, _ symbol: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            icon(symbol, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func swatch(_ ink: DrawingTools.Ink) -> some View {
        Button { tools.setInk(ink) } label: {
            Circle()
                .fill(ink.color)
                .frame(width: 24, height: 24)
                .padding(4)
                .overlay(Circle().stroke(tools.ink == ink ? Color.accentColor : .clear, lineWidth: 2.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Color")
    }

    private func widthButton(_ index: Int) -> some View {
        let preset = tools.kind.widths[index]
        let selected = abs(tools.width - preset) < 0.01
        return Button { tools.setWidth(preset) } label: {
            Circle()
                .fill(Color.primary)
                .frame(width: CGFloat(6 + index * 5), height: CGFloat(6 + index * 5))
                .frame(width: 34, height: 38)
                .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.18) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(["Fino", "Medio", "Grueso"][index])
    }
}
