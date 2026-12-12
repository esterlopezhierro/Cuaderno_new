import SwiftUI
import EventKit
import Combine
import UIKit

// MARK: - Qué calendarios se ven y de qué color es cada evento
//
// El calendario del sistema solo da un color por calendario. El color propio de cada evento lo guarda
// la app (en este dispositivo): no viaja a Google Calendar ni a otros aparatos.

struct AgendaPreferences {
    private enum Keys {
        static let hidden = "agenda.hiddenCalendars"
        static let colors = "agenda.eventColors"
    }

    private let defaults: UserDefaults

    private(set) var hiddenCalendars: Set<String> {
        didSet { defaults.set(Array(hiddenCalendars), forKey: Keys.hidden) }
    }

    /// Identificador del evento → «#RRGGBB».
    private var eventColors: [String: String] {
        didSet { defaults.set(eventColors, forKey: Keys.colors) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hiddenCalendars = Set(defaults.stringArray(forKey: Keys.hidden) ?? [])
        eventColors = defaults.dictionary(forKey: Keys.colors) as? [String: String] ?? [:]
    }

    func isVisible(_ calendarID: String) -> Bool { !hiddenCalendars.contains(calendarID) }

    mutating func setVisible(_ visible: Bool, _ calendarID: String) {
        if visible { hiddenCalendars.remove(calendarID) } else { hiddenCalendars.insert(calendarID) }
    }

    mutating func showOnly(_ calendarID: String, of all: [String]) {
        hiddenCalendars = Set(all.filter { $0 != calendarID })
    }

    mutating func showAll() { hiddenCalendars = [] }

    /// Un evento tiene varios identificadores y alguno puede cambiar al sincronizar: vale cualquiera.
    func color(for keys: [String]) -> String? {
        keys.lazy.compactMap { eventColors[$0] }.first
    }

    /// nil = volver al color del calendario.
    mutating func setColor(_ hex: String?, for keys: [String]) {
        var colors = eventColors
        for key in keys { colors[key] = hex }
        eventColors = colors
    }
}

/// Colores para elegir.
enum EventPalette {
    static let colors: [(name: String, hex: String)] = [
        ("Rojo", "#FF3B30"), ("Naranja", "#FF9500"), ("Amarillo", "#FFCC00"), ("Verde", "#34C759"),
        ("Turquesa", "#30B0C7"), ("Azul", "#007AFF"), ("Morado", "#AF52DE"), ("Rosa", "#FF2D92"),
        ("Marrón", "#A2845E"), ("Gris", "#8E8E93")
    ]
}

extension Color {
    init?(hex: String) {
        guard hex.count == 7, hex.hasPrefix("#"), let value = Int(hex.dropFirst(), radix: 16) else { return nil }
        self.init(
            .sRGB,
            red: Double((value >> 16) & 255) / 255,
            green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255
        )
    }

    var hexString: String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(self).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        // Los colores de pantallas de gama amplia pueden salirse de 0…1.
        func byte(_ x: CGFloat) -> Int { Int((min(1, max(0, x)) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }
}

// MARK: - Barra de calendarios

/// Todos los calendarios del dispositivo: toca uno para verlo u ocultarlo.
struct CalendarBar: View {
    @EnvironmentObject private var agenda: AgendaStore

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(agenda.calendars.sorted { name($0) < name($1) }, id: \.calendarIdentifier) { chip($0) }
                if !agenda.preferences.hiddenCalendars.isEmpty {
                    Button("Ver todos") { agenda.showAllCalendars() }
                        .font(.subheadline)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        }
    }

    /// Si dos cuentas tienen un calendario con el mismo nombre, se añade la cuenta.
    private func name(_ calendar: EKCalendar) -> String {
        let repeated = agenda.calendars.filter { $0.title == calendar.title }.count > 1
        return repeated ? "\(calendar.title) · \(calendar.source.title)" : calendar.title
    }

    private func chip(_ calendar: EKCalendar) -> some View {
        let id = calendar.calendarIdentifier
        let visible = agenda.preferences.isVisible(id)
        let color = Color(cgColor: calendar.cgColor)
        return Button {
            agenda.setVisible(!visible, calendarID: id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: visible ? "checkmark.circle.fill" : "circle").foregroundStyle(color)
                Text(name(calendar)).lineLimit(1)
            }
            .font(.subheadline)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(visible ? color.opacity(0.16) : Color(.secondarySystemFill)))
            .foregroundStyle(visible ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityValue(visible ? "visible" : "oculto")
        .contextMenu {
            Button("Ver solo este", systemImage: "eye") { agenda.showOnly(calendarID: id) }
            Button("Ver todos", systemImage: "eye.circle") { agenda.showAllCalendars() }
        }
    }
}

// MARK: - Elegir color

/// Fila de colores del editor de eventos. nil = el del calendario.
struct EventColorPicker: View {
    @Binding var hex: String?
    let calendarColor: Color

    private let columns = [GridItem(.adaptive(minimum: 38), spacing: 8)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 8) {
            swatch(nil, calendarColor, "Color del calendario", symbol: "calendar")
            ForEach(EventPalette.colors, id: \.hex) { option in
                swatch(option.hex, Color(hex: option.hex) ?? .gray, option.name)
            }
        }
        ColorPicker(
            "Otro color",
            selection: Binding(
                get: { hex.flatMap { Color(hex: $0) } ?? calendarColor },
                set: { hex = $0.hexString }
            ),
            supportsOpacity: false
        )
    }

    private func swatch(_ value: String?, _ color: Color, _ name: String, symbol: String? = nil) -> some View {
        Button {
            hex = value
        } label: {
            Circle()
                .fill(color)
                .frame(width: 30, height: 30)
                .overlay {
                    if let symbol { Image(systemName: symbol).font(.caption).foregroundStyle(.white) }
                }
                .padding(3)
                .overlay(Circle().stroke(Color.primary, lineWidth: hex == value ? 2.5 : 0))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(hex == value ? .isSelected : [])
    }
}

/// Submenú «Color» al mantener pulsado un evento (también en calendarios de solo lectura).
struct EventColorMenu: View {
    @EnvironmentObject private var agenda: AgendaStore
    let event: EKEvent

    var body: some View {
        Menu("Color", systemImage: "paintpalette") {
            Button("El del calendario", systemImage: "calendar") { agenda.setColor(nil, for: event) }
            ForEach(EventPalette.colors, id: \.hex) { option in
                Button {
                    agenda.setColor(option.hex, for: event)
                } label: {
                    Label {
                        Text(option.name)
                    } icon: {
                        Image(uiImage: Self.dot(option.hex))
                    }
                }
            }
        }
    }

    private static func dot(_ hex: String) -> UIImage {
        let color = UIColor(Color(hex: hex) ?? .gray)
        return UIImage(systemName: "circle.fill")?.withTintColor(color, renderingMode: .alwaysOriginal) ?? UIImage()
    }
}
