// B031. Freeze the visual labels before measuring. No files are written.
import Foundation
import RedlampDocument
@testable import RedlampLibrary

@main
enum BurstCheck {
    static let labels: [(Int, Int, Int)] = [
        (3523, 3, 3525), (3572, 3, 3572), (3680, 3, 3682), (3688, 3, 3689),
        (3895, 5, 3899), (3965, 3, 3967), (3997, 4, 3997), (4050, 5, 4052),
        (4096, 6, 4099), (4196, 5, 4198), (4211, 3, 4213), (5578, 4, 5581),
        (5795, 3, 5797), (6285, 3, 6285), (7281, 3, 7282), (7341, 3, 7341),
        // Separately labelled holdout. Do not tune the measure on these.
        (3428, 4, 3429), (3432, 6, 3435), (3438, 2, 3438), (3550, 3, 3552), (3564, 4, 3567),
        (3650, 3, 3651), (3661, 3, 3663), (3722, 3, 3722), (3812, 3, 3814),
    ]
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileReadNoSuchFile) }
        let root = URL(filePath: CommandLine.arguments[1])
        var input = StackLibrary()
        var gold = [[Int64]](), expected = [Int64](), measures = [Int64: PhotoSharpness]()
        var baseline = [Int64: PhotoSharpness]()
        let scheduler = WorkScheduler(canRunBackground: { true })
        for (base, count, pick) in labels {
            var ids = [Int64]()
            for n in base ..< (base + count) {
                let name = String(format: "7M5%05d.ARW", n)
                let day = n < 4563 ? 13 : 14
                let url = root.appending(path: "2026-03-\(day)/\(name)")
                guard let meta = PhotoMetadataReader.read(url: url), let date = meta.captured,
                      let shutter = meta.shutter, meta.model != nil else { throw CocoaError(.fileReadCorruptFile) }
                let id = input.add(name, folder: Int64(day), at: date.timeIntervalSince1970, shutter: shutter)
                ids.append(id)
                measures[id] = try await SharpnessReader.measure(url, imageSize: nil, scheduler: scheduler)
                guard let preview = await LargestPreview.open(url, scheduler: scheduler),
                      let points = AFPointReader.read(url, imageSize: nil),
                      let box = SharpnessMeasure.region(
                          around: points.areas,
                          width: preview.width,
                          height: preview.height,
                      ),
                      let native = preview.region(box) else { throw CocoaError(.fileReadCorruptFile) }
                baseline[id] = PhotoSharpness(focus: .afPoint, score: SharpnessMeasure.score(native))
                if n == pick {
                    expected.append(id)
                }
            }
            gold.append(ids)
        }
        let stacks = input.find()
        let detected = stacks.photos(.burst)
        for (version, measures) in [("v1", baseline), ("current", measures)] {
            print(version)
            let frames = input.photos.map { SoftFrames.Frame(photos: [$0.id], sharpness: measures[$0.id]) }
            let verdicts = SoftFrames.judge(
                frames,
                bursts: detected.map { $0.map { Int($0 - 1) }},
                moments: [],
                mode: .runsOnly,
            )
            var hits = 0, holdout = 0, topTwo = 0
            print(
                "frames",
                frames.count,
                "af",
                measures.values.filter { $0.focus == .afPoint }.count,
                "groups",
                detected.count,
                "missing",
                Set(gold).subtracting(detected).count,
                "extra",
                Set(detected).subtracting(gold).count,
            )
            for (index, ids) in gold.enumerated() {
                let picks = ids.filter { verdicts.verdict(of: $0) == .proposed }
                if picks == [expected[index]], detected.contains(ids) {
                    hits += 1
                    if index >= 16 {
                        holdout += 1
                    }
                }
                let ranked = ids.sorted { (measures[$0]?.score ?? 0) > (measures[$1]?.score ?? 0) }
                if ranked.prefix(2).contains(expected[index]) {
                    topTwo += 1
                }
                print(
                    labels[index].0,
                    labels[index].2,
                    picks.map { labels[index].0 + Int($0 - ids[0]) },
                    ids.map { Int((verdicts.entry(of: $0)?.relative ?? 0) * 100) },
                )
            }
            print("reference marked soft", expected.filter { verdicts.verdict(of: $0) == .soft }.count)
            print("exact hits", hits, "of", gold.count, "holdout", holdout, "of", gold.count - 16, "top two", topTwo)
        }
    }
}
