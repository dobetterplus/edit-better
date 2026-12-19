import Foundation

public enum WaveformFile {
  public static func encode(_ rows: [Int: PeakPyramid]) throws -> Data {
    var data = Data("EBWF".utf8)
    func u(_ n: UInt32) {
      var x = n.littleEndian
      withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
    }
    u(1)
    u(UInt32(rows.count))
    for index in rows.keys.sorted() {
      let row = rows[index]!
      let peaks = row.levels.first ?? []
      let count = peaks.count
      guard count <= Int(UInt32.max) else { throw EditError.invalid("Waveform too large") }
      guard index > 0, index <= Int(UInt32.max), row.rate > 0 else {
        throw EditError.invalid("Invalid waveform track/rate")
      }
      u(UInt32(index))
      u(UInt32(row.rate))
      u(UInt32(count))
      for samples in [
        peaks, row.minima ?? [Float](repeating: 0, count: count), row.maxima ?? peaks,
        row.rms ?? peaks,
      ] {
        guard samples.count == count else { throw EditError.invalid("Waveform array lengths") }
        for value in samples { u(value.bitPattern) }
      }
    }
    return data
  }
  public static func decode(_ data: Data) throws -> [Int: PeakPyramid] {
    var at = 4
    func u() throws -> UInt32 {
      guard at + 4 <= data.count else { throw EditError.invalid("Truncated waveform") }
      defer { at += 4 }
      return (0..<4).reduce(UInt32(0)) { $0 | UInt32(data[at + $1]) << ($1 * 8) }
    }
    guard data.prefix(4) == Data("EBWF".utf8), try u() == 1 else {
      throw EditError.invalid("Old/unsupported waveform cache; rebuild")
    }
    let tracks = try Int(u())
    guard tracks < 1024 else { throw EditError.invalid("Waveform track count") }
    var result: [Int: PeakPyramid] = [:]
    for _ in 0..<tracks {
      let index = try Int(u())
      let rawRate = try u()
      let count = try Int(u())
      guard index > 0, result[index] == nil, rawRate > 0, rawRate <= UInt32(Int32.max) else {
        throw EditError.invalid("Invalid waveform header")
      }
      let rate = Int32(rawRate)
      guard count <= (data.count - at) / 16 else {
        throw EditError.invalid("Waveform payload count")
      }
      var arrays: [[Float]] = []
      for _ in 0..<4 {
        var row: [Float] = []
        row.reserveCapacity(count)
        for _ in 0..<count { row.append(Float(bitPattern: try u())) }
        arrays.append(row)
      }
      result[index] = PeakPyramid(
        samples: arrays[0], rate: rate, minima: arrays[1], maxima: arrays[2], rms: arrays[3])
    }
    guard at == data.count else { throw EditError.invalid("Waveform trailing bytes") }
    return result
  }
}
