import AppKit
import Vision

/// One consistent, packed RGBA representation, independent of the source stride.
/// The capture queue owns the context and all readers of its immutable pixels.
nonisolated final class ScrollFrame {
    let width: Int
    let height: Int
    let context: CGContext
    let pixels: UnsafeMutablePointer<UInt8>
    let space: CGColorSpace

    init?(_ image: CGImage, space: CGColorSpace? = nil) {
        width = image.width
        height = image.height
        guard width >= 16, height >= 32, width <= 32768, height <= 32768 else { return nil }
        self.space = space ?? (image.colorSpace?.model == .rgb ? image.colorSpace : nil)
            ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: self.space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = ctx.data else { return nil }
        context = ctx
        pixels = bytes.assumingMemoryBound(to: UInt8.self)
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    @inline(__always)
    func difference(_ x: Int, _ y: Int, _ other: ScrollFrame, _ ox: Int, _ oy: Int) -> Int {
        let a = pixels + (y * width + x) * 4
        let b = other.pixels + (oy * other.width + ox) * 4
        return abs(Int(a[0]) - Int(b[0])) + abs(Int(a[1]) - Int(b[1])) + abs(Int(a[2]) - Int(b[2]))
    }

    // Ignore a narrow scrollbar rail and isolated animated tiles when settling.
    var contentWidth: Int { width - min(36, width / 12) }
    func stable(comparedTo other: ScrollFrame) -> Bool {
        guard width == other.width, height == other.height else { return false }
        var tiles = [Int](repeating: 0, count: 64)
        for j in 0..<32 {
            let y = j * height / 32
            for i in 0..<32 {
                let x = i * contentWidth / 32
                if difference(x, y, other, x, y) > 6 { tiles[(j / 4) * 8 + i / 4] += 1 }
            }
        }
        let changed = tiles.reduce(0, +)
        return changed <= 10 || (changed <= 96 && tiles.filter { $0 > 0 }.count <= 6)
    }

    // Fixed headers and footers have stationary rows, even when the body moves.
    private func fixedRows(_ other: ScrollFrame, bottom: Bool) -> Int {
        var moving = 0
        for i in 0..<(height / 4) {
            let y = bottom ? height - i - 1 : i
            var hits = 0
            for x in stride(from: 0, to: contentWidth, by: max(1, contentWidth / 96)) {
                if difference(x, y, other, x, y) > 10 { hits += 1 }
            }
            moving = hits >= 2 ? moving + 1 : 0
            if moving == 2 { return i - 1 }
        }
        return height / 4
    }

    private func visionShift(_ next: ScrollFrame, body: Range<Int>) -> Int? {
        let crop = CGRect(x: 0, y: body.lowerBound, width: contentWidth, height: body.count)
        guard crop.width >= 50, crop.height >= 50,
              let a = context.makeImage()?.cropping(to: crop),
              let b = next.context.makeImage()?.cropping(to: crop) else { return nil }
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: a)
        try? VNImageRequestHandler(cgImage: b).perform([request])
        guard let result = request.results?.first as? VNImageTranslationAlignmentObservation else { return nil }
        let shift = result.alignmentTransform.ty
        guard shift.isFinite, abs(shift) < CGFloat(height) else { return nil }
        return Int(shift.rounded())
    }

    // Independent translation votes recover tiny and reverse scrolls and slides
    // on which Vision locks onto a stationary object. Skip repeated blank rows.
    private func fingerprint(_ y: Int) -> UInt64 {
        var hash: UInt64 = 1469598103934665603
        for i in 1...16 {
            let p = pixels + (y * width + i * contentWidth / 17) * 4
            hash = (hash ^ UInt64(p[0]) ^ (UInt64(p[1]) << 8) ^ (UInt64(p[2]) << 16)) &* 1099511628211
        }
        return hash
    }

    private func rowVotes(_ next: ScrollFrame, body: Range<Int>) -> [(key: Int, value: Int)] {
        var locations: [UInt64: Int] = [:]
        for y in body {
            let key = fingerprint(y)
            locations[key] = locations[key] == nil ? y : -1
        }
        var votes: [Int: Int] = [:]
        for y in body {
            if let old = locations[next.fingerprint(y)], old >= 0 {
                votes[old - y, default: 0] += 1
            }
        }
        return Array(votes.filter { $0.value >= 2 }.sorted { $0.value > $1.value }.prefix(4))
    }

    /// Compare several vertical strips over the full shared body. A localized
    /// animation may spoil one strip, but cannot justify moving the whole page.
    private func score(_ next: ScrollFrame, shift: Int, rows: Range<Int>) -> Double? {
        var error = [Int](repeating: 0, count: 5)
        var baseline = error
        var count = 0
        for y in stride(from: rows.lowerBound, to: rows.upperBound, by: max(1, rows.count / 120)) {
            for i in 0..<60 {
                let x = (2 * i + 1) * contentWidth / 120
                let band = i / 12
                error[band] += min(120, difference(x, y + shift, next, x, y))
                baseline[band] += min(120, difference(x, y, next, x, y))
                count += 1
            }
        }
        let worst = error.indices.max { error[$0] < error[$1] } ?? 0
        let residual = error.reduce(0, +) - error[worst]
        let signal = baseline.reduce(0, +) - baseline[worst]
        guard signal > 24, residual * 10 < signal * 7, residual < count * 10 else { return nil }
        return Double(residual) / Double(count)
    }

    func match(_ next: ScrollFrame, expected: Int, reuseAlignment: Bool = false) -> Int? {
        guard width == next.width, height == next.height else { return nil }
        let body = fixedRows(next, bottom: false)..<(height - fixedRows(next, bottom: true))
        let votes = rowVotes(next, body: body)
        // Once registered, a large majority of unique row votes plus an exact
        // multi-band check can avoid a full Vision request on each scroll.
        if reuseAlignment, let vote = votes.first, vote.key != 0,
           vote.value > body.count / 2 {
            let rows = (body.lowerBound + max(0, -vote.key))..<(body.upperBound - max(0, vote.key))
            if score(next, shift: vote.key, rows: rows) == 0 { return vote.key }
        }
        if votes.first?.key == 0, stable(comparedTo: next) { return nil }
        let estimate = visionShift(next, body: body)
        var candidates = Set(votes.map(\.key))
        for seed in [estimate, expected].compactMap({ $0 }) {
            for delta in -3...3 { candidates.insert(seed + delta) }
        }
        var matches: [(shift: Int, error: Double)] = []
        for shift in candidates where shift != 0 && body.count - abs(shift) >= max(12, body.count / 5) {
            let rows = (body.lowerBound + max(0, -shift))..<(body.upperBound - max(0, shift))
            if let error = score(next, shift: shift, rows: rows) { matches.append((shift, error)) }
        }
        matches.sort { $0.error < $1.error }
        guard let best = matches.first else { return nil }
        let tied = matches.filter { $0.error <= best.error + 0.001 }
        if tied.count == 1 { return best.shift }
        if let vote = votes.first?.key, tied.contains(where: { $0.shift == vote }) { return vote }
        if expected != 0, tied.contains(where: { $0.shift == expected }) { return expected }
        return nil
    }

    /// A scrollbar thumb moves down while page pixels move up. Only remove a
    /// thumb when several adjacent columns agree on a uniform stationary rail
    /// with a single, equal-length, downward-moving run. Leave uncertain edges
    /// (including overlay scrollbars over pictures) untouched.
    func scrollbarTrack(_ next: ScrollFrame) -> Range<Int>? {
        func thumb(_ frame: ScrollFrame, _ x: Int, _ background: UInt32) -> Range<Int>? {
            var first = -1
            var end = -1
            for y in 0..<height {
                let pixel = UnsafeRawPointer(frame.pixels + (y * width + x) * 4).loadUnaligned(as: UInt32.self)
                if pixel == background { continue }
                if first < 0 { first = y }
                else if end != y { return nil }
                end = y + 1
                if end - first > height / 2 { return nil }
            }
            return end - first >= 8 ? first..<end : nil
        }
        var start = width
        var end = width
        var travel = 0
        for x in stride(from: width - 1, through: contentWidth, by: -1) {
            let background = UnsafeRawPointer(next.pixels + x * 4).loadUnaligned(as: UInt32.self)
            guard let old = thumb(self, x, background), let new = thumb(next, x, background),
                  old.count == new.count, new.lowerBound > old.lowerBound,
                  travel == 0 || new.lowerBound - old.lowerBound == travel else {
                if start < width { break }
                continue
            }
            if start == width { end = x + 1 }
            travel = new.lowerBound - old.lowerBound
            start = x
        }
        return end - start >= 3 && end - start <= 28 ? start..<end : nil
    }

    /// Pick a cut in the *shared* body. Penalize mismatches and edges in both
    /// directions. A solid horizontal divider has zero horizontal gradient.
    func seam(_ next: ScrollFrame, shift: Int) -> Int? {
        let top = max(2, fixedRows(next, bottom: false))
        let end = height - shift - max(2, fixedRows(next, bottom: true))
        guard end > top + 4 else { return nil }
        let mid = (top + end) / 2
        var best = Int.max
        var cut = mid
        for y in max(top, mid - 100)..<min(end, mid + 101) {
            var cost = abs(mid - y)
            for x in stride(from: 1, to: contentWidth - 1, by: max(1, contentWidth / 256)) {
                let old = y + shift
                cost += 8 * difference(x, old, next, x, y)
                cost += difference(x, old - 1, self, x, old)
                cost += next.difference(x, y - 1, next, x, y)
                cost += next.difference(x - 1, y, next, x + 1, y)
                if cost >= best { break }
            }
            if cost < best { cut = y; best = cost }
        }
        return cut
    }
}

