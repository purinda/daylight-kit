import DaylightWire
import Foundation
import Network
import Security

/// One RFC 8489 Binding transaction. The server receives only a random
/// transaction identifier, never an account, host or pairing identifier.
struct STUNBinding: Sendable {
    private static let cookie: UInt32 = 0x2112_A442
    let request: Data

    init() throws(DirectConnectionError) {
        var random = [UInt8](repeating: 0, count: 12)
        guard SecRandomCopyBytes(kSecRandomDefault, 12, &random) == errSecSuccess else { throw .failed }
        var packet = ByteWriter(capacity: 20)
        packet.appendBigEndian(UInt16(1))
        packet.appendZeros(2)
        packet.appendBigEndian(Self.cookie)
        packet.append(random)
        request = packet.data
    }

    func mappedEndpoint(in reply: Data, scope: InternetEndpoint.Scope) throws(WireError) -> InternetEndpoint {
        var packet = ByteReader(reply)
        guard try packet.readBigEndian(UInt16.self) == 0x0101 else { throw .malformed }
        let length = try Int(packet.readBigEndian(UInt16.self))
        guard try packet.read(16) == request.suffix(16), length == packet.remaining else { throw .malformed }

        var mapping: InternetEndpoint?
        while packet.remaining > 0 {
            let kind = try packet.readBigEndian(UInt16.self)
            let length = try Int(packet.readBigEndian(UInt16.self))
            var value = try ByteReader(packet.read(length))
            _ = try packet.read((4 - length % 4) % 4)
            guard kind == 0x0020 else { continue } // XOR-MAPPED-ADDRESS
            guard mapping == nil, length == 8, try value.readBigEndian(UInt16.self) == 1 else { throw .malformed }
            let port = try value.readBigEndian(UInt16.self) ^ UInt16(Self.cookie >> 16)
            let ip = try value.readBigEndian(UInt32.self) ^ Self.cookie
            guard let address = IPv4Address(withUnsafeBytes(of: ip.bigEndian) { Data($0) }) else { throw .malformed }
            mapping = try InternetEndpoint(address, port: port, scope: scope)
        }
        guard let mapping else { throw .malformed }
        return mapping
    }
}
