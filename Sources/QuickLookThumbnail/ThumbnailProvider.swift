import AppKit
import QuickLookThumbnailing

/// Finder icons / gallery / Quick Look thumbnails for formats macOS can't open itself (WebM, Magic Lantern raw):
/// one frame decoded with the app's seek-bar thumbnail generator (libavformat demux + VideoToolbox, FFmpeg
/// fallback; MLV: in-app decode + Metal develop).
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        let url = request.fileURL
        let maxSize = request.maximumSize
        let maxPixels = max(64, Int((max(maxSize.width, maxSize.height) * request.scale).rounded(.up)))
        // A frame a little way in (the first is often black), like Finder's own movie thumbnails.
        let duration = url.pathExtension.lowercased() == "mlv"
            ? (try? MLVClip(path: url.path))?.duration ?? 0
            : FFDemuxer.headerDuration(path: url.path) ?? 0
        let time = duration > 0 ? min(duration * 0.1, 10) : 0

        DispatchQueue.main.async {
            let gen = ThumbnailGenerator(url: url, applyRotation: true, cacheOnDisk: false)
            var done = false
            func finish(_ image: CGImage?) {
                guard !done else { return }
                done = true
                gen.close()
                guard let image else {
                    handler(nil, NSError(domain: "LightPlayerThumbnail", code: 1,
                                         userInfo: [NSLocalizedDescriptionKey: "No video frame could be decoded"]))
                    return
                }
                let w = CGFloat(image.width), h = CGFloat(image.height)
                let k = min(maxSize.width / w, maxSize.height / h)
                let size = CGSize(width: (w * k).rounded(), height: (h * k).rounded())
                let reply = QLThumbnailReply(contextSize: size) { ctx in
                    ctx.interpolationQuality = .high
                    // The whole drawable area, in whatever units the context uses: Quick Look may hand over a
                    // context in pixels (scale × the point size) rather than pre-scaled to points.
                    ctx.draw(image, in: ctx.boundingBoxOfClipPath)
                    return true
                }
                handler(reply, nil)
            }
            gen.onThumbnail = { image, _ in finish(image) }
            gen.request(time: time, maxPixels: maxPixels)
            // An undecodable file never delivers: give up rather than leave Finder waiting.
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { finish(nil) }
        }
    }
}
