"""The same rule as no-prompt.sh, for the Python helpers that call git."""

import os


def unless_a_person() -> None:
    """With no terminal on stdin, set git to fail rather than ask."""
    if not os.isatty(0):
        os.environ.update(GIT_TERMINAL_PROMPT="0", GIT_ASKPASS="true", SSH_ASKPASS="",
                          SSH_ASKPASS_REQUIRE="never", GCM_INTERACTIVE="never")
