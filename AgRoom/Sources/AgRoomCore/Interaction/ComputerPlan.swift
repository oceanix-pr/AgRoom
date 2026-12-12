import Foundation

/// Only public window identities and value snapshots cross the host adapter boundary.
public struct ComputerWindow: Codable, Sendable, Equatable {
    public let bundle: String
    public let pid: Int32
    public let window: UInt32
    public let launch: Double
    public let bounds: CGRect
    public let title: String
    public let topology: String
    public init(bundle: String, pid: Int32, window: UInt32, launch: Double, bounds: CGRect, title: String, topology: String) {
        self.bundle = bundle; self.pid = pid; self.window = window; self.launch = launch
        self.bounds = bounds; self.title = title; self.topology = topology
    }
}

public struct ComputerObservation: Sendable, Encodable {
    public let observation_id: UUID
    public let target: ComputerWindow
    public let tree: InteractionTree
    public let fingerprint: String

    /// A single canonical encoding for settlement and authorization. Per-sample IDs
    /// and foreground changes are deliberately excluded, as before.
    private struct FingerprintInput: Encodable {
        let target: ComputerWindow
        let tree: InteractionTree
        let masks: [CGRect]
        let fieldDigest: String
        let captureComplete: Bool
    }
    private enum CodingKeys: String, CodingKey { case observation_id, target, tree, masks, displays, captureComplete, target_in_front, has_protected_fields }
    public let target_in_front: Bool
    public var has_protected_fields: Bool { !masks.isEmpty }
    public let captureComplete: Bool
    public let masks: [CGRect]
    public let displays: [UInt32]
    public init(target: ComputerWindow, tree: InteractionTree, masks: [CGRect] = [], displays: [UInt32] = [],
                fieldDigest: String = "", captureComplete: Bool? = nil, targetInFront: Bool = false) throws {
        self.target_in_front = targetInFront
        observation_id = UUID(); self.target = target; self.tree = tree
        self.captureComplete = captureComplete ?? !tree.truncated
        self.masks = masks; self.displays = displays
        fingerprint = try InteractionEvidence.digest(FingerprintInput(target: target, tree: tree, masks: masks,
            fieldDigest: fieldDigest, captureComplete: self.captureComplete))
    }
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(observation_id, forKey: .observation_id)
        try values.encode(target, forKey: .target)
        try values.encode(tree, forKey: .tree)
        try values.encode(masks, forKey: .masks)
        try values.encode(displays, forKey: .displays)
        try values.encode(captureComplete, forKey: .captureComplete)
        try values.encode(target_in_front, forKey: .target_in_front)
        try values.encode(has_protected_fields, forKey: .has_protected_fields)
    }
    /// Only window identity, geometry and complete redaction coverage constrain a capture.
    public func validateWindow(against live: ComputerObservation, stage: ComputerDiagnostic.Stage) throws {
        try validateWindow(live.target, displays: live.displays, masks: live.masks,
                           complete: live.captureComplete, stage: stage)
    }

    public func validateWindow(_ window: ComputerWindow, displays: [UInt32], masks: [CGRect],
                               complete: Bool, stage: ComputerDiagnostic.Stage) throws {
        guard target == window, self.displays == displays,
              captureComplete, complete, self.masks == masks else {
            throw ComputerDiagnostic(.observationChanged, stage: stage)
        }
    }

    public func validateBackgroundAction(_ action: ComputerAction, against live: ComputerObservation) throws {
        try validateWindow(against: live, stage: .beforeAction)
        guard !live.target_in_front else { throw ComputerDiagnostic(.targetInUse, stage: .beforeAction) }
        let node = try element(action.element_id)
        // Equality includes the scoped ID, role, title, identifier, bounds, focus and full control state.
        guard node == (try? live.element(node.id)), !masks.contains(where: { $0.intersects(node.bounds) }) else {
            throw ComputerDiagnostic(.elementChanged, stage: .beforeAction)
        }
    }

    public func validateForegroundAction(_ action: ComputerAction, against live: ComputerObservation) throws {
        try validateWindow(against: live, stage: .beforeAction)
        if let id = action.element_id {
            guard try element(id) == live.element(id) else {
                throw ComputerDiagnostic(.elementChanged, stage: .beforeAction)
            }
        } else if action.kind == .shortcut {
            guard tree.nodes.filter(\.focused) == live.tree.nodes.filter(\.focused) else {
                throw ComputerDiagnostic(.focusChanged, stage: .beforeAction)
            }
        }
        for point in [action.coordinates, action.destination].compactMap({ $0 }) {
            let before = tree.nodes.filter { $0.bounds.contains(point) }
            let after = live.tree.nodes.filter { $0.bounds.contains(point) }
            guard before == after, !before.isEmpty || fingerprint == live.fingerprint else {
                throw ComputerDiagnostic(.elementChanged, stage: .hitTest)
            }
        }
    }
    public func element(_ id: Int?) throws -> InteractionNode {
        guard let id, let node = tree.nodes.first(where: { $0.id == id && $0.enabled }) else {
            throw InteractionError.staleObservation
        }
        return node
    }
}

