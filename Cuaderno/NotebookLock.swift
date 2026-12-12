import SwiftUI
import Combine
import CommonCrypto
import LocalAuthentication

// MARK: - Cuadernos con contraseña
//
// Es un candado de la app: pide la contraseña para abrir el cuaderno y lo esconde de las búsquedas,
// pero NO cifra los ficheros. La contraseña no se guarda, solo una huella (PBKDF2 con sal).

/// El candado de un cuaderno (`Notebook.lock`).
struct NotebookLock: Codable, Hashable {
    var salt: Data
    var hash: Data
    /// Pista que se enseña en la pantalla de bloqueo.
    var hint: String?
    /// También se puede abrir con Face ID / Touch ID.
    var biometrics: Bool

    static let minimumLength = 4

    init(password: String, hint: String? = nil, biometrics: Bool = false) {
        var generator = SystemRandomNumberGenerator()
        salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        hash = Self.derive(password, salt: salt)
        let clean = hint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.hint = clean.isEmpty ? nil : clean
        self.biometrics = biometrics
    }

    func opens(_ password: String) -> Bool { Self.derive(password, salt: salt) == hash }

    private static func derive(_ password: String, salt: Data) -> Data {
        var key = [UInt8](repeating: 0, count: 32)
        let bytes = password.precomposedStringWithCanonicalMapping
        salt.withUnsafeBytes { saltBytes in
            _ = CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), bytes, bytes.utf8.count,
                saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 100_000, &key, key.count
            )
        }
        return Data(key)
    }
}

/// Face ID / Touch ID.
enum Biometrics {
    /// «Face ID», «Touch ID»… o nil si este dispositivo no tiene (o no está configurado).
    static var name: String? {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return nil
        }
    }

    static func authenticate(_ reason: String) async -> Bool {
        await withCheckedContinuation { continuation in
            LAContext().evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { @Sendable ok, _ in
                continuation.resume(returning: ok)
            }
        }
    }
}

// MARK: - Pantalla de bloqueo

/// Enseña `content` solo si el cuaderno no tiene contraseña o ya se ha escrito.
struct LockGate<Content: View>: View {
    @EnvironmentObject private var store: LibraryStore

    let notebookID: UUID
    /// En pantalla partida hay que poder cambiar o cerrar la mitad bloqueada.
    var split: SplitContext?
    @ViewBuilder let content: () -> Content

    var body: some View {
        if let notebook = store.notebooks.first(where: { $0.id == notebookID }),
           let lock = notebook.lock, !store.unlocked.contains(notebookID) {
            LockScreen(notebook: notebook, lock: lock)
                .toolbar {
                    if let split {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            Button("Cambiar de cuaderno", systemImage: "books.vertical", action: split.onChangeNotebook)
                            Button("Cerrar este cuaderno", systemImage: "xmark", action: split.onClose)
                        }
                    }
                }
        } else {
            content()
        }
    }
}

private struct LockScreen: View {
    @EnvironmentObject private var store: LibraryStore

    let notebook: Notebook
    let lock: NotebookLock

    @State private var password = ""
    @State private var failed = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.system(size: 44))
                .foregroundStyle(Palette.color(notebook.colorIndex))
            Text(notebook.title).font(.title2.bold())
            SecureField("Contraseña", text: $password)
                .textContentType(.oneTimeCode)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 280)
                .focused($focused)
                .onSubmit(open)
            if failed {
                Text("Contraseña incorrecta").foregroundStyle(.red)
                if let hint = lock.hint {
                    Text("Pista: \(hint)").foregroundStyle(.secondary)
                }
            }
            Button("Abrir", action: open)
                .buttonStyle(.borderedProminent)
                .disabled(password.isEmpty)
            if lock.biometrics, let name = Biometrics.name {
                Button("Abrir con \(name)", systemImage: "faceid") { openWithBiometrics() }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(notebook.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { focused = !lock.biometrics }
    }

    private func open() {
        failed = !store.unlock(notebook.id, password: password)
        if failed { password = "" }
    }

    private func openWithBiometrics() {
        Task {
            if await Biometrics.authenticate("Abrir «\(notebook.title)»") {
                store.unlockAuthenticated(notebook.id)
            }
        }
    }
}

// MARK: - Poner, cambiar y quitar

