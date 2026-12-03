# T-043 Which rule classifies the record type, and an unknown class
kind: change
status: blocked
reported: 2026-12-01, claude
blocker: owner: revisit when something reads the record type (the data file held)
recommend: hold the rewrite and keep the four special cases
test: -
fixed-in: -

## History
- 2026-12-01 open: reported by claude
- 2026-12-01 benchmark done (agent, no repo change): six lab cases, rule B matches all six
- 2026-12-01 blocked: filed while the owner was away; asked when they write
- 2026-12-02 the owner (morning questions): "Rule B and an unknown class": take both
- 2026-12-02 in-progress: rule B ported, its test added
- 2026-12-02 blocked: the data file's rewrite and the four special cases asked of the owner
- 2026-12-02 second benchmark: no evidence for any of the five changes
- 2026-12-02 the owner (review): "Hold the rewrite": the data file stays as is; rule B stays in the tools