/// Only these panes may be opened. Settings URLs, queries and paths never come from the model.
public struct ComputerSettingsPlan: Sendable {
    public static let bundle = "com.apple.systempreferences"
    public enum Pane: String, Sendable, CaseIterable {
        case wallpaper, appearance, displays, sound, desktop, mouse, trackpad, keyboard, battery
        public var extensionID: String { "com.apple.\(rawValue.capitalized)-Settings.extension" }

        /// Exact AX window titles, never substrings of a sheet, breadcrumb or search result.
        public static func recognized(_ title: String) -> Bool {
            let titles = [
                "Wallpaper", "墙纸", "壁纸", "背景圖片", "桌布", "Fondo de pantalla", "Fond d’écran", "Fond d'écran", "Обои", "خلفية الشاشة",
                "Appearance", "外观", "外觀", "Aspecto", "Apparence", "Оформление", "المظهر",
                "Displays", "显示器", "顯示器", "Pantallas", "Moniteurs", "Дисплеи", "شاشات العرض",
                "Sound", "声音", "聲音", "Sonido", "Son", "Звук", "الصوت",
                "Desktop & Dock", "桌面与程序坞", "桌面與 Dock", "Escritorio y Dock", "Bureau et Dock", "Рабочий стол и Dock", "سطح المكتب وشريط الأيقونات",
                "Mouse", "鼠标", "滑鼠", "Ratón", "Souris", "Мышь", "الماوس",
                "Trackpad", "触控板", "觸控式軌跡板", "Трекпад", "لوحة التعقب",
                "Keyboard", "键盘", "鍵盤", "Teclado", "Clavier", "Клавиатура", "لوحة المفاتيح",
                "Battery", "电池", "電池", "Batería", "Batterie", "Аккумулятор", "البطارية"
            ]
            return titles.contains(title)
        }
    }
    public static let builtins = ["Sonoma.heic", "Mac Blue.heic", "Mac Pink.heic", "Mac Purple.heic",
                                  "Mac Yellow.heic", "Radial Sky Blue.heic", "iMac Green.heic", "iMac Orange.heic"]
    public let pane: Pane
    public let wallpaper: String?

    public static func parse(_ json: String) throws -> Self {
        guard json.utf8.count <= 512,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String],
              Set(object.keys).isSubset(of: ["pane", "wallpaper"]),
              let name = object["pane"], let pane = Pane(rawValue: name) else { throw InteractionError.deniedTarget }
        let image = object["wallpaper"]
        if let image, pane != .wallpaper || !builtins.contains(image) { throw InteractionError.deniedTarget }
        return Self(pane: pane, wallpaper: image)
    }
}

