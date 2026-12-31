import AppKit
import SwiftUI

/// The form for a new task. It is saved switched off, to be tried with Run now first.
struct NewScheduledTaskView: View {
    @ObservedObject var model: ScheduledTasksModel
    let fromActivity: Bool
    let onCreated: (String) -> Void
    let onDone: () -> Void
    @State private var draft = ScheduleDraft()
    @State private var problem: String?
    @State private var saving = false
    @State private var finding = false
    @State private var discarding = false
    @State private var showsPath = false
    @State private var copiedFix: String?

    init(model: ScheduledTasksModel, initialMode: String = "goal", fromActivity: ScheduleDraft? = nil,
         onCreated: @escaping (String) -> Void = { _ in }, onDone: @escaping () -> Void) {
        self.model = model
        self.fromActivity = fromActivity != nil && model.newDraft == nil
        self.onCreated = onCreated
        self.onDone = onDone
        _draft = State(initialValue: model.newDraft ?? fromActivity ?? ScheduleDraft(
            timeoutMinutes: ScheduleDraft.suggestedTimeout(for: initialMode), mode: initialMode))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: Space.l) { fields }
                    .padding(.horizontal, Space.xl).padding(.vertical, Space.s)
            }
            footer
        }
        .frame(width: 560)
        .frame(minHeight: 420, idealHeight: 610, maxHeight: 640)
        .background(Tone.deep)
        // Cancelling a save under way would hide whether it went through.
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .confirmationDialog("Discard the draft on this Mac?", isPresented: $discarding) {
            Button("Discard draft", role: .destructive) { model.newDraft = nil; onDone() }
        }
        // What was wrong with one kind of task says nothing about another.
        .onChange(of: draft.mode) { old, _ in
            problem = nil
            draft.measureMobile = false
            draft.suggestTimeout(replacing: old)
        }
        .onChange(of: draft.cwd) { _, _ in
            if draft.availableCheck == nil { draft.measureMobile = false }
            problem = nil
        }
        .task { await model.loadProjects() }
        .task(id: model.canChange) { await checkVM() }
        .task(id: draft.cwd) { await checkTypedFolder() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            PlaceHeader(title: model.newDraft == nil ? "New task" : "Task draft") {
                StatePill(text: model.canChange ? "Starts paused" : "Local draft", tint: Tone.muted)
                    .help(model.canChange ? "Nothing runs until you try it or turn its timer on" : "It can be created when the VM is back")
            }
            SegmentedTabs(options: [("goal", "Goal"), ("agent", "Maker"), ("command", "Command")],
                          selection: $draft.mode)
                .accessibilityLabel("Kind of task")
        }
        .padding(.horizontal, Space.xl).padding(.top, Space.xl).padding(.bottom, Space.s)
    }

    /// Stays in view while the fields scroll, so a problem is never out of sight.
    private var footer: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            if let problem {
                Text(problem).font(Typeface.callout).foregroundStyle(Palette.failed)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Text(model.canChange ? "A kept draft stays on this Mac until you quit."
                                 : "The VM is offline, so this can only be a draft. It stays on this Mac until you quit.")
                .font(Typeface.caption).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Space.s) {
                if model.newDraft != nil {
                    Button("Discard draft") { discarding = true }.buttonStyle(.destructiveAction)
                }
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("Cancel", action: onDone).buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
                if model.canChange {
                    Button("Keep draft", action: keepDraft).buttonStyle(.secondaryAction).keyboardShortcut("s")
                    Button("Create task", action: create).buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
                } else {
                    Button("Keep draft", action: keepDraft).buttonStyle(.primaryAction).keyboardShortcut("s")
                }
            }
        }
        .padding(.horizontal, Space.xl).padding(.top, Space.m).padding(.bottom, Space.l)
    }

    @ViewBuilder private var fields: some View {
        if fromActivity {
            Label("Only your unsent text was copied here. Read it again and choose a project.",
                  systemImage: "text.bubble").font(Typeface.caption).foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack(alignment: .top, spacing: Space.m) {
            ScheduleField(title: "Name", text: $draft.name, prompt: "seo-report").autocorrectionDisabled()
            projectField
        }
        copyOffer
        needs
        advanced
        VStack(alignment: .leading, spacing: Space.s) {
            switch draft.mode {
            case "goal": goalFields
            case "agent": agentFields
            default: commandFields
            }
        }
        TaskTimingFields(interval: $draft.everyMinutes, limit: $draft.timeoutMinutes)
    }

    private var projectField: some View {
        VStack(alignment: .leading, spacing: Space.xs + Space.xxs) {
            Text("Project").font(Typeface.callout.weight(.medium)).accessibilityHidden(true)
            Button { finding = true } label: {
                HStack(spacing: Space.s) {
                    Image(systemName: "folder").foregroundStyle(Tone.muted)
                    Text(draft.projectName ?? "Choose a project").lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(draft.projectName == nil ? Tone.muted : Tone.text)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down").font(Typeface.caption).foregroundStyle(Tone.muted)
                }
                .font(Typeface.body)
                .padding(.horizontal, Space.m).frame(minHeight: Size.barHeight)
                .fieldWell(focused: finding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("The project this task works in, on the VM")
            .accessibilityLabel(draft.projectName.map { "Project \($0)" } ?? "Choose a project")
            .disabled(model.copying != nil)
            .popover(isPresented: $finding, arrowEdge: .bottom) {
                ScheduleFolderPicker(model: model, forGoal: draft.mode == "goal") { choice in
                    pick(choice)
                    finding = false
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Shown while the chosen project isn't on the VM.
    @ViewBuilder private var copyOffer: some View {
        if let project = draft.project, draft.cwd.isEmpty, let vm = model.vm, model.canChange {
            VStack(alignment: .leading, spacing: Space.s) {
                if case .taken(let path) = vm.place(of: project) {
                    note("The VM has another project in its \((path as NSString).lastPathComponent) folder. Sandtrout won’t replace it. Rename that folder on the VM, or type another folder under Advanced.")
                } else if project.source == nil {
                    note("\(project.name) isn’t on the VM, and it has no GitHub remote on this Mac to copy it from.")
                } else if vm.isOutdated {
                    note("\(project.name) isn’t on the VM. \(ScheduleError.outdated("copy projects from Sandtrout").description)")
                } else {
                    copyRow(project)
                }
            }
        }
    }

    @ViewBuilder private func copyRow(_ project: SandtroutProject) -> some View {
        HStack(spacing: Space.s) {
            if model.copying == project {
                ProgressView().controlSize(.small)
                note("Copying \(project.name) from GitHub. A large project can take a few minutes.")
            } else {
                note("\(project.name) isn’t on the VM yet.")
                Spacer(minLength: 0)
                Button("Copy from GitHub") { copy(project) }.buttonStyle(.secondaryAction)
                    .disabled(model.copying != nil)
            }
        }
        if let failed = model.copyProblem, failed.project == project {
            Text(failed.message).font(Typeface.callout).foregroundStyle(Palette.failed)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Missing sign-ins and folders, before anything is created.
    @ViewBuilder private var needs: some View {
        if model.canChange, let vm = model.vm {
            let found = ScheduleNeed.all(for: draft, on: vm)
            ForEach(found) { need in needRow(need) }
            if !found.isEmpty { checkAgain }
        } else if model.canChange, let failed = model.vmProblem {
            note("Sandtrout couldn’t check what the VM needs. \(failed)")
            checkAgain
        }
    }

    private var checkAgain: some View {
        HStack(spacing: Space.s) {
            Button("Check again") { Task { await checkVM() } }.buttonStyle(.secondaryAction)
                .disabled(model.isChecking)
            if model.isChecking { ProgressView().controlSize(.small) }
        }
    }

    private func needRow(_ need: ScheduleNeed) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .top, spacing: Space.s) {
                Image(systemName: need.level == .unknown ? "questionmark.circle" : "exclamationmark.triangle")
                    .accessibilityHidden(true)
                Text(need.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .font(Typeface.callout)
            .foregroundStyle(need.level == .blocks ? Palette.failed : need.level == .warns ? Palette.attention : Tone.muted)
            if let fix = need.fix {
                HStack(alignment: .top, spacing: Space.s) {
                    Text(fix).font(Typeface.codeSmall).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(copiedFix == fix ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        copiedFix = NSPasteboard.general.setString(fix, forType: .string) ? fix : nil
                    }
                    .buttonStyle(.secondaryAction).accessibilityLabel("Copy the command")
                }
            }
        }
    }

    private var advanced: some View {
        DisclosureGroup(isExpanded: $showsPath) {
            ScheduleField(title: "Folder on the VM, inside your home folder",
                          text: Binding(get: { draft.cwd }, set: { draft.typeFolder($0) }), prompt: "work/repo", isCode: true)
                .autocorrectionDisabled()
                .padding(.top, Space.s)
        } label: {
            Text("Advanced").foregroundStyle(Tone.muted)
        }
        .font(Typeface.caption)
    }

    @ViewBuilder private var commandFields: some View {
        ScheduleField(title: "Program", text: $draft.program, prompt: "npm", isCode: true).autocorrectionDisabled()
        area("Arguments", text: $draft.argumentLines, hint: "One per line, spaces stay together",
             example: "run\ntest:seo", height: 62)
        area("Standard input", text: $draft.stdin, hint: "Optional", example: "", height: 46)
        note("It runs directly, without a shell. The VM saves these fields as plain text, so leave out passwords and tokens.")
    }

    @ViewBuilder private var goalFields: some View {
        area("What should it reach?", text: $draft.brief, hint: "What to improve and what to keep",
             example: "Shrink the CSS for mobile answer pages. Keep the layout and focus states.",
             height: draft.availableCheck == nil ? 96 : 70, isProse: true)
        if let check = draft.availableCheck {
            HStack(spacing: Space.s) {
                Toggle("Measure mobile load time", isOn: $draft.measureMobile)
                    .toggleStyle(.inkCheck).font(Typeface.callout)
                Spacer()
                Text("Base \(check.base.prefix(10))").font(Typeface.codeSmall).foregroundStyle(Tone.muted)
                    .help(check.base)
            }
            note(draft.measureMobile
                ? "Builds a copy on the VM, offline, and checks six pages in Chromium. Makers may only edit \(check.paths.joined(separator: ", "))."
                : "Checks this version of the project in a browser. Off, the maker picks an offline check.")
        } else {
            note("Sandtrout picks a way to check the result from your committed files, and says so when it finds none.")
        }
        GoalAttempts(selection: $draft.attempts)
        note("Nothing is applied until you decide. Makers use your account to edit a copy, and others review the best change independently. The VM saves the goal as plain text, so leave out passwords and tokens.")
    }

    @ViewBuilder private var agentFields: some View {
        area("What should it do?", text: $draft.brief, hint: "What to look into and what to report",
             example: "Check the docs against the code and list what is out of date.", height: 150, isProse: true)
        note("Codex only reads and changes nothing. It works under your automation account and may read any file that account can open. The VM saves this as plain text, so leave out passwords and tokens.")
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func area(_ title: String, text: Binding<String>, hint: String, example: String, height: CGFloat,
                      isProse: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: Space.xs + Space.xxs) {
            HStack {
                Text(title).font(Typeface.callout.weight(.medium)).accessibilityHidden(true)
                Spacer()
                Text(hint).font(Typeface.caption).foregroundStyle(Tone.muted)
            }
            LiteralTextArea(text: text, title: title, font: isProse ? Typeface.controlNS : Typeface.codeNS)
                .frame(height: height)
                .overlay(alignment: .topLeading) {
                    if text.wrappedValue.isEmpty {
                        Text(example).font(isProse ? Typeface.callout : Typeface.code).foregroundStyle(Tone.muted)
                            .padding(.horizontal, Space.m).padding(.vertical, Space.s)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .well()
        }
    }

    private func pick(_ choice: ScheduleFolderPicker.Choice) {
        switch choice {
        case .project(let project): place(project)
        case .folder(let path): draft.choose(path, check: model.vm?.check(for: path))
        }
        problem = nil
    }

    /// Fills in the project's folder on the VM, or leaves it empty until there is one.
    private func place(_ project: SandtroutProject) {
        var path: String?
        if let vm = model.vm, case .ready(let found) = vm.place(of: project) { path = found }
        draft.choose(project, path: path, check: model.vm?.check(for: path))
    }

    private func copy(_ project: SandtroutProject) {
        Task { @MainActor in
            guard await model.copy(project) != nil, draft.project == project else { return }
            place(project)
        }
    }

    private func checkVM() async {
        guard model.canChange else { return }
        let path = draft.cwd.trimmingCharacters(in: .whitespaces)
        await model.checkVM(folder: path.isEmpty ? nil : path)
        // Chosen before the VM answered, or kept in a draft from when it was offline.
        if let project = draft.project, draft.cwd.isEmpty { place(project) }
    }

    /// Waits for a pause in the typing, then asks what the folder is.
    private func checkTypedFolder() async {
        let path = draft.cwd.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, model.vm != nil else { return }
        do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
        await model.checkFolder(path)
    }

    private func keepDraft() {
        guard !saving else { return }
        model.newDraft = draft
        onDone()
    }

    private func create() {
        guard !saving, model.canChange else { return }
        do { _ = try draft.definition(existing: model.tasks.map(\.name)) } catch { return show(error) }
        saving = true
        problem = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await model.create(draft)
                model.newDraft = nil
                onCreated(draft.name)
                onDone()
            } catch { show(error) }
        }
    }

    private func show(_ error: Error) {
        problem = (error as? ScheduleDraft.Problem)?.message ?? "\(error)"
    }
}

/// A text box that keeps exactly what is typed. SwiftUI's TextEditor follows the Mac's smart
/// quotes and dashes, which turn `--flag` into something no program understands.
private struct LiteralTextArea: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    @Binding var text: String
    let title: String
    let font: NSFont

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.string = text
        view.font = font
        view.textColor = Ink.text
        view.insertionPointColor = Ink.text
        // The well behind it is the background.
        view.drawsBackground = false
        scroll.drawsBackground = false
        // The container pads its lines by 5 more at each side.
        view.textContainerInset = NSSize(width: Space.s - 1, height: Space.s)
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.setAccessibilityLabel(title)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isEditable = isEnabled
        if view.string != text { view.string = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }

        /// Tab moves on to the next field, as in the rest of the form.
        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertTab(_:)): view.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): view.window?.selectPreviousKeyView(nil)
            default: return false
            }
            return true
        }
    }
}
