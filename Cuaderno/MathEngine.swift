import Foundation

// MARK: - Motor de cálculo para las operaciones escritas a mano
//
// Solo usa Foundation. Recibe líneas de texto (lo que Vision reconoce de la tinta) y las evalúa
// una a una, de arriba abajo, guardando variables y funciones definidas por el usuario:
//
//   2+3*4 =        → 14
//   x = 5          → define x
//   x*2 =          → 10
//   f(x) = x^2+1   → define f
//   f(3) =         → 10
//   2x+3 = 11      → x = 4   (ecuación lineal con una incógnita)
//   2+3 = 5        → ✓       (comprobación)

enum MathError: Error {
    case syntax
    case undefined(String)
    case domain(String)
    case arguments(String)

    var message: String {
        switch self {
        case .syntax: return "No entiendo la operación"
        case .undefined(let name): return "«\(name)» no está definido"
        case .domain(let text): return text
        case .arguments(let name): return "Argumentos incorrectos en \(name)"
        }
    }
}

indirect enum MathNode {
    case number(Double)
    case ident(String)
    case negate(MathNode)
    case binary(Character, MathNode, MathNode)
    case postfix(Character, MathNode)
    case call(String, [MathNode])
}

struct UserFunction {
    let params: [String]
    let body: MathNode
}

/// Resultado de evaluar una línea.
enum MathOutcome: Equatable {
    /// Valor para mostrar junto al «=».
    case value(String)
    /// Definición guardada («x = 5», «f(x)»).
    case defined(String)
    /// Igualdad escrita: correcta o no (y el valor que sale).
    case check(ok: Bool, shown: String)
    /// Incógnita despejada («x = 4»).
    case solved(String)
    case failure(String)
    /// Recta o función y = f(x) para dibujar.
    case graph(MathGraph)
}

/// Curva y = f(x) lista para dibujar. Se compara solo por su etiqueta.
struct MathGraph: Equatable {
    let label: String
    let isLinear: Bool
    let sample: (Double) -> Double?

    static func == (a: MathGraph, b: MathGraph) -> Bool { a.label == b.label }
}

// MARK: - Lectura del texto

enum MathText {

    /// Vision a veces devuelve letras cirílicas o griegas que se ven igual que las latinas
    /// («4х» con la х rusa). Para el cálculo tienen que ser la misma letra.
    static func latinize(_ input: String) -> String {
        let lookalikes: [Character: Character] = [
            "х": "x", "Х": "X", "χ": "x", "у": "y", "У": "Y", "γ": "y",
            "а": "a", "А": "A", "α": "a", "е": "e", "Е": "E", "о": "o", "О": "O", "ο": "o",
            "р": "p", "Р": "P", "ρ": "p", "с": "c", "С": "C", "к": "k", "К": "K", "κ": "k",
            "т": "t", "Т": "T", "м": "m", "М": "M", "н": "h", "Н": "H", "в": "b", "В": "B",
            "і": "i", "І": "I", "ı": "i", "ј": "j", "ѕ": "s", "ԁ": "d", "ν": "v", "ѵ": "v",
            "ⅹ": "x", "Ⅹ": "X"
        ]
        return String(input.map { lookalikes[$0] ?? $0 })
    }

    /// Para mostrar: «4x^(2)» → «4x²», «*» → «·».
    static func pretty(_ input: String) -> String {
        let digits: [Character: Character] = [
            "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
            "-": "⁻", "n": "ⁿ", "x": "ˣ", "y": "ʸ"
        ]
        var t = input.replacingOccurrences(of: "*", with: "·")
        // ^(…) con paréntesis, o ^ seguido de cifras o de una sola letra.
        if let expression = try? NSRegularExpression(pattern: #"\^(?:\(([0-9nxy-]+)\)|([0-9]+|[nxy]))"#) {
            let ns = t as NSString
            for match in expression.matches(in: t, range: NSRange(location: 0, length: ns.length)).reversed() {
                let group = match.range(at: 1).location != NSNotFound ? 1 : 2
                let exponent = ns.substring(with: match.range(at: group))
                let converted = String(exponent.compactMap { digits[$0] })
                guard converted.count == exponent.count else { continue }
                t = (t as NSString).replacingCharacters(in: match.range, with: converted)
            }
        }
        return t
    }

