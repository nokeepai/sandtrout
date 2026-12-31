import SwiftUI

/// The part of an agent's menu that stops its turn.
struct TurnStopItems: View {
    let session: TerminalSession
    let store: SessionStore

    var body: some View {
        let refusal = store.turnStopRefusal(session)
        Button("Stop turn") { store.stopTurn(session) }
            .disabled(refusal != nil)
            .help(refusal ?? TurnStop.help)
        if store.mayForceTurnStop(session) {
            Button("Force stop turn (Ctrl-C)") { store.stopTurn(session, hard: true) }.help(TurnStop.forceHelp)
        }
    }
}

/// The part of a group's menu that holds it or lets it go on. A group of this Mac pauses only at its
/// dollar limit; one of the service has no such limit and pauses when the owner says so.
struct GroupPauseItems: View {
    let group: SessionGroup
    let store: SessionStore

    var body: some View {
        if group.isOnBrain == true {
            let refusal = store.pauseChangeRefusal(group)
            Button(group.isPaused == true ? "Continue ring" : "Pause ring") { store.setPaused(group, group.isPaused != true) }
                .disabled(refusal != nil)
                .help(refusal ?? (group.isPaused == true ? GroupPause.continueHelp : GroupPause.help))
        } else if group.isPaused == true {
            let more = store.limit(of: group) + SessionStore.usualGroupDollars
            Button("Go on, up to \(CloudSettings.dollars(more))") { store.goOn(group.id, upTo: more) }
        }
    }
}
