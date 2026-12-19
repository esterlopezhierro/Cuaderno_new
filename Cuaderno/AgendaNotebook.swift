import SwiftUI
import PencilKit
import EventKit
import Combine

// MARK: - Cuaderno-agenda
//
// Una agenda es un cuaderno normal cuyas hojas llevan una plantilla mensual (como una agenda de papel):
// cada mes son dos hojas, la izquierda con la columna de notas y lunes-miércoles, y la derecha con
// jueves-domingo. La app sabe qué día es cada casilla, así que lo que escribes con el Apple Pencil en una
// casilla se puede convertir en un evento del Calendario con un toque en el cuadradito «+».

// MARK: Modelo

enum AgendaSide: String, Codable {
    case cover, left, right
}

/// De qué mes es una hoja de agenda y qué lado del libro es.
struct AgendaPageInfo: Codable, Hashable {
    var year: Int
    var month: Int
    var side: AgendaSide
}

/// Una entrada ya enviada al calendario. `x, y, width, height` es la zona de la hoja donde está escrita.
struct AgendaLink: Identifiable, Codable, Hashable {
    var id = UUID()
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var eventID: String

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    init(rect: CGRect, eventID: String) {
        x = Double(rect.minX)
        y = Double(rect.minY)
        width = Double(rect.width)
        height = Double(rect.height)
        self.eventID = eventID
    }
}

// MARK: Calendario y casillas

enum AgendaCalendar {
    /// Semanas que empiezan en lunes, como la agenda.
    static var cal: Calendar {
        var c = Calendar.current
        c.firstWeekday = 2
        c.minimumDaysInFirstWeek = 4
        // La app no está traducida, así que el sistema le daría los meses en inglés: los queremos en español.
        c.locale = Locale(identifier: "es_ES")
        return c
    }

    static func monthName(_ month: Int) -> String {
        let symbols = cal.monthSymbols
        return symbols[min(max(month, 1), 12) - 1]
    }

    static func shortMonthName(_ month: Int) -> String {
        let symbols = cal.shortMonthSymbols
        return symbols[min(max(month, 1), 12) - 1].replacingOccurrences(of: ".", with: "").capitalized
    }

    /// Rótulo de cada día de la semana, de lunes a domingo.
    static var weekdayLabels: [String] {
        let c = cal
        let symbols = c.shortStandaloneWeekdaySymbols
        // `symbols[0]` es domingo.
        return (0..<7).map { symbols[(c.firstWeekday - 1 + $0) % 7].replacingOccurrences(of: ".", with: "").uppercased() }
    }
}

extension AgendaPageInfo {
    var firstOfMonth: Date {
        AgendaCalendar.cal.date(from: DateComponents(year: year, month: month, day: 1)) ?? Date()
    }

    /// Lunes de la primera fila de la cuadrícula.
    var gridStart: Date {
        let cal = AgendaCalendar.cal
        let first = firstOfMonth
        let lead = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
        return cal.date(byAdding: .day, value: -lead, to: first) ?? first
    }

    /// Día de la semana (0 = lunes) que corresponde a una columna de la hoja; nil en la columna de notas.
    func weekdayIndex(column: Int) -> Int? {
        switch side {
        case .left: return column == 0 ? nil : column - 1
        case .right: return 3 + column
        case .cover: return nil
        }
    }

    /// Día de una casilla. En las casillas de otro mes (que van en blanco) es igualmente la fecha real.
    func date(row: Int, column: Int) -> Date? {
        guard let weekday = weekdayIndex(column: column) else { return nil }
        return AgendaCalendar.cal.date(byAdding: .day, value: row * 7 + weekday, to: gridStart)
    }

    func isInMonth(_ date: Date) -> Bool {
        let c = AgendaCalendar.cal.dateComponents([.year, .month], from: date)
        return c.year == year && c.month == month
    }
}

/// Medidas de la cuadrícula de una hoja de agenda (todo en puntos de hoja).
struct AgendaGeometry {
    static let columns = 4
    static let rows = 6

    let size: CGSize

    var margin: CGFloat { (size.width * 0.035).rounded() }
    var headerHeight: CGFloat { (size.height * 0.07).rounded() }
    var labelsHeight: CGFloat { 26 }

    var gridRect: CGRect {
        let top = margin + headerHeight + labelsHeight
        return CGRect(x: margin, y: top, width: size.width - 2 * margin, height: size.height - top - margin)
    }

    var columnWidth: CGFloat { gridRect.width / CGFloat(Self.columns) }
    var rowHeight: CGFloat { gridRect.height / CGFloat(Self.rows) }

