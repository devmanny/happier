import Foundation

/// A step's icon: what it does, at a glance down the list. Almost every step is a command, so a tool alone says
/// little; a command goes by the verb of the phrase the agent wrote for it, in English or Spanish. The verbs are
/// the ones agents use most (counted over a month of Manny's sessions, Dec 2026); the rest share `generic`.
public extension ToolRendering {
    static let generic = "terminal"

    /// An SF Symbol.
    static func icon(_ tool: ToolCall) -> String {
        let name = canonicalName(tool)
        switch name {
        case "Bash": return words(tool).split(separator: " ").first.flatMap { verbIcon(String($0)) } ?? generic
        case "Read": return "doc.text"
        case "Write", "Edit", "MultiEdit", "Patch", "Diff": return "pencil"
        case "Delete": return "trash"
        case "Glob", "Grep", "CodeSearch": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "TodoWrite", "TodoRead": return "checklist"
        case "SubAgent": return "person.2"
        case "Reasoning": return "brain"
        case "AskUserQuestion": return "questionmark.bubble"
        case "EnterPlanMode", "ExitPlanMode": return "list.bullet.clipboard"
        case "PushNotification": return "paperplane"
        default: break
        }
        // A connector goes by its action ("slack_read_channel"), not by its own name.
        let connector = name.hasPrefix("mcp__")
        let action = connector ? name.components(separatedBy: "__").dropFirst(2).joined(separator: "_") : name
        return nameWords(action).lazy.compactMap { icons[$0] }.first ?? (connector ? "puzzlepiece.extension" : generic)
    }

    /// The icon of a verb as written: "Rerun" and "Re-check" do again what "run" and "check" do, and
    /// "Squash-merge" merges.
    private static func verbIcon(_ written: String) -> String? {
        let word = written.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if let icon = icons[word] { return icon }
        if word.hasPrefix("re"), let icon = icons[String(word.dropFirst(2))] { return icon }
        return word.split(separator: "-").lazy.compactMap { icons[String($0)] }.first
    }

    /// "MessageSendText" and "slack_read_channel" in lowercase words.
    private static func nameWords(_ name: String) -> [String] {
        name.replacing(#/([a-z0-9])([A-Z])/#) { "\($0.1) \($0.2)" }.lowercased().split { !$0.isLetter }.map(String.init)
    }

    private static let icons: [String: String] = {
        let verbs: KeyValuePairs = [
            "magnifyingglass": "find look search locate grep rg query explore scan identify trace buscar busca ubicar encontrar localizar",
            "doc.text": "read see show view inspect print review get extract decode dump peek skim cat sed head tail open outline summarize "
                + "leer lee ver releer mostrar muestra extraer resumir repasar abrir",
            "list.bullet": "list ls count history map classify group listar lista contar",
            "checkmark.circle": "check verify confirm compare test audit validate typecheck lint measure diff probe prove try ensure debug diagnose "
                + "revisar revisa verificar comprobar confirmar comparar probar medir validar consultar",
            "pencil": "write add update fix edit append change rewrite replace apply create record note log correct adjust draft set format mark "
                + "rename register save document patch fill wire escribir agregar agrega añadir anotar registrar crear corregir guardar actualizar "
                + "cambiar ajustar aplicar poner apuntar marcar rehacer",
            "play": "run start launch restart relaunch reload retry serve simulate execute correr iniciar arrancar reiniciar repetir ejecutar",
            "hammer": "build compile generate make prepare assemble package install configure implement convert render transcribe bundle "
                + "compilar armar generar preparar instalar convertir hacer",
            "clock": "wait watch monitor poll schedule track follow sleep cron esperar espera vigilar programar seguir",
            "arrow.triangle.branch": "commit push merge branch rebase stage pull clone git gh fusionar mergear",
            "paperplane": "send reply tell post ask announce notify answer relay forward react report avisar avisarle avisarme mandar mandarle "
                + "enviar contestar contestarle responder pedir pedirle encargar",
            "arrow.down.circle": "download fetch collect gather import curl bajar descargar traer sacar",
            "arrow.up.circle": "upload publish deploy release submit export subir publicar desplegar",
            "camera": "capture screenshot photograph crop retake zoom montage snapshot capturar retratar recortar",
            "trash": "remove delete clean drop clear discard rm tidy quitar borrar limpiar eliminar",
            "stop.circle": "stop kill cancel close end quit parar detener cerrar cancelar",
            "folder": "move copy archive restore sync cp mv mkdir mover copiar respaldar archivar",
            "cursorarrow.click": "click press type focus paste choose select tap",
            "globe": "browser browse navigate navegar",
        ]
        let pairs = verbs.flatMap { icon, words in words.split(separator: " ").map { (String($0), icon) } }
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }()
}
