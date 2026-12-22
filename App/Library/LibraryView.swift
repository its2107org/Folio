import SwiftUI
import UniformTypeIdentifiers

enum Shelf: String, CaseIterable, Identifiable {
    case all, reading, new, finished, audio
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: "All books"
        case .reading: "Reading"
        case .new: "Not started"
        case .finished: "Finished"
        case .audio: "Audiobooks"
        }
    }
}

enum ShelfSort: String, CaseIterable, Identifiable {
    case recent, title, author
    var id: String { rawValue }
    var label: String {
        switch self {
        case .recent: "Recent"
        case .title: "Title"
        case .author: "Author"
        }
    }
}

struct LibraryView: View {
    @Environment(AppModel.self) private var app
    @State private var library = Library.shared
    @State private var sync = SyncEngine.shared
    @State private var query = ""
    @AppStorage("shelf") private var shelf: Shelf = .all
    @AppStorage("shelfSort") private var sort: ShelfSort = .recent
    @State private var importing = false
    /// The file picker is choosing a folder rather than files.
    @State private var pickingFolder = false
    @State private var dropTargeted = false
    @State private var info: BookRecord?
    @State private var deleting: BookRecord?
    @Namespace private var zoom

    private var books: [BookRecord] {
        var list = library.sortedBooks
        switch shelf {
        case .all: break
        case .reading: list = list.filter { $0.finishedAt == nil && library.state($0.id).progress > 0.001 }
        case .new: list = list.filter { $0.finishedAt == nil && library.state($0.id).progress <= 0.001 }
        case .finished: list = list.filter { $0.finishedAt != nil }
        case .audio: list = list.filter(\.isAudio)
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { list = list.filter { $0.title.localizedStandardContains(q) || $0.author.localizedStandardContains(q) } }
        switch sort {
        case .recent: break
        case .title: list.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .author: list.sort { lastName($0.author).localizedStandardCompare(lastName($1.author)) == .orderedAscending }
        }
        return list
    }

    var body: some View {
        @Bindable var app = app
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if query.isEmpty, let current = library.currentBook, library.isAvailable(current.id) {
                        ContinueCard(record: current, zoom: zoom) { open(current.id, from: current.id + "-hero") } catchUp: { open(current.id, from: current.id + "-hero", catchUp: true) }
                    }
                    if library.books.isEmpty {
                        emptyState
                    } else {
                        grid
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Library")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Title or author")
            .toolbar { toolbar }
            .overlay(alignment: .bottom) { importBanner }
            .overlay { if dropTargeted { dropHint } }
            .onDrop(of: [.item], isTargeted: $dropTargeted) { providers in
                Task { await importDropped(providers) }
                return true
            }
            .refreshable { await sync.syncNow() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: pickingFolder ? [.folder] : Self.importTypes, allowsMultipleSelection: !pickingFolder) { result in
            if case .success(let urls) = result {
                let folder = pickingFolder ? urls.first : nil
                Task {
                    let added: [BookRecord]
                    if let folder { added = await library.importFolder(folder) } else { added = await library.importFiles(urls) }
                    if added.count == 1, let b = added.first { app.open(b.id) }
                }
            }
        }
        .sheet(item: $info) { BookInfoSheet(record: $0) }
        .sheet(isPresented: $app.showSettings) { SettingsView() }
        .confirmationDialog("Delete “\(deleting?.title ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete from iPhone and iPad", role: .destructive) {
                if let d = deleting { withAnimation { library.delete(d.id) } }
                deleting = nil
            }
        } message: {
            Text("Your place and highlights in this book will be removed too.")
        }
        .alert("Couldn't add a book", isPresented: Binding(get: { !library.importProblems.isEmpty }, set: { if !$0 { library.importProblems.removeAll() } })) {
            Button("OK") { library.importProblems.removeAll() }
        } message: {
            Text(library.importProblems.map { "\($0.fileName): \($0.message)" }.joined(separator: "\n\n"))
        }
        .fullScreenCover(item: $app.reading) { opened in
            if let p = opened.publication {
                ReaderScreen(record: opened.record, publication: p, catchUp: opened.catchUp)
            }
        }
        .fullScreenCover(item: $app.listening) { record in
            AudiobookScreen(record: record)
        }
    }

