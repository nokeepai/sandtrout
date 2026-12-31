import SwiftUI

/// Where pages get numbers from. Agents see the names and the made-up samples, nothing else of this.
struct DataSourcesView: View {
    let done: () -> Void
    @ObservedObject private var sources = DataSources.shared
    @State private var editing: SourceDraft?
    @State private var removing: DataSource?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            if let draft = editing {
                SourceEditor(draft: draft) { editing = nil }.id(draft.source.id)
            } else {
                overview
            }
        }
        .padding(Space.xl)
        .frame(width: 620, height: 560, alignment: .topLeading)
        .background(Tone.floor)
        .foregroundStyle(Tone.text)
        .task { await sources.lookForKeys() }
        .confirmationDialog("Remove this source?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { source in
            Button("Remove source and key", role: .destructive) { remove(source) }
        } message: { source in Text("Pages can no longer show what “\(source.name)” gives. Its key is deleted from your Keychain.") }
    }

    @ViewBuilder private var overview: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            PlaceHeader(title: "Data sources") { EmptyView() }
            Text("Your pages get their numbers from here. Sandtrout fetches them itself. The key stays in your Keychain; no page and no maker gets it. Use a key that can only read.")
                .font(Typeface.callout).foregroundStyle(Tone.muted).fixedSize(horizontal: false, vertical: true)
        }
        if let problem { ProblemLine(text: problem) }
        if sources.sources.isEmpty {
            EmptyMessage(symbol: "tray", title: "No sources yet", detail: "Add one to show your own numbers on a page. Without one, pages can still show the server's load and the last results of your scheduled tasks.")
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(sources.sources) { source in
                        if source.id != sources.sources.first?.id { SettingsDivider() }
                        row(source)
                    }
                }
                .padding(.vertical, Space.xs)
                .glass(Radius.pane)
            }
        }
        HStack(spacing: Space.s) {
            Button("Add source") { editing = SourceDraft(DataSource(name: "", address: "", header: "Authorization", reads: [])) }.buttonStyle(.secondaryAction)
            Spacer()
            Button("Done", action: done).buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
        }
    }

    private func row(_ source: DataSource) -> some View {
        let hasKey = sources.withKey.contains(source.id)
        return HStack(spacing: Space.m) {
            VStack(alignment: .leading, spacing: Space.xxs) {
                Text(source.name).font(Typeface.headline)
                Text(source.address.isEmpty ? "No address yet" : source.address).font(Typeface.codeSmall).foregroundStyle(Tone.muted).lineLimit(1).truncationMode(.middle)
                Text(source.reads.map(\.name).joined(separator: ", ")).font(Typeface.caption).foregroundStyle(Tone.muted).lineLimit(2)
            }
            Spacer(minLength: Space.s)
            StatePill(text: hasKey ? "Key saved" : "No key: example numbers", tint: hasKey ? Palette.running : Palette.attention)
            Button("Edit") { editing = SourceDraft(source) }.buttonStyle(.secondaryAction).accessibilityLabel("Edit \(source.name)")
            Button("Remove…") { removing = source }.buttonStyle(.destructiveAction).accessibilityLabel("Remove \(source.name)")
        }
        .settingsRow()
    }

    private func remove(_ source: DataSource) {
        do { try sources.remove(source); problem = nil } catch { problem = error.localizedDescription }
    }
}

/// A source as it is typed.
struct SourceDraft: Equatable {
    struct Read: Equatable, Identifiable {
        let id = UUID()
        var name = "", path = "/", fields = "", seconds = "300", sample = "{}"
    }

    var source: DataSource
    var reads: [Read]