/// Positions are measured in original pixels relative to the first viewport.
/// Reversing changes the tracking frame, never the already captured extent.
nonisolated final class ScrollCanvas {
    private var tracking: ScrollFrame?
    private var frontier: ScrollFrame?
    private var position = 0
    private var extent = 0
    private var strips: [Data] = []
    private var rail: Range<Int>?
    private(set) var height = 0
    private(set) var preview: CGImage?
    private var miniature = Data()
    private var previewStep = 1
    private let maxBytes = 512 * 1024 * 1024

    func add(_ next: ScrollFrame, expected: Int) -> ScrollCapturer.FrameOutcome {
        let stride = next.width * 4
        var cut = 0
        var origin = 0
        if let tracking, let frontier {
            guard next.width == tracking.width, next.height == tracking.height else { return .unmatched }
            guard let delta = tracking.match(next, expected: expected, reuseAlignment: extent > 0) else {
                return tracking.stable(comparedTo: next) ? .noNewContent : .unmatched
            }
            origin = position + delta
            if origin <= extent {
                self.tracking = next
                position = origin
                return .revisited
            }
            let advance = origin - extent
            if tracking !== frontier && frontier.match(next, expected: advance) != advance { return .unmatched }
            guard let row = frontier.seam(next, shift: advance) else { return .unmatched }
            cut = row
        }
        let newHeight = origin + next.height
        guard newHeight <= maxBytes / stride else { return .atFrameLimit }
        let keep = origin + cut
        guard keep <= height else { return .unmatched }
        var trim = (height - keep) * stride
        while trim > 0 {
            var last = strips.removeLast()
            let amount = min(trim, last.count)
            if amount < last.count {
                last.removeLast(amount)
                strips.append(last)
            }
            trim -= amount
        }
        var refresh = keep
        if rail == nil, let frontier, let track = frontier.scrollbarTrack(next) {
            rail = track
            refresh = 0
            for index in strips.indices { clearThumb(&strips[index], stride: stride, track: track, source: next) }
        }
        var strip = Data(bytes: next.pixels + cut * stride, count: (next.height - cut) * stride)
        if let rail {
            // Overlay scrollers can disappear. Do not paint over content if
            // the previously detected track is no longer present.
            let visible = rail.allSatisfy { x in
                var matches = 0
                for y in 0..<16 where next.difference(x, y * next.height / 16, next, x, 0) == 0 {
                    matches += 1
                }
                return matches >= 8
            }
            if visible { clearThumb(&strip, stride: stride, track: rail, source: next) }
        }
        strips.append(strip)
        position = origin
        extent = origin
        height = newHeight
        tracking = next
        frontier = next
        updatePreview(next, keep: refresh)
        return .appended
    }

    private func clearThumb(_ strip: inout Data, stride: Int, track: Range<Int>, source: ScrollFrame) {
        let background = source.pixels + track.lowerBound * 4
        strip.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            for row in 0..<(bytes.count / stride) {
                memcpy(base + row * stride + track.lowerBound * 4, background, track.count * 4)
            }
        }
    }

    private func updatePreview(_ frame: ScrollFrame, keep: Int) {
        let step = max(1, (frame.width + 239) / 240, (height + 799) / 800)
        let width = (frame.width + step - 1) / step
        let rows = (height + step - 1) / step
        let first = step == previewStep ? (keep + step - 1) / step : 0
        previewStep = step
        miniature.count = rows * width * 4
        miniature.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            var start = 0
            for strip in strips {
                let end = start + strip.count / (frame.width * 4)
                defer { start = end }
                if end <= first * step { continue }
                strip.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    for y in max(first, (start + step - 1) / step)..<((end + step - 1) / step) {
                        for x in 0..<width {
                            let offset = ((y * step - start) * frame.width + x * step) * 4
                            dst.storeBytes(of: src.loadUnaligned(fromByteOffset: offset, as: UInt32.self),
                                           toByteOffset: (y * width + x) * 4, as: UInt32.self)
                        }
                    }
                }
            }
        }
        if let provider = CGDataProvider(data: miniature as CFData) {
            preview = image(provider, width: width, height: rows, space: frame.space)
        }
    }

    private func image(_ provider: CGDataProvider, width: Int, height: Int, space: CGColorSpace) -> CGImage? {
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    func output() -> CGImage? {
        guard let frontier else { return nil }
        let count = height * frontier.width * 4
        guard let storage = malloc(count) else { return nil }
        var destination = storage
        for strip in strips {
            strip.copyBytes(to: destination.assumingMemoryBound(to: UInt8.self), count: strip.count)
            destination += strip.count
        }
        guard let provider = CGDataProvider(dataInfo: nil, data: storage, size: count, releaseData: { _, bytes, _ in
            free(UnsafeMutableRawPointer(mutating: bytes))
        }) else {
            free(storage)
            return nil
        }
        return image(provider, width: frontier.width, height: height, space: frontier.space)
    }
}