    static let importTypes: [UTType] = {
        var t: [UTType] = [.epub, .audio, .mpeg4Audio, .mp3]
        for ext in ["mobi", "azw", "azw3", "prc", "kf8", "m4b"] {
            if let u = UTType(filenameExtension: ext) { t.append(u) }
        }
        t.append(.data)
        return t
    }()

    // MARK: - Pieces

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button { app.showSettings = true } label: { Image(systemName: "gearshape") }
                .accessibilityLabel("Settings")
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Picker("Show", selection: $shelf) {
                    ForEach(Shelf.allCases) { Text($0.label).tag($0) }
                }
                Picker("Sort by", selection: $sort) {
                    ForEach(ShelfSort.allCases) { Text($0.label).tag($0) }
                }
            } label: {
                Image(systemName: shelf == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
            }
            .accessibilityLabel("Show and sort")
            Menu {
                Button("Books or audiobooks", systemImage: "book") { pickingFolder = false; importing = true }
                Button("Folder of MP3s as one audiobook", systemImage: "folder") { pickingFolder = true; importing = true }
            } label: { Image(systemName: "plus") }
                .accessibilityLabel("Add books")
        }
    }

    private var grid: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(shelf == .all ? "Books" : shelf.label).font(.title3.weight(.semibold))
                Text("\(books.count)").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
            }
            if books.isEmpty {
                Text(query.isEmpty ? "Nothing here yet." : "No books match “\(query)”.")
                    .foregroundStyle(.secondary).padding(.vertical, 30).frame(maxWidth: .infinity)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 170), spacing: 18, alignment: .top)], spacing: 26) {
                ForEach(books) { book in
                    BookCell(record: book, downloading: !library.isAvailable(book.id))
                        .matchedTransitionSource(id: book.id, in: zoom)
                        .contentShape(.rect)
                        .onTapGesture { open(book.id, from: book.id) }
                        .contextMenu { menu(book) } preview: {
                            CoverView(record: book, large: true).frame(width: 260)
                        }
                }
            }
            .animation(.snappy, value: books.map(\.id))
        }
    }

    @ViewBuilder
    private func menu(_ book: BookRecord) -> some View {
        Button { app.open(book.id) } label: { Label(book.isAudio ? "Listen" : "Read", systemImage: book.isAudio ? "headphones" : "book") }
        if !book.isAudio, library.state(book.id).progress > 0.01 {
            Button { app.open(book.id, catchUp: true) } label: { Label("Catch me up", systemImage: "sparkles") }
        }
        if book.finishedAt == nil {
            Button { library.setFinished(book.id, true) } label: { Label("Mark as finished", systemImage: "checkmark.circle") }
        } else {
            Button { library.setFinished(book.id, false) } label: { Label("Mark as not finished", systemImage: "arrow.uturn.backward.circle") }
        }
        Button { info = book } label: { Label("Details", systemImage: "info.circle") }
        Divider()
        Button(role: .destructive) { deleting = book } label: { Label("Delete", systemImage: "trash") }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "books.vertical").font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
            Text("No books yet").font(.title3.weight(.semibold))
            Text("EPUB, Kindle and audiobook files.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { pickingFolder = false; importing = true } label: { Label("Add books", systemImage: "plus").padding(.horizontal, 8) }
                .buttonStyle(.glassProminent)
                .padding(.top, 4)
        }
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }

    @ViewBuilder
    private var importBanner: some View {
        if library.importingCount > 0 {
            HStack(spacing: 10) {
                ProgressView()
                Text(library.importingCount == 1 ? "Adding book…" : "Adding \(library.importingCount) books…").font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .glassEffect(.regular, in: .capsule)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var dropHint: some View {
        RoundedRectangle(cornerRadius: 24, style: .continuous)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 8]))
            .background(Color.accentColor.opacity(0.06), in: .rect(cornerRadius: 24))
            .overlay { Label("Drop to add", systemImage: "plus").font(.title3.weight(.semibold)).foregroundStyle(Color.accentColor) }
            .padding(12)
            .allowsHitTesting(false)
    }

    private func open(_ id: String, from source: String, catchUp: Bool = false) {
        app.zoomSource = source
        app.open(id, catchUp: catchUp)
    }

    private func lastName(_ author: String) -> String {
        author.split(separator: " ").last.map(String.init) ?? author
    }

    private func importDropped(_ providers: [NSItemProvider]) async {
        var urls: [URL] = []
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Dropped-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        for p in providers {
            let type = p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .data) == true } ?? UTType.data.identifier
            let url: URL? = await withCheckedContinuation { cont in
                _ = p.loadFileRepresentation(forTypeIdentifier: type) { file, _ in
                    guard let file else { cont.resume(returning: nil); return }
                    let name = p.suggestedName.map { n in file.pathExtension.isEmpty || n.hasSuffix(file.pathExtension) ? n : n + "." + file.pathExtension } ?? file.lastPathComponent
                    let dest = temp.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: dest)
                    do { try FileManager.default.copyItem(at: file, to: dest); cont.resume(returning: dest) } catch { cont.resume(returning: nil) }
                }
            }
            if let url { urls.append(url) }
        }
        _ = await library.importFiles(urls, removeSource: true)
    }
}

