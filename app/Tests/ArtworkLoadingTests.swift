import Foundation
import Synchronization
import UIKit
import XCTest
@testable import ListenArc

private final class ArtworkURLProtocol: URLProtocol, @unchecked Sendable {
    struct State { var data = Data(); var requests = 0; var failures = 0 }
    static let state = Mutex(State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (data, status) = Self.state.withLock { state in
            state.requests += 1
            return (state.data, state.requests <= state.failures ? 503 : 200)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "image/png"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@MainActor
final class ArtworkLoadingTests: XCTestCase {
    private func loader(failures: Int = 0) -> ArtworkLoader {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let data = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 800), format: format)
            .pngData { context in UIColor.red.setFill(); context.fill(CGRect(x: 0, y: 0, width: 800, height: 800)) }
        ArtworkURLProtocol.state.withLock { $0 = .init(data: data, failures: failures) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtworkURLProtocol.self]
        return ArtworkLoader(session: URLSession(configuration: configuration))
    }

    func testScrollingCancellationDoesNotCancelSharedArtwork() async throws {
        let loader = loader()
        let url = URL(string: "https://artwork.test/\(UUID()).png")!
        let first = Task { await loader.loadImage(from: url, pixelSize: 156) }
        await Task.yield()
        first.cancel()
        let loaded = await loader.loadImage(from: url, pixelSize: 156)
        let image = try XCTUnwrap(loaded)
        _ = await first.value
        XCTAssertEqual(image.cgImage?.width, 156)
        XCTAssertEqual(ArtworkURLProtocol.state.withLock { $0.requests }, 1)
        XCTAssertTrue(ArtworkCache.image(for: url.absoluteString, pixelSize: 156) === image)
    }

    func testDifferentSizesShareOneDownload() async throws {
        let loader = loader()
        let url = URL(string: "https://artwork.test/\(UUID()).png")!
        async let small = loader.loadImage(from: url, pixelSize: 80)
        async let large = loader.loadImage(from: url, pixelSize: 480)
        let images = await (small, large)
        XCTAssertEqual(try XCTUnwrap(images.0).cgImage?.width, 80)
        XCTAssertEqual(try XCTUnwrap(images.1).cgImage?.width, 480)
        XCTAssertEqual(ArtworkURLProtocol.state.withLock { $0.requests }, 1)
    }

    func testTransientStartupFailureRetriesAndCachesSuccess() async throws {
        let loader = loader(failures: 1)
        let url = URL(string: "https://artwork.test/\(UUID()).png")!
        let loaded = await loader.loadImage(from: url, pixelSize: 80)
        XCTAssertNotNil(loaded)
        let cached = await loader.loadImage(from: url, pixelSize: 80)
        XCTAssertTrue(cached === loaded)
        XCTAssertEqual(ArtworkURLProtocol.state.withLock { $0.requests }, 2)
    }
}
