import AVFoundation
import Foundation
import UniformTypeIdentifiers

final class ReelAssetLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    typealias Fetch = @Sendable (Int, @escaping @Sendable (Data?) -> Void) -> (@Sendable () -> Void)

    private final class Flight {
        let cancel: @Sendable () -> Void

        init(cancel: @escaping @Sendable () -> Void) {
            self.cancel = cancel
        }
    }

    private final class Delivery: @unchecked Sendable {
        private weak var loader: ReelAssetLoader?
        private let index: Int

        init(loader: ReelAssetLoader, index: Int) {
            self.loader = loader
            self.index = index
        }

        func send(_ data: Data?) {
            loader?.complete(index, data: data)
        }
    }

    private static let maxConcurrentFlights = 2
    private static let speculativePrefetchMinBytes: Int64 = 65_536

    private let lengths: [Int]
    private let offsets: [Int]
    private let totalLength: Int
    private let seekTable: [(ptsMS: UInt32, byteOffset: UInt64)]
    private let fetch: Fetch
    private let queue = DispatchQueue(label: "duhcord.reel-resource-loader")
    private var requests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
    private var waitingOnChunk: [ObjectIdentifier: Int] = [:]
    private var flights: [Int: Flight] = [:]
    private var cache: [Int: Data] = [:]
    private var leastRecent: [Int] = []
    private var cancelled = false

    init(lengths: [Int], seekTable: [(ptsMS: UInt32, byteOffset: UInt64)] = [], fetch: @escaping Fetch) {
        var offsets: [Int] = []
        var total = 0
        var valid = !lengths.isEmpty && lengths.allSatisfy { $0 > 0 }
        for length in lengths where valid {
            offsets.append(total)
            let (next, overflow) = total.addingReportingOverflow(length)
            valid = !overflow
            total = next
        }
        self.lengths = valid ? lengths : []
        self.offsets = valid ? offsets : []
        totalLength = valid ? total : 0
        self.seekTable = seekTable.sorted { $0.ptsMS < $1.ptsMS }
        self.fetch = fetch
        super.init()
    }

    /// Maps a scrub timestamp to the nearest fMP4 fragment byte offset using the Reel v2 seek table,
    /// allowing instant prefetch of the exact target chunk alongside chunk 0.
    func prefetchForSeek(seconds: Double) {
        guard !seekTable.isEmpty, seconds.isFinite, seconds >= 0 else { return }
        let targetMS = UInt32(min(Double(UInt32.max), (seconds * 1000).rounded()))
        var low = 0
        var high = seekTable.count - 1
        var best = 0
        while low <= high {
            let mid = (low + high) / 2
            if seekTable[mid].ptsMS <= targetMS {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let targetOffset = Int64(seekTable[best].byteOffset)
        queue.async {
            if let idx = self.chunkIndex(forOffset: targetOffset) {
                self.startFetch(idx, priority: true)
            }
        }
    }

    func makeAsset() -> AVURLAsset {
        let url = URL(string: "duhcord-reel://\(UUID().uuidString)/video.mp4")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard !cancelled, totalLength > 0 else {
            loadingRequest.finishLoading(with: URLError(.cannotDecodeContentData))
            return true
        }
        if let information = loadingRequest.contentInformationRequest {
            information.contentType = UTType.mpeg4Movie.identifier
            information.contentLength = Int64(totalLength)
            information.isByteRangeAccessSupported = true
        }
        guard loadingRequest.dataRequest != nil else {
            loadingRequest.finishLoading()
            return true
        }
        requests[ObjectIdentifier(loadingRequest)] = loadingRequest
        service(loadingRequest)
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(loadingRequest)
        requests[key] = nil
        waitingOnChunk[key] = nil
        cancelUnusedFlights()
    }

    func cancelAll() {
        queue.async {
            self.cancelled = true
            let flights = self.flights.values
            self.flights = [:]
            for flight in flights { flight.cancel() }
            let requests = self.requests.values
            self.requests = [:]
            self.waitingOnChunk = [:]
            for request in requests { request.finishLoading(with: URLError(.cancelled)) }
            for key in Array(self.cache.keys) {
                if var buf = self.cache.removeValue(forKey: key), !buf.isEmpty {
                    buf.resetBytes(in: 0..<buf.count)
                }
            }
            self.leastRecent = []
        }
    }

    private func service(_ loadingRequest: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(loadingRequest)
        while true {
            guard !cancelled, !loadingRequest.isCancelled else {
                requests[key] = nil
                waitingOnChunk[key] = nil
                cancelUnusedFlights()
                return
            }
            guard let request = loadingRequest.dataRequest else {
                finish(loadingRequest)
                return
            }
            let start = max(request.requestedOffset, request.currentOffset)
            guard start >= 0, start <= Int64(totalLength) else {
                fail(loadingRequest, with: URLError(.badURL))
                return
            }
            let end: Int64
            if request.requestsAllDataToEndOfResource {
                end = Int64(totalLength)
            } else {
                let (requestedEnd, overflow) = request.requestedOffset
                    .addingReportingOverflow(Int64(request.requestedLength))
                guard !overflow else {
                    fail(loadingRequest, with: URLError(.badURL))
                    return
                }
                end = min(Int64(totalLength), requestedEnd)
            }
            guard start <= end else {
                fail(loadingRequest, with: URLError(.badURL))
                return
            }
            if start == end {
                finish(loadingRequest)
                return
            }
            guard let index = chunkIndex(forOffset: start) else {
                fail(loadingRequest, with: URLError(.badURL))
                return
            }
            let shouldPrefetchNext = request.requestsAllDataToEndOfResource
                || (end - start) >= Self.speculativePrefetchMinBytes
                || end > Int64(offsets[index] + lengths[index])
            guard let data = cached(index) else {
                waitingOnChunk[key] = index
                startFetch(index, priority: true)
                if shouldPrefetchNext { startFetch(index + 1, priority: false) }
                return
            }
            waitingOnChunk[key] = nil
            if shouldPrefetchNext { startFetch(index + 1, priority: false) }
            let chunkStart = Int64(offsets[index])
            let lower = Int(start - chunkStart)
            let upper = Int(min(end, chunkStart + Int64(lengths[index])) - chunkStart)
            guard upper > lower else {
                fail(loadingRequest, with: URLError(.badURL))
                return
            }
            request.respond(with: data.subdata(in: lower..<upper))
            let after = max(request.requestedOffset, request.currentOffset)
            if after <= start {
                // AVFoundation stopped advancing (e.g., cancelled concurrently); exit to avoid spinning.
                return
            }
        }
    }

    private func chunkIndex(forOffset offset: Int64) -> Int? {
        var low = 0
        var high = offsets.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let chunkStart = Int64(offsets[mid])
            let chunkEnd = chunkStart + Int64(lengths[mid])
            if offset < chunkStart {
                high = mid - 1
            } else if offset >= chunkEnd {
                low = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    private func startFetch(_ index: Int, priority: Bool) {
        guard !cancelled, lengths.indices.contains(index), cache[index] == nil, flights[index] == nil else { return }
        if flights.count >= Self.maxConcurrentFlights {
            guard priority else { return }
            let needed = Set(waitingOnChunk.values)
            if let speculative = flights.keys.first(where: { !needed.contains($0) }) {
                flights.removeValue(forKey: speculative)?.cancel()
            } else {
                return
            }
        }
        let delivery = Delivery(loader: self, index: index)
        let completionQueue = queue
        let cancel = fetch(index) { data in
            completionQueue.async { delivery.send(data) }
        }
        flights[index] = Flight(cancel: cancel)
    }

    private func cancelUnusedFlights() {
        let needed = Set(waitingOnChunk.values)
        var keep = needed
        if !requests.isEmpty {
            for idx in needed where lengths.indices.contains(idx + 1) {
                keep.insert(idx + 1)
            }
        }
        for index in Array(flights.keys) where !keep.contains(index) {
            flights.removeValue(forKey: index)?.cancel()
        }
    }

    private func complete(_ index: Int, data: Data?) {
        guard !cancelled, flights.removeValue(forKey: index) != nil else { return }
        guard let data, data.count == lengths[index] else {
            // Only fail loading requests actively waiting on this chunk; a failed speculative prefetch must not
            // kill playback of another chunk.
            let affected = waitingOnChunk.filter { $0.value == index }.map(\.key)
            for key in affected {
                waitingOnChunk[key] = nil
                if let request = requests.removeValue(forKey: key) {
                    request.finishLoading(with: URLError(.cannotDecodeContentData))
                }
            }
            // Start any queued priority chunk fetches now that a flight slot freed up.
            for neededIndex in Set(waitingOnChunk.values).sorted() {
                startFetch(neededIndex, priority: true)
            }
            return
        }
        cache[index] = data
        leastRecent.removeAll { $0 == index }
        leastRecent.append(index)
        while leastRecent.count > 3 {
            let evictedKey = leastRecent.removeFirst()
            if var buf = cache.removeValue(forKey: evictedKey), !buf.isEmpty {
                buf.resetBytes(in: 0..<buf.count)
            }
        }
        for request in Array(requests.values) { service(request) }
        for neededIndex in Set(waitingOnChunk.values).sorted() {
            startFetch(neededIndex, priority: true)
        }
    }

    private func cached(_ index: Int) -> Data? {
        guard let data = cache[index] else { return nil }
        leastRecent.removeAll { $0 == index }
        leastRecent.append(index)
        return data
    }

    private func finish(_ request: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(request)
        requests[key] = nil
        waitingOnChunk[key] = nil
        request.finishLoading()
    }

    private func fail(_ request: AVAssetResourceLoadingRequest, with error: Error) {
        let key = ObjectIdentifier(request)
        requests[key] = nil
        waitingOnChunk[key] = nil
        request.finishLoading(with: error)
    }
}
