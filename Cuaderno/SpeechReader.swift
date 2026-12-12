import SwiftUI
import Combine
import AVFoundation
import NaturalLanguage

/// Un trozo de texto que se puede leer: un cuadro de texto, lo escrito a mano de una hoja
/// o el texto de la imagen de su plantilla.
struct SpeechSegment: Identifiable, Equatable {
    let id: String
    let pageID: UUID
    let pageNumber: Int
    let sectionTitle: String
    let source: SearchHit.Source
    let text: String

    static func == (a: SpeechSegment, b: SpeechSegment) -> Bool { a.id == b.id && a.text == b.text }
}

/// Lee en voz alta los segmentos de un cuaderno: desde donde se indique, o solo un texto seleccionado.
@MainActor
final class SpeechReader: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {

    enum State { case stopped, speaking, paused }

    @Published private(set) var segments: [SpeechSegment] = []
    @Published private(set) var state: State = .stopped
    /// Segmento que suena ahora (nil si se lee una selección suelta o está parado).
    @Published private(set) var currentIndex: Int?
    /// Palabra que suena, dentro del texto del segmento actual.
    @Published private(set) var highlight: NSRange?

    /// Velocidad (0 = lentísima, 1 = rapidísima; el valor normal es ~0.5).
    @Published var rate: Float {
        didSet {
            defaults.set(rate, forKey: Keys.rate)
            restartIfSpeaking()
        }
    }
    /// Voz elegida (identificador); nil = la del sistema para el idioma del texto.
    @Published var voiceID: String? {
        didSet {
            defaults.set(voiceID, forKey: Keys.voice)
            restartIfSpeaking()
        }
    }

    /// Idioma fijado en el cuaderno; nil = automático (se detecta en cada texto).
    var language: String? {
        didSet {
            if oldValue != language { restartIfSpeaking() }
        }
    }

    private enum Keys {
        static let rate = "speech.rate"
        static let voice = "speech.voice"
    }

    private struct UtteranceInfo {
        let generation: Int
        /// nil = selección suelta.
        let segment: Int?
        /// Caracteres del segmento que se saltaron al empezar a mitad.
        let skipped: Int
    }

    /// Un solo sintetizador para toda la app: así nunca suenan dos voces a la vez.
    private static let sharedSynthesizer = AVSpeechSynthesizer()
    /// Lector que lo está usando.
    private static weak var owner: SpeechReader?
    /// Lista de voces ya consultada: pedirla al sistema es lento y se usa en cada redibujo.
    private static var voiceCache: [AVSpeechSynthesisVoice]?

