import CoreGraphics

/// Geometry of the remote picture's content rect within a view. The host preview and the client
/// **share these pure functions**, so where we draw (displayLayer.frame) and where clicks land
/// (normalized mapping) use identical geometry; otherwise clicks would be offset.
///
/// Coordinates: the view uses AppKit's default **bottom-left origin, y up** (not flipped).
enum ContentLayout {
    /// Computes the video content rect (view coordinates, bottom-left origin).
    /// - letterbox (fillHeight=false): aspect-fit inside bounds, possibly with black bars (same as AVMakeRect).
    /// - fill height (fillHeight=true): aspect-scale so the **height fills** bounds; width follows
    ///   and overflows both sides of bounds when too wide. `panX` (0…maxPanX) is the horizontal
    ///   pan: pushes the content left to reveal more of the right side; rect minX = bounds.minX - panX.
    static func rect(videoSize: CGSize, bounds: CGRect, fillHeight: Bool, panX: CGFloat) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let aspect = videoSize.width / videoSize.height

        if !fillHeight {
            // letterbox: same as AVMakeRect(aspectRatio:insideRect:), centered.
            let boundsAspect = bounds.width / bounds.height
            var w = bounds.width, h = bounds.height
            if aspect > boundsAspect { h = bounds.width / aspect } else { w = bounds.height * aspect }
            return CGRect(x: bounds.minX + (bounds.width - w) / 2,
                          y: bounds.minY + (bounds.height - h) / 2, width: w, height: h)
        }

        // Fill height: height = bounds.height, width proportional.
        let h = bounds.height
        let w = h * aspect
        if w <= bounds.width {
            // No overflow (picture narrower than the window) → center horizontally, no pan.
            return CGRect(x: bounds.minX + (bounds.width - w) / 2, y: bounds.minY, width: w, height: h)
        }
        let maxPan = w - bounds.width
        let clampedPan = min(max(0, panX), maxPan)
        return CGRect(x: bounds.minX - clampedPan, y: bounds.minY, width: w, height: h)
    }

    /// Maximum pan (how far the content width exceeds bounds); ≤0 means no pan needed or possible.
    static func maxPanX(videoSize: CGSize, bounds: CGRect, fillHeight: Bool) -> CGFloat {
        guard fillHeight, videoSize.width > 0, videoSize.height > 0, bounds.height > 0 else { return 0 }
        let w = bounds.height * (videoSize.width / videoSize.height)
        return max(0, w - bounds.width)
    }

    /// Point in the view → normalized `(nx, ny)` (both 0…1, **top-left origin**: ny=0 is the
    /// content top, ny=1 the bottom); nil if the point is outside the content rect. `content` comes
    /// from `rect(...)` above. The view has a bottom-left origin, so ny is flipped:
    /// `(content.maxY - p.y)/height` maps the content's top edge to ny=0.
    static func normalize(point p: CGPoint, content: CGRect) -> (nx: Double, ny: Double)? {
        guard content.width > 0, content.height > 0 else { return nil }
        let nx = Double((p.x - content.minX) / content.width)
        let ny = Double((content.maxY - p.y) / content.height)
        guard (0.0...1.0).contains(nx), (0.0...1.0).contains(ny) else { return nil }
        return (nx, ny)
    }
}