public enum ComputerFence {
    /// Resolution grants no data access. The host must still validate the signed system path and window.
    public static func mayResolve(bundle: String, host: String? = nil) -> Bool {
        (bundle == ComputerSettingsPlan.bundle && bundle != host) || allows(bundle: bundle, host: host)
    }

    public static func allows(bundle: String, title: String = "", host: String? = nil) -> Bool {
        let id = bundle.lowercased()
        guard !id.isEmpty, id != host?.lowercased(),
              bundle.utf8.count <= 180, bundle.contains("."),
              bundle.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9.-]+$"#, options: .regularExpression) != nil else { return false }
        if bundle == ComputerSettingsPlan.bundle { return ComputerSettingsPlan.Pane.recognized(title) }
        let blocked = ["agroom", "keychain", "securityagent", "securityui", "authorization",
                       "systempreferences", "systemsettings", "systemuiserver", "loginwindow", "controlcenter",
                       "password", "bitwarden", "keepass", "enpass", "dashlane", "lastpass", "agilebits",
                       "protonpass", "authenticator", "terminal", "iterm", "scripteditor", "automator", "pinentry"]
        guard !blocked.contains(where: id.contains) else { return false }
        let title = title.lowercased()
        return !["keychain", "password", "passkey", "security & privacy", "privacy & security", "密码", "密碼",
                 "钥匙串", "鑰匙圈", "隐私与安全", "隱私權與安全", "contraseña", "mot de passe", "парол", "كلمة السر"]
            .contains(where: title.contains)
    }
}

public struct ComputerAction: Codable, Sendable, Equatable {
    public static let keyCodes: [String: UInt16] = [
        "a":0, "b":11, "c":8, "d":2, "e":14, "f":3, "g":5, "h":4, "i":34,
        "j":38, "k":40, "l":37, "m":46, "n":45, "o":31, "p":35, "q":12, "r":15,
        "s":1, "t":17, "u":32, "v":9, "w":13, "x":7, "y":16, "z":6,
        "0":29, "1":18, "2":19, "3":20, "4":21, "5":23, "6":22, "7":26, "8":28, "9":25,
        "f1":122, "f2":120, "f3":99, "f4":118, "f5":96, "f6":97, "f7":98, "f8":100,
        "f9":101, "f10":109, "f11":103, "f12":111, "f13":105, "f14":107, "f15":113,
        "f16":106, "f17":64, "f18":79, "f19":80, "f20":90,
        "return":36, "tab":48, "space":49, "delete":51, "forwardDelete":117,
        "escape":53, "up":126, "down":125, "left":123, "right":124,
        "home":115, "end":119, "pageUp":116, "pageDown":121
    ]

    public enum Kind: String, Codable, Sendable, CaseIterable {
        case activate, focus, click, rightClick, doubleClick, drag, scroll, text, shortcut, setValue, setChecked, setSelected, setExpanded, setNumber, replaceSelection, increment, decrement, showMenu
    }
    public enum Mode: String, Codable, Sendable { case background, foreground }
    public let mode: Mode?
    public var executionMode: Mode { mode ?? .background }
    public let kind: Kind
    public let element_id: Int?
    public let x, y, to_x, to_y: Double?
    public let delta, delta_x: Int32?
    public let text, key: String?
    public let modifiers: [String]?
    public let expect: ComputerExpectation?
    public let flag: Bool?
    public let number: Double?

