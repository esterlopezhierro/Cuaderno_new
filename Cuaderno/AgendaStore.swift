import SwiftUI
import EventKit
import Combine

/// Datos editables de un evento (lo que muestra el editor).
struct EventDraft {
    var title = ""
    var location = ""
    var notes = ""
    var isAllDay = true
    var start: Date
    var end: Date
    var calendarID: String?
    /// Color propio del evento («#RRGGBB»); nil = el del calendario.
    var colorHex: String?

    init(start: Date, end: Date? = nil) {
        self.start = start
        self.end = end ?? start
    }

    init(event: EKEvent) {
        title = event.title ?? ""
        location = event.location ?? ""
        notes = event.notes ?? ""
        isAllDay = event.isAllDay
        start = event.startDate ?? Date()
        end = event.endDate ?? event.startDate ?? Date()
        calendarID = event.calendar?.calendarIdentifier
    }
}

/// Agenda respaldada por el calendario del sistema (EventKit).
///
/// Si en Ajustes › Calendario tienes añadida tu cuenta de Google, los eventos que se crean
/// aquí se suben a Google Calendar y los que creas en el móvil o en la web aparecen aquí.
/// La sincronización con Google la hace iOS; la app solo lee y escribe en el calendario local.
@MainActor
final class AgendaStore: ObservableObject {

    enum Access {
        case unknown, granted, denied
    }

    @Published private(set) var access: Access = .unknown
    @Published private(set) var calendars: [EKCalendar] = []
    /// Eventos del mes visible, agrupados por día (inicio del día).
    @Published private(set) var eventsByDay: [Date: [EKEvent]] = [:]
    /// Identificador del calendario donde se guardan los eventos nuevos.
    @Published var writeCalendarID: String? {
        didSet { UserDefaults.standard.set(writeCalendarID, forKey: Keys.writeCalendar) }
    }

    /// Calendarios ocultos y colores de los eventos.
    @Published private(set) var preferences = AgendaPreferences()

    private enum Keys {
        static let writeCalendar = "agenda.writeCalendar"
    }

    private let eventStore = EKEventStore()
    /// Mes que enseña cada ventana: se cargan todos para que una no vacíe a otra.
    private var visibleMonths: [UUID?: Date] = [:]
    private var observer: AnyCancellable?
    let calendar = Calendar.current

