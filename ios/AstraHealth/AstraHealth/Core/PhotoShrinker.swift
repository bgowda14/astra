import UIKit

/// Makes a photo small enough to send: at most 1568 points on the long side
/// (the models gain little from more) and under about 1 MB.
enum PhotoShrinker {
    static let maxBytes = 1_000_000
    static let maxSide: CGFloat = 1568

    static func jpeg(from image: UIImage) async -> Data? {
        await Task.detached(priority: .userInitiated) { shrink(image) }.value
    }

    static func shrink(_ image: UIImage) -> Data? {
        var side = maxSide
        while side > 300 {
            let small = resized(image, maxSide: side)
            for quality in [0.8, 0.6, 0.4] {
                if let data = small.jpegData(compressionQuality: quality), data.count <= maxBytes { return data }
            }
            side *= 0.75
        }
        return nil
    }

    /// Keeps the shape of the photo; never enlarges it.
    private static func resized(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let scale = min(1, maxSide / max(image.size.width, image.size.height, 1))
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
