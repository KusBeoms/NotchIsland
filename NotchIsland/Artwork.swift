import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps
import ImageIO

// MARK: - Artwork (from the player itself; Apple's public iTunes lookup by store id when the player has none)

/// Pick a representative album hue rather than averaging complementary colours into grey.
/// Neutral margins don't overwhelm coloured artwork; monochrome covers stay monochrome.
func playbackColor(from img: NSImage) -> NSColor {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return accent }
    let side = 48, binCount = 24
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
        guard let ctx = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        return true
    }
    guard rendered else { return accent }
    struct Sample {
        var weight: CGFloat = 0
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        mutating func add(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, weight w: CGFloat) {
            weight += w; red += r * w; green += g * w; blue += b * w
        }
    }
    var bins = [Sample](repeating: Sample(), count: binCount)
    var neutral = Sample()
    for i in stride(from: 0, to: pixels.count, by: 4) {
        let alpha = CGFloat(pixels[i + 3]) / 255
        guard alpha >= 0.1 else { continue }
        // CGContext returns premultiplied RGBA: recover the original colour first.
        let r = CGFloat(pixels[i]) / (255 * alpha)
        let g = CGFloat(pixels[i + 1]) / (255 * alpha)
        let b = CGFloat(pixels[i + 2]) / (255 * alpha)
        neutral.add(r, g, b, weight: alpha)
        let color = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, unused: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &unused)
        guard saturation >= 0.18, brightness >= 0.12 else { continue }
        let bin = min(binCount - 1, Int(hue * CGFloat(binCount)))
        bins[bin].add(r, g, b, weight: alpha * saturation * brightness)
    }
    guard neutral.weight > 0 else { return accent }
    var sample = neutral
    if let peak = bins.indices.max(by: { bins[$0].weight < bins[$1].weight }), bins[peak].weight > 0 {
        // Merge neighbouring hues so gradients and the red hue wrap stay coherent.
        sample = Sample()
        for offset in -1...1 {
            let bin = bins[(peak + offset + binCount) % binCount]
            sample.weight += bin.weight
            sample.red += bin.red; sample.green += bin.green; sample.blue += bin.blue
        }
    }
    let color = NSColor(srgbRed: sample.red / sample.weight, green: sample.green / sample.weight,
                        blue: sample.blue / sample.weight, alpha: 1)
    var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, unused: CGFloat = 0
    color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &unused)
    return NSColor(hue: hue, saturation: saturation, brightness: max(brightness, 0.85), alpha: 1)
}

// Music leaves the picture out of the now-playing info (it only names it), so it is asked for through a "now playing
// controller", which fills in its answer without a callback (JXA cannot pass blocks). Players that do put it into the
// info are the second try.
private let artworkScript = """
ObjC.import("Foundation");
$.NSBundle.bundleWithPath("/System/Library/PrivateFrameworks/MediaRemote.framework/").load;
var C = function (n) { return $.NSClassFromString(n); };
var out = null;
try {
  var config = C("MRNowPlayingControllerConfiguration").alloc.initWithDestination(C("MRDestination").localDestination);
  var request = C("MRPlaybackQueueRequest").defaultPlaybackQueueRequest.copy;
  request.setArtworkWidth(300); request.setArtworkHeight(300); request.setIncludeMetadata(true);
  config.setRequestPlaybackQueue(true); config.setPlaybackQueueRequest(request);
  var controller = C("MRNowPlayingController").alloc.initWithConfiguration(config);
  controller.beginLoadingUpdates;
  var until = Date.now() + 1800;
  while (!out && Date.now() < until) {
    $.NSRunLoop.currentRunLoop.runModeBeforeDate($.NSDefaultRunLoopMode, $.NSDate.dateWithTimeIntervalSinceNow(0.05));
    var response = controller.response; if (response.isNil()) continue;
    var queue = response.playbackQueue; if (queue.isNil()) continue;
    var items = queue.contentItems; if (items.isNil() || items.count == 0) continue;
    var item = items.objectAtIndex(0), art = item.artwork;
    if (art.isNil() || art.imageData.isNil() || art.imageData.length == 0) continue;
    out = { title: ObjC.unwrap(item.metadata.title) || "", data: ObjC.unwrap(art.imageData.base64EncodedStringWithOptions(0)) };
  }
  controller.endLoadingUpdates;
} catch (e) {}
if (!out) try {
  var info = C("MRNowPlayingRequest").localNowPlayingItem.nowPlayingInfo;
  var d = info.objectForKey("kMRMediaRemoteNowPlayingInfoArtworkData");
  if (d && !d.isNil()) out = { title: ObjC.unwrap(info.objectForKey("kMRMediaRemoteNowPlayingInfoTitle")) || "", data: ObjC.unwrap(d.base64EncodedStringWithOptions(0)) };
} catch (e) {}
out ? JSON.stringify(out) : "";
"""

/// `{"title", "data" (base64)}` from `artworkScript`: the picture, if it belongs to the track that was asked about (the
/// song can change while the question is under way).
func parseArtwork(_ s: String, title: String) -> NSImage? {
    guard let json = s.data(using: .utf8),
          let j = try? JSONSerialization.jsonObject(with: json) as? [String: String],
          j["title"] == title, let base64 = j["data"],
          let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { return nil }
    return coverImage(data)
}

/// The largest side a cover is kept at: players hand over originals of several thousand pixels, tens of MB each once decoded.
let coverPixels = 300

/// The picture in `data`, no larger than `coverPixels`.
func coverImage(_ data: Data) -> NSImage? {
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                    kCGImageSourceThumbnailMaxPixelSize: coverPixels]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
}

/// The cover of whatever is playing, as the player itself hands it over (no store id needed).
func queryArtwork(title: String) -> NSImage? { parseArtwork(runJXA(artworkScript), title: title) }

/// The player's own picture first (it is what the player shows, and needs no network); the store lookup when the player
/// has none and the store knows the track.
func loadCover(for m: Media, completion: @escaping (NSImage?) -> Void) {
    DispatchQueue.global(qos: .utility).async {
        if let image = queryArtwork(title: m.title) { completion(image) }
        else if !m.storeID.isEmpty { fetchArtwork(storeID: m.storeID, completion: completion) }
        else { completion(nil) }
    }
}

func fetchArtwork(storeID: String, completion: @escaping (NSImage?) -> Void) {
    let region = Locale.current.region?.identifier ?? "US"
    guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(storeID)&country=\(region)") else { completion(nil); return }
    var req = URLRequest(url: url); req.timeoutInterval = 8
    URLSession.shared.dataTask(with: req) { data, _, _ in
        guard let data = data,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let r = (j["results"] as? [[String: Any]])?.first,
              let u100 = r["artworkUrl100"] as? String,
              let imgURL = URL(string: u100.replacingOccurrences(of: "100x100bb", with: "300x300bb")) else { completion(nil); return }
        var r2 = URLRequest(url: imgURL); r2.timeoutInterval = 8
        URLSession.shared.dataTask(with: r2) { d2, _, _ in completion(d2.flatMap(coverImage)) }.resume()
    }.resume()
}

