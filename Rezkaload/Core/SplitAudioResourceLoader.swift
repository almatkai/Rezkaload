import AVFoundation
import UniformTypeIdentifiers

/// Only the small synthetic master is local. AVFoundation requests both real
/// media playlists and all segments directly using their absolute HTTP URLs.
final class SplitAudioResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private static let queue = DispatchQueue(label: "Rezkaload.SplitAudioMaster")
    private let url = URL(string: "rezkaload-hls://\(UUID().uuidString)/master.m3u8")!
    private let data: Data

    init?(stream: StreamItem) {
        guard let playlist = Self.playlist(for: stream) else { return nil }
        data = Data(playlist.utf8)
    }

    static func playlist(for stream: StreamItem) -> String? {
        guard let audio = stream.audioURL else { return nil }
        let title = (stream.audioTitle ?? "Озвучка").components(separatedBy: CharacterSet.controlCharacters
            .union(CharacterSet(charactersIn: "\""))).joined(separator: " ")
        let resolution: String
        if let width = stream.qualityWidth, let height = stream.qualityHeight, width > 0, height > 0 {
            resolution = ",RESOLUTION=\(width)x\(height)"
        } else { resolution = "" }
        return """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="\(title)",DEFAULT=YES,AUTOSELECT=YES,URI="\(audio.absoluteString)"
        #EXT-X-STREAM-INF:BANDWIDTH=\(max(1, stream.bandwidth ?? 2_000_000))\(resolution),AUDIO="a"
        \(stream.url.absoluteString)

        """
    }

    func asset(headers: [String: String]) -> AVURLAsset {
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        asset.resourceLoader.setDelegate(self, queue: Self.queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url == url else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = UTType.m3uPlaylist.identifier
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
            info.isEntireLengthAvailableOnDemand = true
        }
        if let body = request.dataRequest {
            let offset = max(body.requestedOffset, body.currentOffset)
            if offset >= 0, offset < data.count, body.requestedLength >= 0 {
                let start = Int(offset)
                let length = body.requestsAllDataToEndOfResource ? data.count - start : min(body.requestedLength, data.count - start)
                body.respond(with: data.subdata(in: start..<(start + length)))
            }
        }
        request.finishLoading()
        return true
    }
}
