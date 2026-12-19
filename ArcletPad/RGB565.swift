import Foundation

enum KodeckVideo {
    static let width = 320
    static let height = 240
    static let byteCount = width * height * 2

    static func rgba(_ rgb565: Data) -> Data? {
        guard rgb565.count == byteCount else { return nil }
        var rgba = Data(count: width * height * 4)
        rgb565.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            rgba.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                for i in 0..<(width * height) {
                    let p = UInt16(src[i * 2]) | (UInt16(src[i * 2 + 1]) << 8)
                    let r = UInt8((p >> 11) & 31), g = UInt8((p >> 5) & 63), b = UInt8(p & 31)
                    dst[i * 4] = (r << 3) | (r >> 2)
                    dst[i * 4 + 1] = (g << 2) | (g >> 4)
                    dst[i * 4 + 2] = (b << 3) | (b >> 2)
                    dst[i * 4 + 3] = 255
                }
            }
        }
        return rgba
    }
}
