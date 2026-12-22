import SwiftUI

struct ReaderRepresentable: UIViewControllerRepresentable {
    let model: ReaderModel
    func makeUIViewController(context: Context) -> ReaderController { ReaderController(model: model) }
    func updateUIViewController(_ controller: ReaderController, context: Context) {}
}

/// The reading screen: the pages, plus controls that appear with a tap in the middle.
struct ReaderScreen: View {
    @State private var model: ReaderModel
    @Environment(\.dismiss) private var dismiss
    @State private var scrubPage: Double?

    private let catchUp: Bool

    init(record: BookRecord, publication: Publication, catchUp: Bool = false) {
        _model = State(initialValue: ReaderModel(record: record, publication: publication))
        self.catchUp = catchUp
    }

    var body: some View {
        let theme = model.theme
        ZStack {
            theme.bg.ignoresSafeArea()
            ReaderRepresentable(model: model)
                .ignoresSafeArea()
            if model.chromeVisible {
                scrim(theme)
                    .transition(.opacity)
                chrome(theme)
                    .transition(.opacity)
            }
            if model.offerCatchUp, !model.chromeVisible, model.backLocation == nil, model.otherPlace == nil {
                footerPill(theme, close: { model.offerCatchUp = false }) {
                        model.offerCatchUp = false
                        model.askContext = AskContext(term: "", mode: .recap)
                        model.showAsk = true
                    } label: {
                    Label("Catch up on the story so far", systemImage: "sparkles")
                }
            }
            if let other = model.otherPlace, !model.chromeVisible {
                footerPill(theme, close: { model.otherPlace = nil }) {
                    model.goToOtherPlace()
                } label: {
                    Label("Go to your place on the \(other.device)", systemImage: "arrow.right.circle")
                }
            } else if let back = model.backLocation, !model.chromeVisible {
                footerPill(theme, close: { model.backLocation = nil }) {
                    model.controller?.goBack()
                } label: {
                    Label("Back to where you were", systemImage: "arrow.uturn.backward")
                }
                .id(back.chapter)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.chromeVisible)
        .animation(.easeOut(duration: 0.3), value: model.offerCatchUp)
        .animation(.easeOut(duration: 0.2), value: model.backLocation)
        .animation(.easeOut(duration: 0.2), value: model.otherPlace)
        .statusBarHidden(!model.chromeVisible)
        .persistentSystemOverlays(.hidden)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            ReaderModel.active = model
            Library.shared.markOpened(model.bookID)
            if !catchUp, model.daysAway >= 2, !SelfTest.isRunning {
                Task {
                    try? await Task.sleep(for: .milliseconds(900))
                    model.offerCatchUp = true
                    try? await Task.sleep(for: .seconds(8))
                    model.offerCatchUp = false
                }
            }
            if catchUp {
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    model.askContext = AskContext(term: "", mode: .recap)
                    model.showAsk = true
                }
            }
        }
        .sheet(isPresented: $model.showAppearance) {
            AppearanceSheet(model: model)
                .presentationDetents([.height(500), .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .height(500)))
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $model.showContents) {
            ContentsSheet(model: model)
        }
        .sheet(isPresented: $model.showSearch) {
            SearchSheet(model: model)
        }
        .sheet(isPresented: $model.showAsk) {
            AskSheet(model: model, context: model.askContext ?? AskContext(term: "", mode: .recap))
                .presentationDetents([.medium, .large])
                .presentationBackground(model.theme.bg)
        }
        .sheet(item: $model.footnote) { note in
            FootnoteSheet(model: model, note: note)
                .presentationDetents([.fraction(0.32), .medium, .large])
                .presentationBackground(model.theme.bg)
        }
        // Always say which look we want: nil wouldn't undo an earlier dark choice, leaving dark controls on a light page.
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    /// Fades the page out behind the controls, so they sit on a clean background instead of over text.
    private func scrim(_ theme: ReaderTheme) -> some View {
        VStack(spacing: 0) {
            LinearGradient(stops: [.init(color: theme.bg, location: 0), .init(color: theme.bg, location: 0.55), .init(color: theme.bg.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 150)
            Spacer(minLength: 0)
            LinearGradient(stops: [.init(color: theme.bg.opacity(0), location: 0), .init(color: theme.bg, location: 0.4), .init(color: theme.bg, location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 260)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func chrome(_ theme: ReaderTheme) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Library")
                VStack(spacing: 1) {
                    Text(model.record.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(model.chapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                Button { model.showContents = true } label: {
                    Image(systemName: "list.bullet").frame(width: 40, height: 44)
                }
                .accessibilityLabel("Contents")
                Button { model.showSearch = true } label: {
                    Image(systemName: "magnifyingglass").frame(width: 40, height: 44)
                }
                .accessibilityLabel("Search")
            }
            .padding(.horizontal, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 26))
            .padding(.horizontal, 12)
            .padding(.top, 4)

            Spacer()

            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Button {
                        model.askContext = AskContext(term: "", mode: .recap)
                        model.showAsk = true
                    } label: {
                        Label("Catch me up", systemImage: "sparkles")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 11)
                    }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    Spacer()
                    Button { model.showAppearance = true } label: {
                        Image(systemName: "textformat.size").font(.title3).frame(width: 48, height: 44)
                    }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .accessibilityLabel("Text and appearance")
                }
                VStack(spacing: 6) {
                    let total = Double(max(1, model.totalPages))
                    Slider(value: Binding(get: { scrubPage ?? Double(model.currentPage) },
                                          set: { scrubPage = $0 }),
                           in: 1...max(1.0001, total), step: 1,
                           onEditingChanged: { editing in
                        if !editing, let page = scrubPage {
                            go(toPage: Int(page))
                            scrubPage = nil
                        }
                    })
                    HStack {
                        Text(scrubPage.map { "Page \(Int($0)) of \(model.totalPages)" } ?? "Page \(model.currentPage) of \(model.totalPages)")
                            .monospacedDigit()
                        Spacer()
                        Text("\(Pace.format(minutes: model.minutesLeftInBook)) left in book")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .glassEffect(.regular, in: .rect(cornerRadius: 24))
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .tint(theme.fg)
        .foregroundStyle(theme.fg)
    }

    private func go(toPage page: Int) {
        var remaining = max(0, page - 1) / max(1, model.columns)
        for c in model.readingOrder {
            let n = model.screensFor(c)
            if remaining < n {
                model.controller?.goTo(chapter: c, target: .screen(remaining), rememberBack: false)
                return
            }
            remaining -= n
        }
        if let last = model.readingOrder.last { model.controller?.goTo(chapter: last, target: .end) }
    }
}

struct FootnoteSheet: View {
    let model: ReaderModel
    let note: ReaderModel.Footnote
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(note.text)
                    .font(ReaderFont.named(model.settings.fontID).preview(size: 18))
                    .lineSpacing(5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .textSelection(.enabled)
            }
            .navigationTitle("Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
                if let href = note.href {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Go to note") {
                            dismiss()
                            model.controller?.followFootnote(href)
                        }
                    }
                }
            }
        }
    }
}


extension ReaderScreen {
    /// A small button that sits in the page-number row (never over the text), on a solid background
    /// so no page text shows through it. The row's page number and time are covered while it shows.
    func footerPill(_ theme: ReaderTheme, close: (() -> Void)? = nil, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        VStack(spacing: 0) {
            Spacer()
            ZStack {
                Rectangle().fill(theme.bg).frame(height: 30)
                HStack(spacing: 0) {
                    Button(action: action) {
                        label()
                            .font(.footnote.weight(.semibold))
                            .padding(.leading, 14).padding(.trailing, close == nil ? 14 : 6).padding(.vertical, 6)
                    }
                    if let close {
                        Button(action: close) {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(theme.fg.opacity(0.6))
                                .padding(.leading, 6).padding(.trailing, 12).padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Close")
                    }
                }
                .background(Capsule().fill(theme.bg))
                .overlay(Capsule().strokeBorder(theme.fg.opacity(0.22), lineWidth: 1))
                .tint(theme.fg)
                .foregroundStyle(theme.fg)
            }
            .padding(.bottom, -3)
        }
        .transition(.opacity)
    }
}
