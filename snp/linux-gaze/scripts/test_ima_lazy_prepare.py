#!/usr/bin/env python3
"""Unit tests for the lazy-IMA v2/v3 companion layouts."""

import hashlib
import importlib.util
import pathlib
import struct
import tempfile
import unittest


SCRIPT = pathlib.Path(__file__).with_name("ima_lazy_prepare.py")
SPEC = importlib.util.spec_from_file_location("ima_lazy_prepare", SCRIPT)
PREPARE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PREPARE)


class LazyImaFormatTests(unittest.TestCase):
    def setUp(self):
        self.hashes = [
            hashlib.sha256(f"block-{index}".encode()).digest()
            for index in range(129)
        ]

    def build_v3(self):
        return PREPARE.build_v3_companion(
            self.hashes, "sha256", nr_pages=129, block_pages=1
        )

    def unpack_header(self, companion):
        return struct.unpack_from(
            PREPARE.IMA_LAZY_V3_HEADER_FORMAT, companion
        )

    def test_v3_header_is_fixed_and_self_consistent(self):
        companion, root_hash, open_bytes, metadata_pages = self.build_v3()
        header = self.unpack_header(companion)

        self.assertEqual(PREPARE.IMA_LAZY_V3_HEADER_SIZE, 64)
        self.assertEqual(header[0], PREPARE.IMA_LAZY_V3_MAGIC)
        self.assertEqual(header[1], PREPARE.IMA_LAZY_XATTR_VERSION)
        self.assertEqual(header[3], PREPARE.IMA_LAZY_V3_HEADER_SIZE)
        self.assertEqual(header[6], len(self.hashes))
        self.assertEqual(header[8], 128)
        self.assertEqual(header[9], metadata_pages)
        self.assertEqual(header[10], PREPARE.IMA_LAZY_V3_HEADER_SIZE)
        self.assertEqual(header[11], open_bytes)
        self.assertEqual(header[12], len(companion))
        self.assertEqual(hashlib.sha256(companion[:open_bytes]).digest(),
                         root_hash)
        self.assertEqual(PREPARE.HASH_ALGO_MAP["sm3"], 17)

    def test_boundary_hashes_have_constant_time_slots(self):
        companion, _, open_bytes, metadata_pages = self.build_v3()
        self.assertEqual(metadata_pages, 2)

        for block_index in (0, 127, 128):
            page_index, slot = divmod(block_index, 128)
            offset = open_bytes + page_index * PREPARE.PAGE_SIZE
            offset += slot * hashlib.sha256().digest_size
            actual = companion[offset:offset + hashlib.sha256().digest_size]
            self.assertEqual(actual, self.hashes[block_index])

    def test_each_metadata_page_is_authenticated_and_padded(self):
        companion, _, open_bytes, metadata_pages = self.build_v3()
        header = self.unpack_header(companion)
        index_offset = header[10]
        hash_len = hashlib.sha256().digest_size

        for page_index in range(metadata_pages):
            page_offset = open_bytes + page_index * PREPARE.PAGE_SIZE
            page = companion[page_offset:page_offset + PREPARE.PAGE_SIZE]
            expected_offset = index_offset + page_index * hash_len
            expected = companion[expected_offset:expected_offset + hash_len]
            self.assertEqual(hashlib.sha256(page).digest(), expected)

        final_page = companion[-PREPARE.PAGE_SIZE:]
        self.assertEqual(final_page[hash_len:], b"\x00" *
                         (PREPARE.PAGE_SIZE - hash_len))

    def test_tampering_breaks_the_corresponding_authentication(self):
        companion, root_hash, open_bytes, _ = self.build_v3()

        bad_index = bytearray(companion)
        bad_index[PREPARE.IMA_LAZY_V3_HEADER_SIZE] ^= 1
        self.assertNotEqual(
            hashlib.sha256(bad_index[:open_bytes]).digest(), root_hash
        )

        bad_page = bytearray(companion)
        bad_page[open_bytes] ^= 1
        expected = companion[
            PREPARE.IMA_LAZY_V3_HEADER_SIZE:
            PREPARE.IMA_LAZY_V3_HEADER_SIZE + hashlib.sha256().digest_size
        ]
        self.assertNotEqual(
            hashlib.sha256(bad_page[open_bytes:
                                    open_bytes + PREPARE.PAGE_SIZE]).digest(),
            expected,
        )

    def test_malformed_offsets_and_lengths_are_detectable(self):
        companion, root_hash, open_bytes, _ = self.build_v3()
        header = self.unpack_header(companion)
        self.assertNotEqual(header[12], len(companion) - 1)

        bad_offset = bytearray(companion)
        struct.pack_into("<Q", bad_offset, 40, open_bytes + PREPARE.PAGE_SIZE)
        self.assertNotEqual(
            hashlib.sha256(bad_offset[:open_bytes]).digest(), root_hash
        )
        changed_header = self.unpack_header(bad_offset)
        self.assertNotEqual(changed_header[11], open_bytes)

    def test_v3_output_is_deterministic_and_exact_length(self):
        first = self.build_v3()
        second = self.build_v3()
        self.assertEqual(first, second)
        companion, _, open_bytes, metadata_pages = first
        self.assertEqual(
            len(companion),
            open_bytes + metadata_pages * PREPARE.PAGE_SIZE,
        )
        self.assertEqual(
            companion[PREPARE.IMA_LAZY_V3_HEADER_SIZE +
                      metadata_pages * hashlib.sha256().digest_size:
                      open_bytes],
            b"\x00" * (
                open_bytes - PREPARE.IMA_LAZY_V3_HEADER_SIZE -
                metadata_pages * hashlib.sha256().digest_size
            ),
        )

    def test_v2_legacy_root_is_unchanged(self):
        companion, root_hash, open_bytes, metadata_pages = \
            PREPARE.build_v2_companion(self.hashes, "sha256")
        self.assertEqual(companion, b"".join(self.hashes))
        self.assertEqual(root_hash, hashlib.sha256(companion).digest())
        self.assertEqual(open_bytes, len(companion))
        self.assertEqual(metadata_pages, 0)

    def test_v3_supports_variable_digest_lengths(self):
        for algo_name in ("md5", "sha1", "sha224", "sha256",
                          "sha384", "sha512"):
            with self.subTest(algo=algo_name):
                digest = getattr(hashlib, algo_name)(b"block").digest()
                companion, root_hash, open_bytes, metadata_pages = \
                    PREPARE.build_v3_companion(
                        [digest], algo_name, nr_pages=1, block_pages=1
                    )
                header = self.unpack_header(companion)
                self.assertEqual(header[8], PREPARE.PAGE_SIZE // len(digest))
                self.assertEqual(metadata_pages, 1)
                self.assertEqual(
                    getattr(hashlib, algo_name)(
                        companion[:open_bytes]
                    ).digest(),
                    root_hash,
                )

    def test_empty_file_still_has_one_authenticated_block(self):
        with tempfile.NamedTemporaryFile() as source:
            hashes = PREPARE.compute_block_hashes(source.name, "sha256", 1)
        self.assertEqual(hashes, [hashlib.sha256(b"").digest()])
        companion, _, _, metadata_pages = PREPARE.build_v3_companion(
            hashes, "sha256", nr_pages=1, block_pages=1
        )
        self.assertEqual(metadata_pages, 1)
        self.assertEqual(len(companion), 2 * PREPARE.PAGE_SIZE)

    def test_xattr_failure_restores_existing_companion(self):
        with tempfile.TemporaryDirectory() as directory:
            source = pathlib.Path(directory, "data")
            source.write_bytes(b"payload")
            companion = pathlib.Path(PREPARE.companion_path(source))
            companion.write_bytes(b"old-companion")
            original_set_xattr = PREPARE.set_xattr
            PREPARE.set_xattr = lambda *_args: (_ for _ in ()).throw(
                OSError("injected xattr failure")
            )
            try:
                self.assertFalse(PREPARE.process_file(
                    source, "sha256", 1, format_version="v3"
                ))
            finally:
                PREPARE.set_xattr = original_set_xattr
            self.assertEqual(companion.read_bytes(), b"old-companion")
            self.assertEqual(list(pathlib.Path(directory).glob(
                ".ima.lazy.data.*"
            )), [])

    def test_xattr_failure_removes_new_companion(self):
        with tempfile.TemporaryDirectory() as directory:
            source = pathlib.Path(directory, "data")
            source.write_bytes(b"payload")
            companion = pathlib.Path(PREPARE.companion_path(source))
            original_set_xattr = PREPARE.set_xattr
            PREPARE.set_xattr = lambda *_args: (_ for _ in ()).throw(
                OSError("injected xattr failure")
            )
            try:
                self.assertFalse(PREPARE.process_file(
                    source, "sha256", 1, format_version="v3"
                ))
            finally:
                PREPARE.set_xattr = original_set_xattr
            self.assertFalse(companion.exists())


if __name__ == "__main__":
    unittest.main()
