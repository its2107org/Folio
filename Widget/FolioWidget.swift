import SwiftUI
import WidgetKit

@main
struct FolioWidgets: WidgetBundle {
    var body: some Widget {
        NowReadingWidget()
    }
}

struct ReadingEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct ReadingProvider: TimelineProvider {
    func placeholder(in context: Context) -> ReadingEntry { ReadingEntry(date: .now, snapshot: .sample) }

    func getSnapshot(in context: Context, completion: @escaping (ReadingEntry) -> Void) {
        let s = WidgetSnapshot.load()
        completion(ReadingEntry(date: .now, snapshot: (s?.current == nil && context.isPreview) ? .sample : (s ?? WidgetSnapshot())))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ReadingEntry>) -> Void) {
        let entry = ReadingEntry(date: .now, snapshot: WidgetSnapshot.load() ?? WidgetSnapshot())
        completion(Timeline(entries: [entry], policy: .after(.now.addingTimeInterval(60 * 60))))
    }
}

struct NowReadingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NowReading", provider: ReadingProvider()) { entry in
            NowReadingView(entry: entry)
        }
        .configurationDisplayName("Now reading")
        .description("Your current book, how far you are, and the time left.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct NowReadingView: View {
    let entry: ReadingEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if let book = entry.snapshot.current {
                switch family {
                case .accessoryCircular: circular(book)
                case .accessoryRectangular: rectangular(book)
                case .accessoryInline: Text("\(book.title) · \(Int(book.progress * 100))%")
                case .systemMedium: medium(book)
                default: small(book)
                }
            } else {
                empty
            }
        }
        .widgetURL(URL(string: entry.snapshot.current.map { "folio://open/\($0.id)" } ?? "folio://library"))
        .containerBackground(for: .widget) { Color(.systemBackground) }
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: "book.closed").font(.title2)
            Text("Add a book in Folio").font(.caption).multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
    }

    private func timeLine(_ book: WidgetBook) -> String {
        if let m = book.minutesLeft { return TimeText.short(m) + " left" }
        return "\(Int(book.progress * 100))%"
    }

    private func circular(_ book: WidgetBook) -> some View {
        Gauge(value: book.progress) {
            Image(systemName: book.isAudio ? "headphones" : "book")
        } currentValueLabel: {
            Text("\(Int(book.progress * 100))")
        }
        .gaugeStyle(.accessoryCircularCapacity)
    }

    private func rectangular(_ book: WidgetBook) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(book.title).font(.headline).lineLimit(1).widgetAccentable()
            ProgressView(value: book.progress)
            Text(timeLine(book)).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func small(_ book: WidgetBook) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                MiniCover(book: book).frame(width: 46, height: 68)
                Spacer()
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: 4)
                    Circle().trim(from: 0, to: book.progress).stroke(.tint, style: StrokeStyle(lineWidth: 4, lineCap: .round)).rotationEffect(.degrees(-90))
                    Text("\(Int(book.progress * 100))").font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
                .frame(width: 34, height: 34)
            }
            Spacer(minLength: 0)
            Text(book.title).font(.subheadline.weight(.semibold)).lineLimit(2)
            Text(timeLine(book)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func medium(_ book: WidgetBook) -> some View {
        HStack(spacing: 14) {
            MiniCover(book: book).frame(width: 78, height: 116)
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title).font(.headline).lineLimit(2)
                Text(book.author).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                if let ch = book.chapterTitle, let m = book.minutesLeftInChapter {
                    Text("\(TimeText.short(m)) left in \(ch)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                ProgressView(value: book.progress)
                HStack {
                    Text("\(Int(book.progress * 100))%")
                    Spacer()
                    Text(timeLine(book))
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

struct MiniCover: View {
    let book: WidgetBook

    var body: some View {
        if let data = book.cover, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else {
            let (bg, fg) = CoverPalette.pair(for: book.title)
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color(hex: bg))
                Text(book.title).font(.system(size: 9, weight: .semibold, design: .serif))
                    .foregroundStyle(Color(hex: fg)).multilineTextAlignment(.center).padding(4).minimumScaleFactor(0.6)
            }
        }
    }
}
