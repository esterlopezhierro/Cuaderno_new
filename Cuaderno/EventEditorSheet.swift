import SwiftUI
import PencilKit
import EventKit
import Combine

/// Confirmación para eliminar un evento. Si se repite, pregunta si se borra solo este o también los siguientes.
struct EventDeletionDialog: ViewModifier {
    @EnvironmentObject private var agenda: AgendaStore
    @Binding var event: EKEvent?
    let onDeleted: () -> Void
    let onFailed: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "¿Eliminar «\(event?.title ?? "")»?",
            isPresented: Binding(get: { event != nil }, set: { if !$0 { event = nil } }),
            titleVisibility: .visible,
            presenting: event
        ) { target in
            if target.hasRecurrenceRules {
                Button("Solo este evento", role: .destructive) { remove(target, .thisEvent) }
                Button("Este y los siguientes", role: .destructive) { remove(target, .futureEvents) }
            } else {
                Button("Eliminar", role: .destructive) { remove(target, .thisEvent) }
            }
            Button("Cancelar", role: .cancel) {}
        } message: { target in
            Text(target.calendar.source.title.isEmpty
                 ? "Se borrará del calendario."
                 : "Se borrará de «\(target.calendar.title)» (\(target.calendar.source.title)) y de tus otros dispositivos.")
        }
    }

    private func remove(_ target: EKEvent, _ span: EKSpan) {
        if agenda.delete(target, span: span) { onDeleted() } else { onFailed() }
    }
}

extension View {
    func eventDeletion(_ event: Binding<EKEvent?>, onDeleted: @escaping () -> Void = {}, onFailed: @escaping () -> Void = {}) -> some View {
        modifier(EventDeletionDialog(event: event, onDeleted: onDeleted, onFailed: onFailed))
    }
}

/// Editor de un evento: título (escrito o a mano), lugar, fechas (rango), hora, calendario y notas.
struct EventEditorSheet: View {
    @EnvironmentObject private var agenda: AgendaStore
    @Environment(\.dismiss) private var dismiss

    /// nil = evento nuevo.
    let editing: EKEvent?

    @State private var draft: EventDraft
    @State private var handwriting = PKDrawing()
    @State private var isRecognizing = false
    @State private var pendingDelete: EKEvent?
    @State private var saveFailed = false

    /// Se llama con el evento ya guardado en el calendario.
    private let onSaved: ((EKEvent) -> Void)?
    /// Si se indica, cierra el editor en lugar de `dismiss` (cuando va en un panel lateral y no en una hoja).
    private let onClose: (() -> Void)?

    init(start: Date, end: Date? = nil) {
        editing = nil
        onSaved = nil
        onClose = nil
        _draft = State(initialValue: EventDraft(start: start, end: end))
    }

    init(draft: EventDraft, onSaved: ((EKEvent) -> Void)? = nil, onClose: (() -> Void)? = nil) {
        editing = nil
        self.onSaved = onSaved
        self.onClose = onClose
        _draft = State(initialValue: draft)
    }

    init(event: EKEvent, onSaved: ((EKEvent) -> Void)? = nil, onClose: (() -> Void)? = nil) {
        editing = event
        self.onSaved = onSaved
        self.onClose = onClose
        _draft = State(initialValue: EventDraft(event: event))
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private var components: DatePickerComponents {
        draft.isAllDay ? [.date] : [.date, .hourAndMinute]
    }

    /// En un panel lateral (con `onClose`) no lleva su propia barra de navegación: una dentro de otra daba problemas.
    var body: some View {
        if onClose != nil { embedded } else { sheet }
    }

    private var title: String { editing == nil ? "Nueva entrada" : "Editar evento" }

    private var canSave: Bool { !draft.title.trimmingCharacters(in: .whitespaces).isEmpty }

    private func save() {
        if let saved = agenda.saveEvent(draft, editing: editing) {
            onSaved?(saved)
            close()
        } else {
            saveFailed = true
        }
    }

    private var embedded: some View {
        withEditorModifiers(
            VStack(spacing: 0) {
                HStack {
                    Button("Cancelar") { close() }
                    Spacer()
                    Text(title).font(.headline)
                    Spacer()
                    Button("Guardar") { save() }
                        .fontWeight(.semibold)
                        .disabled(!canSave)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                Divider()
                formBody
            }
        )
    }

    private var sheet: some View {
        withEditorModifiers(
            NavigationStack {
                formBody
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { close() } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Guardar") { save() }.disabled(!canSave)
                        }
                    }
            }
        )
        .presentationDetents([.large])
    }

