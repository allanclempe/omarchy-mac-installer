import Darwin
import Foundation
import IOKit
import Observation

/// Unprivileged, zero-`diskutil` IOKit throughput observer for active APFS
/// resizes. Polls cumulative `IOBlockStorageDriver` byte counters on the boot
/// macOS APFS container every 5 seconds to display disk activity.
@MainActor
@Observable
final class ResizeActivityMonitor {
  private(set) var throughputBytesPerSecond: Double?
  private var pollingTask: Task<Void, Never>?

  func start() {
    guard pollingTask == nil else { return }
    pollingTask = Task { [weak self] in
      var previous: (timestamp: Date, totalBytes: UInt64)?
      while !Task.isCancelled {
        let reading = await Task.detached(priority: .utility) {
          Self.blockStorageTotalBytes(bootContainerDisk: Self.bootDataContainerDisk())
        }.value
        guard let self, !Task.isCancelled else { break }
        let now = Date()
        if let totalBytes = reading {
          if let last = previous {
            let dt = now.timeIntervalSince(last.timestamp)
            if dt > 0, dt <= 30, totalBytes >= last.totalBytes {
              self.throughputBytesPerSecond = Double(totalBytes - last.totalBytes) / dt
            } else {
              self.throughputBytesPerSecond = nil
            }
          }
          previous = (now, totalBytes)
        } else {
          previous = nil
          self.throughputBytesPerSecond = nil
        }
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  func stop() {
    pollingTask?.cancel()
    pollingTask = nil
    throughputBytesPerSecond = nil
  }

  nonisolated static func containerDisk(fromMountDevice raw: String) -> String? {
    let trimmed = raw.hasPrefix("/dev/") ? String(raw.dropFirst(5)) : raw
    guard trimmed.hasPrefix("disk") else { return nil }
    let digitsStart = trimmed.index(trimmed.startIndex, offsetBy: 4)
    let rest = trimmed[digitsStart...]
    guard let sliceIndex = rest.firstIndex(of: "s"), sliceIndex > digitsStart else {
      return nil
    }
    let digits = trimmed[digitsStart..<sliceIndex]
    guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
      return nil
    }
    return String(trimmed[..<sliceIndex])
  }

  private nonisolated static func bootDataContainerDisk() -> String? {
    var fs = statfs()
    guard statfs("/System/Volumes/Data", &fs) == 0 else { return nil }
    let raw = withUnsafePointer(to: &fs.f_mntfromname) { pointer in
      pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
        String(cString: $0)
      }
    }
    return containerDisk(fromMountDevice: raw)
  }

  private nonisolated static func nonBooleanCounter(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID()
    else { return nil }
    let signed = number.int64Value
    return signed >= 0 ? UInt64(signed) : nil
  }

  /// Reads cumulative read + write bytes from the `IOBlockStorageDriver`
  /// ancestor of the resolved boot macOS container disk.
  nonisolated static func blockStorageTotalBytes(bootContainerDisk: String?) -> UInt64? {
    guard let bootContainerDisk,
      let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bootContainerDisk)
    else { return nil }
    let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    guard media != 0 else { return nil }
    defer { IOObjectRelease(media) }

    var current: io_registry_entry_t = media
    IOObjectRetain(current)
    defer { IOObjectRelease(current) }

    for _ in 0..<16 {
      var parent: io_registry_entry_t = 0
      guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS,
        parent != 0
      else { break }
      IOObjectRelease(current)
      current = parent
      if IOObjectConformsTo(current, "IOBlockStorageDriver") != 0 {
        guard
          let unmanaged = IORegistryEntryCreateCFProperty(
            current, "Statistics" as CFString, kCFAllocatorDefault, 0
          ),
          let stats = unmanaged.takeRetainedValue() as? [String: Any],
          let readBytes = nonBooleanCounter(stats["Bytes (Read)"]),
          let writeBytes = nonBooleanCounter(stats["Bytes (Write)"])
        else { return nil }
        return readBytes &+ writeBytes
      }
    }
    return nil
  }
}
