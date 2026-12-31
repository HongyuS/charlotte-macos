// SPDX-License-Identifier: GPL-3.0-only

import CharlotteMedia
import Foundation
import Testing

@Suite("Decryption Key Math")
struct DecryptionKeyTests {
    @Test(
        "Filename key matches upstream reference vectors",
        arguments: [
            ("Cs_NodKrai_AQ60161901_BSHMO_Boy", UInt64(24_858_672_235_870_171)),
            ("MDAQ001_OP", UInt64(2_180_990)),
            ("MDAQ001_OPNew_Part1", UInt64(2_180_990)),
            ("MDAQ001_OPNew_Part2_PlayerBoy", UInt64(2_180_990)),
            ("MDAQ001_OPNew_Part2_PlayerGirl", UInt64(2_180_990)),
        ]
    )
    func filenameKeyMatchesReference(stem: String, expected: UInt64) {
        #expect(DecryptionKey.calculateKeyFromFilename(stem) == expected)
    }

    @Test
    func `wrapKey maps zero and multiples of 2^56 to 1 << 56`() {
        #expect(DecryptionKey.wrapKey(0) == (1 << 56))
        #expect(DecryptionKey.wrapKey(1 << 56) == (1 << 56))
        #expect(DecryptionKey.wrapKey(3 << 56) == (1 << 56))
        #expect(DecryptionKey.wrapKey(42) == 42)
        #expect(DecryptionKey.wrapKey((1 << 56) | 0x1234) == 0x1234)
        #expect(DecryptionKey.calculateKeyFromFilename("") == (1 << 56))
    }

    @Test
    func `Long filename key derivation does not overflow UInt64`() {
        let longStem = String(repeating: "Cs_VeryLongCutsceneName_", count: 8)
        let key = DecryptionKey.calculateKeyFromFilename(longStem)
        #expect(key > 0 && key <= (1 << 56))
    }

    @Test
    func `legacyKey and videoKey round-trip including wraparound`() {
        let stem = "Cs_NodKrai_AQ60161901_BSHMO_Boy"
        let filenameKey = DecryptionKey.calculateKeyFromFilename(stem)
        let videoKeys: [UInt64] = [0, 1, 123_456_789, keyMask56 - filenameKey, keyMask56]

        for videoKey in videoKeys {
            let legacy = DecryptionKey.legacyKey(videoKey: videoKey, stem: stem)
            #expect(legacy.aesKey == nil)
            let recovered = DecryptionKey.videoKey(fromCombined: legacy.combined, stem: stem)
            #expect(recovered == (videoKey & keyMask56))
        }
    }
}
