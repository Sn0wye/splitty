import Testing
import UIKit
@testable import Splitty

/// Avatars are decoded off the main thread at the size they are drawn, rather than on the
/// first frame that shows them at the size they were uploaded.
struct AvatarDecodingTests {
    private func jpeg(width: Int, height: Int) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            for row in 0..<16 {
                UIColor(hue: CGFloat(row) / 16, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: row * height / 16, width: width, height: height / 16))
            }
        }
        return try #require(image.jpegData(compressionQuality: 0.9))
    }

    @Test func aLargeAvatarIsDecodedAtTheLargestDrawnSize() throws {
        let image = try #require(AvatarImageCache.decodedForDisplay(try jpeg(width: 1024, height: 768)))
        let cgImage = try #require(image.cgImage)
        #expect(max(cgImage.width, cgImage.height) == AvatarImageCache.maxPixelSize)
        // Aspect kept: 1024x768 is 4:3.
        #expect(cgImage.height == AvatarImageCache.maxPixelSize * 3 / 4)
    }

    @Test func unreadableDataIsNil() {
        #expect(AvatarImageCache.decodedForDisplay(Data("not an image".utf8)) == nil)
    }
}
