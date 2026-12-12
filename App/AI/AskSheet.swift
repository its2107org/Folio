import SwiftUI

/// "Catch me up", "Who is this?" and questions about the book so far.
struct AskSheet: View {
    let model: ReaderModel
    let context: AskContext
    @State private var session = AskSession()
    @State private var question = ""
    @State private var current: AskContext?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    choices
                    Label("Only uses the book up to page \(model.currentPage). Nothing after it.", systemImage: "eye.slash")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let error = session.error {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(14)
                            .background(.thinMaterial, in: .rect(cornerRadius: 14))
                    }
                    if session.text.isEmpty && session.working {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(session.status.isEmpty ? "Thinking…" : session.status)
                                .font(.subheadline).foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                        }
                        .padding(.vertical, 8)
                    }
                    MarkdownText(text: session.text)
                        .textSelection(.enabled)
                        .animation(.easeOut(duration: 0.15), value: session.text)

                    if (current?.mode ?? context.mode) == .lookup && !session.mentionHits.isEmpty && !session.working {
                        mentions
                    }

                    if !session.working && !session.text.isEmpty {
                        Text("Answered by \(session.engineLabel)")
                            .font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .padding(20)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom) { askBar }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { scopeMenu }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { start(context) }
        .onDisappear { session.cancel() }
    }

    @State private var scope: Collections.Scope?

    /// Whether "so far" means the whole book or just the story you're in (for collections). Folio guesses; you can override.
    private var scopeMenu: some View {
        let current = scope ?? Collections.scope(bookID: model.bookID, model.publication)
        return Menu {
            Picker("Use", selection: Binding(get: { current }, set: { new in
                guard new != current else { return }
                Collections.setScope(new, bookID: model.bookID)
                scope = new
                session.cancel()
                start(self.current ?? context)
            })) {
                Text("Whole book so far").tag(Collections.Scope.book)
                Text("This story only").tag(Collections.Scope.story)
            }
        } label: {
            Image(systemName: current == .story ? "doc.text" : "books.vertical")
        }
        .accessibilityLabel(current == .story ? "Using this story only" : "Using the whole book so far")
    }

    private var title: String {
        let c = current ?? context
        switch c.mode {
        case .recap: return "The story so far"
        case .lookup: return c.term.count > 40 ? "About this passage" : c.term
        case .question:
            if c.term.hasPrefix("Summarise just the current chapter") { return "This chapter" }
            if c.term.hasPrefix("List the characters") { return "Characters" }
            return "Your question"
        }
    }

    private var mentions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(session.mentionCount) mention\(session.mentionCount == 1 ? "" : "s") so far")
                .font(.subheadline.weight(.semibold))
            ForEach(session.mentionHits.prefix(40)) { hit in
                Button {
                    dismiss()
                    model.controller?.goTo(chapter: hit.chapter, target: .find((current ?? context).term, hit.occurrence), rememberBack: true)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.publication.chapterTitle(for: hit.chapter) ?? "").font(.caption).foregroundStyle(.secondary)
                        Text(hit.snippet).font(.footnote).foregroundStyle(.primary).lineLimit(3).multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.thinMaterial, in: .rect(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 6)
    }

    /// The three things people most often want, always on show; the one you're looking at is highlighted.
    private var choices: some View {
        let options: [FollowUp] = [
            FollowUp(label: "Story so far", prompt: ""),
            FollowUp(label: "This chapter", prompt: "Summarise just the current chapter up to where I am, in a few short bullet points."),
            FollowUp(label: "Characters", prompt: "List the characters who matter so far, one short line each: who they are and what they've done."),
        ]
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(options, id: \.label) { option in
                    let isCurrent = option.prompt.isEmpty ? (current ?? context).mode == .recap : (current ?? context).term == option.prompt
                    Button {
                        guard !isCurrent else { return }
                        start(option.prompt.isEmpty ? AskContext(term: "", mode: .recap) : AskContext(term: option.prompt, mode: .question))
                    } label: {
                        Text(option.label)
                            .font(.subheadline.weight(isCurrent ? .semibold : .medium))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .glassEffect(isCurrent ? .regular.tint(.accentColor.opacity(0.18)).interactive() : .regular.interactive(), in: .capsule)
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                }
            }
        }
        .scrollClipDisabled()
    }

    private var askBar: some View {
        HStack(spacing: 8) {
            TextField("Ask about the book so far…", text: $question)
                .focused($focused)
                .submitLabel(.send)
                .onSubmit(send)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .glassEffect(.regular.interactive(), in: .capsule)
            if !question.isEmpty {
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.body.weight(.bold)).frame(width: 40, height: 40)
                }
                .glassEffect(.regular.tint(.accentColor).interactive(), in: .circle)
                .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func send() {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        question = ""
        focused = false
        start(AskContext(term: q, mode: .question))
    }

    private func start(_ c: AskContext) {
        current = c
        let fraction = model.screens > 0 ? Double(model.screen + 1) / Double(model.screens) : 0
        let point = ReadingPoint(bookID: model.bookID, title: model.record.title, author: model.record.author,
                                 publication: model.publication, readingOrder: model.readingOrder,
                                 chapter: model.chapter, fractionThroughChapter: fraction)
        session.run(c, point: point)
    }
}

struct FollowUp { let label: String; let prompt: String }

/// Shows the assistant's Markdown nicely: headings, bold, bullet lists.
struct MarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let s):
                    Text(inline(s)).font(.headline).padding(.top, 4)
                case .bullet(let s):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary)
                        Text(inline(s))
                    }
                case .paragraph(let s):
                    Text(inline(s))
                }
            }
        }
        .font(.system(.body, design: .serif))
        .lineSpacing(4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    enum Block { case heading(String), bullet(String), paragraph(String) }

    private var blocks: [Block] {
        text.components(separatedBy: "\n").compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return nil }
            if line.hasPrefix("#") { return .heading(line.trimmingCharacters(in: CharacterSet(charactersIn: "# "))) }
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") { return .bullet(String(line.dropFirst(2))) }
            if line.hasPrefix("**"), line.hasSuffix("**"), line.count < 60, line.dropFirst(2).dropLast(2).contains("**") == false {
                return .heading(String(line.dropFirst(2).dropLast(2)))
            }
            return .paragraph(line)
        }
    }

    private func inline(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s)
    }
}
