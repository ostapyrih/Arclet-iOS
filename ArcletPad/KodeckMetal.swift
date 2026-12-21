import Metal
import QuartzCore
import SwiftUI
import UIKit

enum KodeckMetalSubmission: Sendable { case submitted, busy, unavailable }

@MainActor final class KodeckMetalRenderer {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let upload: [MTLBuffer]
    private let slots = KodeckMetalSlots()
    private weak var layer: CAMetalLayer?
    private var lastViewport: KodeckMetalViewport?
    private var drawPending = false

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "arclet_rgb565_vertex"),
              let fragment = library.makeFunction(name: "arclet_rgb565_fragment"),
              let first = device.makeBuffer(length: KodeckVideo.byteCount, options: .storageModeShared),
              let second = device.makeBuffer(length: KodeckVideo.byteCount, options: .storageModeShared)
        else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.upload = [first, second]
    }

    func attach(_ layer: CAMetalLayer) {
        invalidate()
        self.layer = layer
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
    }

    func invalidate() {
        lastViewport = nil
        slots.invalidate()
    }

    var hasFailed: Bool { slots.hasFailed }

    var needsLayoutRedraw: Bool {
        guard let layer else { return false }
        let size = layer.drawableSize
        guard size.width > 0 && size.height > 0 else { return false }
        return KodeckMetalViewport.fit(width: Int(size.width), height: Int(size.height)) != lastViewport
    }

    /// The CADisplayLink can schedule at most one draw ticket. Acquiring a
    /// CAMetalDrawable can wait briefly, so that also stays off the main thread.
    func schedule(_ rgb: Data, firstPresentation: (@MainActor @Sendable (Bool) -> Void)? = nil,
                  finished: @escaping @MainActor @Sendable (KodeckMetalSubmission) -> Void) -> Bool {
        guard !drawPending, rgb.count == KodeckVideo.byteCount, let layer,
              layer.bounds.width > 0 && layer.bounds.height > 0,
              layer.drawableSize.width > 0 && layer.drawableSize.height > 0,
              let ticket = slots.acquire() else { return false }
        drawPending = true
        let draw = KodeckMetalDraw(layer: layer, queue: queue, pipeline: pipeline,
                                  upload: upload[ticket.slot], slots: slots, slot: ticket.slot,
                                  epoch: ticket.epoch, snapshot: rgb, firstPresentation: firstPresentation)
        KodeckFrameWorkQueue.shared.async { [weak self] in
            let (result, viewport) = draw.encode()
            DispatchQueue.main.async {
                guard let self else { return }
                self.drawPending = false
                if let viewport, self.slots.isCurrent(draw.epoch) { self.lastViewport = viewport }
                finished(result)
            }
        }
        return true
    }
}

/// All references here are immutable. Metal operates on a single serial CPU
/// worker; an upload slot becomes reusable only on command-buffer completion.
private struct KodeckMetalDraw: @unchecked Sendable {
    let layer: CAMetalLayer
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let upload: MTLBuffer
    let slots: KodeckMetalSlots
    let slot: Int
    let epoch: UInt64
    let snapshot: Data
    let firstPresentation: (@MainActor @Sendable (Bool) -> Void)?

    func encode() -> (KodeckMetalSubmission, KodeckMetalViewport?) {
        guard slots.isCurrent(epoch), let drawable = layer.nextDrawable(),
              let viewport = KodeckMetalViewport.fit(width: drawable.texture.width, height: drawable.texture.height),
              slots.isCurrent(epoch) else {
            slots.complete(slot)
            return (.busy, nil)
        }
        guard let command = queue.makeCommandBuffer() else {
            slots.complete(slot, failed: true)
            return (.unavailable, nil)
        }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            slots.complete(slot, failed: true)
            return (.unavailable, nil)
        }
        snapshot.withUnsafeBytes { source in
            if let bytes = source.baseAddress { upload.contents().copyMemory(from: bytes, byteCount: snapshot.count) }
        }
        encoder.setViewport(MTLViewport(originX: Double(viewport.x), originY: Double(viewport.y),
            width: Double(viewport.width), height: Double(viewport.height), znear: 0, zfar: 1))
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBuffer(upload, offset: 0, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        guard slots.isCurrent(epoch) else {
            slots.complete(slot)
            return (.busy, nil)
        }
        command.addCompletedHandler { [slots, slot] commandBuffer in
            slots.complete(slot, failed: commandBuffer.status == .error)
        }
        if let firstPresentation {
            drawable.addPresentedHandler { drawable in
                let visible = drawable.presentedTime > 0
                DispatchQueue.main.async { firstPresentation(visible) }
            }
        }
        command.present(drawable)
        command.commit()
        return (.submitted, viewport)
    }
}

@MainActor final class KodeckMetalLayerView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let metal = layer as? CAMetalLayer else { return }
        let scale = window?.screen.scale ?? contentScaleFactor
        metal.contentsScale = scale
        metal.drawableSize = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
    }
}

@MainActor struct KodeckMetalScreen: UIViewRepresentable {
    let renderer: KodeckMetalRenderer

    func makeUIView(context: Context) -> KodeckMetalLayerView {
        let view = KodeckMetalLayerView()
        view.isOpaque = true
        view.isUserInteractionEnabled = false
        if let layer = view.layer as? CAMetalLayer { renderer.attach(layer) }
        return view
    }

    func updateUIView(_ uiView: KodeckMetalLayerView, context: Context) {}
}