    init(_ source: DataSource) {
        self.source = source
        let coder = JSONEncoder()
        coder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        reads = source.reads.map { read in
            let sample = (try? coder.encode(read.sample)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return Read(name: read.name, path: read.path, fields: read.fields.joined(separator: ", "), seconds: String(read.seconds), sample: sample)
        }
        if reads.isEmpty { reads = [Read()] }
    }

    func finished() throws -> DataSource {
        var made = source
        made.name = source.name.trimmingCharacters(in: .whitespaces)
        made.address = source.address.trimmingCharacters(in: .whitespaces)
        made.reads = try reads.map { read in
            let name = read.name.trimmingCharacters(in: .whitespaces)
            guard let seconds = Int(read.seconds.trimmingCharacters(in: .whitespaces)) else { throw PageProblem("Say in seconds how often \(name) may be fetched.") }
            guard let sample = try? JSONDecoder().decode(BrainJSON.self, from: Data(read.sample.utf8)) else { throw PageProblem("The sample of \(name) isn't valid JSON.") }
            return DataRead(name: name, path: read.path.trimmingCharacters(in: .whitespaces),
                            fields: read.fields.split { $0 == "," || $0.isWhitespace }.map(String.init), seconds: seconds, sample: sample)
        }
        if let problem = made.problem { throw PageProblem(problem) }
        return made
    }
}

private struct SourceEditor: View {
    @State var draft: SourceDraft
    let done: () -> Void
    @State private var key = ""
    @State private var problem: String?
    @ObservedObject private var sources = DataSources.shared

    private var hasKey: Bool { sources.withKey.contains(draft.source.id) }

    var body: some View {
        PlaceHeader(title: draft.source.name.isEmpty ? "New source" : draft.source.name) { EmptyView() }
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xl) {
                access
                VStack(alignment: .leading, spacing: Space.m) {
                    HStack {
                        Text("What it gives").font(Typeface.title).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: Space.s)
                        Button("Add") { draft.reads.append(SourceDraft.Read()) }.buttonStyle(.secondaryAction).accessibilityLabel("Add something to read")
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach($draft.reads) { $read in
                            if read.id != draft.reads.first?.id { SettingsDivider() }
                            reading($read)
                        }
                    }
                    .glass(Radius.pane)
                }
            }
        }
        if let problem { ProblemLine(text: problem) }
        HStack(spacing: Space.s) {
            Spacer()
            Button("Cancel", action: done).buttonStyle(.secondaryAction).keyboardShortcut(.cancelAction)
            Button("Save", action: save).buttonStyle(.primaryAction).keyboardShortcut(.defaultAction)
        }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            field("Name", $draft.source.name, "Shop numbers")
            field("Address", $draft.source.address, "https://admin.example.com")
            field("Header that carries the key", $draft.source.header, "Authorization")
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("Key").font(Typeface.callout).foregroundStyle(Tone.muted)
                SecureField("Key", text: $key, prompt: Text(hasKey ? "Saved. Type a new one to replace it" : "A key that can only read"))
                    .labelsHidden().font(Typeface.code).settingsField().accessibilityLabel("Key")
                Text("If you change the address or header, the saved key is deleted, so it can't go where you didn't mean it to.").font(Typeface.caption).foregroundStyle(Tone.muted)
            }
        }
        .padding(Space.l)
        .glass(Radius.pane)
    }

    private func reading(_ read: Binding<SourceDraft.Read>) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .bottom, spacing: Space.s) {
                field("Name for makers", read.name, "orders_today")
                field("At most every (seconds)", read.seconds, "300")
                Button("Remove") { draft.reads.removeAll { $0.id == read.wrappedValue.id } }.buttonStyle(.destructiveAction)
                    .accessibilityLabel("Remove \(read.wrappedValue.name)").disabled(draft.reads.count < 2)
            }
            field("Path", read.path, "/api/totals")
            field("Fields that may pass", read.fields, "total, days.day, days.orders")
            field("Made-up sample, as JSON. Makers see this", read.sample, "{\"total\": 12}")
        }
        .padding(Space.l)
    }

    private func field(_ title: String, _ text: Binding<String>, _ prompt: String) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Text(title).font(Typeface.callout).foregroundStyle(Tone.muted)
            TextField(title, text: text, prompt: Text(prompt)).labelsHidden().font(Typeface.code).settingsField().accessibilityLabel(title)
        }
    }

    private func save() {
        do {
            try sources.save(try draft.finished(), newKey: key.isEmpty ? nil : key)
            key = ""
            done()
        } catch { problem = error.localizedDescription }
    }
}
