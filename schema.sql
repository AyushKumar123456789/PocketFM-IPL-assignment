-- =============================================================================
-- IPL Platform — RDBMS Schema
-- Target: PostgreSQL 14+
-- Powers three product surfaces: Matches/Results, Points Table, Teams & Squad.
--
-- DESIGN PRINCIPLES
--   1. Franchises are permanent; everything that changes year-to-year (squad,
--      captain, fixtures, standings) hangs off a SEASON. A team's identity
--      (CSK, MI) is stable; its roster is not.
--   2. The Points Table is DERIVED, never stored. It is a function of completed
--      matches + innings scores. See vw_points_table at the bottom. Storing it
--      would create a second source of truth that drifts. Materialize it only
--      if read load demands it (see README).
--   3. One source of truth per fact. Captain lives in the squad (is_captain),
--      not duplicated onto the team. Scores live in `innings`, not on `match`.
--   4. Lifecycle (upcoming/live/completed) and OUTCOME (win/tie/no_result) are
--      separate axes. A row can be 'completed' with no winner (washout).
-- =============================================================================

-- ----------------------------- ENUM TYPES ------------------------------------
-- Native enums are self-documenting and reject bad data at write time.
-- Adding a value later is `ALTER TYPE ... ADD VALUE` (cheap, non-blocking in 14+).

CREATE TYPE match_status AS ENUM ('upcoming', 'live', 'completed');

-- How a COMPLETED match ended. NULL while not yet completed.
--   normal      -> decided on the field (runs/wickets)
--   super_over  -> tied in regulation, decided by super over (winner is set)
--   tie         -> tied with no super over played (points shared)
--   no_result   -> started but abandoned (rain/DLS impossible), points shared
--   abandoned   -> never bowled a legal ball, points shared
CREATE TYPE result_type AS ENUM ('normal', 'super_over', 'tie', 'no_result', 'abandoned');

CREATE TYPE player_role AS ENUM ('batter', 'bowler', 'all_rounder', 'wicket_keeper');

-- Tournament phase of a fixture.
CREATE TYPE match_stage AS ENUM ('league', 'qualifier_1', 'eliminator', 'qualifier_2', 'final');

CREATE TYPE season_status AS ENUM ('upcoming', 'ongoing', 'completed');

CREATE TYPE toss_decision AS ENUM ('bat', 'bowl');

-- =============================================================================
-- CORE / STATIC ENTITIES
-- =============================================================================

-- A tournament edition, e.g. "Indian Premier League 2024".
-- `year` is the natural key the API addresses seasons by (path: /seasons/2024).
CREATE TABLE season (
    id          SERIAL PRIMARY KEY,
    year        INTEGER       NOT NULL UNIQUE,            -- 2008..n
    name        VARCHAR(120)  NOT NULL,
    status      season_status NOT NULL DEFAULT 'upcoming',
    start_date  DATE,
    end_date    DATE,
    -- T20 innings quota in balls. Stored so NRR math is not hard-coded to 120
    -- and a future rain-rule/short-format season can override it.
    overs_per_innings SMALLINT NOT NULL DEFAULT 20,
    created_at  TIMESTAMPTZ   NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ   NOT NULL DEFAULT now(),
    CONSTRAINT chk_season_dates CHECK (end_date IS NULL OR start_date IS NULL OR end_date >= start_date)
);

-- A franchise. Permanent across seasons. Roster/captain are NOT here.
CREATE TABLE team (
    id           SERIAL PRIMARY KEY,
    name         VARCHAR(120) NOT NULL,                   -- "Chennai Super Kings"
    short_name   VARCHAR(5)   NOT NULL UNIQUE,            -- "CSK" (API-friendly key)
    home_city    VARCHAR(80),
    logo_url     TEXT,
    primary_color VARCHAR(7),                             -- hex e.g. "#FDB913" (UI breadth)
    founded_year SMALLINT,
    is_active    BOOLEAN      NOT NULL DEFAULT TRUE,
    created_at   TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at   TIMESTAMPTZ  NOT NULL DEFAULT now()
);