    func cellRect(row: Int, column: Int) -> CGRect {
        CGRect(
            x: gridRect.minX + CGFloat(column) * columnWidth,
            y: gridRect.minY + CGFloat(row) * rowHeight,
            width: columnWidth,
            height: rowHeight
        )
    }

    func cell(at point: CGPoint) -> (row: Int, column: Int)? {
        guard gridRect.contains(point) else { return nil }
        let column = min(Self.columns - 1, max(0, Int((point.x - gridRect.minX) / columnWidth)))
        let row = min(Self.rows - 1, max(0, Int((point.y - gridRect.minY) / rowHeight)))
        return (row, column)
    }
}

// MARK: - Plantilla dibujada

/// La hoja de agenda en blanco: título del mes, rótulos de los días, cuadrícula y el número de cada día.
struct AgendaPageArt: View {
    let info: AgendaPageInfo
    let size: CGSize

    private let ink = Color(white: 0.12)
    private let line = Color(white: 0.74)

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.white
            if info.side == .cover {
                cover
            } else {
                page
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .environment(\.colorScheme, .light)
    }

    private var cover: some View {
        VStack(spacing: 18) {
            Text("AGENDA")
                .font(.system(size: 30, weight: .semibold))
                .tracking(10)
                .foregroundStyle(Color(white: 0.45))
            Text(String(info.year))
                .font(.custom("Noteworthy-Bold", size: 150))
                .foregroundStyle(ink)
        }
        .frame(width: size.width, height: size.height)
    }

    private var page: some View {
        let g = AgendaGeometry(size: size)
        let weekdays = AgendaCalendar.weekdayLabels
        let labelY = g.gridRect.minY - g.labelsHeight / 2
        return ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                // Sábado y domingo, con la casilla un poco más grisácea.
                for column in 0..<AgendaGeometry.columns {
                    guard let weekday = info.weekdayIndex(column: column), weekday >= 5 else { continue }
                    for row in 0..<AgendaGeometry.rows {
                        context.fill(Path(g.cellRect(row: row, column: column)), with: .color(Color(white: 0.93)))
                    }
                }
                var path = Path()
                for r in 0...AgendaGeometry.rows {
                    let y = g.gridRect.minY + CGFloat(r) * g.rowHeight
                    path.move(to: CGPoint(x: g.gridRect.minX, y: y))
                    path.addLine(to: CGPoint(x: g.gridRect.maxX, y: y))
                }
                for c in 0...AgendaGeometry.columns {
                    let x = g.gridRect.minX + CGFloat(c) * g.columnWidth
                    path.move(to: CGPoint(x: x, y: g.gridRect.minY))
                    path.addLine(to: CGPoint(x: x, y: g.gridRect.maxY))
                }
                context.stroke(path, with: .color(line), lineWidth: 1)
            }
            .frame(width: size.width, height: size.height)

            // Título: el mes a la izquierda y el año a la derecha de la hoja.
            if info.side == .left {
                Text(AgendaCalendar.monthName(info.month).uppercased())
                    .font(.custom("Noteworthy-Bold", size: 46))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .frame(width: g.gridRect.width, alignment: .leading)
                    .position(x: g.gridRect.minX + g.gridRect.width / 2, y: g.margin + g.headerHeight / 2 + 6)
            } else {
                Text(String(info.year))
                    .font(.custom("Noteworthy-Light", size: 34))
                    .foregroundStyle(Color(white: 0.45))
                    .frame(width: g.gridRect.width, alignment: .trailing)
                    .position(x: g.gridRect.minX + g.gridRect.width / 2, y: g.margin + g.headerHeight / 2 + 6)
            }

            // Rótulos de los días.
            ForEach(0..<AgendaGeometry.columns, id: \.self) { column in
                if let weekday = info.weekdayIndex(column: column) {
                    Text(weekdays[weekday])
                        .font(.system(size: 13, weight: .medium))
                        .tracking(1.5)
                        .foregroundStyle(Color(white: 0.4))
                        .position(x: g.gridRect.minX + (CGFloat(column) + 0.5) * g.columnWidth, y: labelY)
                }
            }

            // Número de cada día del mes (las casillas de otros meses quedan en blanco).
            ForEach(0..<AgendaGeometry.rows, id: \.self) { row in
                ForEach(0..<AgendaGeometry.columns, id: \.self) { column in
                    if let date = info.date(row: row, column: column), info.isInMonth(date) {
                        let rect = g.cellRect(row: row, column: column)
                        Text(String(AgendaCalendar.cal.component(.day, from: date)))
                            .font(.custom("Noteworthy-Light", size: 24))
                            .foregroundStyle(ink)
                            .position(x: rect.maxX - 20, y: rect.minY + 22)
                    }
                }
            }

