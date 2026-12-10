import Foundation

/// Reads chunks repeatedly from `readNext` and passes each non-empty chunk to
/// `body`, draining an Objective-C `autoreleasepool` every iteration so bridged
/// `NSData` buffers from `FileHandle.read(upToCount:)` never accumulate across
/// multi-GB artifact copies, imports, or hashes.
func streamChunksAutoreleased(
  readNext: () throws -> Data?,
  body: (Data) throws -> Void
) throws {
  while true {
    let hasMore: Bool = try autoreleasepool {
      guard let chunk = try readNext(), !chunk.isEmpty else {
        return false
      }
      try body(chunk)
      return true
    }
    if !hasMore { break }
  }
}

/// Streams chunks of up to `chunkBytes` from `handle`, draining an
/// `autoreleasepool` on every iteration.
func streamChunksAutoreleased(
  from handle: FileHandle,
  chunkBytes: Int = 1_048_576,
  body: (Data) throws -> Void
) throws {
  try streamChunksAutoreleased(
    readNext: { try handle.read(upToCount: chunkBytes) },
    body: body
  )
}
