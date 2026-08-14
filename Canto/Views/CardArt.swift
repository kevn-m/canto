import SwiftUI

// The user-facing setting for what fills a card's art slot. The English
// word beside it never changes - see card-display-modes brief.
enum CardArtMode: String, CaseIterable {
    case mixed, sprites, photos, plain

    var label: String {
        switch self {
        case .mixed: return "Mixed"
        case .sprites: return "Sprites"
        case .photos: return "Photos"
        case .plain: return "Plain"
        }
    }

    // One-line meaning shown under the label in the settings picker.
    var detail: String {
        switch self {
        case .mixed: return "Your photo if you've added one, else the sprite"
        case .sprites: return "Sprite art only"
        case .photos: return "Only photos you've added"
        case .plain: return "No art — just the words"
        }
    }
}

// What a card face draws in its art slot, once a mode has picked between
// the loaded photo/sprite.
enum CardArt {
    case photo(UIImage)
    case sprite(UIImage)
    case placeholder
    case none
}

enum CardArtResolver {
    // Pure: callers load the photo (CardPhotos.load) and sprite
    // (SpriteArt.cardImage) the way each view already does, and just hand
    // the results in.
    static func resolve(mode: CardArtMode, photo: UIImage?, sprite: UIImage?) -> CardArt {
        switch mode {
        case .mixed:
            if let photo { return .photo(photo) }
            if let sprite { return .sprite(sprite) }
            return .placeholder
        case .sprites:
            if let sprite { return .sprite(sprite) }
            return .placeholder
        case .photos:
            if let photo { return .photo(photo) }
            return .placeholder
        case .plain:
            return .none
        }
    }
}

// An empty art tile in the card-frame style, for a mode/asset combo with
// nothing to draw. Same footprint as the art it stands in for, so a
// sprite-less card still reads as designed, not broken.
struct CardArtPlaceholder: View {
    var size: CGFloat
    var cornerRadius: CGFloat = 16

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(GameTheme.navy.opacity(0.08))
            .frame(width: size, height: size)
    }
}
