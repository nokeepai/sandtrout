import CryptoKit
import Foundation

/// A page an agent made for the owner. The service keeps its HTML; this says whose it is, which
/// version counts and what the owner lets it show.
struct AgentPage: BrainRecord {
    let id: String
    let title: String
    /// Nil: the owner made it.
    let maker: String?
    let project: String
    let version: Int
    /// SHA-256 of the HTML of `version`.
    let hash: String?
    let updatedAt: Date?
    /// Names of the data the owner allowed.
    let data: [String]
    let isPinned: Bool
    let createdAt: Date

    /// Pinned ones are kept before the others when there are too many.
    var isOpen: Bool { isPinned }

    init?(_ json: BrainJSON) {
        // It becomes the host of the page's address, so nothing else is taken for one.
        guard let id = json["id"]?.text, id.range(of: "\\A[a-z0-9]{1,40}\\z", options: .regularExpression) != nil,
              let version = json["version"]?.whole, version > 0 else { return nil }
        (self.id, self.version) = (id, version)
        title = String((json["title"]?.text ?? "").prefix(80))
        maker = json["maker_label"]?.text.map { String($0.prefix(100)) }
        project = String((json["project"]?.text ?? "").prefix(4_000))
        hash = json["hash"]?.text
        updatedAt = json["updated_at"]?.date
        data = (json["data"]?.list ?? []).prefix(100).compactMap(\.text).filter(DataRead.isName)
        isPinned = json["pinned"]?.flag ?? false
        createdAt = json["made_at"]?.date ?? .distantPast
    }

    /// The service keeps this many.
    static let versionsKept = 10
    /// Newest first, without the one that counts.
    var earlierVersions: [Int] { Array((max(1, version - Self.versionsKept + 1)...version).dropLast().reversed()) }

    var shownTitle: String {
        let title = BrainWords.clean(title).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Untitled page" : title
    }
    var shownMaker: String { maker.map { "by @" + BrainWords.clean($0) } ?? "by you" }

    static func order(_ a: AgentPage, _ b: AgentPage) -> Bool {
        (a.isPinned ? 0 : 1, a.shownTitle.lowercased(), a.id) < (b.isPinned ? 0 : 1, b.shownTitle.lowercased(), b.id)
    }

    /// The HTML in the service's answer, or why it isn't shown. An old version has no hash to compare.
    static func html(in answer: BrainJSON, of page: AgentPage, version: Int) -> Result<String, PageProblem> {
        guard let html = answer["html"]?.text, answer["version"]?.whole == version else { return .failure(PageProblem("The service's answer made no sense.")) }
        if version == page.version, let hash = page.hash {
            let found = SHA256.hash(data: Data(html.utf8)).map { String(format: "%02x", $0) }.joined()
            guard found == hash else { return .failure(PageProblem("The page on your server isn't the one that was saved there.")) }
        }
        if let secret = SecretScan.reason(html) {
            return .failure(PageProblem("It isn't shown because it seems to contain \(secret). Ask \(page.maker.map { "@" + BrainWords.clean($0) } ?? "a maker") to take it out."))
        }
        return .success(html)
    }
}

/// Said to the owner as it is.
struct PageProblem: LocalizedError, Equatable {
    let errorDescription: String?
    init(_ why: String) { errorDescription = why }
    var why: String { errorDescription ?? "" }
}
