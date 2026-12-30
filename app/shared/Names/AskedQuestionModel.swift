import Foundation

/// One question of an `ask_user` call (`src/pcode/notifications.py`), shared between Mac and iOS.
struct AskedQuestion: Equatable, Hashable, Codable, Sendable {
    struct Option: Equatable, Hashable, Codable, Sendable {
        let label: String
        var detail = ""
        var recommended = false

        private enum CodingKeys: String, CodingKey {
            case label, detail = "description", recommended
        }

        init(_ label: String, detail: String = "", recommended: Bool = false) {
            self.label = label
            self.detail = detail
            self.recommended = recommended
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = try c.decode(String.self, forKey: .label)
            detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
            recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
        }
    }

    let question: String
    var header = ""
    var options: [Option] = []
    var multiSelect = false

    private enum CodingKeys: String, CodingKey {
        case question, header, options, multiSelect = "multi_select"
    }

    init(_ question: String, header: String = "", options: [Option] = [], multiSelect: Bool = false) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decode(String.self, forKey: .question)
        header = try c.decodeIfPresent(String.self, forKey: .header) ?? ""
        options = try c.decodeIfPresent([Option].self, forKey: .options) ?? []
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
    }
}
