import CoreGraphics
import Darwin
import Foundation
import IOKit

/// VESA MCCS codes for monitor hardware controls sent over DDC/CI.
enum VCPCode: UInt8 {
    case brightness = 0x10
    case speakerVolume = 0x62
    /// 1 = muted, 2 = unmuted.
    case speakerMute = 0x8D
}

struct VCPReading: Equatable {
    let current: UInt16
    let maximum: UInt16

    /// Parses a DDC/CI "Get VCP Feature" reply: 6E 88 02 result code type maxHi maxLo curHi curLo checksum.
    init?(reply: [UInt8], code: VCPCode) {
        guard reply.count == 11, reply.dropLast().reduce(0x50, ^) == reply[10],
              reply[2] == 0x02, reply[3] == 0x00, reply[4] == code.rawValue else { return nil }
        maximum = UInt16(reply[6]) << 8 | UInt16(reply[7])
        current = UInt16(reply[8]) << 8 | UInt16(reply[9])
    }

    init(current: UInt16, maximum: UInt16) {
        self.current = current
        self.maximum = maximum
    }
}

/// Monitor hardware controls over the display cable. `IOAVServiceDDC` is the real implementation; tests fake it.
protocol MonitorDDC: AnyObject {
    var isAvailable: Bool { get }
    /// Returns every matched display, with its EDID UUID when available for audio routing.
    func reloadPorts(for displays: [CGDirectDisplayID]) async -> [CGDirectDisplayID: String?]
    func read(_ code: VCPCode, display: CGDirectDisplayID) async -> VCPReading?
    func write(_ code: VCPCode, value: UInt16, display: CGDirectDisplayID) async -> Bool
}

struct DDCPortIdentity: Hashable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32

    /// Pairs ports with displays. Monitors that share vendor, model and serial can't be told apart, so they stay unpaired.
    static func pair(ports: [DDCPortIdentity], displays: [CGDirectDisplayID: DDCPortIdentity]) -> [CGDirectDisplayID: Int] {
        var paired: [CGDirectDisplayID: Int] = [:]
        for (id, identity) in displays {
            let portIndexes = ports.indices.filter { ports[$0] == identity }
            guard portIndexes.count == 1, displays.values.filter({ $0 == identity }).count == 1 else { continue }
            paired[id] = portIndexes[0]
        }
        return paired
    }
}

extension DDCPortIdentity {
    init(display id: CGDirectDisplayID) {
        self.init(vendor: CGDisplayVendorNumber(id), model: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id))
    }
}

/// DDC/CI over IOAVService, an undocumented Apple silicon API loaded at runtime like SkyLight in `DisplayConnection`.
/// All I2C traffic runs on one serial queue.
final class IOAVServiceDDC: MonitorDDC, @unchecked Sendable {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let api: (create: Create, read: Transfer, write: Transfer)? = {
        guard let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let create = dlsym(library, "IOAVServiceCreateWithService"),
              let read = dlsym(library, "IOAVServiceReadI2C"),
              let write = dlsym(library, "IOAVServiceWriteI2C") else {
            dlclose(library)
            return nil
        }
        return (unsafeBitCast(create, to: Create.self), unsafeBitCast(read, to: Transfer.self),
                unsafeBitCast(write, to: Transfer.self))
    }()

    private static let writeInterval: UInt64 = 50_000_000 // ns between writes; faster writes are dropped by some monitors.

    private let queue = DispatchQueue(label: "MacMonitorControl.ddc")
    // Accessed only on `queue`.
    private var services: [CGDirectDisplayID: (service: CFTypeRef, identity: DDCPortIdentity)] = [:]
    private var lastWrite: [CGDirectDisplayID: UInt64] = [:]

    var isAvailable: Bool { Self.api != nil }

    func reloadPorts(for displays: [CGDirectDisplayID]) async -> [CGDirectDisplayID: String?] {
        await onQueue { [self] in
            services.removeAll()
            guard let api = Self.api else { return [:] }
            let ports = Self.externalPorts(api)
            let identities = Dictionary(uniqueKeysWithValues: displays.map { ($0, DDCPortIdentity(display: $0)) })
            var uuids: [CGDirectDisplayID: String?] = [:]
            for (id, index) in DDCPortIdentity.pair(ports: ports.map(\.identity), displays: identities) {
                let port = ports[index]
                services[id] = (port.service, port.identity)
                uuids.updateValue(port.edidUUID, forKey: id)
            }
            return uuids
        }
    }

