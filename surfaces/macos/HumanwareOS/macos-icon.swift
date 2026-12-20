// Draws the macOS shape of an app icon from the instance's one square picture:
// the picture clipped to a rounded square of 824 pixels (corner radius 185),
// centered on a transparent 1,024-pixel canvas, which is Apple's macOS icon grid.
// Usage: swift macos-icon.swift <square source PNG> <output PNG>
import CoreGraphics
import Foundation
import ImageIO

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: macos-icon.swift <square source PNG> <output PNG>\n".utf8))
    exit(2)
}
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}
guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: arguments[1]) as CFURL, nil),
      let picture = CGImageSourceCreateImageAtIndex(source, 0, nil)
else { fail("\(arguments[1]) is not a readable image") }
guard picture.width == picture.height else { fail("\(arguments[1]) is \(picture.width)x\(picture.height); the icon source must be square") }

let canvas = 1024.0
let body = 824.0
let radius = 185.0
guard let context = CGContext(
    data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { fail("cannot create a drawing context") }
let bounds = CGRect(x: (canvas - body) / 2, y: (canvas - body) / 2, width: body, height: body)
context.interpolationQuality = .high
context.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
context.clip()
context.draw(picture, in: bounds)

guard let image = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: arguments[2]) as CFURL, "public.png" as CFString, 1, nil)
else { fail("cannot write \(arguments[2])") }
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fail("cannot write \(arguments[2])") }