            // Número de semana en la columna de notas.
            if info.side == .left {
                ForEach(0..<AgendaGeometry.rows, id: \.self) { row in
                    if let week = weekNumber(row: row) {
                        let rect = g.cellRect(row: row, column: 0)
                        Text("S\(week)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(white: 0.6))
                            .position(x: rect.minX + 18, y: rect.minY + 14)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }

    /// Número de semana de una fila, solo si alguno de sus días es de este mes.
    private func weekNumber(row: Int) -> Int? {
        let cal = AgendaCalendar.cal
        guard let monday = cal.date(byAdding: .day, value: row * 7, to: info.gridStart),
              let sunday = cal.date(byAdding: .day, value: 6, to: monday),
              info.isInMonth(monday) || info.isInMonth(sunday) else { return nil }
        return cal.component(.weekOfYear, from: monday)
    }
}

// MARK: - Crear una agenda

extension LibraryStore {
    /// Crea un cuaderno-agenda con las hojas de cada mes entre `fromMonth` y `toMonth` del año.
    @discardableResult
    func createAgenda(
        year: Int,
        fromMonth: Int,
        toMonth: Int,
        title: String,
        colorIndex: Int,
        category: UUID?
    ) async -> UUID? {
        let size = PageSize.a4.portrait
        var sections: [NotebookSection] = []

        func template(_ info: AgendaPageInfo) -> NotePage? {
            let file: String? = autoreleasepool {
                let renderer = ImageRenderer(content: AgendaPageArt(info: info, size: size))
                renderer.scale = 2
                guard let image = renderer.uiImage else { return nil }
                return importTemplate(image, maxDimension: 2480)
            }
            guard let file else { return nil }
            var page = NotePage(templateFile: file)
            page.agenda = info
            return page
        }

        let first = min(max(fromMonth, 1), 12)
        let last = max(first, min(toMonth, 12))
        for month in first...last {
            // Se deja respirar a la app entre mes y mes: sin esto, las imágenes se acumulan en memoria y fallan las últimas.
            await Task.yield()
            var pages: [NotePage] = []
            if month == first, var cover = template(AgendaPageInfo(year: year, month: month, side: .cover)) {
                cover.coverRaw = true
                pages.append(cover)
            }
            for side in [AgendaSide.left, .right] {
                if let page = template(AgendaPageInfo(year: year, month: month, side: side)) { pages.append(page) }
            }
            guard !pages.isEmpty else { continue }
            sections.append(NotebookSection(
                title: AgendaCalendar.shortMonthName(month),
                colorIndex: (month - 1) % Palette.colors.count,
                pages: pages
            ))
        }
        guard !sections.isEmpty else { return nil }

        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let nb = Notebook(
            title: clean.isEmpty ? "Agenda \(year)" : clean,
            colorIndex: colorIndex,
            pageSize: .a4,
            landscape: false,
            sections: sections,
            pageLayoutRaw: .double,
            categoryID: category
        )
        notebooks.append(nb)
        return nb.id
    }

    /// Quita el cuadradito «+» de lo escrito en `rect`: esa nota no va al calendario.
    func ignoreAgendaEntry(page pageID: UUID, rect: CGRect) {
        for ni in notebooks.indices {
            for si in notebooks[ni].sections.indices {
                guard let pi = notebooks[ni].sections[si].pages.firstIndex(where: { $0.id == pageID }) else { continue }
                var links = notebooks[ni].sections[si].pages[pi].agendaLinks ?? []
                // Si estaba enlazada a un evento, solo se quita la marca; el evento se queda en el calendario.
                links.removeAll { $0.rect.intersects(rect.insetBy(dx: -4, dy: -4)) }
                links.append(AgendaLink(rect: rect, eventID: ""))
                notebooks[ni].sections[si].pages[pi].agendaLinks = links
                return
            }
        }
    }

    /// Anota que lo escrito en `rect` de una hoja ya es el evento `eventID`.
    func linkAgendaEntry(page pageID: UUID, rect: CGRect, eventID: String, replacing linkID: UUID?) {
        for ni in notebooks.indices {
            for si in notebooks[ni].sections.indices {
                guard let pi = notebooks[ni].sections[si].pages.firstIndex(where: { $0.id == pageID }) else { continue }
                var links = notebooks[ni].sections[si].pages[pi].agendaLinks ?? []
                links.removeAll { $0.id == linkID || $0.eventID == eventID || ($0.eventID.isEmpty && $0.rect.intersects(rect)) }
                links.append(AgendaLink(rect: rect, eventID: eventID))
                notebooks[ni].sections[si].pages[pi].agendaLinks = links
                return
            }
        }
    }
}

// MARK: - Qué hay escrito en cada casilla

/// Lo escrito a mano en una casilla (o a lo largo de varios días) que se puede convertir en evento.
struct AgendaInkEntry: Identifiable {
    /// Zona de la hoja que ocupa todo lo escrito.
    var rect: CGRect
    /// Trazos del texto (sin la línea ni los topes), para reconocerlo.
    var textStrokes: [PKStroke]
    var start: Date
    var end: Date
    /// Dónde va el cuadradito «+» (a la izquierda de lo escrito).
    var markerCenter: CGPoint

    var id: String { "\(Int(rect.minX / 4))-\(Int(rect.minY / 4))" }
    var isSpan: Bool { end > start }
}

enum AgendaInk {
    /// Agrupa los trazos de una hoja de agenda en entradas: el texto suelto de cada casilla y las líneas
    /// que unen varios días (con el texto que llevan encima).
    static func entries(in drawing: PKDrawing, info: AgendaPageInfo, size: CGSize) -> [AgendaInkEntry] {
        guard info.side != .cover else { return [] }
        let g = AgendaGeometry(size: size)
        let strokes = drawing.strokes
        let boxes = strokes.map { $0.renderBounds }

        func date(at point: CGPoint) -> (cell: (row: Int, column: Int), date: Date)? {
            guard let cell = g.cell(at: point), let day = info.date(row: cell.row, column: cell.column) else { return nil }
            return (cell, day)
        }

        // 1. Líneas planas que empiezan en una casilla y acaban en otra de la misma fila.
        struct Span {
            var index: Int
            var ticks: [Int] = []
            var text: [Int] = []
            var start: Date
            var end: Date
            var row: Int
        }
        var spans: [Span] = []
        for (i, b) in boxes.enumerated() {
            guard b.width >= g.columnWidth * 0.4, b.height <= max(30, b.width * 0.18),
                  let a = date(at: CGPoint(x: b.minX + 3, y: b.midY)),
                  let z = date(at: CGPoint(x: b.maxX - 3, y: b.midY)),
                  a.cell.row == z.cell.row, a.cell.column != z.cell.column else { continue }
            spans.append(Span(index: i, start: min(a.date, z.date), end: max(a.date, z.date), row: a.cell.row))
        }
        var used = Set(spans.map(\.index))

        // 2. Topes en los extremos de cada línea («|———|»).
        for s in spans.indices {
            let line = boxes[spans[s].index]
            for (j, b) in boxes.enumerated() where !used.contains(j) {
                let isSmall = b.width <= 24 && b.height >= 8 && b.height <= 50
                let nearEnd = abs(b.midX - line.minX) <= 16 || abs(b.midX - line.maxX) <= 16
                if isSmall, nearEnd, abs(b.midY - line.midY) <= 28 {
                    spans[s].ticks.append(j)
                    used.insert(j)
                }
            }
        }

        // 3. Texto que está encima de una línea y dentro de su recorrido: es su título.
        var loose: [Int] = []
        for (j, b) in boxes.enumerated() where !used.contains(j) {
            guard date(at: CGPoint(x: b.midX, y: b.midY)) != nil else { continue } // fuera de las casillas con fecha
            var best: (span: Int, gap: CGFloat)?
            for s in spans.indices {
                let line = boxes[spans[s].index]
                let above = line.midY - b.midY
                guard b.midX >= line.minX - 20, b.midX <= line.maxX + 20,
                      b.maxY <= line.midY + 12, above <= 90,
                      g.cell(at: CGPoint(x: b.midX, y: b.midY))?.row == spans[s].row else { continue }
                if best == nil || above < best!.gap { best = (s, above) }
            }
            if let best { spans[best.span].text.append(j) } else { loose.append(j) }
        }

        var result: [AgendaInkEntry] = []

        for span in spans {
            let line = boxes[span.index]
            let textBox = span.text.map { boxes[$0] }.reduce(nil as CGRect?) { $0?.union($1) ?? $1 }
            var rect = line
            for j in span.ticks { rect = rect.union(boxes[j]) }
            if let textBox { rect = rect.union(textBox) }
            let anchor = textBox ?? line
            let center = CGPoint(x: anchor.minX - 18, y: textBox == nil ? line.midY - 18 : anchor.midY)
            result.append(AgendaInkEntry(
                rect: rect,
                textStrokes: span.text.sorted().map { strokes[$0] },
                start: span.start,
                end: span.end,
                markerCenter: clamp(center, in: g.gridRect)
            ))
        }

        // 4. El resto del texto, agrupado por casilla y cercanía.
        var parent = Array(loose.indices)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        for a in loose.indices {
            for b in loose.indices where b > a {
                let ba = boxes[loose[a]], bb = boxes[loose[b]]
                guard let ca = g.cell(at: CGPoint(x: ba.midX, y: ba.midY)),
                      let cb = g.cell(at: CGPoint(x: bb.midX, y: bb.midY)),
                      ca.row == cb.row, ca.column == cb.column else { continue }
                if ba.insetBy(dx: -26, dy: -20).intersects(bb) { parent[find(a)] = find(b) }
            }
        }
        var groups: [Int: [Int]] = [:]
        for k in loose.indices { groups[find(k), default: []].append(loose[k]) }

        for indices in groups.values {
            let rect = indices.map { boxes[$0] }.reduce(nil as CGRect?) { $0?.union($1) ?? $1 }!
            // Un punto suelto o una motita no es una entrada.
            guard rect.width >= 8 || rect.height >= 8 else { continue }
            let first = indices.min { boxes[$0].minX < boxes[$1].minX }!
            let probe = CGPoint(x: boxes[first].midX, y: boxes[first].midY)
            guard let hit = date(at: probe) else { continue }
            let cellRect = g.cellRect(row: hit.cell.row, column: hit.cell.column)
            let center = CGPoint(x: rect.minX - 18, y: rect.height < 44 ? rect.midY : rect.minY + 14)
            result.append(AgendaInkEntry(
                rect: rect,
                textStrokes: indices.sorted().map { strokes[$0] },
                start: hit.date,
                end: hit.date,
                markerCenter: clamp(center, in: cellRect.insetBy(dx: 2, dy: 2))
            ))
        }

        return result.sorted { ($0.rect.minY, $0.rect.minX) < ($1.rect.minY, $1.rect.minX) }
    }

    private static func clamp(_ p: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(p.x, rect.minX + 14), rect.maxX - 14),
            y: min(max(p.y, rect.minY + 14), rect.maxY - 14)
        )
    }
}

/// Convierte lo escrito (con su hora, si la lleva) en el borrador de evento que se abre en el panel.
enum AgendaEntryDraft {
    static func make(text: String, start: Date, end: Date) -> EventDraft {
        let cal = AgendaCalendar.cal
        let first = cal.startOfDay(for: start)
        let last = cal.startOfDay(for: end)
        var draft = QuickEntry.draft(from: text, day: first, calendar: cal)
        guard last > first else { return draft }
        if draft.isAllDay {
            draft.start = first
            draft.end = last
        } else {
            // Con hora y varios días: empieza el primer día a esa hora y acaba el último una hora después.
            let c = cal.dateComponents([.hour, .minute], from: draft.start)
            let sameTime = cal.date(bySettingHour: c.hour ?? 0, minute: c.minute ?? 0, second: 0, of: last) ?? last
            draft.end = sameTime.addingTimeInterval(3600)
        }
        return draft
    }
}

// MARK: - Cuadradito «+» y panel lateral

/// Lo que el panel de la derecha tiene que abrir.
struct AgendaEntryRequest: Identifiable {
    let id = UUID()
    var pageID: UUID
    /// Zona escrita de la hoja, para enlazarla con el evento al guardar.
    var rect: CGRect
    /// Borrador de un evento nuevo.
    var draft: EventDraft?
    /// Evento que ya existe (la entrada se enlazó antes).
    var eventID: String?
    var linkID: UUID?
}

private struct OpenAgendaEntryKey: EnvironmentKey {
    static let defaultValue: ((AgendaEntryRequest) -> Void)? = nil
}

extension EnvironmentValues {
    /// Acción para abrir una entrada de la agenda en el panel de la derecha; la pone el editor del cuaderno.
    var openAgendaEntry: ((AgendaEntryRequest) -> Void)? {
        get { self[OpenAgendaEntryKey.self] }
        set { self[OpenAgendaEntryKey.self] = newValue }
    }
}

/// Un cuadrado verde con un «+» (o con una marca, si la entrada ya está en el calendario).
private struct AgendaMarkerView: View {
    let linked: Bool
    let busy: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3)
                .fill(linked ? Color.green : Color.white.opacity(0.9))
            RoundedRectangle(cornerRadius: 3)
                .stroke(Color.green, lineWidth: 2)
            if busy {
                ProgressView().scaleEffect(0.6)
            } else {
                Image(systemName: linked ? "checkmark" : "plus")
                    .font(.system(size: 13, weight: .heavy))
                    .foregroundStyle(linked ? Color.white : Color.green)
            }
        }
        .frame(width: 22, height: 22)
    }
}

