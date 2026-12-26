"""What an agent is never shown: secrets in addresses and page text."""

from pcode.agent_redact import sanitize_agent_text, sanitize_agent_url


def test_redaction_covers_schemeless_urls_acronyms_nested_and_json():
    # Scheme-less URLs with userinfo, sensitive params, and fragments are still scrubbed.
    bare = sanitize_agent_url("user:pw@app.test/cb?OTPToken=a1&MFACode=b2&page=2#id_token=c3")
    for leaked in ("user:pw", "a1", "b2", "c3"):
        assert leaked not in bare
    assert "page=2" in bare

    # Nested redirect URLs and PKCE/SAML params are redacted.
    nested = sanitize_agent_url(
        "https://app.test/cb?code_verifier=v1&SAMLResponse=s2"
        "&next=https%3A%2F%2Fapp.test%2Fin%3Ftoken%3Dt3%26ok%3D1&tab=home"
    )
    for leaked in ("v1", "s2", "t3"):
        assert leaked not in nested
    assert "tab=home" in nested

    # Inline JSON (string and numeric) and key=value secrets in console/errors are redacted.
    scrubbed = sanitize_agent_text(
        '{"password": "pw1", "token": "tk2", "otp": 123456, "passcode": 987654} otp=654321 msg=ok'
    )
    for leaked in ("pw1", "tk2", "123456", "987654", "654321"):
        assert leaked not in scrubbed
    assert "msg=ok" in scrubbed

    # Depth > 2 and malformed URL fallbacks strip userinfo as well as query/fragment.
    deep = sanitize_agent_url("https://alice:secret@app.test/cb?token=t1#frag", _depth=3)
    for leaked in ("alice", "secret", "t1", "frag"):
        assert leaked not in deep
    assert deep == "https://app.test/cb"

    malformed = sanitize_agent_url("http://bob:hunter2@[bad-ipv6/path?code=999#sec")
    for leaked in ("bob", "hunter2", "999", "sec"):
        assert leaked not in malformed
