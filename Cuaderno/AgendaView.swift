import SwiftUI
import PencilKit
import EventKit
import Combine

// MARK: - Vista mensual

enum AgendaMode: String, CaseIterable, Identifiable {
    case month, week
    var id: String { rawValue }
    var label: String { self == .month ? "Mes" : "Semana" }
}

/// Agenda: calendario mensual o semanal. Toca un día para ver sus eventos o escribir uno nuevo a mano.
struct AgendaView: View {
    @EnvironmentObject private var agenda: AgendaStore
    @Environment(\.windowID) private var windowID

    @AppStorage("fingerDrawing") private var fingerDrawing = false
    @AppStorage("agendaMode") private var mode: AgendaMode = .month
    /// Fecha en la que está la agenda (su mes, o su semana).
    @State private var month = Date()
    @State private var sheet: AgendaSheet?
    /// Trazo en curso sobre la cuadrícula (en coordenadas de la cuadrícula).
    @State private var linePoints: [CGPoint] = []

    private var cal: Calendar { agenda.calendar }

    var body: some View {
        Group {
            switch agenda.access {
            case .granted:
                if mode == .month { monthContent } else { weekContent }
            case .unknown:
                ContentUnavailableView {
                    Label("Agenda con Google Calendar", systemImage: "calendar")
                } description: {
                    Text("Para ver y guardar tus eventos, la app necesita acceso al calendario del dispositivo. Si tu cuenta de Google está añadida en Ajustes › Calendario, se sincroniza con el móvil.")
                } actions: {
                    Button("Dar acceso al calendario") {
                        Task { await agenda.requestAccess() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            case .denied:
                ContentUnavailableView {
                    Label("Sin acceso al calendario", systemImage: "calendar.badge.exclamationmark")
                } description: {
                    Text("Activa el acceso al calendario para Cuadernos en Ajustes › Privacidad y seguridad › Calendarios.")
                } actions: {
                    Button("Abrir Ajustes") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                }
            }
        }
        .navigationTitle("Agenda")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if agenda.access == .granted {
                ToolbarItem(placement: .topBarTrailing) { calendarMenu }
            }
        }
        .onAppear { agenda.showMonth(month, window: windowID) }
        .onChange(of: month) { _, new in agenda.showMonth(new, window: windowID) }
        .sheet(item: $sheet) { item in
            switch item {
            case .day(let date):
                DayDetailSheet(day: date)
            case .range(let start, let end):
                EventEditorSheet(start: start, end: end)
            }
        }
    }

    // MARK: Contenido del mes

    private var monthContent: some View {
        VStack(spacing: 0) {
            header
            CalendarBar()
            weekdayRow
            Divider()
            grid
            Text(fingerDrawing
                 ? "Traza una línea sobre varios días para crear una entrada."
                 : "Traza una línea con el Apple Pencil sobre varios días para crear una entrada.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
        .background(Color(.systemBackground))
    }

    // MARK: Contenido de la semana

    private var weekContent: some View {
        VStack(spacing: 0) {
            header
            CalendarBar()
            Divider()
            AgendaWeekView(focus: month, onOpenDay: { sheet = .day($0) })
            Text(fingerDrawing
                 ? "Escribe en la franja de cada día: se pasa a texto solo."
                 : "Escribe con el Apple Pencil en la franja de cada día: se pasa a texto solo.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
        .background(Color(.systemBackground))
    }

    private var title: String {
        guard mode == .week, let week = cal.dateInterval(of: .weekOfYear, for: month),
              let last = cal.date(byAdding: .day, value: 6, to: week.start) else {
            return month.formatted(.dateTime.month(.wide).year()).capitalized
        }
        let start = week.start.formatted(.dateTime.day().month(.abbreviated))
        let end = last.formatted(.dateTime.day().month(.abbreviated).year())
        return "\(start) – \(end)"
    }

    private var header: some View {
        HStack(spacing: 16) {
            Button { shift(-1) } label: { Image(systemName: "chevron.left") }
            Text(title)
                .font(.title2.bold())
                .frame(minWidth: 200)
            Button { shift(1) } label: { Image(systemName: "chevron.right") }
            Spacer()
            Picker("Vista", selection: $mode) {
                ForEach(AgendaMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(width: 180)
            Button("Hoy") { month = Date() }
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var weekdayRow: some View {
        HStack(spacing: 0) {
            ForEach(weekdaySymbols, id: \.self) { symbol in
                Text(symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.bottom, 6)
    }

    private var weekdaySymbols: [String] {
        let symbols = cal.shortStandaloneWeekdaySymbols
        let first = cal.firstWeekday - 1
        return Array(symbols[first...] + symbols[..<first]).map { $0.capitalized }
    }

    private var grid: some View {
        GeometryReader { geo in
            let monthWeeks = weeks(of: month)
            let covered = coveredDays(linePoints, size: geo.size, weeks: monthWeeks)
            ZStack {
                VStack(spacing: 0) {
                    ForEach(monthWeeks.indices, id: \.self) { w in
                        HStack(spacing: 0) {
                            ForEach(monthWeeks[w], id: \.self) { day in
                                DayCell(
                                    day: day,
                                    inMonth: cal.isDate(day, equalTo: month, toGranularity: .month),
                                    isToday: cal.isDateInToday(day),
                                    highlighted: covered.contains(day),
                                    events: agenda.events(on: day)
                                )
                            }
                        }
                    }
                }

                // El trazo mientras se dibuja.
                Canvas { context, _ in
                    guard linePoints.count > 1 else { return }
                    var path = Path()
                    path.addLines(linePoints)
                    context.stroke(
                        path,
                        with: .color(.accentColor),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round)
                    )
                }
                .allowsHitTesting(false)

                GridTouchOverlay(
                    allowFinger: fingerDrawing,
                    onTap: { point in
                        if let day = day(at: point, size: geo.size, weeks: monthWeeks) {
                            sheet = .day(day)
                        }
                    },
                    onLine: { linePoints = $0 },
                    onLineEnd: { points in
                        let days = coveredDays(points, size: geo.size, weeks: monthWeeks).sorted()
                        linePoints = []
                        if let first = days.first, let last = days.last {
                            sheet = .range(first, last)
                        }
                    }
                )
            }
        }
    }

    /// Día que hay bajo un punto de la cuadrícula.
    private func day(at point: CGPoint, size: CGSize, weeks: [[Date]]) -> Date? {
        guard !weeks.isEmpty, size.width > 0, size.height > 0 else { return nil }
        let col = min(6, max(0, Int(point.x / (size.width / 7))))
        let row = min(weeks.count - 1, max(0, Int(point.y / (size.height / CGFloat(weeks.count)))))
        return weeks[row][col]
    }

    /// Todos los días entre el primero y el último punto del trazo (de fecha menor a mayor).
    private func coveredDays(_ points: [CGPoint], size: CGSize, weeks: [[Date]]) -> Set<Date> {
        guard let a = points.first, let b = points.last,
              let d1 = day(at: a, size: size, weeks: weeks),
              let d2 = day(at: b, size: size, weeks: weeks) else { return [] }
        var day = min(d1, d2)
        let last = max(d1, d2)
        var result = Set<Date>()
        while day <= last {
            result.insert(day)
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return result
    }

    /// Semanas completas (de `firstWeekday` a 7 días) que cubren el mes.
    private func weeks(of date: Date) -> [[Date]] {
        guard let interval = cal.dateInterval(of: .month, for: date) else { return [] }
        let startOfMonth = interval.start
        let weekday = cal.component(.weekday, from: startOfMonth)
        let lead = (weekday - cal.firstWeekday + 7) % 7
        guard let gridStart = cal.date(byAdding: .day, value: -lead, to: startOfMonth) else { return [] }
        let daysInMonth = cal.range(of: .day, in: .month, for: date)?.count ?? 30
        let rows = Int(ceil(Double(lead + daysInMonth) / 7))
        return (0..<rows).map { r in
            (0..<7).compactMap { c in cal.date(byAdding: .day, value: r * 7 + c, to: gridStart) }
        }
    }

    private func shift(_ delta: Int) {
        let unit: Calendar.Component = mode == .week ? .weekOfYear : .month
        month = cal.date(byAdding: unit, value: delta, to: month) ?? month
    }

    // MARK: Calendario de destino

    private var calendarMenu: some View {
        Menu {
            Toggle("Trazar líneas con el dedo", isOn: $fingerDrawing)
            Section("Guardar eventos nuevos en") {
                Picker("Calendario", selection: Binding(
                    get: { agenda.writeCalendar?.calendarIdentifier ?? "" },
                    set: { agenda.writeCalendarID = $0 }
                )) {
                    ForEach(agenda.writableCalendars, id: \.calendarIdentifier) { c in
                        Text("\(c.title) · \(c.source.title)").tag(c.calendarIdentifier)
                    }
                }
            }
        } label: {
            Label("Calendario", systemImage: "calendar.badge.plus")
        }
    }
}

private enum AgendaSheet: Identifiable {
    case day(Date)
    case range(Date, Date)

    var id: String {
        switch self {
        case .day(let d): return "day-\(d.timeIntervalSince1970)"
        case .range(let a, let b): return "range-\(a.timeIntervalSince1970)-\(b.timeIntervalSince1970)"
        }
    }
}

/// Recoge los toques sobre la cuadrícula: toque = abrir el día; trazo con el Apple Pencil
/// (o con el dedo, si está activado) = rango de días.
private struct GridTouchOverlay: UIViewRepresentable {
    let allowFinger: Bool
    let onTap: (CGPoint) -> Void
    let onLine: ([CGPoint]) -> Void
    let onLineEnd: ([CGPoint]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tap(_:)))
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(tap)
        coordinator.pan = pan
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        var types = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        if allowFinger { types.append(NSNumber(value: UITouch.TouchType.direct.rawValue)) }
        coordinator.pan?.allowedTouchTypes = types
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: GridTouchOverlay?
        var pan: UIPanGestureRecognizer?
        private var points: [CGPoint] = []

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            parent?.onTap(gesture.location(in: gesture.view))
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            let location = gesture.location(in: gesture.view)
            switch gesture.state {
            case .began:
                // El gesto empieza tras unos puntos de recorrido: recuperamos dónde se puso el lápiz.
                let t = gesture.translation(in: gesture.view)
                points = [CGPoint(x: location.x - t.x, y: location.y - t.y), location]
                parent?.onLine(points)
            case .changed:
                points.append(location)
                parent?.onLine(points)
            case .ended:
                points.append(location)
                parent?.onLineEnd(points)
                points = []
            default:
                points = []
                parent?.onLineEnd([])
            }
        }
    }
}

// MARK: - Celda de un día

private struct DayCell: View {
    @EnvironmentObject private var agenda: AgendaStore

    let day: Date
    let inMonth: Bool
    let isToday: Bool
    let highlighted: Bool
    let events: [EKEvent]

    private let maxShown = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(Calendar.current.component(.day, from: day))")
                .font(.subheadline.weight(isToday ? .bold : .regular))
                .foregroundStyle(isToday ? Color.white : (inMonth ? Color.primary : Color.secondary))
                .frame(width: 26, height: 26)
                .background(Circle().fill(isToday ? Color.accentColor : Color.clear))

            ForEach(events.prefix(maxShown), id: \.eventIdentifier) { event in
                Text(label(for: event))
                    .font(.caption2)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 3)
                            .fill(agenda.color(for: event).opacity(0.32))
                    )
            }
            if events.count > maxShown {
                Text("+\(events.count - maxShown) más")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(inMonth ? Color.clear : Color(.secondarySystemBackground).opacity(0.6))
        .background(highlighted ? Color.accentColor.opacity(0.18) : Color.clear)
        .overlay(Rectangle().stroke(Color.gray.opacity(0.25), lineWidth: 0.5))
        .contentShape(Rectangle())
    }

    /// Los eventos con hora llevan la hora delante.
    private func label(for event: EKEvent) -> String {
        let title = event.title ?? ""
        guard !event.isAllDay, let start = event.startDate else { return title }
        return "\(start.formatted(date: .omitted, time: .shortened)) \(title)"
    }
}

// MARK: - Detalle de un día

struct EditTarget: Identifiable {
    let id = UUID()
    let event: EKEvent
}

/// Eventos del día y zona para escribir a mano lo que quieres recordar.
struct DayDetailSheet: View {
    @EnvironmentObject private var agenda: AgendaStore
    @Environment(\.dismiss) private var dismiss

    let day: Date

    @State private var drawing = PKDrawing()
    @State private var recognized = ""
    @State private var isRecognizing = false
    @State private var showReview = false
    @State private var typed = ""
    @State private var editing: EditTarget?
    @State private var showNewEditor = false
    @State private var pendingDelete: EKEvent?
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            List {
                Section("Eventos") {
                    let events = agenda.events(on: day)
                    if events.isEmpty {
                        Text("No hay nada apuntado este día.").foregroundStyle(.secondary)
                    }
                    ForEach(events, id: \.eventIdentifier) { event in
                        HStack(spacing: 10) {
                            Circle().fill(agenda.color(for: event)).frame(width: 10, height: 10)
                            VStack(alignment: .leading) {
                                Text(event.title ?? "")
                                Text(timeText(event)).font(.caption).foregroundStyle(.secondary)
                                if let place = event.location, !place.isEmpty {
                                    Label(place, systemImage: "mappin.and.ellipse")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if event.calendar.allowsContentModifications {
                                Button {
                                    pendingDelete = event
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.red)
                                        .frame(width: 36, height: 36)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Eliminar evento")
                            } else {
                                Image(systemName: "lock")
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Calendario de solo lectura")
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard event.calendar.allowsContentModifications else { return }
                            editing = EditTarget(event: event)
                        }
                        .swipeActions {
                            if event.calendar.allowsContentModifications {
                                Button("Eliminar", systemImage: "trash", role: .destructive) { pendingDelete = event }
                            }
                        }
                        .contextMenu {
                            EventColorMenu(event: event)
                            if event.calendar.allowsContentModifications {
                                Button("Editar", systemImage: "pencil") { editing = EditTarget(event: event) }
                                Button("Eliminar", systemImage: "trash", role: .destructive) { pendingDelete = event }
                            }
                        }
                    }
                }

                Section {
                    HandwritingPad(drawing: $drawing)
                        .frame(height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.4)))
                    HStack {
                        Button("Borrar", role: .destructive) { drawing = PKDrawing() }
                            .disabled(drawing.bounds.isEmpty)
                        Spacer()
                        Button {
                            Task { await convert() }
                        } label: {
                            if isRecognizing {
                                ProgressView()
                            } else {
                                Label("Convertir a texto", systemImage: "text.viewfinder")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(drawing.bounds.isEmpty || isRecognizing)
                    }
                } header: {
                    Text("Escribe a mano")
                } footer: {
                    Text("Una línea = un evento. Revisarás el texto antes de guardarlo.")
                }

                Section {
                    Button("Nuevo evento con hora, lugar o varios días…", systemImage: "calendar.badge.plus") {
                        showNewEditor = true
                    }
                }

                Section("O con el teclado") {
                    HStack {
                        TextField("Nuevo evento", text: $typed)
                            .submitLabel(.done)
                            .onSubmit(addTyped)
                        Button("Añadir", action: addTyped)
                            .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .navigationTitle(day.formatted(.dateTime.weekday(.wide).day().month(.wide)).capitalized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Listo") { dismiss() } }
            }
            .sheet(isPresented: $showReview) { reviewSheet }
            .eventDeletion($pendingDelete, onFailed: { saveFailed = true })
            .sheet(item: $editing) { target in
                EventEditorSheet(event: target.event)
            }
            .sheet(isPresented: $showNewEditor) {
                EventEditorSheet(start: day)
            }
            .alert("No se pudo hacer el cambio en el calendario", isPresented: $saveFailed) {
                Button("Vale", role: .cancel) {}
            }
        }
        .presentationDetents([.large])
    }

    // MARK: Revisión del texto reconocido

    private var reviewSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                Text("Corrige lo que haga falta. Cada línea será un evento.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextEditor(text: $recognized)
                    .padding(6)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.4)))
            }
            .padding()
            .navigationTitle("Texto reconocido")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { showReview = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Guardar en calendario") { saveRecognized() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Acciones

    private func convert() async {
        isRecognizing = true
        let lines = await HandwritingRecognizer.recognize(drawing)
        isRecognizing = false
        recognized = lines.isEmpty ? "" : lines.joined(separator: "\n")
        showReview = true
    }

    private func saveRecognized() {
        let lines = recognized
            .split(whereSeparator: \.isNewline)
            .map { String($0) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let allSaved = lines.allSatisfy { agenda.addEvent(title: $0, day: day) }
        showReview = false
        if allSaved {
            drawing = PKDrawing()
        } else {
            saveFailed = true
        }
    }

    private func addTyped() {
        if agenda.addEvent(title: typed, day: day) {
            typed = ""
        } else {
            saveFailed = true
        }
    }

    private func timeText(_ event: EKEvent) -> String {
        guard let start = event.startDate, let end = event.endDate else { return "" }
        if event.isAllDay {
            let cal = agenda.calendar
            if cal.isDate(start, inSameDayAs: end) { return "Todo el día" }
            return "Del \(start.formatted(.dateTime.day().month(.abbreviated))) al \(end.formatted(.dateTime.day().month(.abbreviated)))"
        }
        let time = "\(start.formatted(date: .omitted, time: .shortened)) – \(end.formatted(date: .omitted, time: .shortened))"
        if agenda.calendar.isDate(start, inSameDayAs: end) { return time }
        return "\(start.formatted(.dateTime.day().month(.abbreviated))) \(start.formatted(date: .omitted, time: .shortened)) – \(end.formatted(.dateTime.day().month(.abbreviated))) \(end.formatted(date: .omitted, time: .shortened))"
    }
}

// MARK: - Zona de escritura a mano

/// Lienzo de PencilKit con su propia barra de herramientas, para escribir un recordatorio.
struct HandwritingPad: UIViewRepresentable {
    @Binding var drawing: PKDrawing
    /// false = solo el Apple Pencil dibuja (el dedo queda libre para hacer scroll).
    var allowFinger = true

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.overrideUserInterfaceStyle = .light
        canvas.backgroundColor = .white
        canvas.drawingPolicy = allowFinger ? .anyInput : .pencilOnly
        canvas.tool = PKInkingTool(.pen, color: .black, width: 3)
        canvas.drawing = drawing
        canvas.delegate = context.coordinator
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        context.coordinator.parent = self
        canvas.drawingPolicy = allowFinger ? .anyInput : .pencilOnly
        // Solo se vuelca desde fuera si cambió (p. ej. al pulsar "Borrar").
        if canvas.drawing != drawing { canvas.drawing = drawing }
    }

    @MainActor
    final class Coordinator: NSObject, PKCanvasViewDelegate {
        var parent: HandwritingPad
        init(_ parent: HandwritingPad) { self.parent = parent }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            parent.drawing = canvasView.drawing
        }
    }
}
