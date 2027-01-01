# Rulesets

`protect-main.json` is what the branch protection on `main` is supposed to be.
It is the intended state, not a mirror of the live one — applying it is a
separate, manual step, the same way `jdwlabs/.github/.github/rulesets` works.

## What is live

The live ruleset (id `23526991`) requires every check the file lists. It differs
from the file in one field, as of 2027-01-01: `allowed_merge_methods` is
`rebase` alone on GitHub, and `squash` and `rebase` here. Applying the file as it
stands would allow squash merges again.

`bypass_actors` is empty, so a required check that cannot run leaves every pull
request unmergeable, including a fix for a production incident.

## Applying it

```bash
# 1. See what is enforced now
gh api repos/jdwillmsen/jdw-deployments/rules/branches/main

# 2. Apply the file
gh api -X PUT /repos/jdwillmsen/jdw-deployments/rulesets/23526991 \
  --input .github/rulesets/protect-main.json

# 3. Confirm what is live
gh api /repos/jdwillmsen/jdw-deployments/rulesets/23526991 \
  --jq '[.rules[].type] | sort'
# deletion, non_fast_forward, pull_request, required_linear_history, required_status_checks
```

## Drift

Nothing reconciles this file against the live ruleset automatically. If the two
disagree, the live one is what is enforced and this one is what was intended —
find out which is wrong before assuming either.
