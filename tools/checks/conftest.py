import pytest

# These functions are steps of their module's main() driver rather than standalone
# tests: they take data positionally (bodies, root, active, tmp) that main()
# derives from the build recipe, so pytest cannot supply it as fixtures.
# tools/checks/run-offline-checks.sh runs them through that driver.
_DRIVER_STEPS = {
    "test_heredocs_compile",
    "test_evidence_heredoc",
    "test_lock_heredoc",
    "test_expected_count_agrees",
    "test_manifest_load_and_effective",
    "test_emit_xml",
}


def pytest_collection_modifyitems(config, items):
    for item in items:
        if item.name.split("[")[0] in _DRIVER_STEPS:
            item.add_marker(
                pytest.mark.skip(reason="driver step: run via tools/checks/run-offline-checks.sh")
            )
