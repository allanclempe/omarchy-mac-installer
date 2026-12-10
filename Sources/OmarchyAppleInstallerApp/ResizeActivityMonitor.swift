import Darwin
import Foundation
import IOKit
import Observation
import OmarchyAppleInstallerTrustCore
import OmarchyInstallerUXCore

/// Unprivileged, zero-`diskutil`, advisory-only observer for active APFS shrinks.
/// Polls IOKit `IOBlockStorageDriver` counters, `statvfs("/System/Volumes/Data")`,
/// and `/bin/ps` every 5 seconds to display disk activity and surface a calm
/// advisory when a resize appears stalled after eviction.
@MainActor
@Observable
final class ResizeActivityMonitor {
  private(set) var state: ResizeStallState = .active(throughputBytesPerSecond: nil)
  private var detector: ResizeStallDetector
  private var pollingTask: Task<Void, Never>?

  init(mode: ResizeStallDetector.Mode) {
    detector = ResizeStallDetector(mode: mode)
  }

  func start(
    targetContainerBytes: UInt64?,
    initialDiskutilPID: Int32? = nil,
    initialDiskutilStartTime: Date? = nil
  ) {
    guard pollingTask == nil else { return }
    let targetBytes = targetContainerBytes
    let fallbackPID = initialDiskutilPID
    let fallbackStart = initialDiskutilStartTime
    pollingTask = Task { [weak self] in
      while !Task.isCancelled {
        let sample = await Task.detached(priority: .utility) {
          Self.collectSample(
            fallbackTargetBytes: targetBytes,
            fallbackDiskutilPID: fallbackPID,
            fallbackDiskutilStartTime: fallbackStart
          )
        }.value
        guard let self, !Task.isCancelled else { break }
        self.state = self.detector.ingest(sample)
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  func stop() {
    pollingTask?.cancel()
    pollingTask = nil
    detector.reset()
    state = .active(throughputBytesPerSecond: nil)
  }

  struct BootStorageIdentity: Equatable, Sendable {
    let containerDisk: String
    let physicalStore: String?
    let physicalStoreBytes: UInt64?
  }

  struct SelectedResizeProcess: Equatable, Sendable {
    let pid: Int32
    let startTime: Date?
    let targetBytes: UInt64?
  }

  private nonisolated static func collectSample(
    fallbackTargetBytes: UInt64?,
    fallbackDiskutilPID: Int32?,
    fallbackDiskutilStartTime: Date?
  ) -> ResizeStallSample {
    _ = fallbackTargetBytes
    let rawEntries = ActiveAPFSResizeDetector().sampleProcesses()
    var processProbeSucceeded = rawEntries != nil
    let entries = rawEntries ?? []
    let storage = bootStorageIdentity()

    let selected = selectResizeProcess(
      from: entries,
      bootContainerDisk: storage?.containerDisk,
      bootPhysicalStore: storage?.physicalStore,
      fallbackDiskutilPID: fallbackDiskutilPID,
      fallbackDiskutilStartTime: fallbackDiskutilStartTime
    )
    var storagekitdPID: Int32?
    var storagekitdStart: Date?

    for entry in entries {
      let trimmedArgs = entry.arguments.trimmingCharacters(in: .whitespaces)
      if trimmedArgs == "(storagekitd)" {
        // Apple's `ps` prints `(storagekitd)` when argv cannot be read; never
        // mistake unreadable argv for daemon death.
        processProbeSucceeded = false
      } else if isStoragekitd(trimmedArgs) {
        storagekitdPID = entry.pid
        storagekitdStart = entry.startTime
      }
    }

    return ResizeStallSample(
      timestamp: Date(),
      processProbeSucceeded: processProbeSucceeded,
      diskutilPID: selected?.pid,
      diskutilStartTime: selected?.startTime,
      storagekitdPID: storagekitdPID,
      storagekitdStartTime: storagekitdStart,
      ioTotalBytes: blockStorageTotalBytes(bootContainerDisk: storage?.containerDisk),
      volumeTotalBytes: dataVolumeTotalBytes(),
      physicalStoreBytes: storage?.physicalStoreBytes,
      targetContainerBytes: selected?.targetBytes
    )
  }

  nonisolated static func selectResizeProcess(
    from entries: [ObservedProcessEntry],
    bootContainerDisk: String?,
    bootPhysicalStore: String?,
    fallbackDiskutilPID: Int32?,
    fallbackDiskutilStartTime: Date?
  ) -> SelectedResizeProcess? {
    var chosen: SelectedResizeProcess?
    for entry in entries {
      guard let parsed = ActiveAPFSResizeDetector.parseMutatingResizeArguments(entry.arguments),
        targetsBootStorage(
          parsed.storeIdentifier,
          bootContainerDisk: bootContainerDisk,
          bootPhysicalStore: bootPhysicalStore
        )
      else {
        continue
      }
      // Prefer the initially observed PID when present; otherwise track the
      // first matching boot-storage resize (ignoring other containers on disk0
      // and external USB resizes). Never inherit another process's target bytes
      // when argv carries an unparsed size operand (such as "0" or "500g").
      if chosen == nil || entry.pid == fallbackDiskutilPID {
        chosen = SelectedResizeProcess(
          pid: entry.pid,
          startTime: entry.startTime
            ?? (entry.pid == fallbackDiskutilPID ? fallbackDiskutilStartTime : nil),
          targetBytes: parsed.targetBytes
        )
      }
    }
    return chosen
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

  nonisolated static func bootStorageIdentity() -> BootStorageIdentity? {
    guard let container = bootDataContainerDisk() else { return nil }
    let store = physicalStoreInfo(forContainerDisk: container)
    return BootStorageIdentity(
      containerDisk: container,
      physicalStore: store?.bsdName,
      physicalStoreBytes: store?.sizeBytes
    )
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

  /// Resolves the exact physical store BSD name (for example `disk0s2`) and
  /// GPT partition byte size (`IOMedia` `"Size"`) backing the synthesized macOS
  /// boot APFS container via IOKit, with zero `diskutil` calls.
  private nonisolated static func physicalStoreInfo(
    forContainerDisk containerDisk: String
  ) -> (bsdName: String, sizeBytes: UInt64?)? {
    guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, containerDisk) else {
      return nil
    }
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
      guard IOObjectConformsTo(current, "IOMedia") != 0 else { continue }
      let whole =
        (IORegistryEntryCreateCFProperty(current, "Whole" as CFString, kCFAllocatorDefault, 0)?
          .takeRetainedValue() as? Bool) ?? false
      if whole { break }
      if let bsdName = IORegistryEntryCreateCFProperty(
        current, "BSD Name" as CFString, kCFAllocatorDefault, 0
      )?.takeRetainedValue() as? String,
        !bsdName.isEmpty,
        bsdName != containerDisk
      {
        let sizeValue = IORegistryEntryCreateCFProperty(
          current, "Size" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue()
        return (bsdName, nonBooleanCounter(sizeValue))
      }
    }
    return nil
  }

  nonisolated static func targetsBootStorage(
    _ storeIdentifier: String,
    bootContainerDisk: String?,
    bootPhysicalStore: String?
  ) -> Bool {
    if let bootPhysicalStore, storeIdentifier == bootPhysicalStore {
      return true
    }
    if let bootContainerDisk, storeIdentifier == bootContainerDisk {
      return true
    }
    return false
  }

  private nonisolated static func isStoragekitd(_ commandLine: String) -> Bool {
    guard let first = commandLine.split(whereSeparator: \.isWhitespace).first else {
      return false
    }
    let executableName = first.split(separator: "/").last.map(String.init) ?? String(first)
    return executableName == "storagekitd"
  }

  private nonisolated static func dataVolumeTotalBytes() -> UInt64? {
    var fs = statvfs()
    guard statvfs("/System/Volumes/Data", &fs) == 0 else { return nil }
    let (total, overflow) = UInt64(fs.f_blocks).multipliedReportingOverflow(
      by: UInt64(fs.f_frsize)
    )
    return overflow ? nil : total
  }

  private nonisolated static func nonBooleanCounter(_ value: Any?) -> UInt64? {
    guard let number = value as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID()
    else { return nil }
    let signed = number.int64Value
    return signed >= 0 ? UInt64(signed) : nil
  }

  /// Reads cumulative read + write bytes exclusively from the `IOBlockStorageDriver`
  /// ancestor of the resolved boot macOS container disk. Never falls back to an
  /// unverified whole-disk guess if the boot container lookup fails.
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
