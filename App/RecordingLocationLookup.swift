import CoreLocation
import MapKit
import OSLog

struct ResolvedRecordingPlace {
    let place: RecordingPlace
    let location: CLLocation

    func isFresh(at date: Date) -> Bool {
        (0...20).contains(date.timeIntervalSince(location.timestamp))
    }

    func matchesRecordingStart(_ date: Date) -> Bool {
        Self.isUsable(location, at: date)
    }

    static func isUsable(_ location: CLLocation, at date: Date) -> Bool {
        location.horizontalAccuracy >= 0 && (-10...20).contains(location.timestamp.timeIntervalSince(date))
    }
}

@MainActor
final class RecordingLocationLookup: NSObject, CLLocationManagerDelegate {
    private static let logger = Logger(subsystem: "org.ramblejourney.app", category: "RecordingLocation")
    private static let desiredAccuracy = kCLLocationAccuracyHundredMeters
    private static let timeoutSeconds: TimeInterval = 20
    private let manager = CLLocationManager()
    private let startedAt: Date
    private let allowsAuthorizationRequest: Bool
    private let cached: ResolvedRecordingPlace?
    private var completion: ((ResolvedRecordingPlace?) -> Void)?
    private var requestedPermission = false
    private var requestedLocation = false
    private var timeout: Task<Void, Never>?
    private var geocoder: MKReverseGeocodingRequest?
    private var coordinateStartedAt: TimeInterval?

    static var authorizationStatus: CLAuthorizationStatus { CLLocationManager().authorizationStatus }

    init(startedAt: Date, allowsAuthorizationRequest: Bool = true, cached: ResolvedRecordingPlace? = nil,
         completion: @escaping (ResolvedRecordingPlace?) -> Void) {
        self.startedAt = startedAt
        self.allowsAuthorizationRequest = allowsAuthorizationRequest
        self.cached = cached
        self.completion = completion
    }

    func start() {
        let remaining = Self.timeoutSeconds - Date().timeIntervalSince(startedAt)
        guard remaining > 0 else { finish(nil); return }
        manager.desiredAccuracy = Self.desiredAccuracy
        manager.delegate = self
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            Self.logger.info("Location title lookup timed out")
            self?.finish(nil)
        }
        requestLocationIfAuthorized()
    }

    func cancel() {
        completion = nil
        manager.delegate = nil
        manager.stopUpdatingLocation()
        timeout?.cancel()
        geocoder?.cancel()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.requestLocationIfAuthorized() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        Task { @MainActor [weak self] in self?.reverseGeocode(locations) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: any Error) {
        Task { @MainActor [weak self] in self?.finish(nil) }
    }

    private func requestLocationIfAuthorized() {
        guard completion != nil else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            guard allowsAuthorizationRequest else { finish(nil); return }
            guard !requestedPermission else { return }
            requestedPermission = true
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            guard !requestedLocation else { return }
            requestedLocation = true
            coordinateStartedAt = ProcessInfo.processInfo.systemUptime
            if let location = manager.location, ResolvedRecordingPlace.isUsable(location, at: startedAt),
               location.horizontalAccuracy <= Self.desiredAccuracy || manager.accuracyAuthorization == .reducedAccuracy {
                reverseGeocode([location])
            } else {
                manager.requestLocation()
            }
        default:
            finish(nil)
        }
    }

    private func reverseGeocode(_ locations: [CLLocation]) {
        guard completion != nil, geocoder == nil else { return }
        let location = locations.reversed().first { ResolvedRecordingPlace.isUsable($0, at: startedAt) }
        guard let location else {
            finish(nil)
            return
        }
        if let coordinateStartedAt {
            Self.logger.info("Location fix in \(Self.elapsedMilliseconds(since: coordinateStartedAt), privacy: .public) ms")
        }
        if let cached, cached.isFresh(at: startedAt), cached.location.distance(from: location) <= 30 {
            finish(ResolvedRecordingPlace(place: cached.place, location: location))
            return
        }
        guard let request = MKReverseGeocodingRequest(location: location) else {
            finish(nil)
            return
        }
        request.preferredLocale = Locale(identifier: "zh-Hans-CN")
        geocoder = request
        let geocodingStartedAt = ProcessInfo.processInfo.systemUptime
        Task { [weak self] in
            let items = try? await request.mapItems
            guard let self, self.completion != nil else { return }
            Self.logger.info("Reverse geocoding in \(Self.elapsedMilliseconds(since: geocodingStartedAt), privacy: .public) ms")
            let place = items?.lazy.compactMap(Self.place(for:)).first
            self.finish(place.map { ResolvedRecordingPlace(place: $0, location: location) })
        }
    }

    private static func elapsedMilliseconds(since start: TimeInterval) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
    }

    private static func place(for item: MKMapItem) -> RecordingPlace? {
        let shortAddress = item.address?.shortAddress
        let address = preferredText([item.addressRepresentations?.fullAddress(includingRegion: false, singleLine: true),
                                     item.address?.fullAddress, shortAddress])
        guard let name = preferredText([item.name, shortAddress, address, item.addressRepresentations?.cityName]) else { return nil }
        let coordinate = item.location.coordinate
        let mapCoordinate = RecordingPlace.Coordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return RecordingPlace(name: name, address: address, coordinate: mapCoordinate.isValid ? mapCoordinate : nil,
                              mapPlaceID: item.identifier?.rawValue)
    }

    private static func preferredText(_ candidates: [String?]) -> String? {
        let texts = candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return texts.first { $0.range(of: #"\p{Han}"#, options: .regularExpression) != nil } ?? texts.first
    }

    private func finish(_ place: ResolvedRecordingPlace?) {
        let notify = completion
        cancel()
        notify?(place)
    }
}