/// Capa de la hoja con los cuadraditos «+» junto a lo escrito en cada casilla.
struct AgendaMarkersLayer: View {
    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var agenda: AgendaStore
    @Environment(\.openAgendaEntry) private var openEntry
    @Environment(\.notebookLanguage) private var language

    let page: NotePage
    let info: AgendaPageInfo
    let pageSize: CGSize

    @State private var entries: [AgendaInkEntry] = []
    @State private var loaded = false
    @State private var busyID: String?

    private var revision: Int { store.revisions[page.id] ?? 0 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(entries.filter { !isIgnored($0) }) { entry in
                let link = linkedEntry(entry)
                Button {
                    tap(entry, link: link)
                } label: {
                    AgendaMarkerView(linked: link != nil, busy: busyID == entry.id)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Mantén pulsado el cuadradito para quitarlo: esa nota no va al calendario.
                .contextMenu {
                    Button(link == nil ? "No añadir al calendario" : "Quitar la marca", systemImage: "xmark.circle") {
                        store.ignoreAgendaEntry(page: page.id, rect: entry.rect)
                    }
                }
                .offset(x: entry.markerCenter.x - 22, y: entry.markerCenter.y - 22)
            }
        }
        .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
        // Espera un poco tras el último trazo para no aparecer mientras aún escribes.
        .task(id: revision) {
            if loaded { try? await Task.sleep(nanoseconds: 600_000_000) }
            guard !Task.isCancelled else { return }
            entries = AgendaInk.entries(in: store.loadDrawing(page.id), info: info, size: pageSize)
            loaded = true
        }
    }

