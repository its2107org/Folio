import Foundation

/// A check of the reading assistant on real books, run on a test machine with "-FolioAITest".
/// It reads Documents/aitest-plan.json, for example:
///   {"engine": "onDevice", "items": [{"file": "SelfTest/book.epub", "chapter": "Tower of Babylon", "at": 0.6,
///     "recap": true, "lookup": ["Hillalum"], "questions": ["Why are they building the tower?"]}]}
/// and writes every answer, with timings and the text just before the reading point, to Documents/aitest.json.
@MainActor
enum AITest {
    static var isRunning: Bool { ProcessInfo.processInfo.arguments.contains("-FolioAITest") }
    private static var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private static var results: [[String: Any]] = []
    private static var report: [String: Any] = [:]

    static func prepare() {
        UserDefaults.standard.set(true, forKey: "welcomed")
        AssistantSettings.prepareNotes = false
        Task { await run() }
    }

    private static func write() {
        report["results"] = results
        if let d = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: docs.appendingPathComponent("aitest.json"))
        }
    }

    private static func run() async {
        report["stage"] = "running"
        report["localModel"] = LocalModel.isAvailable ? "available" : LocalModel.unavailableReason
        report["claudeKey"] = KeyStore.hasKey
        report["online"] = NetworkWatch.shared.online
        write()
        guard let data = try? Data(contentsOf: docs.appendingPathComponent("aitest-plan.json")),
              let plan = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            report["stage"] = "done"; report["error"] = "no aitest-plan.json"; write(); return
        }
        AssistantSettings.choice = AssistantChoice(rawValue: plan["engine"] as? String ?? "") ?? .onDevice
        report["engine"] = AssistantSettings.choice.rawValue
        let library = Library.shared
        for item in plan["items"] as? [[String: Any]] ?? [] {
            let url = docs.appendingPathComponent(item["file"] as? String ?? "")
            let added = await library.importFiles([url], allowSameTitle: true)
            guard let record = added.first ?? library.books.first(where: { $0.title == url.deletingPathExtension().lastPathComponent }),
                  let pub = library.publication(record.id) else {
                results.append(["file": url.lastPathComponent, "error": "couldn't open"]); write(); continue
            }
            let order = pub.spine.indices.filter { pub.spine[$0].linear }
            let want = (item["chapter"] as? String ?? "").lowercased()
            let chapter = order.first { (pub.chapterTitle(for: $0) ?? "").lowercased().contains(want) } ?? order[order.count / 2]
            let at = item["at"] as? Double ?? 0.5
            let point = ReadingPoint(bookID: record.id, title: record.title, author: record.author, publication: pub,
                                     readingOrder: order, chapter: chapter, fractionThroughChapter: at)
            var asks: [AskContext] = []
            if item["recap"] as? Bool ?? true { asks.append(AskContext(term: "", mode: .recap)) }
            for t in item["lookup"] as? [String] ?? [] { asks.append(AskContext(term: t, mode: .lookup)) }
            for q in item["questions"] as? [String] ?? [] { asks.append(AskContext(term: q, mode: .question)) }
            for ask in asks {
                let session = AskSession()
                let start = Date()
                session.run(ask, point: point)
                var waited = 0.0
                try? await Task.sleep(for: .milliseconds(300))
                while session.working && waited < 900 {
                    try? await Task.sleep(for: .milliseconds(500)); waited += 0.5
                }
                results.append([
                    "book": record.title, "chapter": pub.chapterTitle(for: chapter) ?? "\(chapter)", "at": at,
                    "mode": "\(ask.mode)", "term": ask.term,
                    "answeredBy": session.engineLabel, "seconds": Int(Date().timeIntervalSince(start)),
                    "answer": session.text, "error": session.error ?? "",
                    "readerStoppedAt": String(point.currentChapterSoFar.suffix(600))
                ])
                write()
            }
        }
        report["stage"] = "done"
        write()
    }
}