/// Qué se quiere hacer con la contraseña de un cuaderno.
struct PasswordRequest: Identifiable {
    enum Kind {
        /// Poner una o cambiarla.
        case set
        case remove
        /// Borrar un cuaderno protegido también pide la contraseña.
        case deleteNotebook
    }

    let notebookID: UUID
    let kind: Kind

    var id: UUID { notebookID }
}

struct PasswordSheetModifier: ViewModifier {
    @Binding var request: PasswordRequest?

    func body(content: Content) -> some View {
        content.background(
            Color.clear.sheet(item: $request) { PasswordSheet(request: $0) }
        )
    }
}

private struct PasswordSheet: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    let request: PasswordRequest

    @State private var current = ""
    @State private var new = ""
    @State private var repeated = ""
    @State private var hint = ""
    @State private var useBiometrics = true
    @State private var wrong = false

    private var notebook: Notebook? { store.notebooks.first { $0.id == request.notebookID } }
    private var lock: NotebookLock? { notebook?.lock }

    private var title: String {
        switch request.kind {
        case .set: return lock == nil ? "Proteger con contraseña" : "Cambiar contraseña"
        case .remove: return "Quitar contraseña"
        case .deleteNotebook: return "Eliminar cuaderno"
        }
    }

    /// Por qué todavía no se puede guardar.
    private var problem: String? {
        guard request.kind == .set else { return nil }
        if lock != nil && current.isEmpty { return "Escribe arriba la contraseña actual" }
        if new.isEmpty { return nil }
        if new.count < NotebookLock.minimumLength { return "Le faltan caracteres (mínimo \(NotebookLock.minimumLength))" }
        if !repeated.isEmpty && new != repeated { return "Las dos contraseñas no coinciden" }
        if repeated.isEmpty { return "Repite la contraseña para poder guardar" }
        return nil
    }

    private var canConfirm: Bool {
        if lock != nil && current.isEmpty { return false }
        if request.kind != .set { return true }
        return new.count >= NotebookLock.minimumLength && new == repeated
    }

    var body: some View {
        NavigationStack {
            Form {
                if let lock {
                    Section {
                        SecureField("Contraseña actual", text: $current)
                            .textContentType(.oneTimeCode)
                        if wrong {
                            Text("Contraseña incorrecta").foregroundStyle(.red)
                            if let hint = lock.hint { Text("Pista: \(hint)").foregroundStyle(.secondary) }
                        }
                        if lock.biometrics, let name = Biometrics.name, request.kind != .set {
                            Button("Confirmar con \(name)", systemImage: "faceid") { confirmWithBiometrics() }
                        }
                    }
                }
                switch request.kind {
                case .set:
                    Section {
                        SecureField("Contraseña nueva", text: $new)
                            .textContentType(.oneTimeCode)
                        SecureField("Repítela", text: $repeated)
                            .textContentType(.oneTimeCode)
                        if let problem {
                            Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                        }
                        TextField("Pista (opcional)", text: $hint)
                        if let name = Biometrics.name {
                            Toggle("Abrir también con \(name)", isOn: $useBiometrics)
                        }
                    } footer: {
                        Text("Mínimo \(NotebookLock.minimumLength) caracteres. Apúntala: si la olvidas no hay forma de recuperarla.")
                    }
                case .remove:
                    Section { Text("El cuaderno se podrá abrir sin contraseña.") }
                case .deleteNotebook:
                    Section { Text("Se borrarán todas sus hojas y dibujos. No se puede deshacer.") }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancelar") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.kind == .set ? "Guardar" : request.kind == .remove ? "Quitar" : "Eliminar") { confirm() }
                        .disabled(!canConfirm)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func confirm() {
        if let lock, !lock.opens(current) {
            wrong = true
            current = ""
            return
        }
        apply()
    }

    private func confirmWithBiometrics() {
        Task {
            if await Biometrics.authenticate(title) { apply() }
        }
    }

    private func apply() {
        let id = request.notebookID
        switch request.kind {
        case .set:
            store.setLock(NotebookLock(password: new, hint: hint, biometrics: useBiometrics && Biometrics.name != nil), notebook: id)
        case .remove:
            store.setLock(nil, notebook: id)
        case .deleteNotebook:
            store.deleteNotebook(id)
        }
        dismiss()
    }
}
