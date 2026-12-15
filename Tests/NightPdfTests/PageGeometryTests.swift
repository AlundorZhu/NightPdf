//
//  PageGeometryTests.swift
//  NightPdfTests
//

import CoreGraphics
import Testing
@testable import NightPdf

/// The page transforms must be hayro's, or highlights, links and jumps miss
/// the rendered content. Expected values were printed by hayro 0.10
/// (`initial_transform(true)`, `render_dimensions()`) for a generated PDF.
nonisolated struct PageGeometryTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let crop: CGRect
        let rotation: Int
        let size: CGSize
        let transform: [CGFloat]
        var testDescription: String { "crop \(crop) rotate \(rotation)" }
    }

    private static let letter = CGRect(x: 0, y: 0, width: 612, height: 792)
    /// Crop [50 100 400 600] on media [-100 -50 512 742].
    private static let cropped = CGRect(x: 50, y: 100, width: 350, height: 500)

    static let hayroCases: [Case] = [
        Case(crop: letter, rotation: 0, size: CGSize(width: 612, height: 792), transform: [1, 0, 0, -1, 0, 792]),
        Case(crop: letter, rotation: 90, size: CGSize(width: 792, height: 612), transform: [0, 1, 1, 0, 0, 0]),
        Case(crop: letter, rotation: 180, size: CGSize(width: 612, height: 792), transform: [-1, 0, 0, 1, 612, 0]),
        Case(crop: letter, rotation: 270, size: CGSize(width: 792, height: 612), transform: [0, -1, -1, 0, 792, 612]),
        Case(crop: cropped, rotation: 0, size: CGSize(width: 350, height: 500), transform: [1, 0, 0, -1, -50, 600]),
        Case(crop: cropped, rotation: 90, size: CGSize(width: 500, height: 350), transform: [0, 1, 1, 0, -100, -50]),
    ]

    @Test(arguments: hayroCases)
    func transformMatchesHayro(_ expected: Case) {
        let geometry = PageGeometry(cropBox: expected.crop, rotation: expected.rotation)
        let t = geometry.toDisplay
        let actual = [t.a, t.b, t.c, t.d, t.tx, t.ty]
        #expect(zip(actual, expected.transform).allSatisfy { abs($0 - $1) < 1e-9 }, "\(actual)")
        #expect(geometry.size == expected.size)
        #expect(geometry.rotation == expected.rotation)
        #expect(geometry.cropBox == expected.crop)
    }

    @Test(arguments: [0, 90, 180, 270, -90, 450])
    func cropCornersLandOnTheDisplayCorners(rotation: Int) {
        let geometry = PageGeometry(cropBox: Self.cropped, rotation: rotation)
        let display = CGRect(origin: .zero, size: geometry.size)
        let corners = [CGPoint(x: 50, y: 100), CGPoint(x: 400, y: 100), CGPoint(x: 400, y: 600), CGPoint(x: 50, y: 600)]
        let mapped = corners.map { $0.applying(geometry.toDisplay) }
        let expected = [CGPoint(x: display.minX, y: display.minY), CGPoint(x: display.maxX, y: display.minY),
                        CGPoint(x: display.maxX, y: display.maxY), CGPoint(x: display.minX, y: display.maxY)]
        #expect(Set(mapped.map { [$0.x, $0.y] }) == Set(expected.map { [$0.x, $0.y] }))
        // The top-left of the upright page (x0, y1) goes where the rotation
        // puts it: 90 turns the page clockwise, so it ends at the top right.
        let topLeft = CGPoint(x: 50, y: 600).applying(geometry.toDisplay)
        switch geometry.rotation {
        case 0: #expect(topLeft == CGPoint(x: 0, y: 0))
        case 90: #expect(topLeft == CGPoint(x: display.maxX, y: 0))
        case 180: #expect(topLeft == CGPoint(x: display.maxX, y: display.maxY))
        default: #expect(topLeft == CGPoint(x: 0, y: display.maxY))
        }
    }

    @Test(arguments: [0, 90, 180, 270])
    func userToDisplayRoundTrips(rotation: Int) {
        let geometry = PageGeometry(cropBox: Self.cropped, rotation: rotation)
        for point in [CGPoint(x: 50, y: 100), CGPoint(x: 123.25, y: 456.5), CGPoint(x: -3, y: 999)] {
            let back = point.applying(geometry.toDisplay).applying(geometry.fromDisplay)
            #expect(abs(back.x - point.x) < 1e-9 && abs(back.y - point.y) < 1e-9)
        }
    }

    @Test func oddRotationsBehaveLikeHayro() {
        #expect(PageGeometry(cropBox: Self.letter, rotation: -90).rotation == 270)
        #expect(PageGeometry(cropBox: Self.letter, rotation: 450).rotation == 90)
        #expect(PageGeometry(cropBox: Self.letter, rotation: 45).rotation == 0)
        #expect(PageGeometry(cropBox: Self.letter, rotation: -90) == PageGeometry(cropBox: Self.letter, rotation: 270))
    }

    @Test func pageWithoutAreaFallsBackToA4() {
        let geometry = PageGeometry(cropBox: CGRect(x: 10, y: 10, width: 0, height: 500), rotation: 0)
        #expect(abs(geometry.size.width - 595.2756) < 0.001)
        #expect(abs(geometry.size.height - 841.8898) < 0.001)
        #expect(geometry.toDisplay.d == -1)
        #expect(geometry.fromDisplay == geometry.toDisplay.inverted())
    }

    @Test func coreValuesAreKept() {
        let transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: -100, ty: -50)
        let geometry = PageGeometry(cropBox: Self.cropped, rotation: 90, size: CGSize(width: 500, height: 350),
                                    toDisplay: transform)
        #expect(geometry == PageGeometry(cropBox: Self.cropped, rotation: 90))
        #expect(CGPoint(x: 0, y: 0).applying(geometry.fromDisplay) == CGPoint(x: 50, y: 100))
    }
}
