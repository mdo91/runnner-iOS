import HealthKit

enum RecordedWorkoutWeather {
  /// Apple HKUnit.percent uses fractions (0...1); the app/wire stores percent (0...100).
  /// Metadata is optional: never substitute current weather for the recorded workout.
  static func parse(_ metadata: [String: Any]?) -> (temperatureCelsius: Double?, humidityPercent: Double?) {
    func quantity(_ key: String, unit: HKUnit) -> Double? {
      guard let value = metadata?[key] as? HKQuantity, value.is(compatibleWith: unit) else { return nil }
      let number = value.doubleValue(for: unit)
      return number.isFinite ? number : nil
    }
    let temperature = quantity(HKMetadataKeyWeatherTemperature, unit: .degreeCelsius()).flatMap {
      (-100...70).contains($0) ? $0 : nil
    }
    let humidity = quantity(HKMetadataKeyWeatherHumidity, unit: .percent()).flatMap {
      (0...1).contains($0) ? $0 * 100 : nil
    }
    return (temperature, humidity)
  }
}
