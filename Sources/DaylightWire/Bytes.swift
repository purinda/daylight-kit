import Foundation

/// A field was missing, longer than allowed or held a value the protocol
/// does not permit. The message is never partially accepted.
public enum WireError: Error, Equatable, Sendable {
    case truncated
    case malformed
}

/// Builds a fixed-layout message. Integers are written big-endian, as
/// Daylight's protocols define them, unless a field says otherwise.
public struct ByteWriter: Sendable {
    public private(set) var data: Data

    public init(capacity: Int = 0) {
        data = Data()
        data.reserveCapacity(capacity)
    }

    public mutating func append(_ byte: UInt8) {
        data.append(byte)
    }

    public mutating func append(_ bytes: some Sequence<UInt8>) {
        data.append(contentsOf: bytes)
    }

    public mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    /// Writes `value` least significant byte first, for the few fields
    /// that a protocol defines that way.
    public mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }

    public mutating func appendZeros(_ count: Int) {
        data.append(contentsOf: repeatElement(0, count: count))
    }
}

/// Reads a fixed-layout message from the start. Every read checks the
/// remaining length first, so a short message fails instead of trapping.
public struct ByteReader: Sendable {
    private let bytes: Data
    public private(set) var offset = 0

    public init(_ data: Data) {
        // Slices keep their parent's indices. Copying rebases them at zero.
        bytes = Data(data)
    }

    public var remaining: Int { bytes.count - offset }

    public mutating func read(_ count: Int) throws(WireError) -> Data {
        guard count >= 0, count <= remaining else { throw .truncated }
        defer { offset += count }
        return bytes.subdata(in: offset..<offset + count)
    }

    public mutating func readByte() throws(WireError) -> UInt8 {
        try read(1)[0]
    }

    public mutating func readBigEndian<T: FixedWidthInteger>(_: T.Type) throws(WireError) -> T {
        try read(MemoryLayout<T>.size).reduce(T.zero) { $0 << 8 | T($1) }
    }

    /// Reserved space must be zero, so a later version can use it safely.
    public mutating func skipZeros(_ count: Int) throws(WireError) {
        guard try read(count).allSatisfy({ $0 == 0 }) else { throw .malformed }
    }

    /// Fails unless the whole message has been read.
    public func finish() throws(WireError) {
        guard remaining == 0 else { throw .malformed }
    }
}
