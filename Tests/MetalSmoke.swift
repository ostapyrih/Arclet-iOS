import Foundation
import Metal

@main enum MetalSmoke {
    static func main() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            print("Metal shader compiled; no Metal device on this runner, skipping GPU render readback.")
            return
        }
        let library = try device.makeLibrary(URL: URL(fileURLWithPath: CommandLine.arguments[1]))
        let width = 640, height = 500, rowBytes = width * 4
        let config = MTLRenderPipelineDescriptor()
        config.vertexFunction = library.makeFunction(name: "arclet_rgb565_vertex")
        config.fragmentFunction = library.makeFunction(name: "arclet_rgb565_fragment")
        config.colorAttachments[0].pixelFormat = .bgra8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: config)
        let textureConfig = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                      width: width, height: height, mipmapped: false)
        textureConfig.storageMode = .private
        textureConfig.usage = .renderTarget
        guard let target = device.makeTexture(descriptor: textureConfig),
              let upload = device.makeBuffer(length: KodeckVideo.byteCount, options: .storageModeShared),
              let readback = device.makeBuffer(length: rowBytes * height, options: .storageModeShared),
              let queue = device.makeCommandQueue(), let command = queue.makeCommandBuffer(),
              let viewport = KodeckMetalViewport.fit(width: width, height: height) else {
            fatalError("Metal test resource allocation failed")
        }
        var rgb = Data(repeating: 0, count: KodeckVideo.byteCount)
        func pixel(_ x: Int, _ y: Int, _ value: UInt16) {
            let at = (y * 320 + x) * 2
            rgb[at] = UInt8(truncatingIfNeeded: value)
            rgb[at + 1] = UInt8(truncatingIfNeeded: value >> 8)
        }
        pixel(0, 0, 0xf800)       // red; little endian [00, f8]
        pixel(1, 0, 0x07e0)       // green; distinguish nearest-neighbor pixels
        pixel(319, 0, 0x001f)     // blue
        pixel(0, 239, 0xffff)     // white; distinguish top and bottom
        pixel(319, 239, 0x07ff)   // cyan
        pixel(20, 10, 0x8421)     // verify replication, not simply truncating low bits
        rgb.withUnsafeBytes { bytes in
            upload.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let render = command.makeRenderCommandEncoder(descriptor: pass) else { fatalError("encoder") }
        render.setViewport(MTLViewport(originX: Double(viewport.x), originY: Double(viewport.y),
            width: Double(viewport.width), height: Double(viewport.height), znear: 0, zfar: 1))
        render.setRenderPipelineState(pipeline)
        render.setFragmentBuffer(upload, offset: 0, index: 0)
        render.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        render.endEncoding()
        guard let blit = command.makeBlitCommandEncoder() else { fatalError("blit") }
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1), to: readback,
                  destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height)
        blit.endEncoding()
        command.commit()
        command.waitUntilCompleted() // tests only; the app never waits here
        precondition(command.status == .completed, "GPU test command failed: \(String(describing: command.error))")
        let bytes = readback.contents().assumingMemoryBound(to: UInt8.self)
        func expect(_ x: Int, _ y: Int, _ bgra: [UInt8]) {
            let at = y * rowBytes + x * 4
            precondition(Array(UnsafeBufferPointer(start: bytes.advanced(by: at), count: 4)) == bgra,
                "Metal readback mismatch at \(x),\(y)")
        }
        expect(0, 0, [0, 0, 0, 255])
        expect(0, 9, [0, 0, 0, 255])
        expect(0, 10, [0, 0, 255, 255]) // red 2 x 2
        expect(1, 11, [0, 0, 255, 255])
        expect(2, 10, [0, 255, 0, 255]) // green neighbor
        expect(639, 10, [255, 0, 0, 255])
        expect(0, 489, [255, 255, 255, 255])
        expect(639, 489, [255, 255, 0, 255])
        expect(0, 490, [0, 0, 0, 255])
        expect(40, 30, [8, 134, 132, 255])
        print("Metal RGB565 GPU readback passed: endianness, colors, top-left orientation, letterbox and nearest scaling")
    }
}
