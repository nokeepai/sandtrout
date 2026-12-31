import Foundation

/// The steps of the move to the app's new name, in their order.
enum MoveStep: Int, CaseIterable { case backup, conversations, caches, data, check }

/// What the move is doing, for the panel that shows it. The move sets `phase`; the panel calls `answer`.
@MainActor
final class MoveProgress: ObservableObject {
    /// A folder with the user's work, when there are two.
    struct DataChoice: Equatable {
        let folder: URL
        /// What it holds, as the last line of the panel says it.
        let summary: String
        let lastChange: Date?
    }

    enum Phase: Equatable {
        /// Work under the old and the new name. Nothing is opened or moved before the user has said which one to use.
        case choose([DataChoice])
        /// The older app was asked to quit. It may be asking the user, if an agent is at work.
        case waitingForOldApp
        /// It is open and doesn't answer. Nothing was moved.
        case oldAppSilent
        case moving(MoveStep)
        /// Everything is as it was, unless `isUndone` is false.
        case failed(DataDirectoryMigration.Failure)
        /// `notes`: what the user should know although it worked. Mostly empty.
        case done(summary: String, notes: [String])
    }

    enum Answer: Equatable {
        /// After `choose`. The other folder stays where it is.
        case use(URL)
        /// After `done`.
        case open
        /// After `oldAppSilent` or `failed`; while waiting, asks the older app once more.
        case again
        /// After `failed`.
        case openOldApp
        /// After `failed`, when the older app isn't there any more: this one opens the data in its old folder.
        case openWithoutMoving
        /// Closes this app and changes nothing.
        case later
    }

    @Published var phase = Phase.moving(.backup)
    /// Whether an older app is there to go back to.
    let hasOldApp: Bool
    let answer: (Answer) -> Void

    init(hasOldApp: Bool, answer: @escaping (Answer) -> Void) {
        self.hasOldApp = hasOldApp
        self.answer = answer
    }
}