    /// Entradas a las que se les quitó el cuadradito (se guardan como enlaces sin evento).
    private func isIgnored(_ entry: AgendaInkEntry) -> Bool {
        let probe = entry.rect.insetBy(dx: -4, dy: -4)
        return (page.agendaLinks ?? []).contains { $0.eventID.isEmpty && $0.rect.intersects(probe) }
    }

    /// El enlace de esta entrada, si el evento sigue existiendo en el calendario.
    private func linkedEntry(_ entry: AgendaInkEntry) -> AgendaLink? {
        let probe = entry.rect.insetBy(dx: -4, dy: -4)
        let candidates = (page.agendaLinks ?? []).filter { $0.rect.intersects(probe) }
        return candidates.first { agenda.event(id: $0.eventID) != nil }
    }

    private func tap(_ entry: AgendaInkEntry, link: AgendaLink?) {
        guard busyID == nil, let openEntry else { return }
        Task {
            if agenda.access == .unknown { await agenda.requestAccess() }
            if let link {
                openEntry(AgendaEntryRequest(pageID: page.id, rect: entry.rect, eventID: link.eventID, linkID: link.id))
                return
            }
            busyID = entry.id
            var text = ""
            if !entry.textStrokes.isEmpty {
                // Si no se entiende lo escrito (o tarda demasiado), la entrada se abre igual, con el título vacío.
                let drawing = PKDrawing(strokes: entry.textStrokes)
                let lang = language
                let lines = await withTaskGroup(of: [String].self, returning: [String].self) { group in
                    group.addTask { await HandwritingRecognizer.recognize(drawing, language: lang) }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        return []
                    }
                    let first = await group.next() ?? []
                    group.cancelAll()
                    return first
                }
                text = lines.joined(separator: " ")
            }
            busyID = nil
            openEntry(AgendaEntryRequest(
                pageID: page.id,
                rect: entry.rect,
                draft: AgendaEntryDraft.make(text: text, start: entry.start, end: entry.end)
            ))
        }
    }
}