/// One book on the shelf.
struct BookCell: View {
    let record: BookRecord
    var downloading = false
    @State private var library = Library.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            CoverView(record: record)
                .frame(maxWidth: .infinity, alignment: .bottom)
                .aspectRatio(2 / 3, contentMode: .fit)
                .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
                .overlay {
                    if downloading {
                        ZStack {
                            RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.35))
                            ProgressView().tint(.white)
                        }
                    }
                }
            Text(record.title).font(.footnote.weight(.semibold)).lineLimit(2)
            Text(status).font(.caption2).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(record.title), \(record.author). \(status)")
        .accessibilityAddTraits(.isButton)
    }

    private var status: String {
        if downloading { return "Downloading…" }
        if record.finishedAt != nil { return "Finished" }
        let p = library.state(record.id).progress
        if p <= 0.001 {
            if let m = library.minutesLeft(record.id) { return (record.isAudio ? "" : "New · ") + TimeText.short(m) }
            return "New"
        }
        if let m = library.minutesLeft(record.id) { return "\(Int((p * 100).rounded()))% · \(TimeText.short(m)) left" }
        return "\(Int((p * 100).rounded()))%"
    }
}

/// The book you're in the middle of, front and centre.
struct ContinueCard: View {
    let record: BookRecord
    let zoom: Namespace.ID
    let open: () -> Void
    let catchUp: () -> Void
    @State private var library = Library.shared

    var body: some View {
        let state = library.state(record.id)
        HStack(alignment: .top, spacing: 16) {
            CoverView(record: record)
                .frame(width: 92)
                .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
                .matchedTransitionSource(id: record.id + "-hero", in: zoom)
            VStack(alignment: .leading, spacing: 5) {
                Text(record.isAudio ? "CONTINUE LISTENING" : "CONTINUE READING")
                    .font(.caption2.weight(.semibold)).tracking(0.6).foregroundStyle(.secondary)
                Text(record.title).font(.headline).lineLimit(2)
                if !record.author.isEmpty { Text(record.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 6)
                if let ch = chapterLine(state) { Text(ch).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                ProgressView(value: state.progress).tint(.accentColor)
                HStack {
                    Text("\(Int((state.progress * 100).rounded()))%")
                    Spacer()
                    if let m = library.minutesLeft(record.id) { Text("\(TimeText.short(m)) left") }
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
        .contentShape(.rect(cornerRadius: 22))
        .onTapGesture(perform: open)
        .contextMenu {
            Button(action: open) { Label(record.isAudio ? "Listen" : "Read", systemImage: "book") }
            if !record.isAudio, state.progress > 0.01 {
                Button(action: catchUp) { Label("Catch me up", systemImage: "sparkles") }
            }
        }
        .padding(.top, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func chapterLine(_ s: ReadingState) -> String? {
        guard !record.isAudio, let p = library.publication(record.id), let spine = p.spine[safe: s.locator.chapter] else { return nil }
        let left = Double(spine.words) * (1 - s.locator.progression) / library.wordsPerMinute(record.id)
        let title = p.chapterTitle(for: s.locator.chapter) ?? "this chapter"
        return "\(TimeText.short(left)) left in \(title)"
    }
}
