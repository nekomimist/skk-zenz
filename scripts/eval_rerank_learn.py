#!/usr/bin/env python3
"""Simulate reranking with `skk-zenz-rerank-learn` on words zenz does not know.

Each case is a reading, the word the user keeps in the personal dictionary
(a name, a preferred variant, a rare word), and a sequence of uses: a left
context and the word the user wants there, which is sometimes a rival.  The
personal dictionary starts with the user's word.  For every use the script
merges the personal dictionary and SKK-JISYO.L, reranks the candidates,
lets the user confirm the wanted word, and applies SKK's learning (the
confirmed word moves to the head of the personal dictionary) and, for the
`+learn` methods, the rerank learning of skk-zenz.el.

Reported per method: how often the wanted word came first, and the extra
SPC presses (its rank), separately for the user's word and for rivals.

Example:

  scripts/eval_rerank_learn.py --jisyo SKK-JISYO.L
  scripts/eval_rerank_learn.py --jisyo SKK-JISYO.L --controls
  scripts/eval_rerank_learn.py --jisyo SKK-JISYO.L --no-context
"""

import argparse
import json
import math
from collections import defaultdict
from pathlib import Path

from eval_rerank import ROOT, Server, load_jisyo, scorable

LIMIT = 20  # skk-zenz-rerank-limit


def promote(order, s, theta):
    """`promote' in skk-zenz--rerank-words."""
    if order[0] not in s:
        return order
    best = max((w for w in order if w in s), key=lambda w: s[w])
    if best != order[0] and s[best] - s[order[0]] > theta:
        return [best] + [w for w in order if w != best]
    return order


def mix(order, s, beta):
    """`mix' in skk-zenz--rerank-words: sort scored words in their slots."""
    slots = [i for i, w in enumerate(order) if w in s]
    ranked = sorted(slots, key=lambda i: -(s[order[i]] - beta * math.log1p(i)))
    result = list(order)
    for slot, i in zip(slots, ranked):
        result[slot] = order[i]
    return result


def uses(case, jisyo):
    """Replay DDSKK's move-to-front update after each prediction."""
    personal = [case["word"]] if case["word"] else []
    for left, wanted in case["uses"]:
        order = personal + [w for w in jisyo.get(case["kana"], []) if w not in personal]
        if wanted not in order:
            raise SystemExit(f"{wanted} is not a candidate for {case['kana']}")
        yield left, wanted, order
        personal = [wanted] + [w for w in personal if w != wanted]


def distribution(scores):
    peak = max(scores.values())
    weights = {w: math.exp(s - peak) for w, s in scores.items()}
    total = sum(weights.values())
    return {w: x / total for w, x in weights.items()}


class Contextual:
    name = "contextual"

    def __init__(self, threshold, no_context):
        self.threshold = threshold
        self.no_context = no_context

    def run(self, case, jisyo, score):
        history = []  # Newest first, (confirmed text, unadjusted distribution).
        out = []
        for left, wanted, order in uses(case, jisyo):
            words = [w for w in order if scorable(w)]
            if not words or words[0] != order[0]:
                out.append((wanted, order.index(wanted)))
                continue
            priority = [w for w, _ in history if w in words]
            selected = set(list(dict.fromkeys([words[0], *priority, *words]))[:LIMIT])
            pool = [w for w in words if w in selected]
            raw = score(left, pool)
            neutral = score("", pool)
            scores = {w: v for w, v in raw.items() if math.isfinite(v)}
            if len(scores) < 2 or order[0] not in scores:
                out.append((wanted, order.index(wanted)))
                continue
            profile = distribution(scores) if left and not self.no_context else {}
            if all(math.isfinite(neutral[w]) for w in scores):
                adjusted = {w: v - 0.5 * neutral[w] + self.threshold * (w == order[0])
                            for w, v in scores.items()}
                votes = {w: 2 * p for w, p in distribution(adjusted).items()}
                near, far = [], []
                for word, prev in history:
                    if word not in votes:
                        continue
                    distance = sum(abs(profile.get(w, 0) - prev.get(w, 0))
                                   for w in profile.keys() | prev.keys()) / 2
                    if prev and profile and distance <= 0.25:
                        near.append((distance, word))
                    else:
                        far.append(word)
                for _, word in sorted(near, key=lambda pair: pair[0])[:4]:
                    votes[word] += 1
                for word in far:
                    votes[word] += min(0.25, 1 / len(far))
                top = max(votes, key=votes.get)
                result = [top] + [w for w in order if w != top]
            else:
                result = promote(order, scores, self.threshold)
            out.append((wanted, result.index(wanted)))
            if scorable(wanted):
                history = [(wanted, profile), *history[:31]]
        return out


