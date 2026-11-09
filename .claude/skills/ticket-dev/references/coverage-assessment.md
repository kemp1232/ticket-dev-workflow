# Coverage assessment

Part of the contract when route.sh prints `coverage_assessment=on`. It decides, before anything is implemented, how each acceptance criterion will be proven. Write it from what the explorer already found (its **Tests** section) and the lines you read. Do not start another agent or a separate search for it.

## Per acceptance criterion

| Field | What to write |
|---|---|
| Existing | `covered`, `partial` or `none`, with the evidence: `path:line "exact test name"`. `none` means the explorer searched and found nothing; say "not searched" if it did not look. |
| Add | The test cases the change needs: a positive case for the behavior, and a negative case for each risk case below. Name the file, and the existing test or helper to copy (`path:line`). Or `none` with the reason. |
| Risk cases | Only the realistic failures of *this* change (candidates below). `none relevant` is a valid answer. |
| Verify | `unit`, `integration`, `e2e`, `browser journey`, `manual` or `diff`. When it is not an automated test, say why (for example: no UI test setup in the repository, `path:line`). |
| critical | Tag the criterion `critical` when it carries a confirmed HIGH risk signal (auth, security, payments, data-loss, migration, irreversible) or protects data integrity. A critical criterion needs a passing automated test; without one the verifier cannot report PASS. |

Classify by evidence, never by a guessed percentage. Never invent a test path, test name, helper or command: if the repository has no test for the area and no test runner, say so and choose `browser journey`, `manual` or `diff`.

## Depth by route

- **light:** one line per criterion. Mention a risk case only if it is critical or the change obviously invites it (a new input with no validation). A copy, style or config change usually needs no new test: write `Add: none - not behavior-bearing`.
- **standard and complex:** check the boundaries of the changed behavior: invalid and missing input, empty and error states, permissions, and failure of what the code depends on. Complex: also concurrency and rollback where the change touches them.

The number of applicable candidates never changes the routing inputs. Count the test files you plan to change in `--files` as before, and nothing else.

## Risk-case candidates

Pick only what applies to the changed behavior.

- **React / Next.js UI:** empty state; loading state; error state after a failed request; form validation and incorrect or missing input; state kept in sync after an update; what the user sees after a failed request.
- **Node.js / HTTP APIs:** invalid payload; missing parameter; unauthenticated and unauthorized access; expected error status and body; resource not found; a dependency (database, external API) failing.
- **PostgreSQL / transactional logic:** duplicate record; constraint violation; rollback on a mid-transaction failure; concurrent updates to the same row; data integrity after partial failure; authorization boundaries in queries (row ownership).
- **Any stack:** boundary values (zero, maximum, last page); idempotency of a retried operation; backwards compatibility of a changed response.

## Tests the implementer adds

- Reuse the framework, helpers and fixtures the area already uses. No new testing dependency without the developer's approval.
- Add exactly the cases in `Add`. No unrelated test refactors, no snapshot churn, no tests that only raise a coverage number.
- If an essential case cannot be tested safely (needs a real external service, production data, or infrastructure the repository does not have), the implementer stops with `STATUS: ESCALATE` and names the case.

## How the verifier uses it

For each criterion the verifier reports a status (`MET`, `NOT MET`, `UNVERIFIED`), a coverage class and the `critical` tag:

- `COVERED`: a test for it ran and passed in this run (`passed in <check name>`), including its required negative cases.
- `PARTIAL`: a test passed, but a required case from `Add` is missing or did not run.
- `GAP`: no automated test checks it (a diff line is the only evidence).
- `MANUAL`: it needs the browser journey or a manual check named in `Verify`.

`coverage-check.sh` holds the verdict to this evidence: a FAIL stays a FAIL, a SKIP stays a SKIP, a missing test is a GAP (never a failure), and a critical criterion that is not `COVERED` turns PASS into INCOMPLETE.
