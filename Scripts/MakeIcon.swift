import Foundation

func lengthBytes(_ length: Int) -> Data {
    var value = UInt32(length).bigEndian
    return withUnsafeBytes(of: &value) { Data($0) }
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let variants = [
    ("icp4", "16x16"), ("icp5", "32x32"), ("ic07", "128x128"),
    ("ic08", "256x256"), ("ic09", "512x512"), ("ic10", "512x512@2x"),
    ("ic11", "16x16@2x"), ("ic12", "32x32@2x"),
    ("ic13", "128x128@2x"), ("ic14", "256x256@2x"),
]
var chunks = Data()
for (type, name) in variants {
    let png = try Data(contentsOf: folder.appendingPathComponent("icon_\(name).png"))
    chunks.append(contentsOf: type.utf8)
    chunks.append(lengthBytes(png.count + 8))
    chunks.append(png)
}
var icns = Data("icns".utf8)
icns.append(lengthBytes(chunks.count + 8))
icns.append(chunks)
try icns.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
