import Foundation
import XCTest
@testable import RambleTranscription

final class RecordingPlaceTests: XCTestCase {
    func testStoredCoordinateOpensNamedPlace() throws {
        let place = RecordingPlace(name: "测试地点 A & B", address: nil,
                                   coordinate: .init(latitude: 31.2304, longitude: 121.4737))
        let restored = try JSONDecoder().decode(RecordingPlace.self, from: JSONEncoder().encode(place))
        let url = try XCTUnwrap(restored.mapsURL)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "maps.apple.com")
        XCTAssertEqual(components.path, "/place")
        XCTAssertEqual(components.queryItems, [
            URLQueryItem(name: "coordinate", value: "31.2304,121.4737"),
            URLQueryItem(name: "name", value: "测试地点 A & B"),
        ])
    }

    func testOlderRecordingOpensTheSavedAddressAsAPlace() throws {
        let legacy = Data(#"{"name":"人民广场","address":"上海市黄浦区人民大道"}"#.utf8)
        let place = try JSONDecoder().decode(RecordingPlace.self, from: legacy)
        let url = try XCTUnwrap(place.mapsURL)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertNil(place.coordinate)
        XCTAssertEqual(place.displayAddress, "上海市黄浦区人民大道")
        XCTAssertEqual(components.host, "maps.apple.com")
        XCTAssertEqual(components.path, "/place")
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "address", value: place.displayAddress)])
    }

    func testSavedAddressTakesPrecedenceOverTheDeviceCoordinate() throws {
        let place = RecordingPlace(name: "人民广场", address: "上海市黄浦区人民大道 200 号",
                                   coordinate: .init(latitude: 31.23, longitude: 121.47))
        let url = try XCTUnwrap(place.mapsURL)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.path, "/place")
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "address", value: place.displayAddress)])
    }

    func testApplePlaceIDTakesPrecedenceOverAddressAndCoordinate() throws {
        let place = RecordingPlace(name: "测试地点", address: "测试地址",
                                   coordinate: .init(latitude: 31.23, longitude: 121.47), mapPlaceID: "IF149E70A3B3C4CB2")
        let restored = try JSONDecoder().decode(RecordingPlace.self, from: JSONEncoder().encode(place))
        let url = try XCTUnwrap(restored.mapsURL)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(components.path, "/place")
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "place-id", value: place.mapPlaceID)])
    }
}