/// Contenido del panel de la derecha: el editor del evento, con lo escrito en la casilla ya rellenado.
struct AgendaEntryPanel: View {
    @EnvironmentObject private var store: LibraryStore
    @EnvironmentObject private var agenda: AgendaStore

    let request: AgendaEntryRequest
    let onClose: () -> Void

    var body: some View {
        switch agenda.access {
        case .granted:
            if let id = request.eventID {
                if let event = agenda.event(id: id) {
                    EventEditorSheet(event: event, onSaved: linked, onClose: onClose)
                } else {
                    ContentUnavailableView("Este evento ya no está en el calendario", systemImage: "calendar.badge.exclamationmark")
                }
            } else if let draft = request.draft {
                EventEditorSheet(draft: draft, onSaved: linked, onClose: onClose)
            }
        case .unknown:
            ContentUnavailableView {
                Label("Agenda con el calendario", systemImage: "calendar")
            } description: {
                Text("Para crear el evento, la app necesita acceso al calendario del dispositivo.")
            } actions: {
                Button("Dar acceso al calendario") { Task { await agenda.requestAccess() } }
                    .buttonStyle(.borderedProminent)
            }
        case .denied:
            ContentUnavailableView {
                Label("Sin acceso al calendario", systemImage: "calendar.badge.exclamationmark")
            } description: {
                Text("Activa el acceso al calendario para Cuadernos en Ajustes › Privacidad y seguridad › Calendarios.")
            } actions: {
                Button("Abrir Ajustes") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        }
    }

    private func linked(_ event: EKEvent) {
        guard let id = event.eventIdentifier else { return }
        store.linkAgendaEntry(page: request.pageID, rect: request.rect, eventID: id, replacing: request.linkID)
    }
}

// MARK: - Nueva agenda

/// Pide el año (y, si se quiere, de qué mes a qué mes) y crea la agenda con las hojas de cada mes.
struct NewAgendaSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let category: UUID?
    let onCreated: (UUID) -> Void

