import Foundation

/// Decodes a merge's photos at most two at a time, each under its own autorelease pool. Every RAW decoder in flight
/// holds its own working surfaces, so decoding a whole selection at once (a bracketed panorama is a dozen RAWs) costs
/// far more memory than it saves in time.
enum DecodeQueue {
    static let width = 2

    static func forEach(_ count: Int, body: (Int) -> Void) {
        let workers = min(width, count)
        guard workers > 0 else { return }
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            for index in stride(from: worker, to: count, by: workers) {
                autoreleasepool { body(index) }
            }
        }
    }
}