    private var synthesizer: AVSpeechSynthesizer { Self.sharedSynthesizer }
    /// Trozos que faltan por leer. Se pasan al sintetizador de uno en uno, para que parar sea inmediato.
    private var pending: [(text: String, segment: Int?, skipped: Int)] = []
    private var info: [ObjectIdentifier: UtteranceInfo] = [:]
    private var generation = 0

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.object(forKey: Keys.rate) as? Float
        rate = saved ?? AVSpeechUtteranceDefaultSpeechRate
        voiceID = defaults.string(forKey: Keys.voice)
        super.init()
    }

    var isActive: Bool { state != .stopped }

    var currentSegment: SpeechSegment? {
        currentIndex.flatMap { segments.indices.contains($0) ? segments[$0] : nil }
    }

    /// Voces del idioma del cuaderno (o español e inglés en automático), las de mejor calidad primero.
    var availableVoices: [AVSpeechSynthesisVoice] {
        let prefixes = language.map { [String($0.prefix(2))] } ?? ["es", "en"]
        return Self.naturalVoices
            .filter { voice in prefixes.contains { voice.language.hasPrefix($0) } }
            .sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
    }

    // MARK: Control

    func load(_ newSegments: [SpeechSegment]) {
        if newSegments != segments { segments = newSegments }
    }

    /// Lee desde el segmento `index` (saltándose `offset` caracteres del primero) hasta el final.
    func play(from index: Int, offset: Int = 0) {
        guard segments.indices.contains(index) else { return }
        beginNewRun()

        for i in index..<segments.count {
            let full = segments[i].text as NSString
            let skip = i == index ? min(max(0, offset), full.length) : 0
            let text = full.substring(from: skip)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            pending.append((text, i, skip))
        }
        state = pending.isEmpty ? .stopped : .speaking
        speakNext()
    }

    /// Lee solo este texto (una selección) y se para.
    func speakSelection(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        beginNewRun()
        pending = [(clean, nil, 0)]
        state = .speaking
        speakNext()
    }

    func pause() {
        guard state == .speaking else { return }
        synthesizer.pauseSpeaking(at: .word)
        state = .paused
    }

    func resume() {
        guard state == .paused else { return }
        synthesizer.continueSpeaking()
        state = .speaking
    }

    func stop() {
        generation += 1
        pending = []
        // Si ahora lee otro lector, no se le corta.
        if Self.owner === self { synthesizer.stopSpeaking(at: .immediate) }
        info = [:]
        currentIndex = nil
        highlight = nil
        state = .stopped
    }

    /// Siguiente segmento.
    func next() {
        guard let i = currentIndex else { return }
        if i + 1 < segments.count { play(from: i + 1) } else { stop() }
    }

    /// Vuelve al principio del segmento; si ya estaba al principio, al anterior.
    func previous() {
        guard let i = currentIndex else { return }
        let atStart = (highlight?.location ?? 0) < 25
        play(from: atStart ? max(0, i - 1) : i)
    }

    // MARK: Interno

    private func beginNewRun() {
        if let other = Self.owner, other !== self { other.stop() }
        Self.owner = self
        synthesizer.delegate = self
        Self.voiceCache = nil
        generation += 1
        pending = []
        synthesizer.stopSpeaking(at: .immediate)
        info = [:]
        currentIndex = nil
        highlight = nil
        configureAudioSession()
    }

    private func speakNext() {
        guard !pending.isEmpty else { return }
        let (text, segment, skipped) = pending.removeFirst()
        let utterance = AVSpeechUtterance(string: Self.fluent(text))
        utterance.rate = rate
        utterance.voice = voice(for: text)
        utterance.postUtteranceDelay = 0.35
        info[ObjectIdentifier(utterance)] = UtteranceInfo(generation: generation, segment: segment, skipped: skipped)
        synthesizer.speak(utterance)
    }

    /// Al cambiar velocidad o voz mientras suena, se retoma desde la palabra actual.
    private func restartIfSpeaking() {
        guard state == .speaking, let i = currentIndex else { return }
        play(from: i, offset: highlight?.location ?? 0)
    }

    private func voice(for text: String) -> AVSpeechSynthesisVoice? {
        let chosen = voiceID.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        // Idioma fijado en el cuaderno: tu voz si es de ese idioma; si no, la mejor instalada para él.
        if let language {
            if let chosen, chosen.language == language { return chosen }
            return Self.bestVoice(for: language)
        }
        let detected = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue ?? "es"
        if let chosen, chosen.language.hasPrefix(detected) { return chosen }
        switch detected {
        case "es": return Self.bestVoice(for: "es-ES")
        case "en": return Self.bestVoice(for: "en-US")
        default: return Self.bestVoice(for: detected)
        }
    }

    /// Voces que suenan a persona: fuera las de broma y las robóticas «Eloquence».
    private static var naturalVoices: [AVSpeechSynthesisVoice] {
        if let voiceCache { return voiceCache }
        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.identifier.contains(".eloquence.")
        }
        voiceCache = voices
        return voices
    }

    /// La de más calidad (premium o mejorada) de esa región; si no hay región, del mismo idioma.
    /// Pedir la voz solo por idioma daría la básica aunque haya otra mejor descargada.
    private static func bestVoice(for tag: String) -> AVSpeechSynthesisVoice? {
        let voices = naturalVoices
        let exact = voices.filter { $0.language == tag }
        let candidates = exact.isEmpty ? voices.filter { $0.language.hasPrefix(tag.prefix(2)) } : exact
        let best = candidates.max { $0.quality.rawValue < $1.quality.rawValue }
        if let best, best.quality != .default { return best }
        // Entre las básicas, la predeterminada del sistema suele ser la más agradable.
        return AVSpeechSynthesisVoice(language: tag) ?? best
    }

    /// El texto reconocido parte las frases por renglones: si el siguiente empieza en minúscula, es la
    /// misma frase y no hay que pararse. No cambia la longitud, así el resaltado sigue cuadrando.
    static func fluent(_ text: String) -> String {
        text.replacingOccurrences(of: #"\n(?=\p{Ll})"#, with: " ", options: .regularExpression)
    }

    /// Solo hay voces básicas para el idioma que se va a leer (se puede descargar una mejor).
    var onlyBasicVoices: Bool {
        !availableVoices.contains { $0.quality != .default }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
    }

    // MARK: AVSpeechSynthesizerDelegate

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let item = self.info[key], item.generation == self.generation else { return }
            self.currentIndex = item.segment
            self.highlight = nil
        }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let item = self.info[key], item.generation == self.generation, item.segment != nil else { return }
            self.highlight = NSRange(location: characterRange.location + item.skipped, length: characterRange.length)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard let item = self.info.removeValue(forKey: key), item.generation == self.generation else { return }
            if !self.pending.isEmpty {
                self.speakNext()
            } else {
                self.currentIndex = nil
                self.highlight = nil
                self.state = .stopped
            }
        }
    }
}