    init() {
        writeCalendarID = UserDefaults.standard.string(forKey: Keys.writeCalendar)
        refreshAccess()
        // Cambios hechos desde fuera (sincronización con Google, app Calendario…).
        observer = NotificationCenter.default
            .publisher(for: .EKEventStoreChanged, object: eventStore)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reload() }
    }

    // MARK: Permisos

    private func refreshAccess() {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: access = .granted
        case .notDetermined: access = .unknown
        default: access = .denied
        }
        if access == .granted { reload() }
    }

    func requestAccess() async {
        let granted = (try? await eventStore.requestFullAccessToEvents()) ?? false
        access = granted ? .granted : .denied
        if granted { reload() }
    }

    // MARK: Lectura

    /// Calendarios donde se pueden crear eventos (con su cuenta, p. ej. "Google").
    var writableCalendars: [EKCalendar] {
        calendars.filter { $0.allowsContentModifications }
    }

    var writeCalendar: EKCalendar? {
        if let id = writeCalendarID, let c = writableCalendars.first(where: { $0.calendarIdentifier == id }) {
            return c
        }
        if let def = eventStore.defaultCalendarForNewEvents, def.allowsContentModifications { return def }
        return writableCalendars.first
    }

    func showMonth(_ date: Date, window: UUID? = nil) {
        visibleMonths[window] = date
        reload()
    }

    private func reload() {
        guard access == .granted else { return }
        calendars = eventStore.calendars(for: .event)
        var grouped: [Date: [EKEvent]] = [:]
        var loaded = Set<Date>()
        for month in Set(visibleMonths.values) {
            // Dos ventanas cercanas comparten días: cada día se llena una sola vez.
            let (days, events) = events(around: month)
            for (day, list) in events where !loaded.contains(day) { grouped[day] = list }
            loaded.formUnion(days)
        }
        eventsByDay = grouped
    }

    private func events(around month: Date) -> (days: [Date], events: [Date: [EKEvent]]) {
        guard let interval = calendar.dateInterval(of: .month, for: month) else { return ([], [:]) }
        // Un margen por los días de otros meses que se ven en la cuadrícula.
        let start = calendar.date(byAdding: .day, value: -7, to: interval.start) ?? interval.start
        let end = calendar.date(byAdding: .day, value: 7, to: interval.end) ?? interval.end
        // Ojo: una lista vacía en el predicado significaría «todos».
        let visible = calendars.filter { preferences.isVisible($0.calendarIdentifier) }
        let found = visible.isEmpty ? [] : eventStore.events(
            matching: eventStore.predicateForEvents(withStart: start, end: end, calendars: visible)
        )
        var grouped: [Date: [EKEvent]] = [:]
        for event in found {
            // Un evento de varios días aparece en cada uno de ellos.
            guard let start = event.startDate, let finish = event.endDate else { continue }
            let first = calendar.startOfDay(for: start)
            // En eventos con hora, el final es exclusivo (00:00 pertenece al día siguiente).
            let lastMoment = event.isAllDay ? finish : finish.addingTimeInterval(-1)
            let last = max(first, calendar.startOfDay(for: lastMoment))
            var day = first
            while day <= last && day < end {
                grouped[day, default: []].append(event)
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
        }
        for key in grouped.keys {
            grouped[key]?.sort { ($0.isAllDay ? 0 : 1, $0.startDate) < ($1.isAllDay ? 0 : 1, $1.startDate) }
        }
        var days: [Date] = []
        var day = start
        while day < end, let next = calendar.date(byAdding: .day, value: 1, to: day) {
            days.append(calendar.startOfDay(for: day))
            day = next
        }
        return (days, grouped.filter { days.contains($0.key) })
    }

    func events(on day: Date) -> [EKEvent] {
        eventsByDay[calendar.startOfDay(for: day)] ?? []
    }

    // MARK: Calendarios visibles

    func setVisible(_ visible: Bool, calendarID: String) {
        preferences.setVisible(visible, calendarID)
        reload()
    }

    func showOnly(calendarID: String) {
        preferences.showOnly(calendarID, of: calendars.map(\.calendarIdentifier))
        reload()
    }

    func showAllCalendars() {
        preferences.showAll()
        reload()
    }

    // MARK: Colores

    private func keys(_ event: EKEvent) -> [String] {
        [event.calendarItemExternalIdentifier, event.calendarItemIdentifier].compactMap { $0 }.filter { !$0.isEmpty }
    }

    func colorHex(for event: EKEvent) -> String? { preferences.color(for: keys(event)) }

    func color(for event: EKEvent) -> Color {
        colorHex(for: event).flatMap { Color(hex: $0) } ?? Color(cgColor: event.calendar.cgColor)
    }

    func setColor(_ hex: String?, for event: EKEvent) {
        preferences.setColor(hex, for: keys(event))
    }

    // MARK: Escritura

    /// Crea un evento de todo el día. Devuelve `false` si no se pudo guardar.
    @discardableResult
    func addEvent(title: String, day: Date) -> Bool {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard access == .granted, !clean.isEmpty, let target = writeCalendar else { return false }
        let event = EKEvent(eventStore: eventStore)
        event.title = clean
        event.calendar = target
        event.isAllDay = true
        event.startDate = calendar.startOfDay(for: day)
        event.endDate = event.startDate
        do {
            try eventStore.save(event, span: .thisEvent)
            preferences.setVisible(true, target.calendarIdentifier)
            reload()
            return true
        } catch {
            return false
        }
    }

    /// Crea un evento nuevo, o actualiza `editing` si se indica. Devuelve `false` si no se pudo guardar.
    @discardableResult
    func save(_ draft: EventDraft, editing: EKEvent? = nil) -> Bool {
        saveEvent(draft, editing: editing) != nil
    }

    /// Como `save`, pero devuelve el evento guardado (para enlazarlo con lo escrito en la agenda).
    func saveEvent(_ draft: EventDraft, editing: EKEvent? = nil) -> EKEvent? {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard access == .granted, !title.isEmpty else { return nil }

        let event = editing ?? EKEvent(eventStore: eventStore)
        let oldKeys = editing.map(keys) ?? []
        let chosen = writableCalendars.first { $0.calendarIdentifier == draft.calendarID }
        if let target = chosen ?? (editing == nil ? writeCalendar : nil) {
            if event.calendar?.calendarIdentifier != target.calendarIdentifier { event.calendar = target }
        }
        guard event.calendar != nil else { return nil }

        event.title = title
        let place = draft.location.trimmingCharacters(in: .whitespacesAndNewlines)
        event.location = place.isEmpty ? nil : place
        let notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        event.notes = notes.isEmpty ? nil : notes

        event.isAllDay = draft.isAllDay
        if draft.isAllDay {
            // En eventos de todo el día, el final es el último día (inclusive).
            let first = calendar.startOfDay(for: draft.start)
            event.startDate = first
            event.endDate = max(first, calendar.startOfDay(for: draft.end))
        } else {
            event.startDate = draft.start
            // El final nunca antes que el inicio; si coinciden, dura una hora.
            event.endDate = draft.end > draft.start ? draft.end : draft.start.addingTimeInterval(3600)
        }

        do {
            try eventStore.save(event, span: .thisEvent)
            // Al cambiar de calendario pueden cambiar los identificadores.
            preferences.setColor(nil, for: oldKeys)
            preferences.setColor(draft.colorHex, for: keys(event))
            preferences.setVisible(true, event.calendar.calendarIdentifier)
            reload()
            return event
        } catch {
            return nil
        }
    }

    /// El evento con ese identificador, si sigue existiendo en el calendario.
    func event(id: String) -> EKEvent? {
        guard access == .granted else { return nil }
        return eventStore.event(withIdentifier: id)
    }

    @discardableResult
    func updateTitle(_ event: EKEvent, to title: String) -> Bool {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        event.title = clean
        do {
            try eventStore.save(event, span: .thisEvent)
            reload()
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func delete(_ event: EKEvent, span: EKSpan = .thisEvent) -> Bool {
        do {
            try eventStore.remove(event, span: span)
            reload()
            return true
        } catch {
            return false
        }
    }
}