    private func withEditorModifiers<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                if let editing { draft.colorHex = agenda.colorHex(for: editing) }
            }
            .onChange(of: draft.start) { _, new in
                // El final nunca queda antes del inicio.
                if draft.end < new { draft.end = new }
            }
            .eventDeletion($pendingDelete, onDeleted: { close() }, onFailed: { saveFailed = true })
            .alert("No se pudo hacer el cambio en el calendario", isPresented: $saveFailed) {
                Button("Vale", role: .cancel) {}
            }
    }

    private var formBody: some View {
            Form {
                Section("Título") {
                    TextField("¿Qué quieres recordar?", text: $draft.title)
                    DisclosureGroup("Escribir a mano") {
                        HandwritingPad(drawing: $handwriting)
                            .frame(height: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.4)))
                        HStack {
                            Button("Borrar", role: .destructive) { handwriting = PKDrawing() }
                                .disabled(handwriting.bounds.isEmpty)
                            Spacer()
                            Button {
                                Task { await recognize() }
                            } label: {
                                if isRecognizing { ProgressView() } else { Label("Pasar a texto", systemImage: "text.viewfinder") }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(handwriting.bounds.isEmpty || isRecognizing)
                        }
                    }
                }

                Section("Cuándo") {
                    Toggle("Todo el día", isOn: $draft.isAllDay.animation())
                    DatePicker("Desde", selection: $draft.start, displayedComponents: components)
                    DatePicker("Hasta", selection: $draft.end, in: draft.start..., displayedComponents: components)
                    if spansSeveralDays {
                        Label("Se creará una entrada que abarca \(dayCount) días.", systemImage: "calendar.day.timeline.left")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Lugar") {
                    TextField("Lugar", text: $draft.location)
                }

                Section("Calendario") {
                    Picker("Guardar en", selection: Binding(
                        get: { draft.calendarID ?? agenda.writeCalendar?.calendarIdentifier ?? "" },
                        set: { draft.calendarID = $0 }
                    )) {
                        ForEach(agenda.writableCalendars, id: \.calendarIdentifier) { c in
                            Text("\(c.title) · \(c.source.title)").tag(c.calendarIdentifier)
                        }
                    }
                }

                Section("Color") {
                    EventColorPicker(hex: $draft.colorHex, calendarColor: calendarColor)
                }

                Section("Notas") {
                    TextField("Notas", text: $draft.notes, axis: .vertical)
                        .lineLimit(2...6)
                }

                if let editing {
                    Section {
                        Button("Eliminar evento", systemImage: "trash", role: .destructive) { pendingDelete = editing }
                    }
                }
            }
    }

    /// Color del calendario elegido.
    private var calendarColor: Color {
        let chosen = agenda.writableCalendars.first { $0.calendarIdentifier == draft.calendarID } ?? agenda.writeCalendar
        return chosen.map { Color(cgColor: $0.cgColor) } ?? .accentColor
    }

    private var dayCount: Int {
        let cal = agenda.calendar
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: draft.start), to: cal.startOfDay(for: draft.end)).day ?? 0
        return days + 1
    }

    private var spansSeveralDays: Bool { dayCount > 1 }

    private func recognize() async {
        isRecognizing = true
        let lines = await HandwritingRecognizer.recognize(handwriting)
        isRecognizing = false
        guard !lines.isEmpty else { return }
        draft.title = lines.joined(separator: " ")
    }
}