    @State private var year: Int
    @State private var fromMonth = 1
    @State private var toMonth = 12
    @State private var colorIndex = 2
    @State private var title = ""
    @State private var isCreating = false
    @State private var failed = false

    init(category: UUID? = nil, onCreated: @escaping (UUID) -> Void) {
        self.category = category
        self.onCreated = onCreated
        // Desde noviembre, lo normal es preparar la del año que viene.
        let cal = Calendar.current
        let now = Date()
        let y = cal.component(.year, from: now)
        _year = State(initialValue: cal.component(.month, from: now) >= 11 ? y + 1 : y)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: $year, in: 2000...2100) {
                        Text(String(year)).font(.title2.bold())
                    }
                } header: {
                    Text("Año")
                } footer: {
                    Text("Se crea una hoja doble por cada mes, con cada día en su casilla.")
                }

                Section("Meses") {
                    Picker("Desde", selection: $fromMonth) {
                        ForEach(1...12, id: \.self) { Text(AgendaCalendar.monthName($0).capitalized).tag($0) }
                    }
                    Picker("Hasta", selection: $toMonth) {
                        ForEach(fromMonth...12, id: \.self) { Text(AgendaCalendar.monthName($0).capitalized).tag($0) }
                    }
                }

                Section("Título") {
                    TextField("Agenda \(String(year))", text: $title)
                }

                Section("Color de portada") {
                    HStack(spacing: 10) {
                        ForEach(Palette.colors.indices, id: \.self) { i in
                            Circle()
                                .fill(Palette.color(i))
                                .frame(width: 30, height: 30)
                                .overlay(Circle().stroke(Color.primary, lineWidth: colorIndex == i ? 3 : 0))
                                .onTapGesture { colorIndex = i }
                        }
                    }
                }
            }
            .onChange(of: fromMonth) { _, new in
                if toMonth < new { toMonth = new }
            }
            .navigationTitle("Nueva agenda")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }.disabled(isCreating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isCreating {
                        ProgressView()
                    } else {
                        Button("Crear") { create() }
                    }
                }
            }
            .alert("No se pudo crear la agenda", isPresented: $failed) {
                Button("Vale", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(isCreating)
        .presentationDetents([.medium, .large])
    }

    private func create() {
        isCreating = true
        Task {
            let id = await store.createAgenda(
                year: year,
                fromMonth: fromMonth,
                toMonth: toMonth,
                title: title.isEmpty ? "Agenda \(year)" : title,
                colorIndex: colorIndex,
                category: category
            )
            isCreating = false
            if let id {
                // Primero se avisa y luego se cierra; quien abre el cuaderno espera a que la hoja se haya cerrado.
                onCreated(id)
                dismiss()
            } else {
                failed = true
            }
        }
    }
}

// MARK: - Eventos del calendario dentro de la hoja

/// Dibuja en cada casilla los eventos del Calendario (Google, iCloud…) con aspecto de escritos a mano:
/// un recuadro de color para cada evento y, si dura varios días, el título con una línea de tope a tope.
/// Va debajo de la tinta y no se puede tocar. Los eventos creados desde lo escrito en la hoja no se repiten.
struct AgendaEventsLayer: View {
    @EnvironmentObject private var agenda: AgendaStore
    @Environment(\.windowID) private var windowID

    let page: NotePage
    let info: AgendaPageInfo
    let pageSize: CGSize

    private struct Item: Identifiable {
        let id: String
        let title: String
        let color: Color
        let row: Int
        let first: Int
        let last: Int
        let slot: Int
    }

    private static let itemHeight: CGFloat = 30
    private static let topInset: CGFloat = 46

    var body: some View {
        let g = AgendaGeometry(size: pageSize)
        let slots = max(1, Int((g.rowHeight - Self.topInset) / Self.itemHeight))
        let all = items()
        ZStack(alignment: .topLeading) {
            ForEach(all.filter { $0.slot < slots }) { item in
                let origin = g.cellRect(row: item.row, column: item.first)
                let width = CGFloat(item.last - item.first + 1) * g.columnWidth - 12
                itemView(item, width: width)
                    .offset(x: origin.minX + 6, y: origin.minY + Self.topInset + CGFloat(item.slot) * Self.itemHeight)
            }
            // Casillas con más eventos de los que caben.
            ForEach(overflow(all, slots: slots, geometry: g), id: \.key) { entry in
                Text("+\(entry.count)")
                    .font(.custom("Noteworthy-Light", size: 14))
                    .foregroundStyle(Color(white: 0.45))
                    .offset(x: entry.origin.x, y: entry.origin.y)
            }
        }
        .frame(width: pageSize.width, height: pageSize.height, alignment: .topLeading)
        .task {
            // Solo una de las dos hojas pide permiso, para no pedirlo dos veces.
            if info.side == .left, agenda.access == .unknown { await agenda.requestAccess() }
            agenda.showMonth(info.firstOfMonth, window: windowID)
        }
    }

