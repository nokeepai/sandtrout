import SwiftUI

/// The user's projects by name, and the ones only the VM has. The names are matched on this Mac:
/// opening the list sends nothing about local projects.
struct ScheduleFolderPicker: View {
    enum Choice: Equatable {
        case project(SandtroutProject)
        /// A project on the VM that isn't in Sandtrout on this Mac.
        case folder(String)
    }

    @ObservedObject var model: ScheduledTasksModel
    let forGoal: Bool
    let choose: (Choice) -> Void
    @State private var query = ""
    @FocusState private var typing: Bool

    private var projects: [SandtroutProject] {
        model.localProjects.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
    }

    private var folders: [String] {
        model.otherFolders.filter { query.isEmpty || $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack {
                Text("Projects").font(Typeface.headline)
                Spacer()
                if model.isChecking { ProgressView().controlSize(.small) }
            }
            if let issue {
                Text(issue).foregroundStyle(Palette.attention).font(Typeface.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !projects.isEmpty || !folders.isEmpty || !query.isEmpty { list }
            Text(detail).font(Typeface.caption).foregroundStyle(Tone.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.l).frame(width: 320).background(Tone.deep).foregroundStyle(Tone.text)
    }

    @ViewBuilder private var list: some View {
        TextField("Find a project", text: $query).textFieldStyle(.plain).font(Typeface.body).focused($typing)
            .padding(.horizontal, Space.m).frame(minHeight: Size.barHeight).fieldWell(focused: typing)
        if projects.isEmpty && folders.isEmpty { Text("No project with that name").foregroundStyle(Tone.muted) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Space.xs) {
                ForEach(projects) { project in projectRow(project) }
                ForEach(folders, id: \.self) { path in folderRow(path) }
            }
        }
        .frame(height: CGFloat(min(6, projects.count + folders.count)) * (Size.barHeight + Space.xs))
    }

    private func projectRow(_ project: SandtroutProject) -> some View {
        let found = vmPath(of: project)
        let tag: String? = found == nil && model.vm != nil ? "Not on the VM" : nil
        return row(project.name, tag: tag, path: found) { choose(.project(project)) }
    }

    private func folderRow(_ path: String) -> some View {
        row((path as NSString).lastPathComponent, tag: "Only on the VM", path: path) { choose(.folder(path)) }
    }

    private func row(_ name: String, tag: String?, path: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Space.s) {
                Label(name, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if forGoal && model.vm?.check(for: path) != nil { Tag(text: "Mobile check", tint: Palette.working) }
                if let tag { Tag(text: tag, tint: Tone.muted) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(.secondaryAction)
    }

    private func vmPath(of project: SandtroutProject) -> String? {
        guard let vm = model.vm, case .ready(let path) = vm.place(of: project) else { return nil }
        return path
    }

    private var issue: String? {
        guard model.canChange else { return "The VM is offline, but you can already choose a project for your draft." }
        return model.vmProblem ?? (forGoal ? model.vm?.mobileProblem : nil)
    }

    private var detail: String {
        if model.vm?.truncated == true { return "The VM has more projects than fit here. Type any other folder under Advanced." }
        if projects.isEmpty && folders.isEmpty && query.isEmpty {
            return "No Git projects found on this Mac. Start a maker in one, or type a folder on the VM under Advanced."
        }
        return "A project that isn’t on the VM yet can be copied there from GitHub."
    }
}
