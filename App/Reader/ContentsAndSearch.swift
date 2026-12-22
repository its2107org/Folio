import SwiftUI
import Observation

struct ContentsSheet: View {
    let model: ReaderModel
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0

    var body: some View {
        NavigationStack {
            Group {
                if tab == 0 { contents } else { highlights }
            }
            .navigationTitle(model.record.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("", selection: $tab) {
                        Text("Contents").tag(0)
                        Text("Highlights").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }

    private var contents: some View {
        ScrollViewReader { proxy in
            List(model.publication.toc) { entry in
                Button {
                    dismiss()
                    if let c = entry.spineIndex {
                        model.controller?.goTo(chapter: c, target: entry.fragment.map { .fragment($0) } ?? .start, rememberBack: true)
                    }
                } label: {
                    HStack {
                        Text(entry.title)
                            .font(entry.level == 0 ? .body : .subheadline)
                            .foregroundStyle(entry.spineIndex == model.chapter ? Color.accentColor : .primary)
                            .padding(.leading, CGFloat(min(entry.level, 4)) * 16)
                            .lineLimit(2)
                        Spacer()
                        if let c = entry.spineIndex, entry.fragment == nil {
                            Text("\(pageOf(c))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
                .id(entry.id)
            }
            .listStyle(.plain)
            .onAppear {
                if let here = model.publication.toc.last(where: { ($0.spineIndex ?? -1) <= model.chapter }) {
                    proxy.scrollTo(here.id, anchor: .center)
                }
            }
        }
    }

    private func pageOf(_ chapter: Int) -> Int {
        model.readingOrder.filter { $0 < chapter }.reduce(0) { $0 + model.screensFor($1) } * model.columns + 1
    }

    private var highlights: some View {
        let list = Library.shared.state(model.bookID).highlights.filter { !$0.deleted }
        return Group {
            if list.isEmpty {
                ContentUnavailableView("No highlights yet", systemImage: "highlighter",
                                       description: Text("Press and hold text to highlight."))
            } else {
                List {
                    ForEach(list) { h in
                        Button {
                            dismiss()
                            model.controller?.goTo(chapter: h.chapter, target: .anchor(h.start, fallback: 0), rememberBack: true)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(h.text).font(.body).lineLimit(5).foregroundStyle(.primary)
                                Text(model.publication.chapterTitle(for: h.chapter) ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                Library.shared.updateState(model.bookID, newPlace: false) { s in
                                    if let i = s.highlights.firstIndex(where: { $0.id == h.id }) { s.highlights[i].deleted = true }
                                }
                                model.controller?.refreshHighlights()
                            } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }
}

@MainActor
@Observable
final class SearchState {
    static let shared = SearchState()
    var query = ""
}

struct SearchHit: Identifiable {
    let id = UUID()
    let chapter: Int
    let occurrence: Int
    let snippet: AttributedString
}

/// Finds words anywhere in the book, instantly (the text is already on the device).
enum BookSearch {
    static func search(bookID: String, publication: Publication, query: String, upTo limitChapter: Int? = nil, from firstChapter: Int? = nil, limit: Int = 400) -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return [] }
        var hits: [SearchHit] = []
        for c in publication.spine.indices {
            if let limitChapter, c > limitChapter { break }
            if let firstChapter, c < firstChapter { continue }
            let text = Store.chapterText(bookID, c)
            var n = 0
            var range = text.startIndex..<text.endIndex
            while let r = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], range: range) {
                let start = text.index(r.lowerBound, offsetBy: -70, limitedBy: text.startIndex) ?? text.startIndex
                let end = text.index(r.upperBound, offsetBy: 90, limitedBy: text.endIndex) ?? text.endIndex
                var snippet = AttributedString((start > text.startIndex ? "…" : "") + String(text[start..<r.lowerBound]).replacingOccurrences(of: "\n", with: " "))
                var match = AttributedString(String(text[r]))
                match.font = .body.bold()
                snippet += match
                snippet += AttributedString(String(text[r.upperBound..<end]).replacingOccurrences(of: "\n", with: " ") + (end < text.endIndex ? "…" : ""))
                hits.append(SearchHit(chapter: c, occurrence: n, snippet: snippet))
                n += 1
                if hits.count >= limit { return hits }
                range = r.upperBound..<text.endIndex
            }
        }
        return hits
    }
}

struct SearchSheet: View {
    let model: ReaderModel
    @Environment(\.dismiss) private var dismiss
    @State private var search = SearchState.shared
    @State private var hits: [SearchHit] = []
    @State private var task: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            List {
                if !search.query.isEmpty && hits.isEmpty {
                    Text("No matches").foregroundStyle(.secondary)
                }
                if hits.count > 0 {
                    Section {
                        Button {
                            dismiss()
                            model.askContext = AskContext(term: search.query, mode: .lookup)
                            model.showAsk = true
                        } label: {
                            Label("Ask about “\(search.query)” so far", systemImage: "sparkles")
                        }
                    }
                }
                Section(hits.isEmpty ? "" : "\(hits.count == 400 ? "400+" : "\(hits.count)") results") {
                    ForEach(hits) { hit in
                        Button {
                            dismiss()
                            model.controller?.goTo(chapter: hit.chapter, target: .find(search.query, hit.occurrence), rememberBack: true)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.publication.chapterTitle(for: hit.chapter) ?? "")
                                    .font(.caption).foregroundStyle(hit.chapter > model.chapter ? .orange : .secondary)
                                Text(hit.snippet).font(.subheadline).foregroundStyle(.primary).lineLimit(3)
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .searchable(text: $search.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search this book")
            .onChange(of: search.query, initial: true) { _, q in run(q) }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
    }

    private func run(_ q: String) {
        task?.cancel()
        let id = model.bookID, pub = model.publication
        task = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .userInitiated) { BookSearch.search(bookID: id, publication: pub, query: q) }.value
            guard !Task.isCancelled else { return }
            hits = found
        }
    }
}