    /// Arregla lo que el reconocimiento suele confundir y unifica los símbolos.
    static func normalize(_ input: String) -> String {
        var t = latinize(input)
        // «×» leído donde había una x (variable): al final, antes de «=», «^», «)» o de un operador.
        t = regex(t, #"×(?=\s*(?:$|[=+\-*/^)²³]))"#, "x")
        t = regex(t, #"(?<=^|[=+\-*/(])(\s*)×"#, "$1x")
        let map: [(String, String)] = [
            ("×", "*"), ("·", "*"), ("∙", "*"), ("⋅", "*"), ("✕", "*"), ("✖", "*"),
            ("÷", "/"), ("∶", "/"),
            ("−", "-"), ("–", "-"), ("—", "-"), ("‒", "-"),
            ("＋", "+"), ("＝", "="), (":=", "="),
            ("²", "^2"), ("³", "^3"), ("π", "pi"),
            ("**", "^"),
            ("[", "("), ("]", ")"), ("{", "("), ("}", ")"),
            ("√(", "sqrt(")
        ]
        for (from, to) in map { t = t.replacingOccurrences(of: from, with: to) }
        t = t.replacingOccurrences(of: ":", with: "/")
        // √16, √x → sqrt(16), sqrt(x)
        t = regex(t, #"√\s*(\d+(?:\.\d+)?|\p{L}+)"#, "sqrt($1)")
        // 3 x 4, 3x4, (2)x(3) → multiplicación (pero «2x+3» sigue siendo 2·x)
        t = regex(t, #"(?<=[0-9)])\s*[xX]\s*(?=[0-9(])"#, "*")
        // Una letra suelta pegada a una cifra es un exponente que no se vio elevado: «x2» → x², «y=x3» → x³.
        // (Las palabras como «log2» no cuentan: la letra va precedida de otra letra.)
        t = regex(t, #"(?<![\p{L}\d.])([a-zA-Z])(\d+)(?![\d.,])"#, "$1^$2")
        // Coma decimal española: 2,5 → 2.5 (para varios argumentos se usa «;» o «, »).
        t = regex(t, #"(?<=\d),(?=\d)"#, ".")
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func regex(_ text: String, _ pattern: String, _ template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return expression.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    /// Número con coma decimal española, sin ceros de más.
    static func format(_ value: Double) -> String {
        if value == 0 { return "0" }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        if abs(value) >= 1e12 || abs(value) < 1e-6 {
            return String(format: "%.6g", value).replacingOccurrences(of: ".", with: ",")
        }
        var s = String(format: "%.8f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s.replacingOccurrences(of: ".", with: ",")
    }
}

// MARK: - Analizador

private enum Token: Equatable {
    case number(Double)
    case ident(String)
    case op(Character)
    case separator
}

private func tokenize(_ text: String) throws -> [Token] {
    var tokens: [Token] = []
    let chars = Array(text)
    var i = 0
    while i < chars.count {
        let c = chars[i]
        if c.isWhitespace { i += 1; continue }
        if (c.isASCII && c.isNumber) || c == "." {
            var j = i
            while j < chars.count, (chars[j].isASCII && chars[j].isNumber) || chars[j] == "." { j += 1 }
            guard let value = Double(String(chars[i..<j])) else { throw MathError.syntax }
            tokens.append(.number(value))
            i = j
        } else if c.isLetter {
            var j = i
            while j < chars.count, chars[j].isLetter { j += 1 }
            var name = String(chars[i..<j]).lowercased()
            // log2 y log10 llevan cifras en el nombre.
            if name == "log" {
                for suffix in ["10", "2"] where String(chars[j..<min(j + suffix.count, chars.count)]) == suffix {
                    name += suffix
                    j += suffix.count
                    break
                }
            }
            tokens.append(.ident(name))
            i = j
        } else if "+-*/^!%°()".contains(c) {
            tokens.append(.op(c))
            i += 1
        } else if c == ";" || c == "," {
            tokens.append(.separator)
            i += 1
        } else {
            throw MathError.syntax
        }
    }
    return tokens
}

private struct Parser {
    let tokens: [Token]
    var pos = 0

    init(_ text: String) throws { tokens = try tokenize(text) }

    private var peek: Token? { pos < tokens.count ? tokens[pos] : nil }

    static func parse(_ text: String) throws -> MathNode {
        var parser = try Parser(text)
        let node = try parser.expression()
        guard parser.pos == parser.tokens.count else { throw MathError.syntax }
        return node
    }

    private mutating func expression() throws -> MathNode {
        var left = try term()
        while case .op(let c)? = peek, c == "+" || c == "-" {
            pos += 1
            left = .binary(c, left, try term())
        }
        return left
    }

    /// Producto, división y multiplicación implícita («2x», «3(4+1)»).
    private mutating func term() throws -> MathNode {
        var left = try unary()
        while let token = peek {
            switch token {
            case .op("*"), .op("/"):
                guard case .op(let c) = token else { return left }
                pos += 1
                left = .binary(c, left, try unary())
            case .ident, .op("("):
                left = .binary("*", left, try unary())
            default:
                return left
            }
        }
        return left
    }

    private mutating func unary() throws -> MathNode {
        if case .op(let c)? = peek, c == "-" || c == "+" {
            pos += 1
            let inner = try unary()
            return c == "-" ? .negate(inner) : inner
        }
        return try power()
    }

    private mutating func power() throws -> MathNode {
        let base = try postfix()
        if case .op("^")? = peek {
            pos += 1
            return .binary("^", base, try unary())   // asociativa por la derecha
        }
        return base
    }

    private mutating func postfix() throws -> MathNode {
        var node = try primary()
        while case .op(let c)? = peek, c == "!" || c == "%" || c == "°" {
            pos += 1
            node = .postfix(c, node)
        }
        return node
    }

    private mutating func primary() throws -> MathNode {
        guard let token = peek else { throw MathError.syntax }
        switch token {
        case .number(let v):
            pos += 1
            return .number(v)
        case .ident(let name):
            pos += 1
            if case .op("(")? = peek {
                pos += 1
                var args: [MathNode] = []
                if case .op(")")? = peek {
                    pos += 1
                    return .call(name, args)
                }
                while true {
                    args.append(try expression())
                    if case .separator? = peek { pos += 1; continue }
                    guard case .op(")")? = peek else { throw MathError.syntax }
                    pos += 1
                    return .call(name, args)
                }
            }
            return .ident(name)
        case .op("("):
            pos += 1
            let inner = try expression()
            guard case .op(")")? = peek else { throw MathError.syntax }
            pos += 1
            return inner
        default:
            throw MathError.syntax
        }
    }
}

// MARK: - Sesión (variables y funciones de una hoja)

struct MathSession {
    private(set) var variables: [String: Double] = [:]
    private(set) var functions: [String: UserFunction] = [:]

    private static let constants: [String: Double] = ["pi": Double.pi, "e": M_E, "tau": 2 * Double.pi]

    // MARK: Líneas

    /// Evalúa una línea. Devuelve nil si no es una operación (texto normal).
    mutating func run(_ raw: String) -> MathOutcome? {
        var line = MathText.normalize(raw)
        var wantsResult = false
        while line.hasSuffix("=") {
            wantsResult = true
            line = String(line.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !line.isEmpty else { return nil }

        let parts = line.split(separator: "=", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        switch parts.count {
        case 1:
            guard wantsResult else { return nil }
            return show(parts[0])
        case 2:
            let (lhs, rhs) = (parts[0], parts[1])
            if let target = Self.target(lhs) {
                return define(target, rhs, wantsResult: wantsResult)
            }
            return compare(lhs, rhs, wantsResult: wantsResult)
        default:
            return wantsResult ? .failure("Hay más de un «=»") : nil
        }
    }

    private func show(_ expression: String) -> MathOutcome {
        do {
            let node = try Parser.parse(expression)
            // Con «x» sin valor se dibuja como función: «2x+1 =», «f(x) =».
            if freeNames(node) == ["x"], let plot = graph(of: node, label: "y = \(MathText.pretty(expression))") { return .graph(plot) }
            let value = try evaluate(node)
            return .value(MathText.format(value))
        } catch let error as MathError {
            return .failure(error.message)
        } catch {
            return .failure(MathError.syntax.message)
        }
    }

    // MARK: Definiciones

    private enum Target {
        case variable(String)
        case function(String, [String])
    }

    private static func target(_ lhs: String) -> Target? {
        let text = lhs.lowercased()
        if text.range(of: #"^\p{L}+$"#, options: .regularExpression) != nil {
            return constants[text] == nil ? .variable(text) : nil
        }
        guard let open = text.firstIndex(of: "("), text.hasSuffix(")") else { return nil }
        let name = String(text[..<open])
        let inside = text[text.index(after: open)..<text.index(before: text.endIndex)]
        guard name.range(of: #"^\p{L}+$"#, options: .regularExpression) != nil else { return nil }
        let params = inside.split(whereSeparator: { $0 == ";" || $0 == "," }).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard !params.isEmpty,
              params.allSatisfy({ $0.range(of: #"^\p{L}+$"#, options: .regularExpression) != nil }) else { return nil }
        return .function(name, params)
    }

    private mutating func define(_ target: Target, _ rhs: String, wantsResult: Bool) -> MathOutcome? {
        guard !rhs.isEmpty, let body = try? Parser.parse(rhs) else { return nil }
        switch target {
        case .variable(let name):
            if name == "y", freeNames(body) == ["x"], let plot = graph(of: body, label: "y = \(MathText.pretty(rhs))") {
                return .graph(plot)
            }
            guard let value = try? evaluate(body) else {
                return wantsResult ? show(rhs) : nil
            }
            variables[name] = value
            return wantsResult ? .value(MathText.format(value)) : .defined("\(name) = \(MathText.format(value))")
        case .function(let name, let params):
            functions[name] = UserFunction(params: params, body: body)
            return .defined("\(name)(\(params.joined(separator: ", ")))")
        }
    }

    // MARK: Igualdades

    private func compare(_ lhs: String, _ rhs: String, wantsResult: Bool) -> MathOutcome? {
        guard !lhs.isEmpty, !rhs.isEmpty,
              let left = try? Parser.parse(lhs), let right = try? Parser.parse(rhs) else {
            return wantsResult ? .failure(MathError.syntax.message) : nil
        }
        // Dos incógnitas (x, y): una recta o una curva. «4x + y = f(x)»
        if freeNames(left).union(freeNames(right)) == ["x", "y"] {
            if let plot = implicitGraph(left, right, label: MathText.pretty("\(lhs) = \(rhs)")) { return .graph(plot) }
            return wantsResult ? .failure("Solo sé dibujar curvas donde se pueda despejar y") : nil
        }
        do {
            let a = try evaluate(left)
            let b = try evaluate(right)
            let ok = abs(a - b) <= 1e-9 * max(1, abs(b))
            return .check(ok: ok, shown: MathText.format(a))
        } catch MathError.undefined(let name) {
            // Una incógnita: se despeja si la ecuación es lineal.
            if let solved = solveLinear(left, right, for: name) { return .solved("\(name) = \(MathText.format(solved))") }
            if let roots = solveQuadratic(left, right, for: name) {
                switch roots.count {
                case 0: return .failure("No tiene solución real")
                case 1: return .solved("\(name) = \(MathText.format(roots[0]))")
                default: return .solved("\(name) = \(MathText.format(roots[0])) o \(name) = \(MathText.format(roots[1]))")
                }
            }
            return wantsResult ? .failure("No sé despejar «\(name)»") : nil
        } catch let error as MathError {
            return wantsResult ? .failure(error.message) : nil
        } catch {
            return nil
        }
    }

    // MARK: Gráficas

    /// Nombres sin valor que aparecen en la expresión (sin contar los de las llamadas a funciones).
    private func freeNames(_ node: MathNode) -> Set<String> {
        switch node {
        case .number: return []
        case .ident(let name):
            if lookup(name, [:]) != nil { return [] }
            if name.count > 1, name.allSatisfy({ lookup(String($0), [:]) != nil }) { return [] }
            return [name]
        case .negate(let inner), .postfix(_, let inner): return freeNames(inner)
        case .binary(_, let l, let r): return freeNames(l).union(freeNames(r))
        case .call(let name, let args):
            var names = args.reduce(into: Set<String>()) { $0.formUnion(freeNames($1)) }
            let known = functions[name] != nil || Self.isBuiltin(name) || lookup(name, [:]) != nil
            if !known { names.insert(name) }
            return names
        }
    }

    private static func isBuiltin(_ name: String) -> Bool {
        do { return try builtin(name, [1]) != nil } catch { return true }
    }

    /// Dibuja y = expresión(x).
    private func graph(of node: MathNode, label: String) -> MathGraph? {
        let session = self
        return makeGraph(label: label) { x in try? session.evaluate(node, locals: ["x": x]) }
    }

    /// F(x, y) = izquierda − derecha = 0, despejando y cuando F es lineal en y.
    private func implicitGraph(_ left: MathNode, _ right: MathNode, label: String) -> MathGraph? {
        let session = self
        func f(_ x: Double, _ y: Double) -> Double? {
            guard let a = try? session.evaluate(left, locals: ["x": x, "y": y]),
                  let b = try? session.evaluate(right, locals: ["x": x, "y": y]) else { return nil }
            return a - b
        }
        // Debe ser lineal en y en varios puntos; si no, no hay una única y para cada x.
        for x in [-2.0, 0.5, 3.0] {
            guard let f0 = f(x, 0), let f1 = f(x, 1), let f2 = f(x, 2),
                  abs(f1 - f0) > 1e-12, abs(f2 - (2 * f1 - f0)) < 1e-7 * max(1, abs(f0)) else { return nil }
        }
        return makeGraph(label: label) { x in
            guard let f0 = f(x, 0), let f1 = f(x, 1), abs(f1 - f0) > 1e-12 else { return nil }
            return -f0 / (f1 - f0)
        }
    }

    private func makeGraph(label: String, _ y: @escaping (Double) -> Double?) -> MathGraph? {
        let probes = stride(from: -10.0, through: 10.0, by: 1.0).compactMap { y($0) }.filter(\.isFinite)
        guard probes.count >= 3 else { return nil }
        var title = label
        var linear = false
        if let y0 = y(0), let y1 = y(1), let y2 = y(2), let y3 = y(-3),
           abs(y2 - (2 * y1 - y0)) < 1e-9 * max(1, abs(y0)), abs(y3 - (y0 - 3 * (y1 - y0))) < 1e-9 * max(1, abs(y0)) {
            linear = true
            title = Self.lineLabel(slope: y1 - y0, intercept: y0)
        }
        return MathGraph(label: title, isLinear: linear, sample: y)
    }

    private static func lineLabel(slope m: Double, intercept n: Double) -> String {
        func f(_ value: Double) -> String { MathText.format(value) }
        let slopePart = m == 1 ? "x" : (m == -1 ? "-x" : "\(f(m))x")
        if m == 0 { return "y = \(f(n))" }
        if abs(n) < 1e-12 { return "y = \(slopePart)" }
        return n > 0 ? "y = \(slopePart) + \(f(n))" : "y = \(slopePart) - \(f(-n))"
    }

    private func solveLinear(_ left: MathNode, _ right: MathNode, for name: String) -> Double? {
        func f(_ x: Double) -> Double? {
            guard let a = try? evaluate(left, locals: [name: x]),
                  let b = try? evaluate(right, locals: [name: x]) else { return nil }
            return a - b
        }
        guard let f0 = f(0), let f1 = f(1), let f2 = f(2) else { return nil }
        let slope = f1 - f0
        guard abs(slope) > 1e-12, abs(f2 - (f0 + 2 * slope)) < 1e-7 * max(1, abs(f0)) else { return nil }
        return -f0 / slope
    }

    /// Ecuación de segundo grado (x² = 4, x² - 5x + 6 = 0): sus soluciones reales, o nil si no lo es.
    private func solveQuadratic(_ left: MathNode, _ right: MathNode, for name: String) -> [Double]? {
        func f(_ x: Double) -> Double? {
            guard let a = try? evaluate(left, locals: [name: x]),
                  let b = try? evaluate(right, locals: [name: x]) else { return nil }
            return a - b
        }
        guard let fm = f(-1), let f0 = f(0), let f1 = f(1), let f2 = f(2), let f3 = f(3) else { return nil }
        // a·x² + b·x + c a partir de f(-1), f(0), f(1); se comprueba con f(2) y f(3).
        let a = (f1 + fm) / 2 - f0
        let b = (f1 - fm) / 2
        let c = f0
        let scale = max(1, abs(a), abs(b), abs(c))
        guard abs(a) > 1e-12,
              abs(f2 - (4 * a + 2 * b + c)) < 1e-7 * scale,
              abs(f3 - (9 * a + 3 * b + c)) < 1e-7 * scale else { return nil }
        let discriminant = b * b - 4 * a * c
        if discriminant < -1e-12 * scale { return [] }
        if abs(discriminant) <= 1e-12 * scale { return [-b / (2 * a)] }
        let root = discriminant.squareRoot()
        return [(-b - root) / (2 * a), (-b + root) / (2 * a)].sorted()
    }

    // MARK: Evaluación

    private func lookup(_ name: String, _ locals: [String: Double]) -> Double? {
        locals[name] ?? variables[name] ?? Self.constants[name]
    }

    func evaluate(_ node: MathNode, locals: [String: Double] = [:], depth: Int = 0) throws -> Double {
        let value = try eval(node, locals, depth)
        guard value.isFinite else { throw MathError.domain("El resultado no es un número") }
        return value
    }

    private func eval(_ node: MathNode, _ locals: [String: Double], _ depth: Int) throws -> Double {
        switch node {
        case .number(let v):
            return v
        case .ident(let name):
            if let v = lookup(name, locals) { return v }
            // «xy» = x·y si ambas existen.
            if name.count > 1 {
                let factors = name.map { lookup(String($0), locals) }
                if factors.allSatisfy({ $0 != nil }) { return factors.reduce(1) { $0 * $1! } }
            }
            throw MathError.undefined(name)
        case .negate(let inner):
            return -(try eval(inner, locals, depth))
        case .binary(let op, let l, let r):
            let a = try eval(l, locals, depth)
            let b = try eval(r, locals, depth)
            switch op {
            case "+": return a + b
            case "-": return a - b
            case "*": return a * b
            case "/":
                guard b != 0 else { throw MathError.domain("No se puede dividir entre 0") }
                return a / b
            case "^": return pow(a, b)
            default: throw MathError.syntax
            }
        case .postfix(let op, let inner):
            let a = try eval(inner, locals, depth)
            switch op {
            case "%": return a / 100
            case "°": return a * Double.pi / 180
            case "!":
                guard a >= 0, a == a.rounded(), a <= 170 else { throw MathError.domain("El factorial pide un entero entre 0 y 170") }
                return a < 2 ? 1 : (2...Int(a)).reduce(1.0) { $0 * Double($1) }
            default: throw MathError.syntax
            }
        case .call(let name, let argNodes):
            let args = try argNodes.map { try eval($0, locals, depth) }
            if let function = functions[name] {
                guard args.count == function.params.count else { throw MathError.arguments(name) }
                guard depth < 40 else { throw MathError.domain("Demasiadas llamadas anidadas en \(name)") }
                return try eval(function.body, Dictionary(uniqueKeysWithValues: zip(function.params, args)), depth + 1)
            }
            if let result = try Self.builtin(name, args) { return result }
            // «x(3)» donde x es una variable: x·3.
            if args.count == 1, let v = lookup(name, locals) { return v * args[0] }
            throw MathError.undefined(name)
        }
    }

    private static func builtin(_ name: String, _ a: [Double]) throws -> Double? {
        func one(_ f: (Double) -> Double) throws -> Double {
            guard a.count == 1 else { throw MathError.arguments(name) }
            return f(a[0])
        }
        switch name {
        case "sin", "sen": return try one(sin)
        case "cos": return try one(cos)
        case "tan", "tg": return try one(tan)
        case "asin", "arcsin", "arcsen": return try one(asin)
        case "acos", "arccos": return try one(acos)
        case "atan", "arctan", "arctg": return try one(atan)
        case "sinh", "senh": return try one(sinh)
        case "cosh": return try one(cosh)
        case "tanh": return try one(tanh)
        case "sqrt", "raiz": return try one { $0 < 0 ? .nan : sqrt($0) }
        case "cbrt": return try one(cbrt)
        case "abs": return try one { Swift.abs($0) }
        case "ln": return try one { $0 <= 0 ? .nan : log($0) }
        case "log": return try one { $0 <= 0 ? .nan : log10($0) }
        case "log2": return try one { $0 <= 0 ? .nan : log2($0) }
        case "log10": return try one { $0 <= 0 ? .nan : log10($0) }
        case "exp": return try one(exp)
        case "floor": return try one { $0.rounded(.down) }
        case "ceil": return try one { $0.rounded(.up) }
        case "round": return try one { $0.rounded() }
        case "min", "max":
            guard !a.isEmpty else { throw MathError.arguments(name) }
            return name == "min" ? a.min() : a.max()
        case "pow":
            guard a.count == 2 else { throw MathError.arguments(name) }
            return pow(a[0], a[1])
        case "mod":
            guard a.count == 2, a[1] != 0 else { throw MathError.arguments(name) }
            return a[0].truncatingRemainder(dividingBy: a[1])
        default:
            return nil
        }
    }
}
