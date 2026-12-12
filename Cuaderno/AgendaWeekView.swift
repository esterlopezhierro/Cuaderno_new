import SwiftUI
import PencilKit
import EventKit
import Combine

/// Vista semanal: una fila por día, con los eventos a la izquierda y una franja a la derecha
/// donde se escribe con el lápiz. Al dejar de escribir se pasa a texto y se confirma con un toque.
struct AgendaWeekView: View {
    @EnvironmentObject private var agenda: AgendaStore
    @AppStorage("fingerDrawing") private var fingerDrawing = false

    let focus: Date
    let onOpenDay: (Date) -> Void

    @State private var editing: EditTarget?
    @State private var pendingDelete: EKEvent?
    @State private var saveFailed = false

    private var days: [Date] {
        guard let week = agenda.calendar.dateInterval(of: .weekOfYear, for: focus) else { return [] }
        return (0..<7).compactMap { agenda.calendar.date(byAdding: .day, value: $0, to: week.start) }
    }

    var body: some View {
        GeometryReader { geo in
            let rowHeight = max(120, geo.size.height / 7)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(days, id: \.self) { day in
                        WeekDayRow(
                            day: day,
                            events: agenda.events(on: day),
                            allowFinger: fingerDrawing,
                            onOpenDay: { onOpenDay(day) },
                            onEdit: { editing = EditTarget(event: $0) },
                            onDelete: { pendingDelete = $0 }
                        )
                        .frame(height: rowHeight)
                    }
                }
            }
        }
        .sheet(item: $editing) { target in
            EventEditorSheet(event: target.event)
        }
        .eventDeletion($pendingDelete, onFailed: { saveFailed = true })
        .alert("No se pudo hacer el cambio en el calendario", isPresented: $saveFailed) {
            Button("Vale", role: .cancel) {}
        }
    }
}

// MARK: - Fila de un día

private struct WeekDayRow: View {
    @EnvironmentObject private var agenda: AgendaStore

    let day: Date
    let events: [EKEvent]
    let allowFinger: Bool
    let onOpenDay: () -> Void
    let onEdit: (EKEvent) -> Void
    let onDelete: (EKEvent) -> Void

    @State private var drawing = PKDrawing()
    @State private var hasPending = false
    @State private var pendingText = ""
    @State private var moreOptions: DraftBox?
    @State private var saveFailed = false

    private var isToday: Bool { agenda.calendar.isDateInToday(day) }

    var body: some View {
        HStack(spacing: 0) {
            dayColumn
                .frame(width: 230)
            Divider()
            writingArea
        }
        .background(isToday ? Color.accentColor.opacity(0.07) : Color.clear)
        .overlay(alignment: .bottom) { Divider() }
        // Al dejar de escribir un momento, se reconoce lo escrito.
        .task(id: drawing) {
            guard !drawing.bounds.isEmpty, !hasPending else { return }
            do { try await Task.sleep(nanoseconds: 1_300_000_000) } catch { return }
            let lines = await HandwritingRecognizer.recognize(drawing)
            pendingText = lines.joined(separator: "\n")
            hasPending = true
        }
        .sheet(item: $moreOptions, onDismiss: discard) { box in
            EventEditorSheet(draft: box.draft)
        }
        .alert("No se pudo hacer el cambio en el calendario", isPresented: $saveFailed) {
            Button("Vale", role: .cancel) {}
        }
    }

    // MARK: Izquierda: día y eventos

    private var dayColumn: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: onOpenDay) {
                HStack(spacing: 6) {
                    Text(day.formatted(.dateTime.weekday(.wide)).capitalized)
                        .font(.subheadline.weight(.semibold))
                    Text(day.formatted(.dateTime.day().month(.abbreviated)))
                        .font(.subheadline)
                        .foregroundStyle(isToday ? Color.accentColor : Color.secondary)
                }
            }
            .buttonStyle(.plain)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(events, id: \.eventIdentifier) { event in
                        chip(event)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func chip(_ event: EKEvent) -> some View {
        let editable = event.calendar.allowsContentModifications
        return HStack(spacing: 4) {
            if !event.isAllDay, let start = event.startDate {
                Text(start.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary)
            }
            Text(event.title ?? "").lineLimit(1)
            if editable == false { Image(systemName: "lock").foregroundStyle(.secondary) }
        }
        .font(.caption)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 4).fill(agenda.color(for: event).opacity(0.32)))
        .contentShape(Rectangle())
        .onTapGesture { if editable { onEdit(event) } }
        .contextMenu {
            EventColorMenu(event: event)
            if editable {
                Button("Editar", systemImage: "pencil") { onEdit(event) }
                Button("Eliminar", systemImage: "trash", role: .destructive) { onDelete(event) }
            }
        }
    }

    // MARK: Derecha: franja de escritura

    @ViewBuilder
    private var writingArea: some View {
        if hasPending {
            pendingCard
        } else {
            ZStack {
                HandwritingPad(drawing: $drawing, allowFinger: allowFinger)
                if drawing.bounds.isEmpty {
                    Text("Escribe aquí")
                        .font(.title3)
                        .foregroundStyle(Color.gray.opacity(0.45))
                        .allowsHitTesting(false)
                }
            }
            .environment(\.colorScheme, .light)
        }
    }

    private var pendingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Esto es lo que he leído. Corrígelo si hace falta:")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Entrada", text: $pendingText, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
            HStack {
                Button("Descartar", role: .destructive, action: discard)
                Spacer()
                Button("Más opciones…") {
                    let first = pendingText.split(whereSeparator: \.isNewline).first.map(String.init) ?? pendingText
                    moreOptions = DraftBox(draft: QuickEntry.draft(from: first, day: day, calendar: agenda.calendar))
                }
                Button("Guardar", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(lines.isEmpty)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var lines: [String] {
        pendingText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func save() {
        let ok = lines.reduce(true) { result, line in
            agenda.save(QuickEntry.draft(from: line, day: day, calendar: agenda.calendar)) && result
        }
        if ok { discard() } else { saveFailed = true }
    }

    /// Cierra la propuesta y deja la franja limpia para seguir escribiendo.
    private func discard() {
        hasPending = false
        pendingText = ""
        drawing = PKDrawing()
    }
}

private struct DraftBox: Identifiable {
    let id = UUID()
    let draft: EventDraft
}
