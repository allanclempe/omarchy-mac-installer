#if os(macOS)
  import Foundation

  public struct InstallerAssetPreparationRequest: Sendable {
    public let host: AppleSiliconHostInspection
    public let catalogPayload: Data
    public let catalogSignature: Data
    public let trustRoot: AppOwnedTrustRoot
    public let validationTime: Date
    /// The channel whose URL the catalog came from; nil only where there is no
    /// destination to check against.
    public let expectedChannel: String?
    public let previouslyAcceptedCatalog: AcceptedCatalogIdentity?
    public let installerVersion: InstallerVersion?
    public let stagingDirectory: URL

    public init(
      host: AppleSiliconHostInspection,
      catalogPayload: Data,
      catalogSignature: Data,
      trustRoot: AppOwnedTrustRoot,
      validationTime: Date,
      expectedChannel: String?,
      previouslyAcceptedCatalog: AcceptedCatalogIdentity? = nil,
      installerVersion: InstallerVersion? = nil,
      stagingDirectory: URL
    ) {
      self.host = host
      self.catalogPayload = catalogPayload
      self.catalogSignature = catalogSignature
      self.trustRoot = trustRoot
      self.validationTime = validationTime
      self.expectedChannel = expectedChannel
      self.previouslyAcceptedCatalog = previouslyAcceptedCatalog
      self.installerVersion = installerVersion
      self.stagingDirectory = stagingDirectory
    }
  }

  public struct PreparedInstallerAssets: Sendable {
    public let catalogIdentity: AcceptedCatalogIdentity
    public let installer: PinnedInstallerRecord
    public let engine: StagedInstallerArtifact
    public let metadata: StagedInstallerArtifact
    public let payload: StagedInstallerArtifact
    public let repairManifest: StagedInstallerArtifact?
    public let installerCompatibility: InstallerCompatibility?

    /// Room beyond the staged downloads for the app handoff's full-copy
    /// fallback and the helper's verified copy, both of which remain on macOS
    /// while the engine checks resize limits.
    public var additionalHandoffBytes: UInt64 {
      let artifacts = [engine, metadata, payload] + (repairManifest.map { [$0] } ?? [])
      var total: UInt64 = 0
      for staged in artifacts {
        let (copies, copyOverflow) = staged.artifact.expectedSizeBytes.multipliedReportingOverflow(
          by: 2)
        let (sum, sumOverflow) = total.addingReportingOverflow(copies)
        guard !copyOverflow, !sumOverflow else {
          return UInt64.max
        }
        total = sum
      }
      return total
    }

    /// What planning withholds from Linux. The payload downloads while the
    /// engine inspects the disk, so the part not yet on the volume is reserved
    /// too; otherwise the ceiling would depend on how far the download got.
    public func planningReserveBytes(payloadBytesOnDisk: UInt64) -> UInt64 {
      let size = payload.artifact.expectedSizeBytes
      let outstanding = size - min(size, payloadBytesOnDisk)
      let (total, overflow) = additionalHandoffBytes.addingReportingOverflow(outstanding)
      return overflow ? UInt64.max : total
    }

    public init(
      catalogIdentity: AcceptedCatalogIdentity,
      installer: PinnedInstallerRecord,
      engine: StagedInstallerArtifact,
      metadata: StagedInstallerArtifact,
      payload: StagedInstallerArtifact,
      repairManifest: StagedInstallerArtifact? = nil,
      installerCompatibility: InstallerCompatibility? = nil
    ) {
      self.catalogIdentity = catalogIdentity
      self.installer = installer
      self.engine = engine
      self.metadata = metadata
      self.payload = payload
      self.repairManifest = repairManifest
      self.installerCompatibility = installerCompatibility
    }
  }

  public enum InstallerAssetPreparationError: Error, Equatable, Sendable {
    case hostBlocked(String)
    case unsupportedDevice(String)
    /// The channel's verified catalog admits no Mac at all: the channel has
    /// no Mac release yet, whatever this Mac is.
    case noMacRelease
    /// The signed catalog does not list this Mac. Carries the Mac's model
    /// identifier (hw.model) and the catalog's admitted device identifiers so
    /// the app can say which Macs this release supports.
    case notInCatalog(
      deviceIdentifier: String,
      modelIdentifier: String,
      supportedDeviceIdentifiers: [String]
    )
    case deliveryMetadataUnavailable
    case installerOutdated(
      current: InstallerVersion,
      minimum: InstallerVersion,
      downloadURL: URL
    )
  }

  public struct InstallerAssetPreparer: Sendable {
    private let trustCore: AppleInstallerTrustCore
    private let stager: VerifiedArtifactStager

    public init() {
      trustCore = AppleInstallerTrustCore()
      stager = VerifiedArtifactStager()
    }

    init(stager: VerifiedArtifactStager) {
      trustCore = AppleInstallerTrustCore()
      self.stager = stager
    }

    public func prepare(
      _ request: InstallerAssetPreparationRequest,
      progress: ArtifactStagingProgressHandler? = nil,
      previouslyPrepared: PreparedInstallerAssets? = nil,
      includePayload: Bool = true,
      onCatalogValidated: (@Sendable (AcceptedCatalogIdentity) throws -> Void)? = nil
    ) async throws -> PreparedInstallerAssets {
      let deviceIdentifier = try validateHost(request.host)

      let catalog = try trustCore.validateSupportCatalog(
        payload: request.catalogPayload,
        signature: request.catalogSignature,
        trustRoot: request.trustRoot,
        now: request.validationTime,
        expectedChannel: request.expectedChannel,
        previouslyAccepted: request.previouslyAcceptedCatalog
      )
      try onCatalogValidated?(catalog.acceptedIdentity)
      if let compatibility = catalog.installerCompatibility,
        let current = request.installerVersion,
        !compatibility.accepts(current)
      {
        throw InstallerAssetPreparationError.installerOutdated(
          current: current,
          minimum: compatibility.minimumVersion,
          downloadURL: compatibility.downloadURL
        )
      }
      guard !catalog.deviceIdentifiers.isEmpty else {
        throw InstallerAssetPreparationError.noMacRelease
      }
      guard
        case .admitted(let installer) = catalog.admission(
          for: deviceIdentifier
        )
      else {
        throw InstallerAssetPreparationError.notInCatalog(
          deviceIdentifier: deviceIdentifier,
          modelIdentifier: request.host.identity.model,
          supportedDeviceIdentifiers: catalog.deviceIdentifiers
        )
      }
      guard let delivery = installer.delivery else {
        throw InstallerAssetPreparationError.deliveryMetadataUnavailable
      }
      // Two releases can name an artifact identically (every channel ships an
      // installer_data.json) with different bytes. Staging by release keeps a
      // channel switch from tripping over the previous channel's download.
      let stagingDirectory = try Self.releaseStagingDirectory(
        for: installer,
        in: request.stagingDirectory
      )

      if let previous = previouslyPrepared, previous.installer == installer {
        var artifacts = [previous.engine, previous.metadata]
        if includePayload {
          artifacts.append(previous.payload)
        }
        artifacts += previous.repairManifest.map { [$0] } ?? []
        let available = artifacts.allSatisfy { staged in
          guard
            staged.fileURL.deletingLastPathComponent().standardizedFileURL
              == stagingDirectory.standardizedFileURL,
            let values = try? staged.fileURL.resourceValues(forKeys: [
              .isRegularFileKey, .fileSizeKey,
            ]),
            values.isRegularFile == true,
            let size = values.fileSize, size >= 0
          else { return false }
          return UInt64(size) == staged.artifact.expectedSizeBytes
        }
        if available {
          // Reuse for planning only. Handoff and root import still verify bytes.
          return PreparedInstallerAssets(
            catalogIdentity: catalog.acceptedIdentity, installer: installer,
            engine: previous.engine, metadata: previous.metadata, payload: previous.payload,
            repairManifest: previous.repairManifest,
            installerCompatibility: catalog.installerCompatibility
          )
        }
      }

      async let engine = stager.stage(
        delivery.engine,
        in: stagingDirectory,
        progress: progress
      )
      async let metadata = stager.stage(
        delivery.metadata,
        in: stagingDirectory,
        progress: progress
      )
      async let repairManifest = stageRepairManifest(
        delivery.repairManifest,
        in: stagingDirectory,
        progress: progress
      )
      if includePayload {
        async let payload = stager.stage(
          delivery.payload,
          in: stagingDirectory,
          progress: progress
        )
        return PreparedInstallerAssets(
          catalogIdentity: catalog.acceptedIdentity,
          installer: installer,
          engine: try await engine,
          metadata: try await metadata,
          payload: try await payload,
          repairManifest: try await repairManifest,
          installerCompatibility: catalog.installerCompatibility
        )
      }

      let stagedPayload: StagedInstallerArtifact
      if let previous = previouslyPrepared, previous.installer == installer,
        payloadFileIsPresent(previous.payload)
      {
        stagedPayload = previous.payload
      } else {
        stagedPayload = StagedInstallerArtifact(
          artifact: delivery.payload,
          fileURL: stagingDirectory.appendingPathComponent(
            delivery.payload.fileName,
            isDirectory: false
          ),
          reusedExistingFile: false
        )
      }
      return PreparedInstallerAssets(
        catalogIdentity: catalog.acceptedIdentity,
        installer: installer,
        engine: try await engine,
        metadata: try await metadata,
        payload: stagedPayload,
        repairManifest: try await repairManifest,
        installerCompatibility: catalog.installerCompatibility
      )
    }

    static func releaseStagingDirectory(
      for installer: PinnedInstallerRecord,
      in stagingDirectory: URL
    ) throws -> URL {
      let revision = installer.evidenceRevision
      guard revision.range(of: "^[0-9a-z][0-9a-z.-]*$", options: .regularExpression) != nil,
        revision != ".", revision != ".."
      else {
        throw InstallerAssetPreparationError.deliveryMetadataUnavailable
      }
      return stagingDirectory.appendingPathComponent(revision, isDirectory: true)
    }

    private func stageRepairManifest(
      _ artifact: PinnedInstallerArtifact?,
      in stagingDirectory: URL,
      progress: ArtifactStagingProgressHandler?
    ) async throws -> StagedInstallerArtifact? {
      guard let artifact else {
        return nil
      }
      return try await stager.stage(
        artifact,
        in: stagingDirectory,
        progress: progress
      )
    }

    public func stagePayload(
      _ artifact: PinnedInstallerArtifact,
      in stagingDirectory: URL,
      progress: ArtifactStagingProgressHandler? = nil
    ) async throws -> StagedInstallerArtifact {
      try await stager.stage(
        artifact,
        in: stagingDirectory,
        progress: progress
      )
    }

    private func payloadFileIsPresent(_ staged: StagedInstallerArtifact) -> Bool {
      guard
        let values = try? staged.fileURL.resourceValues(forKeys: [
          .isRegularFileKey, .fileSizeKey,
        ]),
        values.isRegularFile == true,
        let size = values.fileSize, size >= 0
      else {
        return false
      }
      return UInt64(size) == staged.artifact.expectedSizeBytes
    }

    func validateHost(
      _ host: AppleSiliconHostInspection
    ) throws -> String {
      if case .blocked(let reason) = host.eligibility {
        throw InstallerAssetPreparationError.hostBlocked(reason)
      }
      return host.identity.deviceIdentifier
    }
  }
#endif
