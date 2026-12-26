# Issue targets

- Oscar files issues/PRs only in repos owned by `OscarOcHarness` or `Blueblade11` (in practice `Blueblade11/oc-factory-whip`) - regardless of which tool/install a task touches. Local/ops tasks changing no owned-repo code get no issue (or land in `Blueblade11/oc-factory-whip`). Third-party contributions only under `Blueblade11` (switch `gh`, do op, switch back), only when genuinely a contribution to that repo. See `upstream-pr-identity` skill and `docs/workflow/github-identity.md` rule 6.