    @ViewBuilder
    private func itemView(_ item: Item, width: CGFloat) -> some View {
        let font = Font.custom("Noteworthy-Light", size: 16)
        if item.last > item.first {
            // Varios días: título y línea con topes, como cuando se dibuja a mano.
            ZStack(alignment: .topLeading) {
                Text(item.title)
                    .font(font)
                    .foregroundStyle(item.color)
                    .lineLimit(1)
                    .frame(width: width, alignment: .leading)
                Path { p in
                    let y: CGFloat = 25
                    p.move(to: CGPoint(x: 0, y: y - 6))
                    p.addLine(to: CGPoint(x: 0, y: y + 6))
                    p.move(to: CGPoint(x: 0, y: y))
                    p.addLine(to: CGPoint(x: width, y: y))
                    p.move(to: CGPoint(x: width, y: y - 6))
                    p.addLine(to: CGPoint(x: width, y: y + 6))
                }
                .stroke(item.color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
            .frame(width: width, height: Self.itemHeight - 2, alignment: .topLeading)
        } else {
            Text(item.title)
                .font(font)
                .foregroundStyle(item.color)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(item.color, lineWidth: 1.5))
                .frame(maxWidth: width, alignment: .leading)
                .frame(height: Self.itemHeight - 2, alignment: .top)
        }
    }

    private struct Overflow {
        let key: String
        let count: Int
        let origin: CGPoint
    }

    private func overflow(_ items: [Item], slots: Int, geometry g: AgendaGeometry) -> [Overflow] {
        var counts: [String: (row: Int, column: Int, count: Int)] = [:]
        for item in items where item.slot >= slots {
            for column in item.first...item.last {
                let key = "\(item.row)-\(column)"
                counts[key, default: (item.row, column, 0)].count += 1
            }
        }
        return counts.map { key, value in
            let rect = g.cellRect(row: value.row, column: value.column)
            return Overflow(key: key, count: value.count, origin: CGPoint(x: rect.maxX - 30, y: rect.maxY - 22))
        }
    }

    /// Eventos de esta hoja, repartidos en filas de cada casilla para que no se pisen.
    private func items() -> [Item] {
        guard agenda.access == .granted else { return [] }
        let hidden = Set((page.agendaLinks ?? []).map(\.eventID))
        var result: [Item] = []
        for row in 0..<AgendaGeometry.rows {
            var found: [String: (event: EKEvent, columns: [Int])] = [:]
            for column in 0..<AgendaGeometry.columns {
                guard let day = info.date(row: row, column: column) else { continue }
                for event in agenda.events(on: day) {
                    if let id = event.eventIdentifier, hidden.contains(id) { continue }
                    let key = "\(event.eventIdentifier ?? event.title ?? "")|\(event.startDate?.timeIntervalSince1970 ?? 0)"
                    found[key, default: (event, [])].columns.append(column)
                }
            }
            // Primero los que duran más días, luego por hora.
            let ordered = found.sorted { a, b in
                if a.value.columns.count != b.value.columns.count { return a.value.columns.count > b.value.columns.count }
                let da = a.value.event.startDate ?? .distantPast, db = b.value.event.startDate ?? .distantPast
                return da == db ? a.key < b.key : da < db
            }
            var used: [Int: Set<Int>] = [:]
            for (key, value) in ordered {
                let first = value.columns.min() ?? 0, last = value.columns.max() ?? 0
                var slot = 0
                while (first...last).contains(where: { used[$0, default: []].contains(slot) }) { slot += 1 }
                for column in first...last { used[column, default: []].insert(slot) }
                result.append(Item(
                    id: "\(row)-\(key)",
                    title: label(value.event),
                    color: agenda.color(for: value.event),
                    row: row,
                    first: first,
                    last: last,
                    slot: slot
                ))
            }
        }
        return result
    }

    /// Los eventos con hora llevan la hora delante.
    private func label(_ event: EKEvent) -> String {
        let title = event.title ?? ""
        guard !event.isAllDay, let start = event.startDate else { return title }
        return "\(start.formatted(date: .omitted, time: .shortened)) \(title)"
    }
}
