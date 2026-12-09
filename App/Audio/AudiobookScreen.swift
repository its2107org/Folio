import SwiftUI
import AVKit

struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.prioritizesVideoDevices = false
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct AudiobookScreen: View {
    let record: BookRecord
    @State private var player = AudioPlayer.shared
    @State private var scrubbing: Double?
    @State private var showChapters = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 22) {
            HStack {
                Button { dismiss() } label: { Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 44, height: 44) }
                Spacer()
                Button { showChapters = true } label: { Image(systemName: "list.bullet").font(.title3).frame(width: 44, height: 44) }
            }
            .padding(.horizontal, 8)

            CoverView(record: record, large: true)
                .frame(maxWidth: 320, maxHeight: 320)
                .shadow(color: .black.opacity(0.25), radius: 24, y: 12)
                .padding(.horizontal, 30)

            VStack(spacing: 4) {
                Text(record.title).font(.title3.weight(.semibold)).multilineTextAlignment(.center).lineLimit(2)
                // The chapter name, unless it just repeats the book's name (single-file audiobooks); then the author.
                let chapter = player.chapterTitle
                let sub = chapter.isEmpty || chapter.caseInsensitiveCompare(record.title) == .orderedSame || Importer.cleanTitle(chapter) == record.title ? record.author : chapter
                if !sub.isEmpty {
                    Text(sub).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 24)

            VStack(spacing: 6) {
                Slider(value: Binding(get: { scrubbing ?? player.time }, set: { scrubbing = $0 }), in: 0...max(1, player.duration),
                       onEditingChanged: { editing in
                    if !editing, let t = scrubbing { player.seek(to: t); scrubbing = nil }
                })
                HStack {
                    Text(clock(scrubbing ?? player.time))
                    Spacer()
                    Text("-" + clock((player.duration - (scrubbing ?? player.time)) / player.rate))
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28)

            HStack(spacing: 44) {
                Button { player.skip(-15) } label: { Image(systemName: "gobackward.15").font(.system(size: 30)) }
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 44))
                        .frame(width: 70, height: 70)
                        .contentTransition(.symbolEffect(.replace))
                }
                Button { player.skip(30) } label: { Image(systemName: "goforward.30").font(.system(size: 30)) }
            }
            .foregroundStyle(.primary)

            HStack(spacing: 30) {
                Menu {
                    ForEach([0.8, 1.0, 1.1, 1.25, 1.4, 1.5, 1.75, 2.0, 2.5, 3.0], id: \.self) { r in
                        Button { player.rate = r } label: { if player.rate == r { Label(speed(r), systemImage: "checkmark") } else { Text(speed(r)) } }
                    }
                } label: { Text(speed(player.rate)).font(.subheadline.weight(.semibold)).frame(minWidth: 50) }
                Menu {
                    Button("Off") { player.setSleep(minutes: nil) }
                    Button("End of chapter") { player.setSleep(minutes: nil); player.sleepAtChapterEnd = true }
                    ForEach([10, 15, 30, 45, 60], id: \.self) { m in Button("\(m) minutes") { player.setSleep(minutes: m) } }
                } label: {
                    Image(systemName: player.sleepEndsAt != nil || player.sleepAtChapterEnd ? "moon.zzz.fill" : "moon.zzz").font(.title3)
                }
                RoutePicker().frame(width: 30, height: 30)
            }
            .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .onAppear { player.load(record) }
        .sheet(isPresented: $showChapters) {
            NavigationStack {
                List(Array((player.manifest?.chapters ?? []).enumerated()), id: \.offset) { i, c in
                    Button {
                        player.goToChapter(i)
                        showChapters = false
                    } label: {
                        HStack {
                            Text(c.title).foregroundStyle(i == player.chapterIndex ? Color.accentColor : .primary)
                            Spacer()
                            Text(clock(c.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                .navigationTitle("Chapters").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { showChapters = false } } }
            }
        }
    }

    private func speed(_ r: Double) -> String {
        r == r.rounded() ? "\(Int(r))×" : String(format: "%g×", r)
    }

    private func clock(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t % 3600 / 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}
