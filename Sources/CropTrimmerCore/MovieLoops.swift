import Foundation

/// A queue entry with its own temporal, crop, and encoding settings, and its own color
/// (a `LoopPalette` index) that marks it in the queue and on the timeline.
public struct MovieLoop: Identifiable, Equatable, Sendable {
    public let id: UUID
    public fileprivate(set) var settings: EditSettings
    public fileprivate(set) var colorIndex: Int
    public var start: Double { settings.start }
    public var end: Double { settings.end }
    public var duration: Double { end - start }

    fileprivate init(start: Double, end: Double, settings: EditSettings, colorIndex: Int) {
        id = UUID(); self.settings = settings; self.colorIndex = colorIndex
        self.settings.start = start; self.settings.end = end
    }
    /// The same edit under a new identity and color.
    fileprivate init(copying loop: MovieLoop, colorIndex: Int) {
        self.init(start: loop.start, end: loop.end, settings: loop.settings, colorIndex: colorIndex)
    }
    fileprivate mutating func setRange(start: Double, end: Double) {
        settings.start = start; settings.end = end
    }
}

/// Owns any number of independent ranges — none at all for a freshly opened movie — and keeps
/// every range inside the source.
public struct MovieLoops: Equatable, Sendable {
    public private(set) var ranges: [MovieLoop] = []
    public private(set) var selectedID: UUID?
    public let sourceDuration: Double
    public var selected: MovieLoop? { ranges.first { $0.id == selectedID } }

    /// `colorIndex` is the first loop's color; nil picks one at random. Pass `withFirstLoop: false`
    /// for the bare movie the editor opens with, whose first loop comes from `add(length:at:)`.
    public init(sourceDuration: Double = 0, defaultLength: Double = 5, settings: EditSettings = EditSettings(), colorIndex: Int? = nil, withFirstLoop: Bool = true) {
        self.sourceDuration = sourceDuration.isFinite && sourceDuration > 0 ? sourceDuration : 0
        if self.sourceDuration > 0, withFirstLoop {
            let color = colorIndex.flatMap { LoopPalette.isValid($0) ? $0 : nil } ?? LoopPalette.randomIndex(avoiding: [])
            let first = MovieLoop(start: 0, end: Self.length(defaultLength, within: self.sourceDuration), settings: settings, colorIndex: color)
            ranges = [first]; selectedID = first.id
        }
    }

    /// Recolors one loop; invalid palette indexes and unknown loops are refused.
    @discardableResult public mutating func setColor(_ id: UUID, to colorIndex: Int) -> Bool {
        guard LoopPalette.isValid(colorIndex), let index = ranges.firstIndex(where: { $0.id == id }) else { return false }
        ranges[index].colorIndex = colorIndex
        return true
    }

    @discardableResult public mutating func select(_ id: UUID) -> Bool {
        guard ranges.contains(where: { $0.id == id }) else { return false }
        selectedID = id
        return true
    }

