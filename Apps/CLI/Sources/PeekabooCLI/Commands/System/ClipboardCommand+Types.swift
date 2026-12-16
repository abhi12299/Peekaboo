struct ClipboardCommandResult: Codable {
    let action: String
    let uti: String?
    let size: Int?
    let filePath: String?
    let slot: String?
    let text: String?
    let textPreview: String?
    let dataBase64: String?
    let verification: ClipboardVerifyResult?
    /// Save only: what the slot holds, and the types that could not be read and were not saved.
    var itemCount: Int?
    var types: [String]?
    var byteCount: Int?
    var unreadableTypes: [String]?
    var partial: Bool?
}

struct ClipboardVerifyResult: Codable {
    let ok: Bool
    let verifiedTypes: [String]
    let skippedTypes: [String]?
}
