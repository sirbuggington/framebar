import Foundation

/// Zooms around the controls involved in an action, including quick clicks on separate targets.
enum FollowClickMotion {
    private struct Shot {
        let start: Double
        let end: Double
        let focus: CGPoint
        let zoom: CGFloat
    }

    static func appendKeys(clicks: [RecordingClick], zoom: CGFloat, duration: Double,
                           emit: (Double, CGFloat, CGPoint) -> Void) throws {
        var previous: Shot?
        var index = 0
        while index < clicks.count {
            try Task.checkCancellation()
            let first = clicks[index]
            var end = first.time
            var left = first.x, right = first.x, top = first.y, bottom = first.y
            index += 1
            while index < clicks.count, clicks[index].time - end < 0.25 {
                let click = clicks[index]
                end = click.time
                left = min(left, click.x); right = max(right, click.x)
                top = min(top, click.y); bottom = max(bottom, click.y)
                index += 1
            }
            let span = max(right - left, bottom - top)
            let magnification = span > 0 ? max(1, min(zoom, 0.80 / span)) : zoom
            let half = 0.5 / magnification
            func center(_ midpoint: Double) -> CGFloat { min(1 - half, max(half, midpoint)) }
            var focus = CGPoint(x: center((left + right) / 2), y: center((top + bottom) / 2))
            if let previous, first.time - previous.end <= 2.3,
               max(abs(left - previous.focus.x), abs(right - previous.focus.x)) * magnification < 0.18,
               max(abs(top - previous.focus.y), abs(bottom - previous.focus.y)) * magnification < 0.16 {
                focus = previous.focus
            }
            let next = Shot(start: first.time, end: end, focus: focus, zoom: magnification)
            if let previous {
                let gap = next.start - previous.end
                let fade = eased((gap - 1.45) / 1.45)
                let middleZoom = previous.zoom + (1 - previous.zoom) * fade
                let half = 0.5 / middleZoom
                let startFocus = middleZoom <= 1 ? next.focus : CGPoint(
                    x: min(1 - half, max(half, previous.focus.x)),
                    y: min(1 - half, max(half, previous.focus.y)))
                let distance = hypot(next.focus.x - startFocus.x, next.focus.y - startFocus.y)
                let travel = middleZoom <= 1 ? 0.38 : min(0.75, 0.30 + 0.57 * distance)
                var travelStart = max(previous.end, next.start - travel)
                if fade > 0 {
                    let halfGap = gap / 2
                    let release = min(0.54, halfGap * 0.65)
                    let start = previous.end + min(0.95, halfGap - release)
                    let releaseEnd = start + release
                    ramp(start, releaseEnd, previous.zoom, middleZoom, previous.focus, previous.focus)
                    travelStart = max(travelStart, releaseEnd)
                }
                ramp(travelStart, next.start, middleZoom, next.zoom, startFocus, next.focus)
            } else {
                ramp(max(0, first.time - 0.38), first.time, 1, next.zoom, next.focus, next.focus)
            }
            emit(end, next.zoom, next.focus)
            previous = next
        }
        if let previous {
            ramp(previous.end + 0.95, previous.end + 1.49, previous.zoom, 1, previous.focus, previous.focus)
        }

        func ramp(_ start: Double, _ end: Double, _ from: CGFloat, _ to: CGFloat, _ p: CGPoint, _ q: CGPoint) {
            guard start <= duration else { return }
            if end <= start { emit(start, to, q); return }
            emit(start, from, p)
            if from == to && p == q { return }
            for step in 1...8 {
                let time = min(duration, start + (end - start) * Double(step) / 8)
                let s = eased((time - start) / (end - start))
                let zoom = from + (to - from) * s
                // Interpolate screen positions so a target framed at both ends stays in view during a pan and zoom.
                let weight = to * s / zoom
                emit(time, zoom, CGPoint(x: p.x + (q.x - p.x) * weight, y: p.y + (q.y - p.y) * weight))
                if time >= duration { break }
            }
        }
    }

    private static func eased(_ fraction: Double) -> Double {
        let t = max(0, min(1, fraction))
        return t * t * t * (10 + t * (-15 + t * 6))
    }
}