    func read(_ code: VCPCode, display: CGDirectDisplayID) async -> VCPReading? {
        await onQueue { [self] in
            transfer([0x82, 0x01, code.rawValue], display: display, replyLength: 11)
                .flatMap { VCPReading(reply: $0, code: code) }
        }
    }

    func write(_ code: VCPCode, value: UInt16, display: CGDirectDisplayID) async -> Bool {
        await onQueue { [self] in
            transfer([0x84, 0x03, code.rawValue, UInt8(value >> 8), UInt8(value & 0xFF)], display: display, replyLength: 0) != nil
        }
    }

    private func onQueue<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// Sends one DDC/CI message to the monitor (I2C address 0x37), retrying a few times. Runs on `queue`.
    private func transfer(_ message: [UInt8], display: CGDirectDisplayID, replyLength: Int) -> [UInt8]? {
        guard let api = Self.api, let port = services[display], CGDisplayIsOnline(display) != 0,
              port.identity == DDCPortIdentity(display: display) else { return nil }
        let service = port.service
        var packet = message + [message.reduce(0x6E ^ 0x51, ^)]
        for attempt in 0..<3 {
            if attempt > 0 { usleep(20_000) }
            let elapsed = DispatchTime.now().uptimeNanoseconds - lastWrite[display, default: 0]
            if elapsed < Self.writeInterval { usleep(useconds_t((Self.writeInterval - elapsed) / 1000)) }
            let wrote = api.write(service, 0x37, 0x51, &packet, UInt32(packet.count)) == kIOReturnSuccess
            lastWrite[display] = DispatchTime.now().uptimeNanoseconds
            guard wrote else { continue }
            guard replyLength > 0 else { return [] }

            usleep(50_000) // DDC/CI gives the monitor at least 40 ms to prepare its reply.
            var reply = [UInt8](repeating: 0, count: replyLength)
            if api.read(service, 0x37, 0x51, &reply, UInt32(replyLength)) == kIOReturnSuccess,
               reply.dropLast().reduce(0x50, ^) == reply[replyLength - 1] {
                return reply
            }
        }
        return nil
    }

    /// Each external DCPAVServiceProxy shares a dispext node with the framebuffer that carries the monitor's EDID attributes.
    private static func externalPorts(
        _ api: (create: Create, read: Transfer, write: Transfer)
    ) -> [(identity: DDCPortIdentity, edidUUID: String?, service: CFTypeRef)] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator)
                == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var ports: [(identity: DDCPortIdentity, edidUUID: String?, service: CFTypeRef)] = []
        while case let proxy = IOIteratorNext(iterator), proxy != 0 {
            defer { IOObjectRelease(proxy) }
            guard property(proxy, "Location") as? String == "External",
                  let framebuffer = framebuffer(near: proxy) else { continue }
            defer { IOObjectRelease(framebuffer) }
            guard let attributes = (property(framebuffer, "DisplayAttributes") as? [String: Any])?["ProductAttributes"]
                    as? [String: Any],
                  let vendor = attributes["LegacyManufacturerID"] as? NSNumber,
                  let model = attributes["ProductID"] as? NSNumber,
                  let service = api.create(kCFAllocatorDefault, proxy)?.takeRetainedValue() else { continue }
            let serial = (attributes["SerialNumber"] as? NSNumber)?.uint32Value ?? 0
            ports.append((DDCPortIdentity(vendor: vendor.uint32Value, model: model.uint32Value, serial: serial),
                          property(framebuffer, "EDID UUID") as? String, service))
        }
        return ports
    }

    /// The proxy's parent is named like "dispext0:dcpav-service-epic:0"; the framebuffer with DisplayAttributes is a
    /// child of the "dispext0" node. Caller releases the result.
    private static func framebuffer(near proxy: io_registry_entry_t) -> io_registry_entry_t? {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(proxy, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
        var name = [CChar](repeating: 0, count: MemoryLayout<io_name_t>.size)
        let named = IORegistryEntryGetName(parent, &name)
        IOObjectRelease(parent)
        guard named == KERN_SUCCESS,
              let node = String(cString: name).split(separator: ":").first, node.hasPrefix("disp") else { return nil }

        let device = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching(String(node)))
        guard device != 0 else { return nil }
        defer { IOObjectRelease(device) }
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(children) }
        while case let child = IOIteratorNext(children), child != 0 {
            if property(child, "DisplayAttributes") != nil { return child }
            IOObjectRelease(child)
        }
        return nil
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
