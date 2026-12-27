"""The log filter of hooks/log_redaction.py, for the engine's own writers.

Without it they still run: a fixed sentence is written in place of the text.
"""

try:
    from hooks.log_redaction import clean
except Exception:  # no filter, no text
    def clean(text: object, limit: int | None = None) -> str:
        return "[command text not recorded: the secret filter failed]"[:limit]
