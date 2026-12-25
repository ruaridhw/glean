---
status: accepted
date: 2026-12-25
---

# One decision model serves every use, and changing it relabels the corpus beside the old answers

Every decision the backend asks for goes to one pinned model (ADR 0010). That is now `typesafe/jev-1.16`. The move is made for all uses at once: dietary flags, recipe attributes, active time, the injection screen, the shopping gate and catalogue matching.

Probabilities do not carry over between models, so a change of model is not a change of one constant. Each question is reworded on the new model, against labelled data, until it does at least as well as the old model did, and its cut-off is measured again. Because every recipe question then has new criteria text, its answers are stored under a new `(recipe, question, criteria hash)` key (ADR 0025). The new answers sit beside the old ones, and each build reads only the answers to its own wording and model.

So the order is: relabel the whole corpus with the new build while the old build serves, then deploy. Deploying first would exclude every recipe under every diet flag, because no recipe would yet have a current answer. Rolling back is redeploying the old build: its answers were never overwritten.

## What moved with jev-1.16

- **Cut-offs.** Gluten-free excludes at 0.45 (was 0.5). Whole food is accepted at 0.95 (was 0.85) and active time at 0.91 (was 0.80). The others are unchanged.
- **Household policy now written into the criteria.** Chestnuts count as tree nuts; water chestnuts and chestnut mushrooms do not. Gluten-free counts the hidden sources that UK shop versions usually carry (crispy fried onions, breaded chicken, sausages, gochujang, gravy base, Marmite and others), and does not count miso, spice blends or stock unless labelled with wheat or barley.

## Considered options

- **Ask two models, each question of the model that does it best.** Rejected by the owner: two versions to pin, calibrate and pay for, indefinitely.
- **Keep the old wordings and only recalibrate the cut-offs.** Rejected: on jev-1.16 the old wordings lost on some flags at any cut-off.
- **Overwrite the stored answers.** Rejected: it leaves no rollback, and the serving build would exclude recipes while the run is in progress.
- **Make the reader prefer either model during the switch.** Rejected: transition code that rewording makes unnecessary.

## Consequences

- **The answer history grows.** Old answers stay in the table and the projection, about twice as many after one change. The API function needs 1024 MB to reload a projection of that size. Removing answers to retired wordings is safe once rollback is no longer wanted.
- **A change of model must reword every recipe question,** or keyed answers would be overwritten in place. Check that all criteria hashes differ before relabelling.
- **A recipe imported between the relabel and the deploy has no current answer** for the new build and is excluded until the enrichment run is repeated. Run it again after deploying; it asks only what is missing.
- **The wordings are fitted to labelled data.** They were tuned on half of it and checked on the other half, and later fixes came from reading what the new model would newly allow, so held-out figures are somewhat optimistic.
