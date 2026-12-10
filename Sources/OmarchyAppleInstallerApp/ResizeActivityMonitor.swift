import Darwin
import Foundation
import IOKit
import Observation
import OmarchyAppleInstallerTrustCore
import OmarchyInstallerUXCore

/// Unprivileged, zero-`diskutil` IOKit throughput and process-liveness observer
/// for active APFS resizes. Polls cumulative `IOBlockStorageDriver` byte
/// counters on the target disk (or boot macOS APFS container during live
/// install) every 5 seconds, and on relaunch verifies that the detected
/// `diskutil apfs resizeContainer` process is still running.
@MainActor
@Observable
final class ResizeActivityMonitor {
  enum WatchedResizeState: Equatable {
    case notWatched
    case checking
    case running
    case finished
    case unverifiable
  }

  private(set) var throughputBytesPerSecond: Double?
  private(set) var watchedResizeState: WatchedResizeState = .notWatched
  private var pollingTask: Task<Void, Never>?

  func start(
    targetStoreIdentifier: String? = nil,
    watchedResizePID: Int32? = nil,
    watchProcess: Bool = false
  ) {
    guard pollingTask == nil else { return }
    watchedResizeState = watchProcess ? .checking : .notWatched
    pollingTask = Task { [weak self] in
      var previous: (timestamp: Date, totalBytes: UInt64)?
      while !Task.isCancelled {
        let sample = await Task.detached(priority: .utility) {
          let processState: WatchedResizeState
          if watchProcess {
            processState = Self.pollWatchedResizeState(
              pid: watchedResizePID,
              storeIdentifier: targetStoreIdentifier
            )
          } else {
            processState = .notWatched
          }
          let bsdTarget = targetStoreIdentifier ?? Self.bootDataContainerDisk()
          let bytes = Self.blockStorageTotalBytes(forBSDName: bsdTarget)
          return (processState, bytes)
        }.value
        guard let self, !Task.isCancelled else { break }
        if watchProcess {
          self.watchedResizeState = sample.0
          if sample.0 == .finished {
            self.throughputBytesPerSecond = nil
            break
          }
          if sample.0 == .unverifiable {
            self.throughputBytesPerSecond = nil
            previous = nil
            try? await Task.sleep(for: .seconds(5))
            continue
          }
        }
        let now = Date()
        if let totalBytes = sample.1 {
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
    watchedResizeState = .notWatched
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

  nonisolated static func normalizeBSDName(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let stripped = trimmed.hasPrefix("/dev/") ? String(trimmed.dropFirst(5)) : trimmed
    guard stripped.hasPrefix("disk"),
      stripped.range(of: #"\Adisk[0-9]+(s[0-9]+)*\z"#, options: .regularExpression) != nil
    else { return nil }
    return stripped
  }

  nonisolated static func pollWatchedResizeState(
    pid: Int32?,
    storeIdentifier: String?,
    detect: () -> ActiveAPFSResizeDetectionResult = { ActiveAPFSResizeDetector().detect() }
  ) -> WatchedResizeState {
    switch detect() {
    case .none:
      return .finished
    case .probeFailed:
      return .unverifiable
    case .active(let processes, let unreadablePIDs):
      let expectedStore = normalizeBSDName(storeIdentifier)
      let stillPresent = processes.contains { process in
        if let pid, process.pid != pid {
          return false
        }
        if let expectedStore, normalizeBSDName(process.storeIdentifier) != expectedStore {
          return false
        }
        return true
      }
      if stillPresent {
        return .running
      }
      // If the watched PID's argv became unreadable (`(diskutil)`) alongside
      // another readable resize, treat it as unverifiable rather than finished.
      if let pid {
        return unreadablePIDs.contains(pid) ? .unverifiable : .finished
      }
      return unreadablePIDs.isEmpty ? .finished : .unverifiable
    }
  }

  struct PreGPTChain: Equatable, Sendable {
    let ids: Set<UInt64>
    /// True only when the IOKit walk reached `IOGUIDPartitionScheme` or
    /// `IOBlockStorageDriver` without any `IORegistryEntry` failure or hop limit.
    let complete: Bool
  }

  /// Classifies whether `storeIdentifier` (for example `disk0s2` or `disk3`)
  /// resolves in IOKit to the boot macOS APFS container or its underlying
  /// physical store partition (stopping before `IOGUIDPartitionScheme` so
  /// sibling partitions on `disk0` and external drives classify as `.nonBootDisk`),
  /// returning `.unknown` whenever `statfs` fails or either IOKit walk is
  /// empty/incomplete rather than misclaiming a non-boot disk. Uses zero `diskutil` calls.
  nonisolated static func classifyTarget(
    _ storeIdentifier: String?,
    bootDiskResolver: () -> String? = bootDataContainerDisk,
    preGPTChainResolver: (String) -> PreGPTChain = preGPTRegistryChain(forBSDName:)
  ) -> ActiveResizeTargetKind {
    guard let targetBSD = normalizeBSDName(storeIdentifier),
      let bootDisk = bootDiskResolver()
    else { return .unknown }
    if targetBSD == bootDisk {
      return .bootContainer
    }
    let bootChain = preGPTChainResolver(bootDisk)
    let targetChain = preGPTChainResolver(targetBSD)
    if !bootChain.ids.isDisjoint(with: targetChain.ids) {
      return .bootContainer
    }
    guard bootChain.complete, targetChain.complete,
      !bootChain.ids.isEmpty, !targetChain.ids.isEmpty
    else {
      return .unknown
    }
    return .nonBootDisk
  }

  private nonisolated static func preGPTRegistryChain(forBSDName bsdName: String) -> PreGPTChain {
    guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else {
      return PreGPTChain(ids: [], complete: false)
    }
    let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
    guard media != 0 else {
      return PreGPTChain(ids: [], complete: false)
    }
    defer { IOObjectRelease(media) }

    var ids = Set<UInt64>()
    var current: io_registry_entry_t = media
    IOObjectRetain(current)
    defer { IOObjectRelease(current) }

    for _ in 0..<16 {
      if IOObjectConformsTo(current, "IOGUIDPartitionScheme") != 0
        || IOObjectConformsTo(current, "IOBlockStorageDriver") != 0
      {
        return PreGPTChain(ids: ids, complete: true)
      }
      var entryID: UInt64 = 0
      guard IORegistryEntryGetRegistryEntryID(current, &entryID) == KERN_SUCCESS else {
        return PreGPTChain(ids: ids, complete: false)
      }
      ids.insert(entryID)
      var parent: io_registry_entry_t = 0
      guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS,
        parent != 0
      else {
        return PreGPTChain(ids: ids, complete: false)
      }
      IOObjectRelease(current)
      current = parent
    }
    return PreGPTChain(ids: ids, complete: false)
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
  /// ancestor of `bsdName` (for example `disk0s2`, `disk3`, or an external disk).
  nonisolated static func blockStorageTotalBytes(forBSDName bsdName: String?) -> UInt64? {
    guard let normalized = normalizeBSDName(bsdName),
      let matching = IOBSDNameMatching(kIOMainPortDefault, 0, normalized)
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
