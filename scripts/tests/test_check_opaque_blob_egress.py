"""Tests for check-opaque-blob-egress.py.

The pytest neighbour every detector in `scripts/` has (see
`scripts/tests/test_check_*.py`), required by CLAUDE.md rule 4.

The clean-diff arm matters as much as the violation arm. A detector that only
ever sees a violation in its tests can reject the interface it is actually
invoked with, and nobody finds out until it blocks every commit — that is the
wiring bug CLAUDE.md rule 4 exists for.

The first two tests are the real ones: the detector must fire on the line that
shipped in PR #1508 and must NOT fire on the line that replaced it.
"""

from __future__ import annotations

import importlib.util
import re
import subprocess
import textwrap
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "check-opaque-blob-egress.py"


def load_module():
    spec = importlib.util.spec_from_file_location("obe", SCRIPT)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


obe = load_module()


# --------------------------------------------------------------- the predicate

def test_the_line_that_shipped_is_flagged():
    """The motivating defect, verbatim from 92142e6cf."""
    src = textwrap.dedent('''
        return ManagedLibraryDiagnostic(
            kind: .libraryNotFound,
            detail: "configuration \\(fingerprint) resolved to no library"
        )
    ''')
    assert len(obe.scan_text(src, "X.swift")) == 1


def test_the_line_that_replaced_it_is_not_flagged():
    """The fix must pass, or the gate punishes the correct code.

    `configuredValue` contains 'config' but does not END at it. An earlier,
    looser predicate flagged this line and missed the one above.
    """
    src = textwrap.dedent('''
        return ManagedLibraryDiagnostic(
            kind: .libraryNotFound,
            detail: "configured library \\(configuredValue) is not in the registry"
        )
    ''')
    assert obe.scan_text(src, "X.swift") == []


@pytest.mark.parametrize("identifier", [
    "payload", "rawPayload", "managedDictionary", "fingerprint",
    "identity", "userInfo", "responseBody", "self.configuration",
])
def test_blob_names_reaching_a_sink_are_flagged(identifier):
    src = f'TPPErrorLogger.logError(withCode: .x, summary: "s", metadata: ["d": "\\({identifier})"])'
    assert len(obe.scan_text(src, "X.swift")) == 1, identifier


@pytest.mark.parametrize("identifier", [
    "configuredValue", "identityProvider", "bodyText", "bookIdentifier",
    "payloadSize", "dictionaryKey",
])
def test_narrower_names_are_not_flagged(identifier):
    """Names that merely contain a blob noun describe a field, not a blob."""
    src = f'TPPErrorLogger.logError(withCode: .x, summary: "s", metadata: ["d": "\\({identifier})"])'
    assert obe.scan_text(src, "X.swift") == [], identifier


def test_a_blob_away_from_any_sink_is_not_flagged():
    """Interpolating a payload into a local log line is not egress."""
    src = 'Log.info(#file, "parsed \\(dictionary)")'
    assert obe.scan_text(src, "X.swift") == []


def test_a_multiline_call_still_associates():
    src = textwrap.dedent('''
        TPPErrorLogger.logError(
            withCode: .appLogicInconsistency,
            summary: "something",
            metadata: [
                "detail": "\\(payload)"
            ]
        )
    ''')
    assert len(obe.scan_text(src, "X.swift")) == 1


def test_suppression_requires_a_reason_marker():
    src = 'detail: "\\(payload)" // no-opaque-egress: every key here is ours'
    assert obe.scan_text(src, "X.swift") == []


# ------------------------------------------------------- identifier predicate
#
# The lines below shipped before the identifier rule existed and were removed
# in the change that added it; each must be flagged verbatim.