    /// The first loop starts at `playhead`, shortened to fit when the playhead is near the end.
    /// Every later loop starts at the selected loop's out point (B), so pressing + repeatedly chains loops
    /// end to end. Whatever remains after B — a full length or a fraction of a second — is the new
    /// loop's range, running to the end of the movie when less than a full length is left. Only when
    /// the selected loop already ends at the movie's end (nothing beyond float dust remains) does it
    /// fall back to an unused spot; overlap is allowed and remains editable. The new loop's color is
    /// `colorIndex`, or a random one whose hue no other loop uses.
    ///
    /// `below` names a loop to chain from instead of the selected one; the new loop then goes directly
    /// under it in the queue rather than at the end.
    @discardableResult public mutating func add(length requestedLength: Double, at playhead: Double = 0, settings: EditSettings = EditSettings(), colorIndex: Int? = nil, below anchorID: UUID? = nil) -> Bool {
        guard sourceDuration > 0 else { return false }
        let anchorIndex = anchorID.flatMap { id in ranges.firstIndex { $0.id == id } }
        guard anchorID == nil || anchorIndex != nil else { return false }
        let anchor = anchorIndex.map { ranges[$0] } ?? selected
        let destination = anchorIndex.map { $0 + 1 } ?? ranges.count
        let length = Self.length(requestedLength, within: sourceDuration)
        let color = colorIndex.flatMap { LoopPalette.isValid($0) ? $0 : nil } ?? LoopPalette.randomIndex(avoiding: ranges.map(\.colorIndex))
        if ranges.isEmpty {
            let latestStart = max(0, sourceDuration - Self.minimumLength)
            let start = min(max(0, playhead.isNaN ? 0 : playhead), latestStart)
            let loop = MovieLoop(start: start, end: min(start + length, sourceDuration), settings: settings, colorIndex: color)
            ranges = [loop]; selectedID = loop.id
            return true
        }
        if let out = anchor?.end, sourceDuration - out > 0.001 {
            let loop = MovieLoop(start: out, end: min(out + length, sourceDuration), settings: anchor?.settings ?? EditSettings(), colorIndex: color)
            ranges.insert(loop, at: destination); selectedID = loop.id
            return true
        }
        let latestStart = sourceDuration - length
        var start = min(anchor?.end ?? 0, latestStart)
        if ranges.contains(where: { abs($0.start - start) < 0.001 && abs($0.duration - length) < 0.001 }), latestStart > 0 {
            let points = ([0, latestStart] + ranges.map(\.start).filter { $0 <= latestStart }).sorted()
            let gaps = zip(points, points.dropFirst()).map { ($0, $1) }
            if let widest = gaps.max(by: { $0.1 - $0.0 < $1.1 - $1.0 }) {
                start = (widest.0 + widest.1) / 2
            }
        }
        let loop = MovieLoop(start: start, end: start + length, settings: anchor?.settings ?? EditSettings(), colorIndex: color)
        ranges.insert(loop, at: destination); selectedID = loop.id
        return true
    }

    /// Puts a copy of a loop, range and every setting included, directly under it and selects the copy.
    @discardableResult public mutating func duplicate(_ id: UUID, colorIndex: Int? = nil) -> Bool {
        guard let index = ranges.firstIndex(where: { $0.id == id }) else { return false }
        let color = colorIndex.flatMap { LoopPalette.isValid($0) ? $0 : nil } ?? LoopPalette.randomIndex(avoiding: ranges.map(\.colorIndex))
        let copy = MovieLoop(copying: ranges[index], colorIndex: color)
        ranges.insert(copy, at: index + 1); selectedID = copy.id
        return true
    }

    /// Moves a loop to `index` in the queue, which is the order the sequence plays and exports in.
    /// The index is clamped; the selection stays on the same loop. False when nothing moved.
    @discardableResult public mutating func reorder(_ id: UUID, to index: Int) -> Bool {
        guard let current = ranges.firstIndex(where: { $0.id == id }) else { return false }
        let destination = max(0, min(index, ranges.count - 1))
        guard destination != current else { return false }
        ranges.insert(ranges.remove(at: current), at: destination)
        return true
    }

    /// Removes any loop, the last one included. Removing the selected loop selects its neighbour,
    /// or nothing when none is left; removing another loop leaves the selection alone.
    @discardableResult public mutating func remove(_ id: UUID) -> Bool {
        guard let index = ranges.firstIndex(where: { $0.id == id }) else { return false }
        ranges.remove(at: index)
        if selectedID == id { selectedID = ranges.isEmpty ? nil : ranges[min(index, ranges.count - 1)].id }
        return true
    }

    @discardableResult public mutating func removeSelected() -> Bool {
        guard let selectedID else { return false }
        return remove(selectedID)
    }

    @discardableResult public mutating func updateSelected(start: Double, end: Double) -> Bool {
        guard start.isFinite, end.isFinite, start >= 0, end > start, end <= sourceDuration,
              let index = ranges.firstIndex(where: { $0.id == selectedID }) else { return false }
        ranges[index].setRange(start: start, end: end)
        return true
    }

    @discardableResult public mutating func updateSelected(settings: EditSettings) -> Bool {
        guard updateSelected(start: settings.start, end: settings.end),
              let index = ranges.firstIndex(where: { $0.id == selectedID }) else { return false }
        ranges[index].settings = settings
        return true
    }

    @discardableResult public mutating func update(id: UUID, settings: EditSettings) -> Bool {
        guard settings.start.isFinite, settings.end.isFinite, settings.start >= 0,
              settings.end > settings.start, settings.end <= sourceDuration,
              let index = ranges.firstIndex(where: { $0.id == id }) else { return false }
        ranges[index].settings = settings
        return true
    }

