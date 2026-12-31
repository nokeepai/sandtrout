import AppKit
import CCefAppKit
import CefKit
import os

// The Chromium of cloud agents' browsers, in a process of its own: what a box's page does to it, up to
// ending it, reaches neither Sandtrout nor the user's own browsers. Sandtrout starts it with the first cloud
// browser and ends it after the last (CloudChromium). It shows nothing itself: it paints pages into
// pictures and hands those to Sandtrout. It lives as long as its stdin is open and Sandtrout runs.

/// Ends this process and Chromium's helpers. Works while the main thread is stuck.
func end(_ why: StaticString, code: Int32 = 0) -> Never {
    Logger(subsystem: "dev.sandtrout.browser", category: "life").notice("Ending (\(code)): \(why, privacy: .public)")
    // The group Sandtrout started it in, with helpers Chromium starts at this very moment. Who ended it on
    // purpose doesn't ask how; a code is for telling Sandtrout, which then ends the group itself.
    if code == 0, getpgrp() == getpid() { kill(0, SIGKILL) }
    for child in ProcessUsage.children(of: getpid()) where child != OwnFolder.remover { kill(child, SIGKILL) }
    _exit(code)
}

signal(SIGPIPE, SIG_IGN)
CEFApplication.install()
NSApplication.shared.setActivationPolicy(.prohibited)

// Its stdin closes when Sandtrout ends, unless something else came to hold the other end; then this is told.
let sandtrout = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .global(qos: .userInitiated))
sandtrout.setEventHandler { end("Sandtrout ended") }
sandtrout.resume()
// Sandtrout ended before that was set up.
if getppid() == 1 { end("Sandtrout ended early") }

let host = MainActor.assumeIsolated { BrowserHost() }
Thread.detachNewThread {
    var lines = WireLines(limit: BrowserWire.longestLine), isStarted = false
    let decoder = JSONDecoder()
    while true {
        let data = FileHandle.standardInput.availableData
        guard !data.isEmpty else { end("Sandtrout closed the line") }
        for line in lines.read(data) {
            guard let line else { continue }
            if !isStarted {
                guard let start = try? decoder.decode(BrowserWire.Start.self, from: line) else { end("a first line that isn't one", code: 2) }
                guard let folder = BrowserFolder.checked(start.folder) else {
                    Logger(subsystem: "dev.sandtrout.browser", category: "folder").error("Refused to start in \(start.folder, privacy: .private)")
                    try? FileHandle.standardOutput.write(contentsOf: BrowserWire.line(BrowserWire.FromBrowser(event: .failed("it was given a folder that isn't Sandtrout's"))))
                    end("a folder that isn't Sandtrout's", code: 2)
                }
                isStarted = true
                OwnFolder.removeOnceGone(folder)
                DispatchQueue.main.async { MainActor.assumeIsolated { host.start(start) } }
            } else if let message = try? decoder.decode(BrowserWire.ToBrowser.self, from: line) {
                DispatchQueue.main.async { MainActor.assumeIsolated { host.received(message) } }
            }
        }
    }
}
NSApplication.shared.run()
