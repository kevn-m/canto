import UIKit
import XCTest
@testable import Canto

final class CardArtResolverTests: XCTestCase {
    private let aPhoto = UIImage()
    private let aSprite = UIImage()

    func test_mixed_prefersPhotoThenSpriteThenPlaceholder() {
        assertCase(CardArtResolver.resolve(mode: .mixed, photo: aPhoto, sprite: aSprite), isPhoto: true)
        assertCase(CardArtResolver.resolve(mode: .mixed, photo: nil, sprite: aSprite), isSprite: true)
        assertCase(CardArtResolver.resolve(mode: .mixed, photo: nil, sprite: nil), isPlaceholder: true)
    }

    func test_sprites_ignoresPhotoFallsBackToPlaceholder() {
        assertCase(CardArtResolver.resolve(mode: .sprites, photo: aPhoto, sprite: aSprite), isSprite: true)
        assertCase(CardArtResolver.resolve(mode: .sprites, photo: aPhoto, sprite: nil), isPlaceholder: true)
    }

    func test_photos_ignoresSpriteFallsBackToPlaceholder() {
        assertCase(CardArtResolver.resolve(mode: .photos, photo: aPhoto, sprite: aSprite), isPhoto: true)
        assertCase(CardArtResolver.resolve(mode: .photos, photo: nil, sprite: aSprite), isPlaceholder: true)
    }

    // Plain never draws art, even when both a photo and a sprite exist -
    // it's the one mode that guarantees every card looks identical.
    func test_plain_alwaysNoneRegardlessOfAvailableAssets() {
        assertCase(CardArtResolver.resolve(mode: .plain, photo: aPhoto, sprite: aSprite), isNone: true)
        assertCase(CardArtResolver.resolve(mode: .plain, photo: nil, sprite: nil), isNone: true)
    }

    private func assertCase(
        _ art: CardArt, isPhoto: Bool = false, isSprite: Bool = false,
        isPlaceholder: Bool = false, isNone: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        switch art {
        case .photo: XCTAssertTrue(isPhoto, "expected .photo", file: file, line: line)
        case .sprite: XCTAssertTrue(isSprite, "expected .sprite", file: file, line: line)
        case .placeholder: XCTAssertTrue(isPlaceholder, "expected .placeholder", file: file, line: line)
        case .none: XCTAssertTrue(isNone, "expected .none", file: file, line: line)
        }
    }
}