-- A person. Role here is the player's PRIMARY/intrinsic role; the squad row
-- carries the season-specific role designation (a player can be slotted
-- differently by different teams/years).
CREATE TABLE player (
    id            SERIAL PRIMARY KEY,
    full_name     VARCHAR(120) NOT NULL,
    display_name  VARCHAR(80),                            -- "RG Gaikwad" for compact UIs
    country       VARCHAR(60),
    date_of_birth DATE,
    primary_role  player_role  NOT NULL,
    batting_style VARCHAR(40),                            -- "Right-hand bat"
    bowling_style VARCHAR(60),                            -- "Right-arm offbreak", NULL if none
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ  NOT NULL DEFAULT now()
);

-- A stadium. Reused across seasons and (home) teams.
CREATE TABLE venue (
    id        SERIAL PRIMARY KEY,
    name      VARCHAR(150) NOT NULL,
    city      VARCHAR(80)  NOT NULL,
    country   VARCHAR(60)  NOT NULL DEFAULT 'India',
    capacity  INTEGER,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_venue UNIQUE (name, city)
);

-- =============================================================================
-- SEASON-SCOPED PARTICIPATION
-- =============================================================================

-- A team's entry in one season. This is the join that makes "10 teams in 2024,
-- 8 teams in 2010" expressible without touching the franchise row.
CREATE TABLE team_season (
    id            SERIAL PRIMARY KEY,
    season_id     INTEGER NOT NULL REFERENCES season(id) ON DELETE CASCADE,
    team_id       INTEGER NOT NULL REFERENCES team(id)   ON DELETE RESTRICT,
    home_venue_id INTEGER REFERENCES venue(id),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_team_per_season UNIQUE (season_id, team_id)
);

-- The squad: which players are on which team in which season, and in what role.
-- Captain is modelled here (is_captain) so it is guaranteed to be a squad member
-- and there is exactly one source of truth. Enforced unique by partial index.
CREATE TABLE squad_member (
    id             SERIAL PRIMARY KEY,
    team_season_id INTEGER     NOT NULL REFERENCES team_season(id) ON DELETE CASCADE,
    player_id      INTEGER     NOT NULL REFERENCES player(id)      ON DELETE RESTRICT,
    role           player_role NOT NULL,                  -- season-specific role
    jersey_number  SMALLINT,
    is_captain     BOOLEAN     NOT NULL DEFAULT FALSE,
    is_overseas    BOOLEAN     NOT NULL DEFAULT FALSE,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_player_per_team_season UNIQUE (team_season_id, player_id)
);

-- Exactly one captain per team per season.
CREATE UNIQUE INDEX uq_one_captain_per_squad
    ON squad_member (team_season_id)
    WHERE is_captain;

-- Jersey numbers unique within a squad (when assigned).
CREATE UNIQUE INDEX uq_jersey_per_squad
    ON squad_member (team_season_id, jersey_number)
    WHERE jersey_number IS NOT NULL;

-- =============================================================================
-- MATCHES & SCORES
-- =============================================================================
--
-- NOTE ON home_team_id / away_team_id: these reference team(id) directly, not
-- team_season(id). Rationale: every read (match list, points table) wants the
-- team's name/logo, so a direct FK keeps joins to one hop and the API obvious.
-- The invariant "both teams are registered in this season" is documented in
-- README and should be enforced by a trigger or the write path (omitted here to
-- keep the schema declarative). This is a deliberate ergonomics-vs-purity call.

