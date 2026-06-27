# IPL Platform API — Build Instructions (for an AI coding agent)

You are generating a working backend from this repository. This README is your
primary instruction set. Read all three files before writing code:

- `schema.sql` — PostgreSQL DDL. The data model is the source of truth.
- `api.md` — REST contracts. Endpoints, params, exact JSON response shapes.
- `README.md` — this file. Build rules, invariants, and assumptions.

If `api.md` and `schema.sql` ever disagree, **`schema.sql` wins** for data
meaning and `api.md` wins for response shape.

---

## What to build

A read-only REST service exposing the 7 endpoints in `api.md`, backed by the
PostgreSQL schema in `schema.sql`. It powers three UI tabs: **Matches/Results**,
**Points Table**, **Teams & Squad**.

### Recommended stack
Either is acceptable; pick one and be consistent:
- **Python + FastAPI + SQLAlchemy (Core) + psycopg** — preferred for speed of generation.
- **Go + chi + pgx**.

Do not switch ORMs/frameworks mid-build. Use parameterized queries everywhere
(never string-format SQL with request input).

### Steps
1. Apply `schema.sql` to a fresh Postgres 14+ database (`psql -f schema.sql`).
2. Implement the 7 endpoints exactly as specified in `api.md`.
3. Implement the response envelopes, pagination, and error shape from `api.md`.
4. Add a `/health` endpoint returning `{"status":"ok"}` (ops convenience).
5. Provide a seed script (`seed.sql` or fixtures) with **one full season** of
   sample data so every endpoint returns non-empty results. The examples in
   `api.md` are realistic targets.
6. Write at least one test per endpoint asserting status code and JSON shape.

---

## Domain model in one paragraph

A **season** is one year's tournament. **Teams** (franchises like CSK) are
permanent; their participation in a season is a **team_season** row, and their
roster for that season is a set of **squad_member** rows (each with a
season-specific `role` and an `is_captain` flag — the captain is a squad member,
nothing else). **Matches** belong to a season, reference two teams, a venue, a
status, and (when completed) a result. Per-team scores live in **innings**
(runs/wickets/balls). The **points table is derived** from completed matches +
innings via the `vw_points_table` view — never stored on a table.

---

## Invariants you MUST enforce (in code or DB)

1. **Match teams belong to the season.** `home_team_id` and `away_team_id` must
   each have a `team_season` row for `match.season_id`. The schema references
   `team(id)` directly for ergonomics, so this rule is *your* responsibility on
   the write path (and assumed true by reads). Reject violations with `422`.
2. **One captain per team per season** — guaranteed by a partial unique index;
   surface a clean `422` if a write would break it.
3. **Result only when completed.** Never emit a `winner_team_id` for a match
   whose `status != 'completed'`. `result` is `null` otherwise (see `api.md`).
4. **Winner is a participant** — enforced by `chk_winner_is_a_participant`.
5. **Super overs are excluded from NRR and from scorecard run/over totals used
   for standings.** They are stored with `is_super_over = TRUE`.

---

## Derived values — compute, do not store

| Value | How |
|---|---|
| Points table (played/won/lost/NR/points/NRR) | Query `vw_points_table`, filter by `season_id`. |
| `rank` | `RANK() OVER (PARTITION BY season_id ORDER BY points DESC, net_run_rate DESC)`. |
| `overs` display string | From `innings.balls`: `floor(balls/6) || '.' || (balls % 6)` → `"19.4"`. |
| `margin` string | `win_margin_runs` → `"N runs"`, else `win_margin_wickets` → `"N wickets"`. |
| `summary` string | `"{winner_name} won by {margin}"`, or washout text when no winner. |
| `squad_by_role` counts | `GROUP BY role` over the team's squad. |

### Points & NRR rules (canonical)
- **Points:** win = 2, no-result / tie-without-super-over / abandoned = 1 each, loss = 0.
- **Tie decided by super over:** the super-over winner is the match winner
  (`result_type = 'super_over'`, `winner_team_id` set) → 2 / 0, not shared.
- **NRR** = `(runs_for*6/balls_for) - (runs_against*6/balls_against)`, where a
  team **bowled out** (`wickets >= 10`) is charged its **full over quota**
  (`season.overs_per_innings * 6` balls), per ICC rule. Already encoded in the view.

---

## Documented assumptions (made deliberately; not asked of the user)

1. **Read-only API.** Ingesting fixtures/results is an admin/ETL concern outside
   these three tabs; no write endpoints are specified.
2. **Standard 20-over format.** NRR uses a fixed per-season over quota
   (`season.overs_per_innings`, default 20). **DLS-shortened matches are not
   specially handled** — for design purposes the full quota is assumed. Flagged
   as the main known simplification.
3. **One regulation innings per team per match** (innings 1 & 2). The `innings`
   table generalises to more rows (super overs) but the model assumes standard T20.
4. **Seasons are addressed by year** in URLs because years are unique and
   user-meaningful; internal joins still use `season.id`.
5. **Teams addressable by `short_name`** (CSK/MI/…) as well as id, since the UI
   and humans think in short codes. Resolve either form.
6. **`player.primary_role` vs `squad_member.role`:** the squad row is
   authoritative for what a player *is* in a given season (handles role changes
   and team moves). The Teams API returns `squad_member.role`.
7. **No auth.** These are public, read-only standings/fixtures. If exposed
   publicly, put it behind a gateway/rate-limiter; the service itself ships
   unauthenticated by design. (Stated explicitly so it is a choice, not an omission.)
8. **Timestamps stored and returned in UTC** (`TIMESTAMPTZ`); clients localise.

---

## Performance notes
- Indexes for the hot read paths are in `schema.sql`.
- `vw_points_table` is a plain `VIEW` (always correct). If the standings
  endpoint becomes hot, convert it to a `MATERIALIZED VIEW` and `REFRESH` it
  when a match flips to `completed`. The endpoint query does not change.

## Definition of done
- All 7 endpoints return JSON matching `api.md` shapes exactly.
- Pagination, error format, and HTTP status codes match `api.md`.
- Seed data present; every endpoint returns a non-empty, realistic payload.
- `schema.sql` applies cleanly to an empty Postgres 14+ database.
- Tests cover status code + shape for each endpoint and pass.