    public var coordinates: CGPoint? {
        guard let x, let y else { return nil }
        return CGPoint(x: x, y: y)
    }
    public var destination: CGPoint? {
        guard let x = to_x, let y = to_y else { return nil }
        return CGPoint(x: x, y: y)
    }
    public func point(in observation: ComputerObservation) throws -> CGPoint {
        let point: CGPoint
        if let coordinates { point = coordinates }
        else {
            let bounds = try observation.element(element_id).bounds
            point = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        guard observation.target.bounds.contains(point), !observation.masks.contains(where: { $0.contains(point) }) else {
            throw InteractionError.invalidCoordinates
        }
        return point
    }

    /// Never translate keyboard input into a destructive field replacement, or promote
    /// an unsupported background request to a foreground event.
    public func validateRoute() throws {
        if executionMode == .foreground {
            guard !Self.semantic.contains(kind) else { throw InteractionError.invalidPlan }
        } else if element_id == nil || !(Self.semantic + [.click, .scroll]).contains(kind) {
            throw ComputerDiagnostic(.backgroundUnsupported, stage: .beforeAction)
        }
    }

    public static let semantic: [Kind] = [.setValue, .setChecked, .setSelected, .setExpanded,
                                         .setNumber, .replaceSelection, .increment, .decrement, .showMenu]
    func validate(in observation: ComputerObservation) throws {
        try expect?.validate()
        guard (x == nil) == (y == nil), (to_x == nil) == (to_y == nil),
              (kind == .drag) == (destination != nil), (kind == .scroll) == (delta != nil || delta_x != nil),
              executionMode == .foreground || delta_x == nil,
              ([.text, .setValue, .replaceSelection].contains(kind)) == (text != nil), (kind == .shortcut) == (key != nil),
              kind == .shortcut || modifiers == nil else { throw InteractionError.invalidPlan }
        guard ([.setChecked, .setSelected, .setExpanded].contains(kind)) == (flag != nil),
              (kind == .setNumber) == (number != nil), number?.isFinite ?? true else { throw InteractionError.invalidPlan }
        if executionMode == .background, let id = element_id, let state = try observation.element(id).state {
            guard state.backgroundActions.contains(kind) else {
                throw ComputerDiagnostic(.backgroundUnsupported, stage: .beforeAction)
            }
        }
        if observation.target.bundle == ComputerSettingsPlan.bundle, kind != .activate {
            // Disallow sidebar navigation, search, shortcuts and blind clicks. Only local
            // choice controls may be pressed. Navigation uses a fixed, separately approved pane.
            guard coordinates == nil, let node = try? observation.element(element_id),
                  kind == .scroll || (kind == .click && ["AXCheckBox", "AXRadioButton", "AXSwitch"].contains(node.role))
            else { throw InteractionError.deniedTarget }
        }
        switch kind {
        case .activate:
            guard x == nil && element_id == nil else { throw InteractionError.invalidPlan }
        case .shortcut:
            let mods = modifiers ?? []
            guard x == nil, element_id == nil, let key,
                  Self.keyCodes[key] != nil,
                  Set(mods).count == mods.count, Set(mods).isSubset(of: ["command","option","control","shift"]),
                  key.count != 1 || !Set(mods).isDisjoint(with: ["command", "control", "option"]) else { throw InteractionError.invalidPlan }
        case .focus, .text, .setValue, .replaceSelection:
            let element = try observation.element(element_id)
            guard x == nil, ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(element.role) else {
                throw InteractionError.deniedTarget
            }
            if let text {
                guard (kind == .setValue || !text.isEmpty), text.utf16.count <= InteractionLimits.textUnits,
                      !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw InteractionError.invalidPlan }
            }
            _ = try point(in: observation)
        default:
            guard (element_id == nil) != (x == nil) else { throw InteractionError.invalidPlan }
            _ = try point(in: observation)
            if let destination {
                guard observation.target.bounds.contains(destination),
                      !observation.masks.contains(where: { $0.contains(destination) }) else { throw InteractionError.invalidCoordinates }
            }
            if kind == .scroll {
                let vertical = delta ?? 0, horizontal = delta_x ?? 0
                guard (-100...100).contains(vertical), (-100...100).contains(horizontal),
                      vertical != 0 || horizontal != 0 else { throw InteractionError.invalidPlan }
            }
        }
    }
}

