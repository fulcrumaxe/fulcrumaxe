"""Estimated AI use in US dollars: tokens times the published list price.

An estimate only. With a subscription the use is covered by the subscription
and nothing is billed per token. A model that is not listed, or counts that do
not say what is needed to price them, give None ("not measured"), never 0.

Claude Haiku 5.5 is left out on purpose: its price depends on the length of
each request, and only totals are stored.
"""

from __future__ import annotations

import re

WORDING = "estimated AI use, covered by your subscription"
# https://platform.claude.com/docs/en/about-claude/pricing
_READ_ON = "2026-12-31"
# US dollars per million tokens:
# (input, cache write 5 min, cache write 1 h, cache read, output), day read
PRICES: dict[str, tuple[tuple[float, float, float, float, float], str]] = {
    model: (price, _READ_ON)
    for models, price in (
        (("fable-5-2", "mythos-5-2"), (8, 10, 16, 0.20, 40)),
        (("fable-5-1", "mythos-5-1"), (10, 12.50, 20, 0.25, 50)),
        (("fable-5", "mythos-5"), (10, 12.50, 20, 1, 50)),
        (("opus-5-6", "opus-5-5"), (4, 5, 8, 0.20, 20)),
        (("opus-5", "opus-4-8", "opus-4-7", "opus-4-6", "opus-4-5"), (5, 6.25, 10, 0.50, 25)),
        (("sonnet-5-6", "sonnet-5-5"), (2, 2.50, 4, 0.10, 10)),
        (("sonnet-5",), (2, 2.50, 4, 0.20, 10)),
        (("sonnet-4-6",), (3, 3.75, 6, 0.30, 15)),
        (("haiku-4-5",), (1, 1.25, 2, 0.10, 5)),
    )
    for model in ("claude-" + name for name in models)
}


def _price(model: str):
    """The price of *model*, also under its dated or long-context name."""
    name = re.sub(r"-\d{8}$", "", model.removesuffix("[1m]"))
    return PRICES.get(name)


def estimate(models: dict) -> tuple[float, list[str]]:
    """(dollars for the priced models, names of the ones not measured).

    *models* is what agent_measure counts per model. A model with no tokens at
    all (the client's own messages) is neither.
    """
    total, unpriced = 0.0, []
    for model, used in sorted(models.items()):
        counts = [used.get(k, 0) for k in ("input", "output", "cache_read", "cache_write")]
        if not any(counts):
            continue
        found = _price(model)
        short, long = used.get("cache_write_5m"), used.get("cache_write_1h")
        if found is None or counts[3] and (short is None or long is None
                                           or short + long != counts[3]):
            unpriced.append(model)
            continue
        inp, write_short, write_long, read, out = found[0]
        total += (counts[0] * inp + counts[1] * out + counts[2] * read
                  + (short or 0) * write_short + (long or 0) * write_long) / 1e6
    return total, unpriced
