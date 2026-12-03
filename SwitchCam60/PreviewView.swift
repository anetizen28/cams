import SwiftUI
import AVFoundation

final class PreviewRelay {
    private let lock = NSLock()
    private weak var displayLayer: AVSampleBufferDisplayLayer?

    func attach(_ layer: AVSampleBufferDisplayLayer) {
        lock.lock()
        displayLayer = layer
        lock.unlock()
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let layer = displayLayer
        lock.unlock()

        guard let layer = layer else { return }
        let renderer = layer.sampleBufferRenderer

        if renderer.status == .failed {
            renderer.flush()
        }
        if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sampleBuffer)
        }
    }

    func flush() {
        lock.lock()
        let layer = displayLayer
        lock.unlock()

        DispatchQueue.main.async {
            layer?.sampleBufferRenderer.flush()
        }
    }
}

final class SampleBufferDisplayView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspectFill
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

struct PreviewView: UIViewRepresentable {
    let relay: PreviewRelay

    func makeUIView(context: Context) -> SampleBufferDisplayView {
        let view = SampleBufferDisplayView()
        relay.attach(view.displayLayer)
        return view
    }

    func updateUIView(_ uiView: SampleBufferDisplayView, context: Context) {
        relay.attach(uiView.displayLayer)
    }
}
