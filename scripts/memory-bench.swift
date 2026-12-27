import Darwin
import Foundation
import RedlampEngine
import RedlampEngineAPI
import RedlampServices

@main
struct Bench {
    static func main() async throws {
        setbuf(stdout, nil)
        let args = CommandLine.arguments
        let rounds = Int(args[1])!
        let idle = Int(args[2])!
        let urls = args.dropFirst(3).map { URL(fileURLWithPath: $0).standardizedFileURL }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(200))
        timer.setEventHandler { sample() }
        timer.resume()
        defer { timer.cancel() }
        let engine = try RedlampEngine(decoder: DecodeServiceClient())
        for round in 1 ... rounds {
            var times = [Double]()
            for (index, url) in urls.enumerated() {
                let start = ProcessInfo.processInfo.systemUptime
                let neighbors = [index, index + 1, index - 1, index + 2].filter { urls.indices.contains($0) }
                engine.prefetch(neighbors.map { urls[$0] })
                let info = try await engine.open(url)
                var recipe = EditRecipe()
                recipe[.exposure] = Double(index % 10) * 0.05
                var request = StillRequest(recipe: recipe, maxLongEdge: 2048)
                request.source = url
                let image = try await engine.renderStill(request)
                let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
                times.append(ms)
                print("render", round, index + 1, info.pixelSize.width, info.pixelSize.height, image.width, ms)
                if (index + 1).isMultiple(of: 100) || index + 1 == urls.count {
                    let sorted = times.sorted()
                    print("group", round, index + 1, "p95_ms", sorted[Int(ceil(0.95 * Double(sorted.count))) - 1])
                    times.removeAll(keepingCapacity: true)
                    sample()
                }
            }
            for second in 0 ... idle {
                if second != 0 {
                    try await Task.sleep(for: .seconds(1))
                }
                if [0, 5, 30, 120, idle].contains(second) {
                    print("idle", round, second)
                    sample()
                }
            }
        }
        withExtendedLifetime(engine) {}
    }
}
