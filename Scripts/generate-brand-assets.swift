import AppKit

// Render the checked-in Mediaflow artwork at the sizes required by Icon Composer and tvOS.
let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let app = repo.appendingPathComponent("Mediaflow")
let shared = app.appendingPathComponent("Assets.xcassets")
let television = shared.appendingPathComponent("App Icon & Top Shelf Image.brandassets")
let mobileIcon = app.appendingPathComponent("Platforms/iOS/Branding.xcassets/MediaflowAppIcon.appiconset/MediaflowAppIcon.png")

func readArtwork(_ relativePath: String) throws -> NSImage {
    let url = shared.appendingPathComponent(relativePath)
    guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else {
        throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
    }
    return image
}

func draw(_ image: NSImage, fitting size: CGSize, centeredAt center: CGPoint, opacity: CGFloat = 1) {
    let scale = min(size.width / image.size.width, size.height / image.size.height)
    let width = image.size.width * scale
    let height = image.size.height * scale
    let rect = CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: opacity)
}

func writePNG(
    _ destination: URL,
    width: Int,
    height: Int,
    background: CGColor? = nil,
    drawContents: (CGRect) -> Void = { _ in }
) throws {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let alpha: CGImageAlphaInfo = background == nil ? .premultipliedLast : .noneSkipLast
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace, bitmapInfo: alpha.rawValue) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: destination])
    }
    let canvas = CGRect(x: 0, y: 0, width: width, height: height)
    if let background {
        context.setFillColor(background)
        context.fill(canvas)
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    NSGraphicsContext.current?.imageInterpolation = .high
    drawContents(canvas)
    NSGraphicsContext.restoreGraphicsState()

    guard let image = context.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: destination])
    }
    try data.write(to: destination, options: .atomic)
}

let symbol = try readArtwork("MediaflowSymbol.imageset/mediaflow-ugol-symbol.svg")
let horizontal = try readArtwork("MediaflowHorizontalLogo.imageset/mediaflow-ugol-horizontal.svg")
let iconData = try Data(contentsOf: mobileIcon)
guard let paper = NSBitmapImageRep(data: iconData)?.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB) else {
    throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: mobileIcon])
}

let macMotif = app.appendingPathComponent("Platforms/macOS/MediaflowAppIcon.icon/Assets/motif.png")
try writePNG(macMotif, width: 1024, height: 1024) { canvas in
    draw(symbol, fitting: CGSize(width: 746, height: 630), centeredAt: CGPoint(x: canvas.midX, y: canvas.midY))
}

let iconSizes = [
    ("App Icon.imagestack", "icon@1x.png", 400, 240),
    ("App Icon.imagestack", "icon@2x.png", 800, 480),
    ("App Icon - App Store.imagestack", "icon.png", 1280, 768),
]
for (stack, filename, width, height) in iconSizes {
    let layers = television.appendingPathComponent(stack)
    let back = layers.appendingPathComponent("Back.imagestacklayer/Content.imageset/\(filename)")
    let middle = layers.appendingPathComponent("Middle.imagestacklayer/Content.imageset/\(filename)")
    let front = layers.appendingPathComponent("Front.imagestacklayer/Content.imageset/\(filename)")
    try writePNG(back, width: width, height: height, background: paper.cgColor)
    try writePNG(middle, width: width, height: height) { canvas in
        let size = CGSize(width: canvas.width * 0.61, height: canvas.height * 0.72)
        draw(symbol, fitting: size, centeredAt: CGPoint(x: canvas.midX, y: canvas.midY - canvas.height * 0.02), opacity: 0.16)
    }
    try writePNG(front, width: width, height: height) { canvas in
        let size = CGSize(width: canvas.width * 0.61, height: canvas.height * 0.72)
        draw(symbol, fitting: size, centeredAt: CGPoint(x: canvas.midX, y: canvas.midY))
    }
}

let banners = [
    (television.appendingPathComponent("Top Shelf Image.imageset/topshelf@1x.png"), 1920, 720),
    (television.appendingPathComponent("Top Shelf Image.imageset/topshelf@2x.png"), 3840, 1440),
    (television.appendingPathComponent("Top Shelf Image Wide.imageset/topshelf-wide@1x.png"), 2320, 720),
    (television.appendingPathComponent("Top Shelf Image Wide.imageset/topshelf-wide@2x.png"), 4640, 1440),
    (repo.appendingPathComponent(".github/social-preview.png"), 1280, 640),
]
for (destination, width, height) in banners {
    try writePNG(destination, width: width, height: height, background: paper.cgColor) { canvas in
        let size = CGSize(width: canvas.width * 0.55, height: canvas.height * 0.50)
        draw(horizontal, fitting: size, centeredAt: CGPoint(x: canvas.midX, y: canvas.midY))
    }
}