    /// The shortest a loop gets when it is pushed against the end of the movie.
    public static let minimumLength = 0.1

    /// The drag's original range is used on every update, preventing cumulative drift. A loop pushed
    /// past the end of the movie keeps its start and runs to the end, shortening instead of stopping;
    /// dragging it back restores the original length.
    @discardableResult public mutating func move(_ id: UUID, originalStart: Double, originalEnd: Double, by delta: Double) -> Bool {
        guard originalStart.isFinite, originalEnd.isFinite, delta.isFinite,
              originalStart >= 0, originalEnd > originalStart, originalEnd <= sourceDuration,
              let index = ranges.firstIndex(where: { $0.id == id }) else { return false }
        let duration = originalEnd - originalStart
        let latestStart = max(0, sourceDuration - min(duration, Self.minimumLength))
        let start = min(max(0, originalStart + delta), latestStart)
        ranges[index].setRange(start: start, end: min(start + duration, sourceDuration))
        selectedID = id
        return true
    }

    /// Times a dragged loop sticks to, Adobe-style: every other loop's A and B, the playhead, and
    /// the movie's two ends. Sorted and de-duplicated; a loop never snaps to its own edges, which
    /// would pin it where it started.
    public func snapTargets(excluding id: UUID, playhead: Double) -> [Double] {
        var targets: [Double] = [0, sourceDuration]
        for loop in ranges where loop.id != id { targets.append(loop.start); targets.append(loop.end) }
        if playhead.isFinite, playhead > 0, playhead < sourceDuration { targets.append(playhead) }
        return targets.sorted().reduce(into: []) { result, value in
            if result.last.map({ abs(value - $0) > 0.000001 }) ?? true { result.append(value) }
        }
    }

    /// Slides a dragged range so whichever edge is nearest a target lands exactly on it, keeping the
    /// range's length. Returns nil when no edge is within `tolerance`, so the drag is left untouched.
    public static func snap(start: Double, end: Double, targets: [Double], tolerance: Double) -> (start: Double, end: Double, guide: Double)? {
        guard tolerance > 0, start.isFinite, end.isFinite else { return nil }
        var best: (distance: Double, shift: Double, guide: Double)?
        for target in targets {
            for edge in [start, end] {
                let distance = abs(target - edge)
                guard distance <= tolerance, distance < (best?.distance ?? .infinity) else { continue }
                best = (distance, target - edge, target)
            }
        }
        guard let best else { return nil }
        return (start + best.shift, end + best.shift, best.guide)
    }

    /// `move` with snapping. `moved` says whether the loop actually moved — a rejected move and a
    /// move that simply found nothing to stick to are different answers, and only the first should
    /// stop a caller. `guide` is the time to draw a snap guide at. Snapping happens before the
    /// end-of-movie clamp, so a loop pushed against the end still shortens rather than sticking.
    @discardableResult public mutating func move(_ id: UUID, originalStart: Double, originalEnd: Double, by delta: Double, snappingTo targets: [Double], tolerance: Double) -> (moved: Bool, guide: Double?) {
        guard delta.isFinite, originalStart.isFinite, originalEnd.isFinite else { return (false, nil) }
        let snapped = Self.snap(start: originalStart + delta, end: originalEnd + delta, targets: targets, tolerance: tolerance)
        let effectiveDelta = snapped.map { $0.start - originalStart } ?? delta
        guard move(id, originalStart: originalStart, originalEnd: originalEnd, by: effectiveDelta) else { return (false, nil) }
        // A snap the clamp then overrode is not a snap; only report a guide the loop actually reached.
        guard let guide = snapped?.guide, let moved = ranges.first(where: { $0.id == id }),
              min(abs(moved.start - guide), abs(moved.end - guide)) < 0.000001 else { return (true, nil) }
        return (true, guide)
    }

    @discardableResult public mutating func resizeSelected(to requestedLength: Double) -> Bool {
        guard let current = selected else { return false }
        let length = Self.length(requestedLength, within: sourceDuration)
        let start = min(current.start, sourceDuration - length)
        return updateSelected(start: start, end: start + length)
    }

    private static func length(_ requested: Double, within source: Double) -> Double {
        min(source, requested.isFinite && requested > 0 ? requested : 5)
    }
}