REMOVED_IDENTIFIER_LINES = [
    'Log.info(#file, "Generated new device ID: \\(newID)")',
    'Log.info(#file, "Adobe DRM activated — fulfilling ACSM for \'\\(book.title)\' with userID: \\(userID ?? "nil")")',
    'Log.info(#file, "Licensor refreshed at sign-out: \\(AdobeClientToken.redacted(clientToken)) for adobe user ID \\(self.userAccount.userID ?? "N/A")")',
    'Crashlytics.crashlytics().setCustomValue(deviceID, forKey: "PalaceDeviceID")',
    'Crashlytics.crashlytics().setCustomValue(vendorID, forKey: "VendorDeviceID")',
    'Analytics.setUserProperty(deviceInfo["device_id"], forName: "device_id")',
    'metadata["responseHeaders"] = response.allHeaderFields',
]


@pytest.mark.parametrize("line", REMOVED_IDENTIFIER_LINES)
def test_removed_identifier_sends_are_flagged(line):
    findings = obe.scan_text(line, "X.swift")
    assert [f.kind for f in findings] == ["identifier"], line


def test_the_multiline_activation_breadcrumb_is_flagged_on_both_ids():
    src = textwrap.dedent('''
        Log.info(#file, """
            Activation success: \\(success)
            Error: \\(box.error?.localizedDescription ?? "N/A")
            DeviceID: \\(deviceID ?? "N/A")
            UserID: \\(userID ?? "N/A")
            ***DRM Auth/Activation completion***
            """)
    ''')
    findings = obe.scan_text(src, "X.swift")
    assert [f.line for f in findings] == [5, 6]


@pytest.mark.parametrize("line", [
    # The replacements: presence, never the value.
    'Log.info(#file, "Generated a new device ID")',
    'Log.info(#file, "fulfilling ACSM for \'\\(bookTitle)\', Adobe user ID: \\(userID == nil ? "missing" : "present")")',
    'Log.info(#file, "hasBarcode=\\(hasBarcode), looksLikeBarcode=\\(looksLikeBarcode)")',
    'Log.info(#file, "hasBarcode=\\(userAccount.barcode != nil)")',
    'Log.info(#file, "barcodeLen=\\(barcode.count), userIDLength=\\(userID?.count ?? 0)")',
    # Building a request is not sending it to a crash reporter.
    'request.setValue("Bearer \\(token)", forHTTPHeaderField: "Authorization")',
    'let cacheControl = response.allHeaderFields["Cache-Control"] as? String',
    # A library DRM vendor name is not a person or device.
    'Log.info(#file, "VendorID: \\(vendor ?? "N/A")")',
    # Passing IDs to the DRM SDK is not egress to a crash reporter.
    'adobeDRMService.fulfill(withACSMData: data, tag: id, userID: userID, deviceID: deviceID)',
])
def test_presence_flags_and_non_sinks_are_not_flagged(line):
    assert obe.scan_text(line, "X.swift") == [], line


def test_the_enrolled_enhanced_logging_key_needs_its_marker():
    line = 'Crashlytics.crashlytics().setCustomValue(deviceID, forKey: "device_id")'
    assert len(obe.scan_text(line, "X.swift")) == 1
    marked = line + " // identifier-egress-ok: enrolled device only"
    assert obe.scan_text(marked, "X.swift") == []


def test_an_identifier_diff_blocks_through_the_cli():
    diff = textwrap.dedent('''
        diff --git a/Palace/A.swift b/Palace/A.swift
        --- a/Palace/A.swift
        +++ b/Palace/A.swift
        @@ -1,0 +2,1 @@
        +Log.info(#file, "Adobe user ID \\(userID)")
    ''').strip()
    r = _run(diff, "--quiet")
    assert r.returncode == 1, r.stdout + r.stderr
    assert "identifier" in r.stdout


# ------------------------------------------------------------------ the wiring

def _run(stdin: str, *args):
    return subprocess.run(
        ["python3", str(SCRIPT), *args],
        input=stdin, capture_output=True, text=True,
    )


