import SwiftUI

struct BookInfoSheet: View {
    let record: BookRecord
    @Environment(\.dismiss) private var dismiss
    @State private var library = Library.shared

    var body: some View {
        let state = library.state(record.id)
        NavigationStack {
            List {
                Section {
                    HStack(alignment: .top, spacing: 16) {
                        CoverView(record: record, large: true).frame(width: 100)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.title).font(.headline)
                            if !record.author.isEmpty { Text(record.author).foregroundStyle(.secondary) }
                            if let s = library.publication(record.id)?.summary, !s.isEmpty {
                                Text(HTMLText.plainText(fromHTML: s)).font(.footnote).foregroundStyle(.secondary).lineLimit(6).padding(.top, 4)
                            }
                        }
                    }
                    .listRowBackground(Color.clear)
                }
                Section("Progress") {
                    row("Read", "\(Int((state.progress * 100).rounded()))%")
                    if let m = library.minutesLeft(record.id) { row("Time left", Pace.format(minutes: m)) }
                    if state.totalSeconds > 60 { row("Time spent", Pace.format(minutes: state.totalSeconds / 60)) }
                    if !record.isAudio { row("Your pace in this book", "\(Int(library.wordsPerMinute(record.id).rounded())) words a minute") }
                    if let f = record.finishedAt { row("Finished", f.formatted(date: .abbreviated, time: .omitted)) }
                }
                Section("Book") {
                    row("Type", record.format.label)
                    if record.totalWords > 0 { row("Length", "\(record.totalWords.formatted()) words") }
                    if let d = record.duration { row("Length", Pace.format(minutes: d / 60)) }
                    if record.fileSize > 0 { row("File size", ByteCountFormatter.string(fromByteCount: record.fileSize, countStyle: .file)) }
                    row("Added", record.addedAt.formatted(date: .abbreviated, time: .omitted))
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label, value: value)
    }
}
