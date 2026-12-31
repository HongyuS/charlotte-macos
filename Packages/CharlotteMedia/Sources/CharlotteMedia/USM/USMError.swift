// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Errors raised while parsing, decrypting, or demuxing CRIWARE `.usm` containers.
public enum USMError: Error, Sendable, Equatable {
    /// A chunk header declared an invalid `dataOffset` (`< 0x18`) or negative payload length.
    case corruptChunk(offset: Int)
    /// A chunk header declared a payload extending past the end of the file.
    case truncatedChunk(offset: Int)
    /// The leading `@SFV` `@UTF` video header table is malformed or truncated.
    case corruptVideoHeader
    /// A v7.1+ stream-cipher file (non-nil `nonce`) was demuxed without an AES-128 key.
    case missingAESKey
    /// An AES-128-CTR key had a length other than 16 bytes.
    case invalidAESKeyLength(Int)
    /// `CommonCrypto` returned a non-zero status code during AES-128-CTR decryption.
    case cryptoFailure(status: Int32)
}
