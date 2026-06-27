# IPL Platform — REST API Contracts

> Read `schema.sql` first. Every field below maps to a column or a documented
> derived value in that schema. This document is the contract; implement it
> exactly.

## Conventions

| Topic | Rule |
|---|---|
| Base path | `/api/v1` |
| Format | JSON only. `Content-Type: application/json; charset=utf-8` |
| Season addressing | By **year** in the path: `/seasons/2024`. (`season.year` is unique.) |
| Team addressing | By numeric `id` **or** `short_name` (e.g. `CSK`). Both resolve. |
| Timestamps | ISO-8601 UTC, e.g. `2024-04-07T14:00:00Z` (`scheduled_at`). |
| Overs format | String `"O.B"` cricket notation, e.g. `"19.4"` = 19 overs 4 balls. Always also expose `balls` (int) for math. Derived from `innings.balls`: `overs = balls/6 "." balls%6`. |
| List envelope | `{ "data": [...], "meta": {...} }` |
| Single resource | Returned as a bare object (no envelope). |
| Pagination | Offset-based: `?page=` (1-based, default 1) + `?page_size=` (default 20, max 100). `meta` carries `page, page_size, total_items, total_pages`. |
| IDs | All `id` fields are integers. |
| Unknown query params | Ignored (do not error). Invalid *values* → `400`. |

### Standard error shape

All non-2xx responses use:

```json
{ "error": { "code": "NOT_FOUND", "message": "Season 2099 does not exist." } }
```

| HTTP | `code` | When |
|---|---|---|
| 400 | `BAD_REQUEST` | Malformed/invalid query param (e.g. `status=foo`, `page_size=999`). |
| 404 | `NOT_FOUND` | Path resource (season/team/match) does not exist. |
| 422 | `UNPROCESSABLE` | Well-formed but semantically invalid request. |
| 500 | `INTERNAL` | Unhandled server error. |

---

## 1. Seasons (supporting resource)

### `GET /api/v1/seasons`
List all seasons, newest first.

**200**
```json
{
  "data": [
    { "id": 17, "year": 2024, "name": "Indian Premier League 2024",
      "status": "completed", "start_date": "2024-03-22", "end_date": "2024-05-26",
      "team_count": 10 }
  ],
  "meta": { "page": 1, "page_size": 20, "total_items": 1, "total_pages": 1 }
}
```

### `GET /api/v1/seasons/{year}`
**200** → single season object (same shape as an item above). **404** if absent.

---

## 2. Matches / Results

### `GET /api/v1/seasons/{year}/matches`
Paginated list of a season's matches.

**Query params**

| Param | Type | Default | Notes |
|---|---|---|---|
| `status` | enum | — | `upcoming` \| `live` \| `completed`. Omit = all. |
| `team` | int \| short_name | — | Matches where this team plays (home or away). |
| `venue_id` | int | — | Filter by venue. |
| `stage` | enum | — | `league` \| `qualifier_1` \| `eliminator` \| `qualifier_2` \| `final`. |
| `sort` | enum | `match_number` | `match_number` \| `scheduled_at` \| `-scheduled_at` (`-` = desc). |
| `page`, `page_size` | int | 1, 20 | See pagination. |

**200**
```json
{
  "data": [
    {
      "id": 1102,
      "match_number": 12,
      "stage": "league",
      "status": "completed",
      "scheduled_at": "2024-04-07T14:00:00Z",
      "venue": { "id": 3, "name": "MA Chidambaram Stadium", "city": "Chennai" },
      "teams": {
        "home": { "id": 1, "short_name": "CSK", "name": "Chennai Super Kings", "logo_url": "https://cdn.ipl/csk.png" },
        "away": { "id": 4, "short_name": "KKR", "name": "Kolkata Knight Riders", "logo_url": "https://cdn.ipl/kkr.png" }
      },
      "innings": [
        { "innings_number": 1, "batting_team_id": 1, "runs": 188, "wickets": 7, "overs": "20.0", "balls": 120 },
        { "innings_number": 2, "batting_team_id": 4, "runs": 190, "wickets": 3, "overs": "18.2", "balls": 110 }
      ],
      "result": {
        "type": "normal",
        "winner_team_id": 4,
        "margin": "7 wickets",
        "summary": "Kolkata Knight Riders won by 7 wickets",
        "player_of_match": { "id": 55, "full_name": "Sunil Narine" }
      }
    },
    {
      "id": 1140,
      "match_number": 50,
      "stage": "league",
      "status": "upcoming",
      "scheduled_at": "2024-04-21T14:00:00Z",
      "venue": { "id": 7, "name": "Wankhede Stadium", "city": "Mumbai" },
      "teams": {
        "home": { "id": 6, "short_name": "MI", "name": "Mumbai Indians", "logo_url": "https://cdn.ipl/mi.png" },
        "away": { "id": 1, "short_name": "CSK", "name": "Chennai Super Kings", "logo_url": "https://cdn.ipl/csk.png" }
      },
      "innings": [],
      "result": null
    }
  ],
  "meta": { "page": 1, "page_size": 20, "total_items": 74, "total_pages": 4 }
}
```