def test_clean_diff_passes():
    """The arm that catches an interface mismatch before it blocks everything."""
    diff = textwrap.dedent('''
        diff --git a/Palace/A.swift b/Palace/A.swift
        --- a/Palace/A.swift
        +++ b/Palace/A.swift
        @@ -1,0 +2,1 @@
        +let x = 1
    ''').strip()
    r = _run(diff, "--quiet")
    assert r.returncode == 0, r.stdout + r.stderr


def test_empty_diff_passes():
    r = _run("", "--quiet")
    assert r.returncode == 0, r.stdout + r.stderr


def test_test_files_are_exempt():
    """A test may construct a foreign payload on purpose; that is its job."""
    assert not obe.is_production_swift("PalaceTests/Mocks/ForeignPayloadCanary.swift")
    assert obe.is_production_swift("Palace/AppInfrastructure/X.swift")


def test_a_decoded_request_body_in_error_metadata_is_flagged():
    """The FCM push token reached error reports as the decoded request body."""
    src = textwrap.dedent('''
        TPPErrorLogger.logError(error,
                                summary: "Couldn't upload token data",
                                metadata: [
                                    "requestURL": endpointUrl,
                                    "tokenData": String(data: requestBody, encoding: .utf8) ?? "",
                                ])
    ''')
    assert len(obe.scan_text(src, "X.swift")) == 1


def test_a_decoded_body_away_from_any_sink_is_not_flagged():
    src = 'let text = String(data: responseBody, encoding: .utf8)\n'
    assert obe.scan_text(src, "X.swift") == []


def test_the_presence_only_token_report_is_not_flagged():
    src = textwrap.dedent('''
        errorLogger.logError(error,
                             summary: "Couldn't upload token data",
                             metadata: ["tokenPresent": !token.isEmpty, "statusCode": status])
    ''')
    assert obe.scan_text(src, "X.swift") == []


@pytest.mark.parametrize("line", [
    'Log.info(#file, "registered \\(fcmToken)")',
    'Log.warn(#file, "push \\(self.pushToken)")',
])
def test_push_tokens_reaching_a_sink_are_flagged(line):
    assert len(obe.scan_text(line + "\n", "X.swift")) == 1


def test_a_decoded_body_via_string_decoding_is_flagged():
    src = 'TPPErrorLogger.logError(error, summary: "x", metadata: ["body": String(decoding: requestBody, as: UTF8.self)])\n'
    assert len(obe.scan_text(src, "X.swift")) == 1


def test_an_unredacted_identifier_query_is_flagged():
    src = 'let url = URL(string: "\\(base)?patron_id=\\(patronID)")\n'
    findings = obe.scan_text(src, "X.swift")
    assert [f.kind for f in findings] == ["identifier"]


def test_the_redacted_device_token_query_is_not_flagged():
    src = 'let url = URL(string: "\\(endpointUrl.absoluteString)?device_token=\\(token)")\n'
    assert obe.scan_text(src, "X.swift") == []


def test_redacted_query_names_match_the_swift_set():
    swift = (SCRIPT.parents[1] / "Palace/Logging/URLRequest+Logging.swift").read_text()
    match = re.search(r"redactedQueryItemNames: Set<String> = \[([^\]]*)\]", swift)
    assert match, "URLRequest.redactedQueryItemNames not found"
    names = set(re.findall(r'"([^"]+)"', match.group(1)))
    assert names == set(obe.REDACTED_QUERY_NAMES)


def test_a_sink_named_only_in_a_comment_is_not_egress_context():
    src = textwrap.dedent('''
        /// Debug level, because Log forwards other levels to Crashlytics.
        func f() {
            Log.debug(#file, "[MARK] \\(fcmToken)")
        }
    ''')
    assert obe.scan_text(src, "X.swift") == []


def test_the_tree_is_clean_today():
    """Calibration, asserted rather than claimed in a comment.

    If this fails, either somebody introduced a disclosure or the predicate
    drifted. Both are worth stopping for.
    """
    root = Path(__file__).resolve().parents[2] / "Palace"
    findings = obe.scan_tree(str(root))
    assert findings == [], "\n".join(str(f) for f in findings)