class Method:
    def __init__(self, name, rerank, learn):
        self.name, self.rerank, self.learn = name, rerank, learn

    def run(self, case, jisyo, score):
        """Return [(wanted, rank)] for the uses of `case`."""
        boost = None  # (word, gap), one per reading
        out = []
        for left, wanted, order in uses(case, jisyo):
            raw = score(left, order)
            scored = {w: raw[w] for w in order[:LIMIT] if w in raw}
            result = order
            if self.rerank and len(scored) > 1:
                s = dict(scored)
                if self.learn and boost and boost[0] in s:
                    s[boost[0]] += boost[1]
                result = self.rerank(order, s)
            rank = result.index(wanted)
            out.append((wanted, rank))
            # skk-zenz--learn-choice
            if self.learn and self.rerank and len(scored) > 1 and rank > 0:
                best = max(scored.values())
                boost = ((wanted, best - scored[wanted])
                         if math.isfinite(scored.get(wanted, -math.inf)) and scored[wanted] < best
                         else None)
        return out


def main():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--cases", default=str(Path(__file__).with_suffix(".json")))
    p.add_argument("--controls", action="store_true", help="also replay 32 ordinary-word uses")
    p.add_argument("--jisyo", required=True, help="SKK dictionary, e.g. SKK-JISYO.L")
    p.add_argument("--server", default=str(ROOT / "build" / "zenz-server"))
    p.add_argument("--model", default=str(ROOT / "models" / "zenz-v3.2-small-Q5_K_M.gguf"))
    p.add_argument("--threshold", type=float, default=1.0)
    p.add_argument("--weight", type=float, default=1.0)
    p.add_argument("--no-context", action="store_true", help="score without left context")
    args = p.parse_args()

    cases = json.loads(Path(args.cases).read_text(encoding="utf-8"))
    if args.controls:
        controls = json.loads(Path(__file__).with_name("eval_rerank_controls.json").read_text(encoding="utf-8"))
        cases.extend({"kana": key, "word": None, "note": "general vocabulary", "uses": examples}
                     for key, examples in controls.items())
    jisyo = load_jisyo(args.jisyo)
    server = Server(args.server, args.model)

    def scorer(kana):
        cache = {}

        def score(left, words):
            left = "" if args.no_context else left
            words = [w for w in words if scorable(w)][:LIMIT]
            missing = [w for w in words if (left, w) not in cache]
            if missing:
                for w, x in zip(missing, server.score(kana, left, "", missing)):
                    cache[(left, w)] = x if x is not None else -math.inf
            return {w: cache[(left, w)] for w in words}
        return score

    methods = [
        Method("dictionary", None, False),
        Method(f"promote θ={args.threshold:g}",
               lambda o, s: promote(o, s, args.threshold), False),
        Method(f"promote θ={args.threshold:g} +learn",
               lambda o, s: promote(o, s, args.threshold), True),
        Method(f"mix β={args.weight:g}", lambda o, s: mix(o, s, args.weight), False),
        Method(f"mix β={args.weight:g} +learn", lambda o, s: mix(o, s, args.weight), True),
        Contextual(args.threshold, args.no_context),
    ]
    stats = defaultdict(lambda: defaultdict(int))
    rows = []
    for case in cases:
        score = scorer(case["kana"])
        line = {}
        for m in methods:
            ranks = m.run(case, jisyo, score)
            line[m.name] = ranks
            for wanted, rank in ranks:
                group = "user" if wanted == case["word"] else "rival"
                if case["word"] is None:
                    group = "general"
                st = stats[(m.name, group)]
                st["n"] += 1
                st["top1"] += rank == 0
                st["spc"] += rank
        rows.append((case, line))

    print(f"left context: {'none' if args.no_context else 'as given'}\n")
    print(f"{'method':24} {'user word top-1':>16} {'extra SPC':>9}"
          f" {'rival top-1':>12} {'extra SPC':>9}"
          + ("  general top-1  extra SPC" if args.controls else ""))
    for m in methods:
        u, r = stats[(m.name, "user")], stats[(m.name, "rival")]
        g = stats[(m.name, "general")]
        control = f" {g['top1']:>9}/{g['n']:<5} {g['spc']:>9}" if args.controls else ""
        print(f"{m.name:24} {u['top1']:>9}/{u['n']:<6} {u['spc']:>9}"
              f" {r['top1']:>6}/{r['n']:<5} {r['spc']:>9}{control}")

    print("\nRank of the wanted word per use (rivals in brackets):")
    for case, line in rows:
        print(f"\n{case['kana']} {case['word'] or ''} ({case['note']})")
        for m in methods[1:]:
            cells = [f"[{rank}]" if case["word"] and wanted != case["word"] else str(rank)
                     for wanted, rank in line[m.name]]
            print(f"  {m.name:24} {' '.join(cells)}")


if __name__ == "__main__":
    main()