**Field rules**
- `result` is `null` unless `status = "completed"`.
- For a washout: `result.type` ∈ `no_result` / `tie` / `abandoned`, `winner_team_id` is `null`, `margin` is `null`, `summary` describes it (e.g. `"Match abandoned — no result"`).
- `margin` is a human string derived from `win_margin_runs`/`win_margin_wickets` (`"18 runs"` or `"7 wickets"`).
- `live` matches show partial `innings`.

### `GET /api/v1/matches/{id}`
Single match. Same object as a list item. **404** if absent.

---

## 3. Points Table

### `GET /api/v1/seasons/{year}/points-table`
Ranked standings for the season. Sourced from `vw_points_table`, ordered
`points DESC, net_run_rate DESC, won DESC`; `rank` assigned in that order.
Not paginated (≤10 rows).

**200**
```json
{
  "data": [
    {
      "rank": 1,
      "team": { "id": 4, "short_name": "KKR", "name": "Kolkata Knight Riders", "logo_url": "https://cdn.ipl/kkr.png" },
      "played": 14, "won": 9, "lost": 4, "no_result": 1,
      "points": 19,
      "net_run_rate": 1.428
    },
    {
      "rank": 2,
      "team": { "id": 8, "short_name": "SRH", "name": "Sunrisers Hyderabad", "logo_url": "https://cdn.ipl/srh.png" },
      "played": 14, "won": 8, "lost": 5, "no_result": 1,
      "points": 17,
      "net_run_rate": 0.414
    }
  ],
  "meta": { "season_year": 2024, "as_of": "2024-05-26T18:30:00Z" }
}
```

- `points = won*2 + no_result*1`.
- `net_run_rate` is rounded to 3 decimals; may be negative; `null` if the team
  has played no completed regulation innings yet.
- `as_of` = max `updated_at` of contributing matches (or `now()`).

---

## 4. Teams & Squad

### `GET /api/v1/seasons/{year}/teams`
All franchises in the season (card view).

**200**
```json
{
  "data": [
    {
      "id": 1,
      "short_name": "CSK",
      "name": "Chennai Super Kings",
      "home_city": "Chennai",
      "logo_url": "https://cdn.ipl/csk.png",
      "primary_color": "#FDB913",
      "captain": { "id": 21, "full_name": "Ruturaj Gaikwad" },
      "squad_size": 25
    }
  ],
  "meta": { "season_year": 2024, "total_items": 10 }
}
```

### `GET /api/v1/seasons/{year}/teams/{team}`
Team profile + full squad for that season. `{team}` = id or `short_name`.

**200**
```json
{
  "id": 1,
  "short_name": "CSK",
  "name": "Chennai Super Kings",
  "home_city": "Chennai",
  "logo_url": "https://cdn.ipl/csk.png",
  "primary_color": "#FDB913",
  "home_venue": { "id": 3, "name": "MA Chidambaram Stadium", "city": "Chennai" },
  "captain": { "id": 21, "full_name": "Ruturaj Gaikwad" },
  "squad": [
    { "player_id": 21, "full_name": "Ruturaj Gaikwad", "role": "batter",
      "jersey_number": 31, "is_captain": true, "is_overseas": false,
      "country": "India", "batting_style": "Right-hand bat" },
    { "player_id": 27, "full_name": "Ravindra Jadeja", "role": "all_rounder",
      "jersey_number": 8, "is_captain": false, "is_overseas": false,
      "country": "India", "batting_style": "Left-hand bat", "bowling_style": "Left-arm orthodox" },
    { "player_id": 40, "full_name": "MS Dhoni", "role": "wicket_keeper",
      "jersey_number": 7, "is_captain": false, "is_overseas": false, "country": "India" }
  ],
  "squad_by_role": {
    "batter": 8, "bowler": 9, "all_rounder": 6, "wicket_keeper": 2
  }
}
```

- `squad` lists every `squad_member` for the team's `team_season` row.
- `role` is the season-specific role (`squad_member.role`), not `player.primary_role`.
- `squad_by_role` is a derived convenience count.
- **404** if the team did not participate in that season.

---

## Endpoint summary

| Method | Path | Tab |
|---|---|---|
| GET | `/api/v1/seasons` | — |
| GET | `/api/v1/seasons/{year}` | — |
| GET | `/api/v1/seasons/{year}/matches` | Matches / Results |
| GET | `/api/v1/matches/{id}` | Matches / Results |
| GET | `/api/v1/seasons/{year}/points-table` | Points Table |
| GET | `/api/v1/seasons/{year}/teams` | Teams & Squad |
| GET | `/api/v1/seasons/{year}/teams/{team}` | Teams & Squad |

All endpoints are read-only (`GET`). Write/admin endpoints are out of scope for
these three tabs.
