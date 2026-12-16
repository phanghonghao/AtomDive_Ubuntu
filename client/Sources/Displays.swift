import AppKit

// Both rectangles use a top-left origin. Bounds are global desktop points;
// picture is the exact pixel region in the H.264 frame, excluding the border.
struct DisplayLayout: Equatable {
    struct Tile: Equatable {
        let id: CGDirectDisplayID
        let bounds: CGRect
        let picture: CGRect

        var metadata: [String: Any] {
            func edges(_ r: CGRect) -> [Int] { [Int(r.minX), Int(r.minY), Int(r.maxX), Int(r.maxY)] }
            return ["id": String(id), "bounds": edges(bounds), "picture": edges(picture)]
        }
    }

    let tiles: [Tile]
    let size: CGSize
    var active: Tile { tiles[0] }

    private static func fit(_ size: CGSize, in box: CGSize) -> CGSize {
        let ratio = min(1, box.width / size.width, box.height / size.height)
        // Avoid any downstream YUV420 trimming that would invalidate the projection.
        func even(_ value: CGFloat) -> CGFloat { 2 * floor(value * ratio / 2) }
        return CGSize(width: even(size.width), height: even(size.height))
    }

    static func streamSize(_ bounds: CGRect) -> CGSize {
        fit(bounds.size, in: CGSize(width: 1024, height: 1024))
    }

    init?(active id: CGDirectDisplayID, bounds: [CGDirectDisplayID: CGRect]) {
        guard let main = bounds[id], bounds.values.allSatisfy({ !$0.isEmpty && !$0.isInfinite && !$0.isNull }) else {
            return nil
        }
        let others = bounds.keys.filter { $0 != id }.sorted()
        if others.isEmpty {
            size = Self.streamSize(main)
            tiles = [Tile(id: id, bounds: main, picture: CGRect(origin: .zero, size: size))]
        } else {
            let border: CGFloat = 4, gutter: CGFloat = 8, column: CGFloat = 192
            let mainSize = Self.fit(main.size, in: CGSize(width: 1024 - 2 * border - gutter - column,
                                                          height: 1024 - 2 * border))
            size = CGSize(width: mainSize.width + 2 * border + gutter + column, height: mainSize.height + 2 * border)
            var views = [Tile(id: id, bounds: main,
                              picture: CGRect(origin: CGPoint(x: border, y: border), size: mainSize))]
            let cell = CGSize(width: column, height: (size.height + gutter) / CGFloat(others.count) - gutter)
            var y: CGFloat = 0
            for other in others {
                guard let rect = bounds[other] else { return nil }
                let thumb = Self.fit(rect.size, in: cell)
                guard thumb.width > 0, thumb.height > 0 else { return nil }
                let x = size.width - column + (column - thumb.width) / 2
                views.append(Tile(id: other, bounds: rect, picture: CGRect(origin: CGPoint(x: x, y: y), size: thumb)))
                y += thumb.height + gutter
            }
            tiles = views
        }
        guard min(size.width, size.height) >= 16, !active.picture.isEmpty else { return nil }
    }

    func composite(_ images: [CGDirectDisplayID: CGImage], stale: Set<CGDirectDisplayID> = []) -> CGImage? {
        guard !stale.contains(active.id), images[active.id] != nil else { return nil }
        if tiles.count == 1, let image = images[active.id],
           image.width == Int(size.width), image.height == Int(size.height) { return image }
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 0.08, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        for tile in tiles {
            // CGContext has a bottom-left origin; CGImage cropping uses the top left.
            var destination = tile.picture
            destination.origin.y = size.height - destination.maxY
            guard let image = images[tile.id], !stale.contains(tile.id) else {
                context.setFillColor(CGColor(gray: 0.35, alpha: 1))
                context.fill(destination)
                continue
            }
            if tiles.count > 1 && tile.id == active.id {
                context.setFillColor(CGColor(red: 0.97, green: 0.12, blue: 0.16, alpha: 1))
                context.fill(destination.insetBy(dx: -4, dy: -4))
            }
            context.draw(image, in: destination)
        }
        return context.makeImage()
    }
}
