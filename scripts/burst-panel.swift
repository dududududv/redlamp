// B126. Frozen assistant picks, in capture order, on two independent events.
// Compile with StackTestSupport.swift and the test build of RedlampLibrary.
import Foundation
import RedlampDocument
@testable import RedlampLibrary

@main enum BurstPanel {
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileReadNoSuchFile) }
        let root = URL(filePath: CommandLine.arguments[1])
        let scheduler = WorkScheduler(canRunBackground: { true })
        let races = [
            (2, [7531, 7533, 7534]), (2, [8087, 8088, 8102]), (3, [8450, 8452, 8456]),
            (4, [8484, 8492, 8506, 8511]), (1, [8625, 8627, 8642]), (2, [8645, 8657, 8666]),
            (2, [8894, 8898, 8900, 8901, 8915]), (3, [8950, 8957, 8958]), (1, [8969, 8980, 8985, 8987, 8994]),
        ]
        let portraits = [(6, Array(2192 ... 2197)), (2, Array(2198 ... 2201)), (2, Array(2202 ... 2206))]
        for (folder, groups) in [("2026/2026-03-15", races), ("2024/2024-02-18", portraits)] {
            var input = StackLibrary()
            var gold = [[Int64]](), measures = [Int64: PhotoSharpness]()
            for (_, numbers) in groups {
                var ids = [Int64]()
                for n in numbers {
                    let name = n < 3000 ? "PS5_\(n).RW2" : "7M50\(n)\(n >= 8894 ? "-2" : "").ARW"
                    let url = root.appending(path: folder).appending(path: name)
                    guard let meta = PhotoMetadataReader.read(url: url), let date = meta.captured,
                          let shutter = meta.shutter else { throw CocoaError(.fileReadCorruptFile) }
                    let id = input.add(name, folder: 1, at: date.timeIntervalSince1970, shutter: shutter)
                    ids.append(id)
                    measures[id] = try await SharpnessReader.measure(url, imageSize: nil, scheduler: scheduler)
                }
                gold.append(ids)
            }
            let detected = input.find().photos(.burst)
            guard detected.count == gold.count, Set(detected) == Set(gold) else { print(
                "Group mismatch",
                detected,
                gold,
            ); throw CocoaError(.fileReadCorruptFile) }
            let frames = input.photos.map { SoftFrames.Frame(photos: [$0.id], sharpness: measures[$0.id]) }
            let result = SoftFrames.judge(
                frames,
                bursts: detected.map { $0.map { Int($0 - 1) }},
                moments: [],
                mode: .runsOnly,
            )
            var first = 0, two = 0, soft = 0, skipped = 0
            for (index, ids) in gold.enumerated() {
                let pick = groups[index].0
                let reference = ids[pick - 1]
                let winner = ids.firstIndex { result.verdict(of: $0) == .proposed }.map { $0 + 1 }
                let ranked = ids.filter { result.entry(of: $0)?.relative != nil }
                    .sorted { (result.entry(of: $0)?.relative ?? 0) > (result.entry(of: $1)?.relative ?? 0) }
                if winner == pick {
                    first += 1
                }
                if winner == nil {
                    skipped += 1
                }
                if ranked.prefix(2).contains(reference) {
                    two += 1
                }
                if result.verdict(of: reference) == .soft {
                    soft += 1
                }
                print(index + 1, pick, winner ?? 0, ids.map { Int((result.entry(of: $0)?.relative ?? -1) * 100) })
            }
            print(
                folder,
                frames.count,
                "first",
                first,
                "of",
                groups.count,
                "top two",
                two,
                "soft",
                soft,
                "skipped",
                skipped,
            )
        }
    }
}
