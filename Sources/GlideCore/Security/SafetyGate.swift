import Foundation

public enum SafetyDecision: Sendable, Equatable {
    case allow
    case confirm(reason: String, riskLevel: RiskLevel)
    case deny(reason: String)
}

public enum RiskLevel: String, Codable, Sendable {
    case low, medium, high, critical
}

/// Deterministic local policy running strictly outside the model.
/// Includes NFKC + zero-width/bidi + Cyrillic/Greek confusable folding, 17-language risky-label
/// matching, raw-coordinate click checks, and Return/Enter gating in sensitive apps.
public actor SafetyGate {
    private var consecutiveDenials = 0
    private var lastBatchKey: String?
    private var repeatedBatchCount = 0
    private var selfOverlayFrames: [ScreenRect] = []

    // Hidden / zero-width / bidi / blank filler characters that can split a word visually.
    private static let hiddenScalars: Set<UInt32> = [
        0x034F, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180E, 0x2800, 0x3164, 0xFFA0,
    ]

    // Cyrillic, Greek, and IPA look-alikes folded to ASCII Latin.
    private static let confusables: [Character: Character] = [
        "а": "a", "в": "b", "е": "e", "ё": "e", "к": "k", "м": "m", "н": "h",
        "о": "o", "р": "p", "с": "c", "т": "t", "у": "y", "х": "x", "ѕ": "s",
        "і": "i", "ї": "i", "ј": "j", "ԁ": "d", "ԛ": "q", "ԝ": "w", "ɡ": "g",
        "α": "a", "β": "b", "ε": "e", "η": "n", "ι": "i", "κ": "k", "μ": "m",
        "ν": "v", "ο": "o", "ρ": "p", "τ": "t", "υ": "u", "χ": "x", "ϲ": "c",
        "ı": "i",
    ]

    private struct RiskPattern: @unchecked Sendable {
        let category: String
        let wordRegex: NSRegularExpression?
        let cjkRegex: NSRegularExpression?
    }

    private static let riskPatterns: [RiskPattern] = {
        let specs: [(String, String, String?)] = [
            ("pay",
             "buy|buying|purchase|purchasing|pay|paying|pay now|payments?|checkout|check out|place (?:an |the |your )?orders?|order now|transfer|wire|cancel (?:my |the |your )?(?:subscription|membership|plan|account|order)|authori[sz]e|subscribe|donate|donation|book now|book and pay|confirm and (?:book|pay|buy)|confirm (?:the |your )?(?:payment|purchase|order|booking)|reserve now"
             + "|αγορα|αγορασε|αγοραστε|πληρωμη|πληρωσε|πληρωστε|ολοκληρωση (?:της )?παραγγελιας|εμβασμα|συνδρομη|δωρεα|κρατηση|κλεισε τωρα"
             + "|kaufen|jetzt kaufen|bezahlen|zahlen|zahlungspflichtig bestellen|bestellen|abonnieren|spenden|buchen|jetzt buchen|uberweisen"
             + "|acheter|payer|commander|valider (?:la |ma )?commande|abonner|s'abonner|faire un don|reserver"
             + "|comprar|pagar|suscribirse|suscribir|donar|reservar|finalizar (?:la )?compra|realizar (?:el )?pedido"
             + "|acquista|paga|pagare|abbonati|dona|prenota|ordina"
             + "|assinar|doar|fazer (?:o )?pedido"
             + "|kopen|nu kopen|betalen|abonneren|doneren|boeken"
             + "|kup|kupuje|kup teraz|zaplac|zamow|zamawiam|subskrybuj|wplac|zarezerwuj"
             + "|satin al|ode|odeme yap|abone ol|bagis yap|rezervasyon yap|siparis ver"
             + "|купить|оплатить|оплата|заказать|подписаться|пожертвовать|забронировать|перевести"
             + "|купити|оплатити|замовити|підписатися|пожертвувати|забронювати|переказати"
             + "|شراء|اشتر|ادفع|الدفع|اشترك|تبرع|احجز|اطلب الان"
             + "|खरीदे|खरीदो|भुगतान|सदस्यता ले|दान करे|बुक करे|ऑर्डर करे",
             "购买|購買|支付|付款|结账|結帳|订阅|訂閱|捐赠|捐款|预订|預訂|下单|購入|支払|お支払い|注文を確定|注文する|寄付|予約|구매|결제|구독|기부|예약|주문하기"),
            ("delete",
             "delete|deleting|deletion|remove|removing|erase|erasing|wipe|trash|empty (?:the )?trash|permanently|drop table|format|overwrite|revoke"
             + "|διαγραφη|διαγραψε|διαγραψτε|αφαιρεση|αφαιρεσε|οριστικα"
             + "|loschen|entfernen|endgultig|supprimer|effacer|eliminar|borrar|suprimir|elimina|cancella|rimuovi|excluir|apagar|remover"
             + "|verwijderen|wissen|usun|skasuj|sil|kaldir|удалить|стереть|видалити|حذف|احذف|ازالة|हटाए|मिटाए|डिलीट",
             "删除|刪除|削除|삭제"),
            ("secret",
             "passwords?|passcodes?|passphrases?|credentials?|(?:api|secret|private) keys?|sign in|signing in|log in|login|sign out|log out"
             + "|κωδικος|κωδικο|συνθηματικο|συνδεση|συνδεθειτε"
             + "|passwort|kennwort|anmelden|mot de passe|se connecter|connexion|contrasena|iniciar sesion|accedi|senha|wachtwoord|inloggen|haslo|zaloguj"
             + "|sifre|parola|giris yap|пароль|войти|увійти|كلمة المرور|تسجيل الدخول|पासवर्ड|लॉग इन",
             "密码|密碼|パスワード|ログイン|登录|登入|비밀번호|로그인"),
            ("publish",
             "publish|publishing|go live|make public|merge|approve|share|upload"
             + "|δημοσιευση|δημοσιευσε|δημοσιευστε|veroffentlichen|publier|publicar|pubblica|publiceren|opublikuj|yayinla|опубликовать|опублікувати|نشر|انشر|प्रकाशित करे",
             "发布|發佈|発行|공개|게시"),
            ("install",
             "install|installing|uninstall|uninstalling|quit|shut down|restart"
             + "|εγκατασταση|απεγκατασταση|installieren|installer|instalar|installa|installeren|zainstaluj|yukle|установить|встановити|تثبيت|इंस्टॉल",
             "安装|安裝|インストール|설치"),
            ("send",
             "send|sending|submit|submitting|reply|replies|forward|post|posting|tweet|resend|unsubscribe|confirm"
             + "|στειλε|στειλτε|αποστολη|αποστολης|υποβολη|υποβαλε|απαντησε|προωθηση|επιβεβαιωση"
             + "|senden|absenden|abschicken|bestatigen|antworten|weiterleiten|envoyer|soumettre|confirmer|repondre|transferer|enviar|confirmar|responder|reenviar"
             + "|invia|inviare|conferma|rispondi|inoltra|encaminhar|verzenden|versturen|verstuur|bevestigen|beantwoorden|doorsturen|wyslij|potwierdz|odpowiedz|przeslij"
             + "|gonder|onayla|yanitla|ilet|отправить|подтвердить|ответить|переслать|надіслати|відправити|підтвердити|відповісти|переслати"
             + "|ارسال|ارسل|تاكيد|رد|भेजे|भेजो|पुष्टि करे|जवाब दे",
             "发送|發送|提交|确认|確認|送信|返信|전송|보내기|제출|확인"),
        ]
        return specs.map { cat, words, cjk in
            let wFolded = fold(words)
            let wRe = try? NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])(?:\#(wFolded))(?![\p{L}\p{N}])"#)
            let cRe = cjk.flatMap { try? NSRegularExpression(pattern: fold($0)) }
            return RiskPattern(category: cat, wordRegex: wRe, cjkRegex: cRe)
        }
    }()

    private static let destructiveShellPatterns: [String] = [
        #"\brm\s+-[^\s]*r"#,
        #"\bsudo\b"#,
        #"\bmkfs\b"#,
        #"\bdd\s+if="#,
        #"\bcurl\b.*\|\s*(?:sh|bash|zsh)"#,
        #"\bgit\s+push\s+.*--force"#,
        #"\bgit\s+reset\s+--hard"#,
        #"\bdrop\s+(?:table|database)\b"#,
        #"\btruncate\s+table\b"#,
        #"\bchmod\s+777\b"#,
    ]

    private static let sensitiveAppKeywords: [String] = [
        "safari", "chrome", "chromium", "firefox", "arc", "brave", "edge", "opera", "vivaldi", "zen", "orion",
        "mail", "mimestream", "spark", "thunderbird", "outlook", "superhuman", "airmail",
        "messages", "slack", "discord", "telegram", "whatsapp", "signal", "teams", "zoom", "messenger",
    ]

    private static let safeReturnAppKeywords: [String] = [
        "terminal", "iterm", "warp", "alacritty", "kitty", "ghostty", "wezterm", "hyper",
        "notes", "pages", "word", "textedit", "obsidian", "notion", "bear", "ulysses", "ia writer",
        "xcode", "code", "cursor", "zed", "sublime", "neovide", "nova", "bbedit", "antigravity",
    ]

    public init() {}

    /// NFKC -> strip hidden/bidi/format chars -> NFD -> strip combining marks -> lowercase -> collapse spaces.
    public static func fold(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) {
            return text.lowercased()
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
        }
        let nfkc = text.precomposedStringWithCompatibilityMapping
        var stripped = String.UnicodeScalarView()
        stripped.reserveCapacity(nfkc.unicodeScalars.count)
        for s in nfkc.unicodeScalars {
            if s.properties.generalCategory == .format || hiddenScalars.contains(s.value) {
                continue
            }
            stripped.append(s)
        }
        let nfd = String(stripped).decomposedStringWithCanonicalMapping
        var noMarks = String.UnicodeScalarView()
        noMarks.reserveCapacity(nfd.unicodeScalars.count)
        for s in nfd.unicodeScalars {
            if s.properties.generalCategory == .nonspacingMark || s.properties.generalCategory == .spacingMark || s.properties.generalCategory == .enclosingMark {
                continue
            }
            noMarks.append(s)
        }
        return String(noMarks).lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Maps Cyrillic/Greek/IPA Latin look-alikes onto ASCII Latin.
    public static func foldConfusables(_ text: String) -> String {
        String(text.map { confusables[$0] ?? $0 })
    }

    /// Returns the first matched `(category, matchedText)` for a button/link/menu label.
    public static func matchedRiskyWord(_ label: String) -> (category: String, word: String)? {
        let folded = fold(label)
        guard !folded.isEmpty else { return nil }
        let latin = foldConfusables(folded)
        let fNS = folded as NSString
        let lNS = latin as NSString
        let fRange = NSRange(location: 0, length: fNS.length)
        let lRange = NSRange(location: 0, length: lNS.length)

        for p in riskPatterns {
            if let re = p.wordRegex {
                if let m = re.firstMatch(in: folded, range: fRange) {
                    return (p.category, fNS.substring(with: m.range))
                }
                if latin != folded, let m = re.firstMatch(in: latin, range: lRange) {
                    return (p.category, lNS.substring(with: m.range))
                }
            }
            if let cjk = p.cjkRegex, let m = cjk.firstMatch(in: folded, range: fRange) {
                return (p.category, fNS.substring(with: m.range))
            }
        }
        return nil
    }

    public func updateOverlayFrames(_ frames: [ScreenRect]) {
        self.selfOverlayFrames = frames
    }

    public func recordDenial() -> Bool {
        consecutiveDenials += 1
        return consecutiveDenials >= 3
    }

    public func recordApproval() {
        consecutiveDenials = 0
    }

    public func resetTask() {
        consecutiveDenials = 0
        lastBatchKey = nil
        repeatedBatchCount = 0
    }

    /// Detects stalling loops (3rd identical batch on an unchanged screen).
    public func checkBatchStall(commands: [ActionCommand], frameHash: UInt64?) -> Bool {
        let key = commands.map(\.dslLine).joined(separator: ";") + "@\(frameHash ?? 0)"
        if key == lastBatchKey {
            repeatedBatchCount += 1
            return repeatedBatchCount >= 2
        }
        lastBatchKey = key
        repeatedBatchCount = 0
        return false
    }

    public func evaluate(
        command: ActionCommand,
        mode: DelegationMode,
        snapshot: ScreenSnapshot?
    ) -> SafetyDecision {
        // Non-input commands are always allowed.
        switch command {
        case .wait, .showNumbers, .hideNumbers, .guide, .say, .needVision, .ask, .done:
            return .allow
        default:
            break
        }

        // Guide and dry-run never inject input.
        if mode == .guide || mode == .dryRun {
            return .deny(reason: "Mode '\(mode.displayName)' does not allow OS input.")
        }

        // Practice sandbox is isolated and safe.
        if snapshot?.isPractice == true {
            return .allow
        }

        // Hard-block typing into password/secure fields; flag destructive shell, secrets, and newlines in chat/web.
        if case .type(let text) = command {
            if snapshot?.focusedIsSecure == true {
                return .deny(reason: "Refused to type into a password/secure field. Please enter it yourself.")
            }
            let lower = text.lowercased()
            for pattern in Self.destructiveShellPatterns {
                if lower.range(of: pattern, options: .regularExpression) != nil {
                    return .confirm(reason: "Typed text looks like a destructive shell command.", riskLevel: .critical)
                }
            }
            if SecretScrubber.containsSecret(text) {
                return .confirm(reason: "Typed text looks like a secret or credential.", riskLevel: .high)
            }
            if (text.contains("\n") || text.contains("\r")) && Self.shouldGateReturn(snapshot: snapshot) {
                return .confirm(reason: "Typed text contains a line break in \(snapshot?.appName ?? "this app") and may submit/send.", riskLevel: .medium)
            }
        }

        // Reject non-finite or absurdly out-of-range coordinates before any Int conversion.
        switch command {
        case .clickPoint(let x, let y, _, _), .move(let x, let y):
            if !x.isFinite || !y.isFinite || abs(x) > 65_536 || abs(y) > 65_536 {
                return .deny(reason: "Rejected invalid screen coordinates.")
            }
        case .drag(let x1, let y1, let x2, let y2):
            if ![x1, y1, x2, y2].allSatisfy({ $0.isFinite && abs($0) <= 65_536 }) {
                return .deny(reason: "Rejected invalid drag coordinates.")
            }
        default:
            break
        }

        // Reject clicks onto Glide's own overlay; classify raw clickPoint against smallest element or sensitive app.
        if case .clickPoint(let x, let y, _, let button) = command {
            if selfOverlayFrames.contains(where: { $0.contains(x: x, y: y) }) {
                return .deny(reason: "Rejected self-click on Glide overlay.")
            }
            if button != "right" {
                if let el = Self.smallestElement(atX: x, y: y, in: snapshot) {
                    if el.isSecure {
                        return .confirm(reason: "Clicking a password/secure field (\(el.label)).", riskLevel: .high)
                    }
                    if let hit = Self.matchedRiskyWord(el.label) {
                        return .confirm(reason: "Clicking \"\(el.label)\" matches sensitive action '\(hit.word)' (\(hit.category)).", riskLevel: .high)
                    }
                } else if Self.isSensitiveSurface(snapshot) {
                    let app = snapshot?.appName ?? "an unknown window"
                    return .confirm(reason: "Unlabeled raw click at (\(Int(x)),\(Int(y))) in \(app).", riskLevel: .medium)
                }
            }
        }

        if case .clickIndex(let idx, _) = command, let el = snapshot?.element(atIndex: idx) {
            if selfOverlayFrames.contains(where: { $0.contains(x: el.frame.midX, y: el.frame.midY) }) {
                return .deny(reason: "Rejected self-click on Glide overlay.")
            }
            if el.isSecure {
                return .confirm(reason: "Clicking a password/secure field (\(el.label)).", riskLevel: .high)
            }
            if let hit = Self.matchedRiskyWord(el.label) {
                return .confirm(reason: "Clicking \"\(el.label)\" matches sensitive action '\(hit.word)' (\(hit.category)).", riskLevel: .high)
            }
        }
        if case .clickLabel(let label) = command, let hit = Self.matchedRiskyWord(label) {
            return .confirm(reason: "Clicking \"\(label)\" matches sensitive action '\(hit.word)' (\(hit.category)).", riskLevel: .high)
        }
        if case .menu(let path) = command, let last = path.last, let hit = Self.matchedRiskyWord(last) {
            return .confirm(reason: "Menu item \"\(path.joined(separator: " > "))\" matches '\(hit.word)' (\(hit.category)).", riskLevel: .high)
        }

        // Risky keyboard shortcuts & bare Return gating.
        if case .press(let chord) = command {
            let norm = chord.lowercased().replacingOccurrences(of: " ", with: "")
            let highRiskChords = ["cmd+q", "command+q", "cmd+backspace", "cmd+shift+backspace", "cmd+opt+esc"]
            if highRiskChords.contains(norm) {
                return .confirm(reason: "Shortcut \(chord) can quit or delete data.", riskLevel: .high)
            }
            let closeChords = ["cmd+w", "command+w", "alt+f4"]
            if closeChords.contains(norm) {
                return .confirm(reason: "Shortcut \(chord) closes a window or tab.", riskLevel: .medium)
            }
            let sendChords = ["cmd+return", "cmd+enter", "ctrl+return", "ctrl+enter"]
            if sendChords.contains(norm) {
                return .confirm(reason: "Shortcut \(chord) may send a message or submit a form.", riskLevel: .medium)
            }
            let bareReturn = ["return", "enter", "kp_enter", "linefeed"]
            if bareReturn.contains(norm) && Self.shouldGateReturn(snapshot: snapshot) {
                let app = snapshot?.appName ?? "this app"
                return .confirm(reason: "Pressing \(chord) in \(app) may send a message or submit a form.", riskLevel: .medium)
            }
        }

        // Review mode asks before every OS input.
        if mode == .review {
            return .confirm(reason: "Review mode: allow `\(command.dslLine)`?", riskLevel: .low)
        }

        // Assist mode auto-runs scroll, open, focus, tile, move; confirms clicks/typing/press/drag.
        if mode == .assist {
            switch command {
            case .scroll, .openApp, .openURL, .focusApp, .tile, .move, .raycast:
                return .allow
            default:
                return .confirm(reason: "Assist mode: confirm `\(command.dslLine)`?", riskLevel: .low)
            }
        }

        return .allow
    }

    private static func smallestElement(atX x: Double, y: Double, in snapshot: ScreenSnapshot?) -> ScreenElement? {
        guard let elements = snapshot?.elements else { return nil }
        return elements
            .filter { $0.frame.contains(x: x, y: y) && !$0.frame.isEmpty }
            .min { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }
    }

    private static func isSensitiveSurface(_ snapshot: ScreenSnapshot?) -> Bool {
        guard let snapshot else { return true }
        let haystack = "\(snapshot.appName) \(snapshot.bundleIdentifier ?? "")".lowercased()
        if haystack.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        return sensitiveAppKeywords.contains { haystack.contains($0) }
    }

    private static func isSafeReturnApp(_ snapshot: ScreenSnapshot?) -> Bool {
        guard let snapshot else { return false }
        let haystack = "\(snapshot.appName) \(snapshot.bundleIdentifier ?? "")".lowercased()
        return safeReturnAppKeywords.contains { haystack.contains($0) }
    }

    private static func shouldGateReturn(snapshot: ScreenSnapshot?) -> Bool {
        guard let snapshot else { return true }
        if isSafeReturnApp(snapshot) { return false }
        if let focused = snapshot.elements.first(where: \.isFocused) {
            let role = focused.role.lowercased()
            let label = fold(focused.label)
            if role.contains("search") || label.contains("search") || label.contains("query") || label.contains("find") || label.contains("address") {
                return false
            }
        }
        return isSensitiveSurface(snapshot)
    }
}
