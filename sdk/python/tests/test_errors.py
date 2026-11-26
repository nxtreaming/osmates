from __future__ import annotations

import json
import unittest

from support import REPOSITORY

from osmates import errors

API = REPOSITORY / "docs/reference/api.json"


class ErrorCodeTests(unittest.TestCase):
    @unittest.skipUnless(API.exists(), "needs the repository's docs/reference/api.json")
    def test_the_codes_are_the_published_ones(self) -> None:
        published = json.loads(API.read_text())
        self.assertEqual(errors.ERROR_CODES, frozenset(published["errorCodes"]))
        self.assertEqual(set(errors.ERROR_KINDS), set(published["errorKinds"]))

    def test_every_mapped_code_is_published(self) -> None:
        self.assertLessEqual(set(errors.CODE_ERRORS), errors.ERROR_CODES)

    def test_an_error_object_maps_to_its_class(self) -> None:
        error = errors.error_from(
            {"error": {"code": "controlPausedByPerson", "kind": "temporary", "message": "Paused.", "actions": []}}
        )
        self.assertIsInstance(error, errors.ControlPausedError)
        self.assertTrue(error.temporary)
        self.assertEqual(str(error), "Paused.")

    def test_an_error_without_a_code_is_an_osmates_error(self) -> None:
        error = errors.error_from({"error": {"kind": "failed", "message": "It failed.", "actions": []}})
        self.assertIs(type(error), errors.OSMatesError)
        self.assertIsNone(error.code)

    def test_an_account_code_is_an_osmates_error(self) -> None:
        # No agent's session gets the account's requests, so their codes have no class of their own.
        error = errors.error_from(
            {"error": {"code": "accountKeychainUnavailable", "kind": "temporary", "message": "x", "actions": []}}
        )
        self.assertIs(type(error), errors.OSMatesError)
        self.assertIn("accountKeychainUnavailable", errors.ERROR_CODES)
        self.assertTrue(error.temporary)

    def test_an_unknown_kind_reads_as_failed(self) -> None:
        error = errors.error_from({"error": {"code": "invalidInput", "kind": "odd", "message": "x", "actions": []}})
        self.assertEqual(error.kind, "failed")
        self.assertIsInstance(error, errors.InvalidInputError)


if __name__ == "__main__":
    unittest.main()