CREATE TABLE match (
    id              SERIAL PRIMARY KEY,
    season_id       INTEGER       NOT NULL REFERENCES season(id) ON DELETE CASCADE,
    match_number    SMALLINT,                             -- sequential within season; NULL allowed
    stage           match_stage   NOT NULL DEFAULT 'league',
    status          match_status  NOT NULL DEFAULT 'upcoming',
    scheduled_at    TIMESTAMPTZ   NOT NULL,               -- start time, UTC
    venue_id        INTEGER       REFERENCES venue(id),

    home_team_id    INTEGER       NOT NULL REFERENCES team(id),
    away_team_id    INTEGER       NOT NULL REFERENCES team(id),

    toss_winner_team_id INTEGER   REFERENCES team(id),
    toss_decision   toss_decision,

    -- Outcome (populated when status='completed').
    result_type     result_type,
    winner_team_id  INTEGER       REFERENCES team(id),
    win_margin_runs    SMALLINT,                          -- set when team batting first wins
    win_margin_wickets SMALLINT,                          -- set when team chasing wins
    player_of_match_id INTEGER    REFERENCES player(id),

    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),

    CONSTRAINT chk_two_distinct_teams CHECK (home_team_id <> away_team_id),
    CONSTRAINT chk_winner_is_a_participant
        CHECK (winner_team_id IS NULL
               OR winner_team_id IN (home_team_id, away_team_id)),
    -- A winner only makes sense for a completed match.
    CONSTRAINT chk_winner_only_when_completed
        CHECK (winner_team_id IS NULL OR status = 'completed'),
    -- Margin is one-or-the-other, never both.
    CONSTRAINT chk_margin_exclusive
        CHECK (NOT (win_margin_runs IS NOT NULL AND win_margin_wickets IS NOT NULL)),
    CONSTRAINT uq_match_number_per_season UNIQUE (season_id, match_number)
);

-- One row per batting innings. Standard T20 = 2 rows (innings 1 & 2).
-- Super overs are stored with is_super_over=TRUE and EXCLUDED from NRR.
-- Scores are kept as integers (runs, wickets, balls) — `balls` (not a float
-- "overs") is the precise unit, because 19.4 overs is 19*6+4 = 118 balls, not
-- 19.66. Display-format overs are computed in the API layer.
CREATE TABLE innings (
    id              SERIAL PRIMARY KEY,
    match_id        INTEGER  NOT NULL REFERENCES match(id) ON DELETE CASCADE,
    innings_number  SMALLINT NOT NULL,                    -- 1,2 (3,4 for super over)
    batting_team_id INTEGER  NOT NULL REFERENCES team(id),
    bowling_team_id INTEGER  NOT NULL REFERENCES team(id),
    runs            SMALLINT NOT NULL DEFAULT 0,
    wickets         SMALLINT NOT NULL DEFAULT 0,
    balls           SMALLINT NOT NULL DEFAULT 0,          -- legal balls faced
    is_super_over   BOOLEAN  NOT NULL DEFAULT FALSE,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_innings_per_match UNIQUE (match_id, innings_number),
    CONSTRAINT chk_innings_teams_distinct CHECK (batting_team_id <> bowling_team_id),
    CONSTRAINT chk_wickets_range CHECK (wickets BETWEEN 0 AND 10),
    CONSTRAINT chk_non_negative   CHECK (runs >= 0 AND balls >= 0)
);

-- =============================================================================
-- INDEXES (read paths the three tabs hit hardest)
-- =============================================================================
CREATE INDEX idx_match_season_status   ON match (season_id, status);
CREATE INDEX idx_match_season_schedule ON match (season_id, scheduled_at);
CREATE INDEX idx_match_home_team       ON match (home_team_id);
CREATE INDEX idx_match_away_team       ON match (away_team_id);
CREATE INDEX idx_match_winner          ON match (winner_team_id);
CREATE INDEX idx_innings_match         ON innings (match_id);
CREATE INDEX idx_innings_batting_team  ON innings (batting_team_id);
CREATE INDEX idx_team_season_season    ON team_season (season_id);
CREATE INDEX idx_squad_team_season     ON squad_member (team_season_id);
CREATE INDEX idx_squad_player          ON squad_member (player_id);

