// Rasterize a single PDF page in the host's restricted renderer process.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 4, let index = Int(args[1]), index > 0 else { exit(2) }
let input = URL(fileURLWithPath: args[2])
let output = URL(fileURLWithPath: args[3])
guard let document = CGPDFDocument(input as CFURL), !document.isEncrypted,
    document.numberOfPages > 0 else { exit(3) }
if index > document.numberOfPages {
    print(document.numberOfPages)
    exit(4)
}
guard let page = document.page(at: index) else { exit(3) }
let box = page.getBoxRect(.mediaBox)
guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0,
    box.width <= 20000, box.height <= 20000 else { exit(3) }
let rotated = abs(page.rotationAngle % 180) == 90
let (width, height) = rotated ? (box.height, box.width) : (box.width, box.height)
let scale = min(1.0, 1200 / max(width, height))
let pixelsWide = max(1, Int(ceil(width * scale)))
let pixelsHigh = max(1, Int(ceil(height * scale)))
guard let context = CGContext(data: nil, width: pixelsWide, height: pixelsHigh,
    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { exit(3) }
let target = CGRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh)
context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
context.fill(target)
context.concatenate(page.getDrawingTransform(.mediaBox, rect: target, rotate: 0, preserveAspectRatio: true))
context.drawPDFPage(page)
guard let image = context.makeImage(),
    let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else { exit(3) }
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { exit(3) }
print(document.numberOfPages)
