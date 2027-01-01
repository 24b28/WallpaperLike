import Compression
import Foundation
import Metal
import XCTest
@testable import WallpaperLikeEngines

final class SceneEngineTests: XCTestCase {
    // Helper to synthesize a valid Wallpaper Engine PKGV0001 binary archive in memory.
    private func makeSyntheticPKG(entries: [(path: String, data: Data)]) -> Data {
        var header = Data()
        func appendUInt32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { header.append(contentsOf: $0) }
        }
        func appendString(_ str: String) {
            let utf8 = Data(str.utf8)
            appendUInt32(UInt32(utf8.count))
            header.append(utf8)
        }

        appendString("PKGV0001")
        appendUInt32(UInt32(entries.count))

        var payload = Data()
        for entry in entries {
            appendString(entry.path)
            appendUInt32(UInt32(payload.count))
            appendUInt32(UInt32(entry.data.count))
            payload.append(entry.data)
        }

        header.append(payload)
        return header
    }

    // Helper to synthesize a TEXV0005 / TEXI0001 / TEXB0002 RGBA8 texture (optionally LZ4-compressed).
    private func makeSyntheticTEX(width: Int, height: Int, rgba: Data, compressLZ4: Bool) -> Data {
        var out = Data()
        func appendCString(_ s: String) {
            out.append(Data(s.utf8))
            out.append(0)
        }
        func appendUInt32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }

        appendCString("TEXV0005")
        appendCString("TEXI0001")
        appendUInt32(0) // RGBA8888
        appendUInt32(0) // flags
        appendUInt32(UInt32(width))
        appendUInt32(UInt32(height))
        appendUInt32(UInt32(width))
        appendUInt32(UInt32(height))
        appendUInt32(0) // unkInt0

        appendCString("TEXB0002")
        appendUInt32(1) // imageCount
        appendUInt32(1) // mipmapCount
        appendUInt32(UInt32(width))
        appendUInt32(UInt32(height))

        let payload: Data
        if compressLZ4 {
            var dst = Data(count: max(64, rgba.count * 2))
            let written = dst.withUnsafeMutableBytes { dstBuf in
                rgba.withUnsafeBytes { srcBuf in
                    compression_encode_buffer(
                        dstBuf.bindMemory(to: UInt8.self).baseAddress!,
                        dstBuf.count,
                        srcBuf.bindMemory(to: UInt8.self).baseAddress!,
                        rgba.count,
                        nil,
                        COMPRESSION_LZ4_RAW
                    )
                }
            }
            XCTAssertGreaterThan(written, 0)
            payload = dst.prefix(written)
            appendUInt32(1) // isLZ4Compressed
            appendUInt32(UInt32(rgba.count))
        } else {
            payload = rgba
            appendUInt32(0) // uncompressed
            appendUInt32(UInt32(rgba.count))
        }

        appendUInt32(UInt32(payload.count))
        out.append(payload)
        return out
    }

    func testPKGArchiveParsesAndExtractsEntries() throws {
        let hello = Data("hello world".utf8)
        let json = Data("{\"general\":{}}".utf8)
        let pkgBytes = makeSyntheticPKG(entries: [
            ("scene.json", json),
            ("materials\\sky.tex", hello)
        ])

        let archive = try PKGArchive(data: pkgBytes)
        XCTAssertEqual(archive.version, "PKGV0001")
        XCTAssertEqual(archive.entries.count, 2)
        XCTAssertEqual(archive.data(forPath: "scene.json"), json)
        // Case-insensitive and slash-normalized lookup
        XCTAssertEqual(archive.data(forPath: "MATERIALS/SKY.TEX"), hello)
        XCTAssertNil(archive.data(forPath: "missing.bin"))
    }

    func testPKGArchiveRejectsInvalidMagic() {
        var bad = Data()
        var len = UInt32(4).littleEndian
        withUnsafeBytes(of: &len) { bad.append(contentsOf: $0) }
        bad.append(Data("NOPE".utf8))
        XCTAssertThrowsError(try PKGArchive(data: bad))
    }

    func testTEXDecoderHandlesUncompressedAndLZ4RGBA() throws {
        let width = 8
        let height = 4
        var rgba = Data(count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[i * 4 + 0] = UInt8((i * 7) % 256)
            rgba[i * 4 + 1] = 128
            rgba[i * 4 + 2] = 255
            rgba[i * 4 + 3] = 255
        }

        let rawTEX = makeSyntheticTEX(width: width, height: height, rgba: rgba, compressLZ4: false)
        let decodedRaw = try TEXDecoder.decode(data: rawTEX)
        XCTAssertEqual(decodedRaw.width, width)
        XCTAssertEqual(decodedRaw.height, height)
        XCTAssertEqual(decodedRaw.layout, .rgba8Unorm)
        XCTAssertEqual(decodedRaw.data, rgba)

        let lz4TEX = makeSyntheticTEX(width: width, height: height, rgba: rgba, compressLZ4: true)
        let decodedLZ4 = try TEXDecoder.decode(data: lz4TEX)
        XCTAssertEqual(decodedLZ4.width, width)
        XCTAssertEqual(decodedLZ4.height, height)
        XCTAssertEqual(decodedLZ4.layout, .rgba8Unorm)
        XCTAssertEqual(decodedLZ4.data, rgba)
    }

    func testSceneJSONParsingResolvesModelMaterialAndEffects() throws {
        let modelJSON = Data("{\"material\":\"materials/lake.json\"}".utf8)
        let matJSON = Data("{\"passes\":[{\"blending\":\"screen\",\"textures\":[\"lake_albedo\"]}]}".utf8)
        let texDummy = Data([1, 2, 3, 4])
        let sceneJSON = Data("""
        {
          "general": {
            "clearcolor": "0.1 0.2 0.3",
            "cameraparallax": true,
            "cameraparallaxamount": 0.5,
            "orthogonalprojection": { "width": 1920, "height": 1080 }
          },
          "objects": [
            {
              "name": "Lake",
              "image": "models/lake.json",
              "origin": "960 200 0",
              "size": "1920 400",
              "scale": "1 1 1",
              "parallaxDepth": "0.6 0.3",
              "alpha": 0.9,
              "effects": [
                { "file": "effects/waterwaves/effect.json", "visible": true },
                { "file": "effects/scroll/effect.json", "visible": false }
              ]
            },
            {
              "name": "Fireflies",
              "particle": "particles/fireflies.json",
              "parallaxDepth": "0.8 0.8"
            }
          ]
        }
        """.utf8)

        let pkgBytes = makeSyntheticPKG(entries: [
            ("scene.json", sceneJSON),
            ("models/lake.json", modelJSON),
            ("materials/lake.json", matJSON),
            ("materials/lake_albedo.tex", texDummy)
        ])
        let archive = try PKGArchive(data: pkgBytes)
        let doc = try SceneLoader.parseSceneJSON(
            data: sceneJSON,
            fallbackTitle: "TestScene",
            archive: archive,
            baseDirectory: nil
        )

        XCTAssertEqual(doc.camera.orthoWidth, 1920)
        XCTAssertEqual(doc.camera.parallaxAmount, 0.5)
        XCTAssertEqual(doc.layers.count, 1)
        XCTAssertEqual(doc.layers[0].texture, .pkgPath("materials/lake_albedo.tex"))
        XCTAssertEqual(doc.layers[0].blendMode, .screen)
        XCTAssertEqual(doc.layers[0].parallaxDepthX, 0.6, accuracy: 0.001)
        // Visible waterwaves effect mapped; invisible scroll effect skipped.
        XCTAssertEqual(doc.layers[0].effects.count, 1)
        XCTAssertEqual(doc.particles.count, 1)
    }

    func testBuiltInSceneAndNativeWLSceneRoundTrip() throws {
        let builtIn = SceneTemplates.builtInAlpineDusk
        XCTAssertEqual(builtIn.layers.count, 5)
        XCTAssertEqual(builtIn.particles.count, 1)

        let encoded = try JSONEncoder().encode(builtIn)
        let decoded = try JSONDecoder().decode(SceneDocument.self, from: encoded)
        XCTAssertEqual(decoded, builtIn)

        // Ensure procedural texture generator returns valid RGBA data.
        let sky = ProceduralSceneTextures.generate(name: "sky")
        XCTAssertEqual(sky.width, 512)
        XCTAssertEqual(sky.height, 512)
        XCTAssertEqual(sky.data.count, 512 * 512 * 4)
    }

    func testParentTransformAudioAndExtendedEffectsParsing() throws {
        let modelJSON = Data("{\"material\":\"materials/hero.json\"}".utf8)
        let matJSON = Data("{\"passes\":[{\"blending\":\"translucent\",\"textures\":[\"hero\"]}]}".utf8)
        let dummy = Data([1, 2, 3, 4])
        let sceneJSON = Data("""
        {
          "general": {
            "orthogonalprojection": { "width": 1920, "height": 1080 }
          },
          "objects": [
            {
              "id": 10,
              "name": "ParentRoot",
              "origin": "100 50 0",
              "scale": "2 2 1",
              "parallaxDepth": "0.5 0.5"
            },
            {
              "id": 11,
              "parent": 10,
              "name": "ChildHero",
              "image": "models/hero.json",
              "origin": "50 25 0",
              "size": "400 400",
              "scale": "1 1 1",
              "effects": [
                { "file": "effects/waterripple/effect.json", "visible": true, "passes": [{ "constantshadervalues": { "ui_editor_properties_ripple_strength": 0.05 } }] },
                { "file": "effects/godrays/effect.json", "visible": true, "passes": [{ "constantshadervalues": { "ui_editor_properties_intensity": 0.4 } }] },
                { "file": "effects/chromaticaberration/effect.json", "visible": true },
                { "file": "effects/bloom/effect.json", "visible": true },
                { "file": "effects/spin/effect.json", "visible": true, "passes": [{ "constantshadervalues": { "ui_editor_properties_speed": 1.25 } }] },
                { "file": "effects/custommystery/effect.json", "visible": true }
              ]
            },
            {
              "id": 12,
              "name": "AmbientBGM",
              "sound": ["sounds/bgm.mp3"],
              "volume": 0.6
            }
          ]
        }
        """.utf8)

        let pkgBytes = makeSyntheticPKG(entries: [
            ("scene.json", sceneJSON),
            ("models/hero.json", modelJSON),
            ("materials/hero.json", matJSON),
            ("materials/hero.tex", dummy),
            ("sounds/bgm.mp3", dummy)
        ])
        let archive = try PKGArchive(data: pkgBytes)
        let doc = try SceneLoader.parseSceneJSON(
            data: sceneJSON,
            fallbackTitle: "ExtendedScene",
            archive: archive,
            baseDirectory: nil
        )

        XCTAssertEqual(doc.layers.count, 1)
        let hero = doc.layers[0]
        // Inherited parent origin (100, 50) + child (50, 25) * parent scale (2, 2) = (200, 100)
        XCTAssertEqual(hero.originX, 200, accuracy: 0.01)
        XCTAssertEqual(hero.originY, 100, accuracy: 0.01)
        XCTAssertEqual(hero.scaleX, 2.0, accuracy: 0.01)
        XCTAssertEqual(hero.parallaxDepthX, 0.5, accuracy: 0.01)
        XCTAssertEqual(hero.effects.count, 5)
        XCTAssertEqual(doc.audioTracks.count, 1)
        XCTAssertEqual(doc.audioTracks[0].volume, 0.6, accuracy: 0.01)
        XCTAssertEqual(doc.unsupportedFeatures, ["custommystery"])
    }

    func testSceneShadersCompileOnMetalDevice() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available in test environment.")
        }
        let library = try await device.makeLibrary(source: SceneShaders.mslSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: "sceneLayerVertex"))
        XCTAssertNotNil(library.makeFunction(name: "sceneLayerFragment"))
        XCTAssertNotNil(library.makeFunction(name: "sceneParticleVertex"))
        XCTAssertNotNil(library.makeFunction(name: "sceneParticleFragment"))
    }
}