-- =============================================================================
-- DERIVED: POINTS TABLE  (the single source of standings truth)
-- =============================================================================
-- Points: win = 2, no-result/tie/abandoned = 1 each, loss = 0.
-- NRR  = (runs_scored / overs_faced) - (runs_conceded / overs_bowled)
--        where, by ICC rule, a team bowled out is charged its FULL over quota
--        (not the overs actually faced). We approximate the quota as
--        season.overs_per_innings (no DLS-shortened-match handling — see README).
-- Super overs are excluded.
--
-- Replace VIEW with MATERIALIZED VIEW + REFRESH on match completion if the
-- standings endpoint becomes hot.

CREATE VIEW vw_points_table AS
WITH team_match AS (
    -- one row per (completed match, team) — covers W/L/NR counting,
    -- including washouts that may have no innings rows.
    SELECT m.id AS match_id, m.season_id, m.home_team_id AS team_id,
           m.away_team_id AS opponent_id, m.winner_team_id
    FROM match m WHERE m.status = 'completed'
    UNION ALL
    SELECT m.id, m.season_id, m.away_team_id, m.home_team_id, m.winner_team_id
    FROM match m WHERE m.status = 'completed'
),
quota AS (
    SELECT s.id AS season_id, (s.overs_per_innings * 6) AS quota_balls
    FROM season s
),
reg_innings AS (   -- regulation innings only (no super overs)
    SELECT match_id, batting_team_id, runs, wickets, balls
    FROM innings WHERE is_super_over = FALSE
),
scoring AS (
    -- For each (match, team): runs/balls they made, and runs/balls they conceded.
    -- Bowled-out -> charged full quota of overs for NRR.
    SELECT tm.season_id, tm.team_id,
           bat.runs AS runs_for,
           CASE WHEN bat.wickets >= 10 THEN q.quota_balls ELSE bat.balls END AS balls_for,
           bowl.runs AS runs_against,
           CASE WHEN bowl.wickets >= 10 THEN q.quota_balls ELSE bowl.balls END AS balls_against
    FROM team_match tm
    JOIN quota q       ON q.season_id = tm.season_id
    JOIN reg_innings bat  ON bat.match_id  = tm.match_id AND bat.batting_team_id  = tm.team_id
    JOIN reg_innings bowl ON bowl.match_id = tm.match_id AND bowl.batting_team_id = tm.opponent_id
),
results AS (
    SELECT season_id, team_id,
           COUNT(*)                                                          AS played,
           COUNT(*) FILTER (WHERE winner_team_id = team_id)                  AS won,
           COUNT(*) FILTER (WHERE winner_team_id IS NOT NULL
                              AND winner_team_id <> team_id)                 AS lost,
           COUNT(*) FILTER (WHERE winner_team_id IS NULL)                    AS no_result
    FROM team_match
    GROUP BY season_id, team_id
),
agg_scoring AS (
    SELECT season_id, team_id,
           SUM(runs_for) AS runs_for, SUM(balls_for) AS balls_for,
           SUM(runs_against) AS runs_against, SUM(balls_against) AS balls_against
    FROM scoring
    GROUP BY season_id, team_id
)
SELECT
    r.season_id,
    r.team_id,
    r.played,
    r.won,
    r.lost,
    r.no_result,
    (r.won * 2 + r.no_result) AS points,
    -- runs per over = runs * 6 / balls; NRR = for_rate - against_rate
    ROUND(
        (COALESCE(s.runs_for, 0)     * 6.0 / NULLIF(s.balls_for, 0))
      - (COALESCE(s.runs_against, 0) * 6.0 / NULLIF(s.balls_against, 0))
    , 3) AS net_run_rate,
    COALESCE(s.runs_for, 0)     AS runs_for,
    COALESCE(s.balls_for, 0)    AS balls_for,
    COALESCE(s.runs_against, 0) AS runs_against,
    COALESCE(s.balls_against, 0) AS balls_against
FROM results r
LEFT JOIN agg_scoring s ON s.season_id = r.season_id AND s.team_id = r.team_id;

-- Standings ORDER (apply in the endpoint query, not the view):
--   ORDER BY points DESC, net_run_rate DESC, won DESC
-- Rank via: RANK() OVER (PARTITION BY season_id ORDER BY points DESC, net_run_rate DESC)
