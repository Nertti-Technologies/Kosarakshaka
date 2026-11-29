// Draws the icon's foreground letter "K" in white on a transparent canvas.
// The letterform is our own geometry, not a font: system fonts are licensed
// for interface mock-ups only, and any other font would bring its own terms.
//
//   swift scripts/icon/letter.swift <out.png> [size]
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 2 else { FileHandle.standardError.write("usage: letter.swift <out.png> [size]\n".data(using: .utf8)!); exit(2) }
let size = args.count >= 3 ? Int(args[2])! : 1024
let s = CGFloat(size)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
// Work in a unit square with y pointing down, like the artwork.
ctx.translateBy(x: 0, y: s)
ctx.scaleBy(x: s, y: -s)
ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))

// Cap height and baseline: the letter sits in the optical centre of the icon.
let top: CGFloat = 0.255, bottom: CGFloat = 0.745
let stemLeft: CGFloat = 0.315, stemWidth: CGFloat = 0.112
// The stem.
ctx.fill(CGRect(x: stemLeft, y: top, width: stemWidth, height: bottom - top))
// The arm and the leg are thick strokes cut flat at the cap height and the
// baseline, so their ends line up with the stem's.
ctx.saveGState()
ctx.clip(to: CGRect(x: stemLeft, y: top, width: 1, height: bottom - top))
ctx.setLineCap(.butt)
ctx.setLineWidth(0.108)
ctx.move(to: CGPoint(x: stemLeft + stemWidth * 0.55, y: 0.585))
ctx.addLine(to: CGPoint(x: 0.745, y: 0.185))
ctx.strokePath()
ctx.setLineWidth(0.116)
ctx.move(to: CGPoint(x: 0.468, y: 0.455))
ctx.addLine(to: CGPoint(x: 0.760, y: 0.815))
ctx.strokePath()
ctx.restoreGState()

let url = URL(fileURLWithPath: args[1])
let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
print("wrote \(url.path) (\(size)×\(size))")