public struct ComputerPlan: Sendable, Decodable {
    public enum Tool: String, Sendable, CaseIterable {
        case listApps = "computer_list_apps", listWindows = "computer_list_windows", wait = "computer_wait"
        case launch = "computer_launch", observe = "computer_observe", screenshot = "computer_screenshot", act = "computer_act"
    }
    public struct Region: Decodable, Sendable {
        public let x, y, width, height: Double
        public var rect: CGRect { .init(x: x, y: y, width: width, height: height) }
    }
    public let query: String?
    public let expect: ComputerExpectation?
    public let bundle_id: String?
    public let window_id, display_id: UInt32?
    public let observation_id: UUID?
    public let ocr: Bool?
    public let annotate: Bool?
    public let crop: Region?
    public let actions: [ComputerAction]?

    public static func parse(_ json: String, for tool: Tool, observation: ComputerObservation?) throws -> ComputerPlan {
        guard json.utf8.count <= 32_768,
              let raw = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let plan = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)) else { throw InteractionError.invalidPlan }
        let keys = Set(raw.keys)
        let conditionKeys: Set<String> = ["identifier", "role", "title", "checked", "selected", "expanded"]
        if let condition = raw["expect"] as? [String: Any], !Set(condition.keys).isSubset(of: conditionKeys) {
            throw InteractionError.invalidPlan
        }
        if tool == .listApps {
            guard keys == ["query"], let query = plan.query, (2...80).contains(query.utf8.count) else { throw InteractionError.invalidPlan }
            return plan
        }
        if tool == .listWindows || tool == .wait {
            guard (tool == .listWindows ? keys == ["bundle_id"] : keys.isSubset(of: ["bundle_id", "window_id", "expect"])),
                  let bundle = plan.bundle_id,
                  ComputerFence.mayResolve(bundle: bundle), tool != .wait || plan.expect != nil else { throw InteractionError.invalidPlan }
            try plan.expect?.validate()
            return plan
        }
        if tool == .launch {
            guard keys == ["bundle_id"], let bundle = plan.bundle_id, ComputerFence.allows(bundle: bundle)
            else { throw InteractionError.deniedTarget }
            return plan
        }
        if tool == .observe {
            guard keys.isSubset(of: ["bundle_id","window_id"]), let bundle = plan.bundle_id, ComputerFence.mayResolve(bundle: bundle)
            else { throw InteractionError.deniedTarget }
            return plan
        }
        guard let observation, plan.observation_id == observation.observation_id else { throw InteractionError.staleObservation }
        guard ComputerFence.allows(bundle: observation.target.bundle, title: observation.target.title) else {
            throw InteractionError.deniedTarget
        }
        if tool == .screenshot {
            guard observation.captureComplete else { throw InteractionError.unsafeCapture }
            guard keys.isSubset(of: ["observation_id","crop","display_id","ocr","annotate"]),
                  plan.display_id.map(observation.displays.contains) ?? true else { throw InteractionError.invalidPlan }
            if let crop = plan.crop {
                guard crop.rect.isUsable, observation.target.bounds.contains(crop.rect),
                      let object = raw["crop"] as? [String: Any], object.count == 4 else { throw InteractionError.invalidCoordinates }
            }
            return plan
        }
        guard keys == ["observation_id","actions"], let actions = plan.actions,
              (1...InteractionLimits.sequence).contains(actions.count), let items = raw["actions"] as? [[String: Any]] else {
            throw InteractionError.invalidPlan
        }
        for (index, step) in actions.enumerated() {
            guard Set(items[index].keys).isSubset(of: ["kind","mode","element_id","x","y","to_x","to_y","delta","delta_x","text","key","modifiers","flag","number","expect"])
            else { throw InteractionError.invalidPlan }
            if let condition = items[index]["expect"] as? [String: Any],
               !Set(condition.keys).isSubset(of: conditionKeys) { throw InteractionError.invalidPlan }
            try step.validate(in: observation)
            try step.validateRoute()
            guard step.executionMode == actions.first?.executionMode else { throw InteractionError.invalidPlan }
            if actions.count > 1 {
                // A focus/input pair is the only compound operation. No implicit submit or switch.
                guard actions.count == 2, actions[0].kind == .focus, actions[1].kind == .text,
                      actions[0].element_id == actions[1].element_id else { throw InteractionError.invalidPlan }
            }
            if step.kind == .text, index == 0, try !observation.element(step.element_id).focused {
                throw ComputerDiagnostic(.focusChanged, stage: .focus)
            }
        }
        return plan
    }

    private static let highRiskKeywords: [String] = [
        "delete", "remove", "erase", "format", "uninstall", "empty trash", "destroy", "reset",
        "send", "pay", "purchase", "checkout", "transfer", "submit", "publish",
        "sign out", "log out", "quit", "shut down", "restart",
        "删除", "清空", "移除", "格式化", "卸载", "抹掉", "销毁", "重置",
        "发送", "支付", "付款", "结算", "转账", "提交", "发布",
        "退出登录", "注销", "关机", "重启"
    ]

    /// High-risk / irreversible red-line check for desktop control.
    /// Ordinary navigation, clicks, double-clicks, typing and shortcuts on an allowed app
    /// are covered by the per-app control lease; only destructive, commit or system-level
    /// actions force per-action manual hard confirmation.
    public func isHighRisk(for tool: Tool, observation: ComputerObservation?) -> Bool {
        guard tool == .act, let actions else { return false }
        for step in actions {
            if step.kind == .shortcut {
                let mods = Set(step.modifiers ?? [])
                let key = step.key ?? ""
                if mods.contains("command") {
                    if ["delete", "forwardDelete", "q", "return"].contains(key) { return true }
                    if mods.contains("shift"), ["d", "3", "4", "5", "6"].contains(key) { return true }
                    if mods.contains("option"), key == "escape" { return true }
                }
                if mods.contains("control"), key == "return" { return true }
            }
            var candidates: [InteractionNode] = []
            if let id = step.element_id, let node = try? observation?.element(id) {
                candidates.append(node)
            } else if let point = step.coordinates, let observation {
                candidates = observation.tree.nodes.filter { $0.bounds.contains(point) }
            }
            for node in candidates {
                let text = (node.title + " " + node.identifier).lowercased()
                if Self.highRiskKeywords.contains(where: { text.contains($0) }) {
                    return true
                }
            }
        }
        return false
    }

    public func approval(_ tool: Tool, observation: ComputerObservation?) -> InteractionApproval {
        let name = bundle_id ?? query ?? observation?.target.bundle ?? ""
        let id = window_id ?? (tool == .observe ? nil : observation?.target.window)
        let target = name + (id.map { " · #\($0)" } ?? "")
        var details = [String]()
        for step in actions ?? [] {
            var detail = step.kind.rawValue
            if let node = try? observation?.element(step.element_id) { detail += " #\(node.id) \(node.role) \(node.title)" }
            for p in [step.coordinates, step.destination].compactMap({ $0 }) { detail += " (\(p.x), \(p.y))" }
            if let delta = step.delta { detail += " Δy=\(delta)" }
            if let horizontal = step.delta_x { detail += " Δx=\(horizontal)" }
            if let key = step.key { detail += " " + ((step.modifiers ?? []) + [key]).joined(separator: "+") }
            if let flag = step.flag { detail += " " + String(flag) }
            if let number = step.number { detail += " " + String(number) }
            if let text = step.text { detail += " " + text }
            details.append(detail)
        }
        if let display_id { details.append("#\(display_id)") }
        if let crop { details.append("(\(crop.x), \(crop.y)) \(crop.width) × \(crop.height)") }
        let high = isHighRisk(for: tool, observation: observation)
        return .init(target: target, actions: details, risk: high ? .high : [.act, .launch].contains(tool) ? .change : .observation,
                     irreversible: high, visual: tool == .screenshot,
                     desktopMode: tool == .launch ? .background : actions?.first?.executionMode)
    }
}
