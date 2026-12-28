-- Queries against anime_cache and its child tables.
--
-- Each :one / :many / :exec annotation tells sqlc which result shape to
-- generate.  Parameters use $1, $2, ... in declaration order; sqlc emits
-- a Params struct once parameter count exceeds the query_parameter_limit
-- set in sqlc.yaml (5).
--
-- See go-api/README.md "Adding a new endpoint" for the handler-side
-- pattern that calls these.

-- name: GetCompletedGems :many
-- "Completed gems" is the /api/anime/completed-gems endpoint —
-- a random sample of finished, highly-rated anime with a cover image.
-- Replaces server/controllers/anime.controller.js:77-87.
--
-- average_score is on the AniList 0-100 scale (verified against prod:
-- min 19, max 91, avg 64.25).  The Express threshold of 75 corresponds
-- to "highly rated by AniList community" and is preserved verbatim.
SELECT
    anilist_id,
    title_romaji,
    title_english,
    title_native,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    cover_image_url,
    cover_image_color,
    poster_accent,
    average_score,
    bangumi_score,
    episodes,
    season,
    season_year,
    status,
    format,
    description,
    -- Trailer metadata, for a consumer that renders a preview straight
    -- from a list.  trailer_checked_at is deliberately NOT here: it is
    -- cache bookkeeping, and a list reader's question is only "is there
    -- a trailer to show".
    trailer_id,
    trailer_site
FROM anime_cache
WHERE
    status = 'FINISHED'
    AND average_score >= 75
    AND cover_image_url IS NOT NULL
    -- A home-page widget: the same exclusion the seasonal listing has
    -- always applied, by the column rather than the genre.
    AND NOT is_adult
ORDER BY random()
LIMIT $1;

-- name: GetYearlyTop :many
-- Top-rated TV/Movie/ONA anime for a single year.  Backs
-- /api/anime/yearly-top, replacing anime.controller.js:93-110.
-- Express limit is 20 hard, slice down to query limit in handler.
SELECT
    anilist_id,
    title_romaji,
    title_english,
    title_native,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    cover_image_url,
    cover_image_color,
    poster_accent,
    average_score,
    bangumi_score,
    episodes,
    season,
    season_year,
    status,
    format,
    description,
    -- Trailer metadata, for a consumer that renders a preview straight
    -- from a list.  trailer_checked_at is deliberately NOT here: it is
    -- cache bookkeeping, and a list reader's question is only "is there
    -- a trailer to show".
    trailer_id,
    trailer_site
FROM anime_cache
WHERE
    season_year = $1
    AND average_score > 0
    AND format IN ('TV', 'MOVIE', 'ONA')
    AND NOT is_adult
ORDER BY average_score DESC
LIMIT $2;

-- name: GetSeasonalAnime :many
-- Paginated season listing.  Backs /api/anime/seasonal (cache-first path)
-- and replaces the warmed-cache branch of anime.controller.js:113-127 +
-- the cached fallback in anilist.service.js getSeasonalAnime ②③.
-- Hentai filter is preserved verbatim — Express skipped via $nin.
--
-- `genres` is aggregated per row because the /seasonal page filters on it
-- client-side.  The old Express endpoint surfaced genres from the Mongo
-- enrichment cache; when the Go cutover landed this column was not carried
-- over, so `SeasonalAnime.genres` arrived undefined and every genre chip
-- silently matched nothing (lib/types.ts called this exact failure out as a
-- risk of the cutover).  The subquery costs nothing extra in practice: the
-- Hentai exclusion below already forces the same anime_genres lookup.
--
-- The columns after trailer_site are what the seasonal page sorts, filters
-- and badges by: popularity and favourites (sorts), the next episode (the
-- air-time countdown and the weekday bars), start_date (the premiere-month
-- bars), source (the source filter), duration and the main studio (the
-- card's details), and is_sequel (new or sequel).  Two of them are read
-- from child tables that only the detail fetch writes -- studio from
-- anime_studios, is_sequel from anime_relations -- so a row that only
-- listing upserts have written answers NULL for the studio ("not known
-- yet", not "AniList has none") and relations_known false, which the
-- handler turns into a null isSequel.  See internal/anime/seasonal.go.
SELECT
    anilist_id,
    title_romaji,
    title_english,
    title_native,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    cover_image_url,
    banner_image_url,
    cover_image_color,
    poster_accent,
    average_score,
    bangumi_score,
    episodes,
    season,
    season_year,
    status,
    format,
    description,
    -- The Chinese synopsis channels, carried for the same reason title_hant is
    -- carried: this endpoint returns every variant and the Next layer picks one
    -- with pickDescription(). Without them the homepage hero — which reads the
    -- top 5 of this list — printed an English synopsis under a Chinese title,
    -- on a site whose whole acquisition channel is Chinese search.
    --
    -- The two *_source columns come along even though nothing renders them yet.
    -- pickDescription() answers a missing source field with null rather than an
    -- error, so omitting them would leave a future source badge silently blank
    -- instead of obviously broken — and they are ten bytes each.
    description_cn,
    description_cn_source,
    description_hant,
    description_hant_source,
    ARRAY(
        SELECT g.genre
        FROM anime_genres g
        WHERE g.anime_id = anime_cache.anilist_id
        ORDER BY g.genre
    )::text[] AS genres,
    (SELECT count(*)::bigint
     FROM episode_comments discussion
     WHERE discussion.anilist_id = anime_cache.anilist_id
    ) AS discussion_count,
    -- See GetCompletedGems for why trailer_checked_at stays out of list
    -- projections.
    trailer_id,
    trailer_site,
    -- The alphabetically first main studio: the one GetAnimeStudiosByID
    -- lists first, so the card and the detail page's Studio row agree.
    --
    -- An array of at most one rather than a scalar, for sqlc: it types a
    -- scalar subquery over the NOT NULL studio column as a non-null string,
    -- which cannot scan the NULL of a title with no main studio.  The
    -- handler takes the first element.  Not a LEFT JOIN on anime_studios
    -- either, which sqlc would type as nullable: the planner answers that
    -- join with a hash over every main studio in the table, where this is
    -- one primary-key probe per listed title.
    ARRAY(
        SELECT s.studio
        FROM anime_studios s
        WHERE s.anime_id = anime_cache.anilist_id AND s.is_main
        ORDER BY s.studio
        LIMIT 1
    )::text[] AS main_studio,
    -- The next episode as AniList last stated it.  As fresh as the row, so
    -- it can lie in the past; the reader compares it with its own clock.
    next_airing_at,
    next_airing_episode,
    popularity,
    favourites,
    source,
    start_date,
    duration,
    -- A PREQUEL that is itself an anime.  A PREQUEL edge can also point at
    -- a manga or a novel -- a prequel story nobody animated -- and that does
    -- not make this title an anime sequel.
    EXISTS (
        SELECT 1 FROM anime_relations r
        WHERE r.anime_id = anime_cache.anilist_id
          AND r.relation_type = 'PREQUEL'
          AND r.format IN ('TV', 'TV_SHORT', 'MOVIE', 'SPECIAL', 'OVA', 'ONA', 'MUSIC')
    ) AS is_sequel,
    -- Whether anime_relations has been written for this title at all: the
    -- detail fetch writes it and stamps detail_fetched_at.  Until then
    -- is_sequel's false cannot tell "no prequel" from "not fetched", and the
    -- item says null.
    (detail_fetched_at IS NOT NULL)::boolean AS relations_known
FROM anime_cache
WHERE
    season = $1
    AND season_year = $2
    AND NOT is_adult
    AND NOT EXISTS (
        SELECT 1 FROM anime_genres
        WHERE anime_genres.anime_id = anime_cache.anilist_id
          AND anime_genres.genre = 'Hentai'
    )
-- anilist_id makes this a total order. Pages are LIMIT/OFFSET slices of it,
-- and with average_score alone equal scores came back in a different order
-- for each LIMIT, so a show could appear on two pages and another on none.
ORDER BY average_score DESC NULLS LAST, anilist_id
LIMIT $3 OFFSET $4;

-- name: CountSeasonal :one
-- Total non-Hentai entries for a given season + year.  Drives the
-- pagination meta in /api/anime/seasonal so the frontend can render
-- "X of Y" without a separate count call.
SELECT count(*)::bigint AS total
FROM anime_cache
WHERE
    season = $1
    AND season_year = $2
    AND NOT is_adult
    AND NOT EXISTS (
        SELECT 1 FROM anime_genres
        WHERE anime_genres.anime_id = anime_cache.anilist_id
          AND anime_genres.genre = 'Hentai'
    );

-- name: GetTrendingWithCounts :many
-- Most-subscribed anime with their cached metadata, ordered by watcher
-- count desc.  Backs /api/anime/trending and replaces the
-- Subscription.aggregate + AnimeCache.find round-trip in
-- anime.controller.js:17-50.  Single SQL with JOIN — no need for the
-- Express two-query pattern.
--
-- watching-only is preserved (the Mongo agg counts everything; the
-- Postgres replacement scopes to status='watching' to match the
-- frontend's "X watchers" semantic).
--
-- Adult rows are dropped here, as in every other listing: a show gets in
-- by being subscribed to, which never passes the isAdult:false filter on
-- the AniList list queries.  The Hentai genre is checked too, as the
-- seasonal listing does.  The filter sits before the LIMIT so a dropped
-- row does not take a place.
SELECT
    a.anilist_id,
    a.title_romaji,
    a.title_english,
    a.title_native,
    a.title_chinese,
    a.title_hant,
    a.title_hant_source,
    a.title_hant_seo,
    a.cover_image_url,
    a.cover_image_color,
    a.poster_accent,
    a.average_score,
    a.bangumi_score,
    a.episodes,
    a.season,
    a.season_year,
    a.status,
    a.format,
    a.description,
    s.watcher_count
FROM anime_cache a
JOIN (
    SELECT anilist_id, count(*)::bigint AS watcher_count
    FROM subscriptions
    WHERE status = 'watching'
    GROUP BY anilist_id
) s ON s.anilist_id = a.anilist_id
WHERE NOT a.is_adult
  AND NOT EXISTS (
      SELECT 1 FROM anime_genres g
      WHERE g.anime_id = a.anilist_id
        AND g.genre = 'Hentai'
  )
ORDER BY s.watcher_count DESC
LIMIT $1;

-- name: GetWatchers :many
-- The public list and its total come from the same snapshot.
-- The aggregate supplies one empty-name row when no watcher is visible.
WITH visible AS (
    SELECT u.username, u.avatar_url, u.backdrop_anilist_id
    FROM subscriptions s
    JOIN users u ON u.id = s.user_id
    WHERE s.anilist_id = $1 AND s.status = 'watching' AND u.is_public
), limited AS (
    SELECT * FROM visible LIMIT $2
)
SELECT COALESCE(limited.username, '')::text AS username, limited.avatar_url,
       bc.cover_image_url AS backdrop_cover_url, counts.total
FROM (SELECT count(*)::bigint AS total FROM visible) counts
LEFT JOIN limited ON true
LEFT JOIN anime_cache bc ON bc.anilist_id = limited.backdrop_anilist_id;

-- name: ListSitemapShard :many
-- One modulo slice of the whole catalogue, for /api/anime/sitemap.
--
-- Deliberately unfiltered.  Every row in anime_cache renders a 200 at
-- /anime/{anilist_id} — the detail page reads GetAnimeMainByID and the
-- row existing IS the page existing — so any WHERE clause here would be
-- an editorial judgement about which real pages to hide from Google,
-- not a correctness constraint.  The previous sitemap made that
-- judgement by accident (it reused /yearly-top, which is one year's
-- top-rated) and published 20 of 17,603.
--
-- Sharded by `anilist_id % $1` rather than LIMIT/OFFSET because a shard
-- has to stay stable as the catalogue grows: with offsets, one new row
-- shifts every anime after it into a different sitemap file, and a
-- crawler re-reading them sees the whole tail as churn.  Modulo keeps
-- each id in the same file for life, and the id space is dense enough
-- that the shards stay balanced without tuning (measured on prod:
-- 4129 / 4653 / 4061 / 4760 at $1 = 4).
--
-- updated_at, not now(): Google discards lastmod it can prove wrong,
-- and "every URL changed this second, on every fetch" is provably wrong.
SELECT
    anilist_id,
    updated_at
FROM anime_cache
WHERE anilist_id % sqlc.arg(shard_count)::int = sqlc.arg(shard_index)::int
ORDER BY anilist_id;

-- name: UpsertAnimeCache :exec
-- Upsert anime_cache main row from AniList sync.  Bangumi columns
-- (title_chinese, bgm_id, bangumi_score, bangumi_votes, bangumi_version)
-- are intentionally NOT overwritten on conflict — the enrichment workers
-- own those, and an AniList re-fetch should NOT clobber them.  Same goes
-- for admin_flag (manual override) and created_at (immutable).
--
-- cached_at + updated_at always bump to now() on both insert and update
-- so the stale-detection logic in /:anilistId can rely on monotonic
-- ordering.
--
-- Child tables (anime_genres / anime_studios / relations / characters /
-- staff / recommendations) are NOT touched here — callers must update
-- them in a separate transaction if needed.  /search + /schedule never
-- mutate child tables; only /:anilistId detail-fetch does.
INSERT INTO anime_cache (
    anilist_id,
    title_romaji, title_english, title_native,
    cover_image_url, cover_image_color,
    poster_accent, poster_accent_rgb, poster_accent_contrast_on_black,
    banner_image_url,
    description,
    episodes, status, season, season_year,
    average_score, format,
    trailer_id, trailer_site, trailer_checked_at,
    start_date, end_date, duration, source,
    detail_fetched_at,
    popularity, favourites, mal_id, is_adult, country_of_origin,
    next_airing_at, next_airing_episode,
    cached_at, updated_at
) VALUES (
    $1,
    $2, $3, $4,
    $5, $6,
    $7, $8, $9,
    $10,
    $11,
    $12, $13, $14, $15,
    $16, $17,
    $18, $19, CASE WHEN sqlc.arg(trailer_checked)::boolean THEN now() ELSE NULL END,
    sqlc.arg(start_date), sqlc.arg(end_date), sqlc.arg(duration), sqlc.arg(source),
    CASE WHEN sqlc.arg(detail_fetched)::boolean THEN now() ELSE NULL END,
    sqlc.arg(popularity), sqlc.arg(favourites), sqlc.arg(mal_id),
    COALESCE(sqlc.narg(is_adult)::boolean, false), sqlc.arg(country_of_origin),
    sqlc.arg(next_airing_at), sqlc.arg(next_airing_episode),
    now(), now()
)
ON CONFLICT (anilist_id) DO UPDATE SET
    title_romaji = EXCLUDED.title_romaji,
    title_english = EXCLUDED.title_english,
    title_native = EXCLUDED.title_native,
    cover_image_url = EXCLUDED.cover_image_url,
    cover_image_color = EXCLUDED.cover_image_color,
    poster_accent = EXCLUDED.poster_accent,
    poster_accent_rgb = EXCLUDED.poster_accent_rgb,
    poster_accent_contrast_on_black = EXCLUDED.poster_accent_contrast_on_black,
    banner_image_url = EXCLUDED.banner_image_url,
    description = EXCLUDED.description,
    episodes = EXCLUDED.episodes,
    status = EXCLUDED.status,
    season = EXCLUDED.season,
    season_year = EXCLUDED.season_year,
    average_score = EXCLUDED.average_score,
    format = EXCLUDED.format,
    -- EXCLUDED.trailer_checked_at is non-NULL exactly when this caller's
    -- GraphQL document selected `trailer`.  A caller whose query did not
    -- (search) therefore leaves all three columns alone instead of
    -- overwriting a stored trailer with the nothing it did not ask for.
    trailer_id = CASE WHEN EXCLUDED.trailer_checked_at IS NOT NULL THEN EXCLUDED.trailer_id ELSE anime_cache.trailer_id END,
    trailer_site = CASE WHEN EXCLUDED.trailer_checked_at IS NOT NULL THEN EXCLUDED.trailer_site ELSE anime_cache.trailer_site END,
    trailer_checked_at = CASE WHEN EXCLUDED.trailer_checked_at IS NOT NULL THEN EXCLUDED.trailer_checked_at ELSE anime_cache.trailer_checked_at END,
    -- The four facts AnimeDetailQuery and SeasonalAnimeQuery select.
    -- COALESCE rather than the trailer's CASE because these have no "asked,
    -- none" state worth keeping: a release date, once known, does not
    -- become unknown again.  So a caller whose document did not select them
    -- (search) passes NULL and leaves the stored value standing, and a
    -- caller whose document did select them overwrites with whatever
    -- AniList says now -- except where AniList says nothing, which leaves
    -- the stored value standing too.
    start_date = COALESCE(EXCLUDED.start_date, anime_cache.start_date),
    end_date   = COALESCE(EXCLUDED.end_date,   anime_cache.end_date),
    duration   = COALESCE(EXCLUDED.duration,   anime_cache.duration),
    source     = COALESCE(EXCLUDED.source,     anime_cache.source),
    -- Same shape as trailer_checked_at: non-NULL exactly when this
    -- caller's document selected the child connections, so a listing
    -- upsert cannot un-stamp a row the detail path has been through.
    detail_fetched_at = CASE WHEN EXCLUDED.detail_fetched_at IS NOT NULL THEN EXCLUDED.detail_fetched_at ELSE anime_cache.detail_fetched_at END,
    -- The 0036 scalar block.  Every document that reaches this statement
    -- selects all of these, so a null here is AniList's answer for the
    -- row and is written as such -- EXCEPT mal_id, which COALESCEs for
    -- the reason the four facts above do: an id, once known, does not
    -- become unknown.  is_adult arrives as a nullable so a Media decoded
    -- from a document that predates the field (none in this tree, but
    -- the type allows it) reads as "not stated" rather than as false
    -- overwriting true; the CASE keeps the stored value in that case.
    popularity          = EXCLUDED.popularity,
    favourites          = EXCLUDED.favourites,
    mal_id              = COALESCE(EXCLUDED.mal_id, anime_cache.mal_id),
    is_adult            = CASE WHEN sqlc.narg(is_adult)::boolean IS NULL THEN anime_cache.is_adult ELSE EXCLUDED.is_adult END,
    country_of_origin   = EXCLUDED.country_of_origin,
    next_airing_at      = EXCLUDED.next_airing_at,
    next_airing_episode = EXCLUDED.next_airing_episode,
    cached_at = now(),
    updated_at = now();

-- name: GetAnimeByAnilistIDs :many
-- Bulk read for /search post-upsert re-read so enriched fields
-- (title_chinese, bangumi_*) flow into the response even when the upsert
-- only carried AniList-side data.  Returns the same shape as
-- /completed-gems / /yearly-top so handlers can reuse the response
-- struct treatment.
--
-- title_hant / title_hant_source / title_hant_seo (migration 0022) ride
-- along on all three so a zh-Hant reader sees a Traditional card title.
-- title_hant_seo is the machine-conversion-free projection; SEO code
-- reads that one and no other.
SELECT
    anilist_id,
    title_romaji,
    title_english,
    title_native,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    cover_image_url,
    cover_image_color,
    poster_accent,
    average_score,
    bangumi_score,
    episodes,
    season,
    season_year,
    status,
    format,
    description
FROM anime_cache
WHERE anilist_id = ANY($1::int[])
ORDER BY average_score DESC NULLS LAST;

-- name: GetTitleChineseByAnilistIDs :many
-- Lightweight enrichment lookup for /schedule — only the fields the
-- schedule items need.  bangumi_version is included so the caller can
-- decide whether to enqueue v1 enrichment for unenriched entries.
--
-- The hant trio (migration 0022) rides along because /schedule renders a
-- title, and it was the last displayed-title surface without a
-- Traditional one — every other list DTO already carries these three.
-- The name is now a slight lie; it is kept because the query is also the
-- warm-season worker's bangumi_version probe (queue/warm_season.go:259)
-- and renaming it would churn three test fakes for no behaviour change.
SELECT
    anilist_id,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    bangumi_version
FROM anime_cache
WHERE anilist_id = ANY($1::int[]);

-- name: ListScheduleFallbackRows :many
-- The catalogue's own answer to "what airs this week", for /schedule when
-- AniList cannot be asked.  One row per title with a stated next episode
-- that is either inside the window or stale by at most a few weeks: the
-- caller steps a stale airing forward a week at a time, because the row is
-- only as fresh as its last refresh and a refresh is exactly what an AniList
-- outage stops.  A finished title has next_airing_at NULL (the upsert writes
-- it plainly), so it never appears.
--
-- Same adult and Hentai exclusions as the seasonal listing; the AniList path
-- drops isAdult items too.
SELECT
    anilist_id,
    title_romaji,
    title_english,
    title_native,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    cover_image_url,
    cover_image_color,
    format,
    average_score,
    episodes,
    next_airing_at::timestamptz AS next_airing_at,
    next_airing_episode::int AS next_airing_episode,
    ARRAY(
        SELECT g.genre
        FROM anime_genres g
        WHERE g.anime_id = anime_cache.anilist_id
        ORDER BY g.genre
    )::text[] AS genres
FROM anime_cache
WHERE
    next_airing_at IS NOT NULL
    AND next_airing_at >= sqlc.arg(stale_floor)::timestamptz
    AND next_airing_at < sqlc.arg(week_end)::timestamptz
    AND NOT is_adult
    AND NOT EXISTS (
        SELECT 1 FROM anime_genres
        WHERE anime_genres.anime_id = anime_cache.anilist_id
          AND anime_genres.genre = 'Hentai'
    )
ORDER BY next_airing_at, anilist_id;

-- name: ListAnimeForHantBackfill :many
-- Whole-table read for cmd/hantbackfill.  Every row, every run.
--
-- No WHERE clause and no candidate filter, which is a decision rather
-- than an omission: the tool's report has to account for all four tiers
-- plus the rows that reach none of them, and --restale has to recompute
-- a digest per row to know whether it is stale, so no predicate could
-- narrow the scan anyway.  That is the same reasoning that kept an index
-- out of migration 0022.
--
-- description_cn is here because it is the opencc tier's only input.  It
-- makes this the widest read in the file; it is also a one-shot CLI that
-- runs from an operator's shell, not a request path.
SELECT
    anilist_id,
    title_native,
    title_chinese,
    description_cn,
    title_hant,
    title_hant_source,
    title_hant_source_hash,
    description_hant,
    description_hant_source,
    description_hant_source_hash
FROM anime_cache
ORDER BY anilist_id;

-- name: ApplyHantTitleBatch :execrows
-- Bulk title_hant write for cmd/hantbackfill --apply, 500 rows a call.
--
-- Parallel arrays rather than one array of composites because sqlc maps
-- text[] cleanly and a composite type would need a migration.  The three
-- value arrays never carry NULL: a row only appears here when a tier
-- produced something, so the caller has a value, a source and a hash for
-- every id it passes.
--
-- CALLER CONTRACT: all four arrays must be the same length.  Postgres
-- evaluates several set-returning functions in one SELECT list in
-- lockstep and pads the shorter ones with NULL rather than raising, so a
-- caller that passes 4 ids and 3 hashes gets a silent NULL hash on the
-- last row instead of an error.  cmd/hantbackfill enforces the lengths
-- in Go before calling (see applyBatches); anything else that reaches
-- this query must do the same.
--
-- :execrows so the caller can report how many rows actually changed.
-- The manual guard below means that number can legitimately be lower
-- than the number of ids passed -- a row hand-promoted to 'manual'
-- between the report and the apply is skipped -- and reporting the
-- input count as though it were the write count would hide exactly that.
--
-- The manual guard is the load-bearing line.  cmd/hantbackfill already
-- refuses to propose anything for a manual row, but that check lives in
-- Go and a future caller of this query will not have read it.  Expressed
-- here, "manual is never overwritten" survives a bug in the tool.
UPDATE anime_cache AS a
SET title_hant             = v.title_hant,
    title_hant_source      = v.title_hant_source,
    title_hant_source_hash = v.title_hant_source_hash
FROM (
    SELECT
        unnest(sqlc.arg(anilist_ids)::int[])  AS anilist_id,
        unnest(sqlc.arg(titles)::text[])      AS title_hant,
        unnest(sqlc.arg(sources)::text[])     AS title_hant_source,
        unnest(sqlc.arg(hashes)::text[])      AS title_hant_source_hash
) AS v
WHERE a.anilist_id = v.anilist_id
  AND (a.title_hant_source IS NULL OR a.title_hant_source <> 'manual');

-- name: ApplyHantDescriptionBatch :execrows
-- description_hant equivalent of ApplyHantTitleBatch.  Separate statement
-- rather than six more columns on that one because the two fill
-- independently — a row can have a Traditional title from a dataset and
-- no Chinese synopsis to convert, or the reverse — and merging them would
-- force NULL elements into the arrays, which text[] cannot carry through
-- sqlc without an empty-string sentinel.
UPDATE anime_cache AS a
SET description_hant             = v.description_hant,
    description_hant_source      = v.description_hant_source,
    description_hant_source_hash = v.description_hant_source_hash
FROM (
    SELECT
        unnest(sqlc.arg(anilist_ids)::int[])   AS anilist_id,
        unnest(sqlc.arg(descriptions)::text[]) AS description_hant,
        unnest(sqlc.arg(sources)::text[])      AS description_hant_source,
        unnest(sqlc.arg(hashes)::text[])       AS description_hant_source_hash
) AS v
WHERE a.anilist_id = v.anilist_id
  AND (a.description_hant_source IS NULL OR a.description_hant_source <> 'manual');

-- name: GetTorrentQueryInputsByAnilistID :one
-- Resolves the inputs the magnet aggregator needs to search by AniList id
-- instead of a raw keyword.  Backs the /api/anime/torrents?anilistId=N path:
-- the handler turns the four titles into deduped search variants, checks
-- keyword hits against those four plus title_hant (Traditional Chinese,
-- used only for that check, never searched) to drop other shows' releases,
-- uses anidb_id (when present) to pull AnimeTosho's complete aid feed, and falls
-- back to bgm_id when the AniList id alone does not name the show's Mikan
-- bangumi page (internal/mikanidmap).
--
-- anidb_id comes from anidb_id_map (Fribb's AniList->AniDB pairs), not from
-- bgm_id_map: whether Bangumi agrees about a show says nothing about its
-- AniDB id, and bgm_id_map leaves out every show whose Bangumi link the two
-- upstream datasets dispute (migration 0041).  LEFT JOIN so a row with no
-- pair still returns its titles — anidb_id comes back NULL and the handler
-- degrades to keyword-only (no aid feed).  pgx.ErrNoRows means "no such
-- anime cached" → handler 404s.
SELECT
    a.title_romaji,
    a.title_native,
    a.title_english,
    a.title_chinese,
    a.title_hant,
    d.anidb_id,
    a.bgm_id
FROM anime_cache a
LEFT JOIN anidb_id_map d ON d.anilist_id = a.anilist_id
WHERE a.anilist_id = $1;

-- name: GetAnimeForBangumiSearch :one
-- Phase 1 worker uses titleNative (primary) → titleRomaji (fallback) as
-- the keyword for Bangumi search.  Mirrors anilist.service.js V1
-- enqueue (fetchBangumiData first arg).  title_english / season_year /
-- episodes feed the match scorer (internal/bangumi.PickBest) so a
-- low-confidence candidate is rejected instead of blindly bound.
SELECT title_native, title_romaji, title_english, season_year, episodes
FROM anime_cache
WHERE anilist_id = $1;

-- name: MarkBangumiV1NotFound :exec
-- Phase-1 found no Bangumi match. Mirror Express's no-bgmId branch:
-- terminal version=2 with null title_chinese + bgm_id so the orphan
-- scan (version=0) and re-enrich stop re-processing this row. Guarded
-- on bangumi_version=0 so we never clobber a row another worker advanced.
UPDATE anime_cache
SET title_chinese = NULL, bgm_id = NULL, bangumi_version = 2
WHERE anilist_id = $1 AND bangumi_version = 0;

-- name: UpdateBangumiV1 :execrows
-- Phase 1 result write — set bgm_id + title_chinese (the latter only
-- when the Bangumi search produced an exact native match with a
-- non-empty name_cn).  bangumi_version=1 marks ready for Phase 2.
--
-- title_chinese is *string so callers can pass nil when no exact match
-- (keeps the column NULL).  bgm_id is also *int because Bangumi search
-- may legitimately return no hits at all → caller sets bangumi_version
-- via a separate path or leaves it 0.
--
-- ── WHY `AND bangumi_version = 0` (and why :execrows) ──
-- river has no built-in arg-hash dedupe, and ScanAndEnqueueOrphans runs
-- both at boot and on a periodic job, so the same anilist_id can sit in
-- the queue twice.  A V1 job enqueued while the row was still v0 can
-- therefore execute AFTER another worker (or an admin action) already
-- advanced that row to v1/v2/v3.  Without the version predicate that
-- stale job silently overwrites bgm_id, title_chinese and
-- bgm_match_source, and resets bangumi_version to 1 — including on rows
-- a human corrected by hand.  orphan.go's "the V1 worker itself is
-- effectively idempotent" is not true without this predicate.
--
-- Safe for every caller: all six EnqueueV1Many call sites target rows at
-- version 0.  The admin single-row path is not an exception — it runs
-- ResetAnimeEnrichment (admin.sql), whose first SET is bangumi_version=0,
-- BEFORE enqueuing.  So there is no legitimate "upgrade an already-bound
-- row" path for this predicate to block; the way to re-bind is to reset
-- first, which is exactly what the admin endpoint already does.
--
-- :execrows rather than :exec so the worker can tell "wrote it" from
-- "a stale job was rejected" and log the latter.  A guard that fires
-- silently would reproduce the very failure mode it exists to stop:
-- nobody notices.
--
-- ── WHY the `NOT EXISTS` on bgm_id ──
-- One Bangumi subject describes one work.  BindBgmIdsFromIdMap has refused to
-- bind an already-taken subject since it was written; this path -- the fuzzy
-- scorer's -- did not, and that asymmetry is where every collision came from.
-- Measured 2026-09-05: 541 subjects were held by two or more anilist_ids,
-- covering 1,161 rows and 22,019 episode-title rows, and NOT ONE of those
-- rows had bgm_match_source='id_map'.  The guarded path produced zero.
--
-- The symptom is silent and it is public: the second row shows the first
-- row's Chinese title, synopsis and per-episode names, and nothing in the
-- schema can tell that apart from a correct binding.
--
-- The predicate is a backstop, not the primary check.  The worker asks
-- CountAnimeBoundToBgmID first so it can PARK a colliding row (needs-review)
-- instead of leaving it at version 0 to be re-scored forever.  This clause
-- exists for the race the pre-check cannot close: two V1 jobs scoring
-- different anime onto the same subject at the same time.  A NULL bgm_id
-- (Bangumi returned no hit) skips it -- there is nothing to collide with.
UPDATE anime_cache AS a
SET bgm_id           = $2,
    title_chinese    = $3,
    bgm_match_source = $4,
    bangumi_version  = 1,
    updated_at       = now()
WHERE a.anilist_id = $1 AND a.bangumi_version = 0
  AND ($2::integer IS NULL
       OR NOT EXISTS (SELECT 1 FROM anime_cache b
                       WHERE b.bgm_id = $2::integer
                         AND b.anilist_id <> $1));

-- name: ListBgmBindingsForReEnrich :many
-- The bindings behind an explicit list of anilist_ids, for the admin
-- re-enrich-by-id path.
--
-- It exists because ListAnimeForReEnrichByVersion cannot serve that path: it
-- selects by `bangumi_version`, and a row that has already completed V2 sits
-- at version 2 or 3 -- outside every branch of the version-keyed endpoint.  So
-- a fix that changes what V2 WRITES has no way to reach the rows V2 already
-- wrote.  That gap is the reason this query is here, and re-stamping 600 rows'
-- version to squeeze them back into the version=1 branch is the alternative it
-- exists to avoid: `bangumi_version` is the whole pipeline's scheduling state,
-- and rewriting it to trigger a one-off is a lasting change made for a
-- temporary reason.
--
-- bgm_id comes back NULLABLE on purpose.  "not in the catalogue" and "in the
-- catalogue with no binding" are different answers for the operator who typed
-- the list, and collapsing them into a single `skipped` count hides which of
-- the two happened.  The caller reports them separately.
SELECT anilist_id, bgm_id
FROM anime_cache
WHERE anilist_id = ANY(sqlc.arg(anilist_ids)::int[]);

-- name: CountAnimeBoundToBgmID :one
-- How many OTHER anime already hold this Bangumi subject.
--
-- Read before binding so the worker can distinguish the two reasons a bind
-- writes no rows.  Folding both into UpdateBangumiV1's WHERE would make them
-- indistinguishable, and they need opposite handling: a stale duplicate is
-- finished (the row moved on), while a collision leaves the row at version 0
-- -- eligible for the orphan scan, re-scored on every pass, colliding again
-- every time.  That row has to be parked, and parking it is a decision the
-- caller makes, not a predicate.
SELECT count(*) FROM anime_cache ac
WHERE ac.bgm_id = sqlc.arg(bgm_id)::integer
  AND ac.anilist_id <> sqlc.arg(exclude_anilist_id)::integer;

-- name: LookupBgmIdMap :one
-- Authoritative AniList->Bangumi binding from the vendored id map
-- (bgm_id_map, seeded from data/anilist_bgm_map.json).  The V1 worker
-- consults this BEFORE any Bangumi search; a hit binds the subject with
-- source='id_map' and skips fuzzy matching entirely.  pgx.ErrNoRows means
-- "not in the map" → caller falls through to the search + scorer path.
SELECT bgm_id FROM bgm_id_map WHERE anilist_id = $1;

-- name: MarkBangumiNeedsReview :exec
-- Phase-1 scorer found candidates but none confident enough to bind.  We
-- REFUSE to guess: no bgm_id is written.  Park the row terminal
-- (bangumi_version=2) so the auto-pipeline stops re-processing it, flag it
-- for a human, and record why via bgm_match_source='fuzzy_low'.  Guarded on
-- bangumi_version=0 so we never clobber a row another worker advanced.
UPDATE anime_cache
SET bgm_id           = NULL,
    title_chinese    = NULL,
    bgm_match_source = 'fuzzy_low',
    admin_flag       = 'needs-review',
    bangumi_version  = 2,
    updated_at       = now()
WHERE anilist_id = $1 AND bangumi_version = 0;

-- name: ListIdMapBindCandidates :many
-- Read-only preview of what BindBgmIdsFromIdMap would do, and of what it
-- would refuse.  It exists so a human can read the refusals before any
-- binding is written: a wrong bgm_id does not fail loudly, it quietly puts
-- another show's Chinese title and synopsis on a public page.
--
-- The three verdicts, and why the two refusals are refusals:
--
--	bindable               the map names a subject nothing else holds.
--	subject-already-bound  another anime_cache row already carries this
--	                       bgm_id.  Binding a second row to it would make
--	                       GetAnimeByBgmID -- a :one query -- return an
--	                       arbitrary one of them, so the subject is left
--	                       to the row that already has it.
--	subject-claimed-twice  two unbound AniList entries both map to this
--	                       subject.  At least one of the two is wrong and
--	                       nothing here can say which, so neither is bound.
--	                       (Live example: Gekidol and its prequel special
--	                       Alice in Deadly School both map to bgm 195723.)
--
-- `claims` counts over the unbound set only, which is what makes the two
-- refusals distinct rather than one collapsed "taken" case: a subject held
-- by a bound row is somebody else's, while a subject two unbound rows both
-- want is nobody's yet.
WITH unbound AS (
    SELECT a.anilist_id,
           m.bgm_id,
           a.title_romaji,
           a.title_native,
           a.season_year,
           count(*) OVER (PARTITION BY m.bgm_id) AS claims
    FROM anime_cache a
    JOIN bgm_id_map m ON m.anilist_id = a.anilist_id
    WHERE a.bgm_id IS NULL
      -- Same exclusion the writer applies.  A preview that listed rows the
      -- writer will not touch would report work that never happens.
      AND (a.admin_flag IS DISTINCT FROM 'manually-corrected')
)
SELECT anilist_id,
       bgm_id,
       title_romaji,
       title_native,
       season_year,
       CASE
           WHEN EXISTS (
               SELECT 1 FROM anime_cache b WHERE b.bgm_id = unbound.bgm_id
           ) THEN 'subject-already-bound'
           WHEN claims > 1 THEN 'subject-claimed-twice'
           ELSE 'bindable'
       END::text AS verdict
FROM unbound
ORDER BY anilist_id;

-- name: BindBgmIdsFromIdMap :many
-- Bind the vendored id map's answer onto rows that carry no bgm_id.
--
-- # Why these rows need a second entry point at all
--
-- The V1 worker already consults this same map first, and trusts it without
-- a search (bangumi_v1.go step 0).  But UpdateBangumiV1 is guarded on
-- `bangumi_version = 0`, and the rows this query is for sit at version 3 --
-- the bulk state migration 0004 records for everything enriched under the
-- pre-Go pipeline.  So V1's tier-0 answer is right and simply unreachable
-- for them: the map gained an entry after their one pass had already run,
-- and no producer looks at a version-3 row again.
--
-- # What licenses trusting the map without a second signal
--
-- Measured on production before this query was written: of the rows that
-- ARE bound and have a map entry, 3,769 were bound by the pre-Go pipeline
-- with no bgm_match_source recorded -- an entirely separate process from
-- this map -- and the map agrees with every single one of them.  Zero
-- disagreements out of 3,769 independent bindings is the evidence; V1
-- trusting the same map unconditionally is the precedent.
--
-- # The two guards, and why both are load-bearing
--
-- anime_cache.bgm_id has no unique index (541 subjects are already held by
-- more than one row, so one cannot be added without a cleanup first), which
-- means nothing below this query would catch a double binding.  Both guards
-- are therefore the only defence:
--
--	claims = 1   no OTHER unbound row maps to the same subject.  Needed
--	             because a data-modifying statement cannot see its own
--	             writes: without it, two rows mapping to one subject would
--	             both pass the NOT EXISTS check in the same statement and
--	             both be bound.
--	NOT EXISTS   no BOUND row already holds the subject.
--
-- `AND a.bgm_id IS NULL` on the UPDATE itself is the CAS: it re-checks, at
-- write time, the condition the CTE selected on.
--
-- The write also retires a 'needs-review' flag, for the reason given inline
-- on that clause.
--
-- Concurrency: two of these running at once could each pass NOT EXISTS for
-- the same subject.  The sweep that calls it runs on its own queue at
-- MaxWorkers 1, which is what makes that unreachable; a second caller would
-- need the same discipline.
--
-- LIMIT keeps a batch bounded so the sweep's runtime is predictable.  The
-- ORDER BY makes successive batches walk the catalogue in a stable order
-- rather than re-drawing from the same end of it.
WITH unbound AS (
    SELECT a.anilist_id,
           m.bgm_id,
           count(*) OVER (PARTITION BY m.bgm_id) AS claims
    FROM anime_cache a
    JOIN bgm_id_map m ON m.anilist_id = a.anilist_id
    WHERE a.bgm_id IS NULL
      -- A human's decision outranks the map.  Without this there is no way to
      -- say "not this one": unbinding a row hands it straight back to the next
      -- pass, because the only thing that made it a candidate was the empty
      -- bgm_id the correction just created.
      AND (a.admin_flag IS DISTINCT FROM 'manually-corrected')
),
eligible AS (
    SELECT anilist_id, bgm_id
    FROM unbound
    WHERE claims = 1
      AND NOT EXISTS (
          SELECT 1 FROM anime_cache b WHERE b.bgm_id = unbound.bgm_id
      )
    ORDER BY anilist_id
    LIMIT sqlc.arg(lim)::int
)
UPDATE anime_cache a
SET bgm_id           = e.bgm_id,
    bgm_match_source = 'id_map',
    -- A row parked by V1's needs-review path (no bgm_id, admin_flag set,
    -- bgm_match_source 'fuzzy_low') is a candidate here the moment the map
    -- gains its entry, and the map answering IS the resolution of that
    -- review.  Leaving the flag would keep a settled row in the admin queue
    -- for good.
    --
    -- The ELSE arm now only ever carries NULL forward: 'manually-corrected'
    -- is excluded from the candidate set above, which is the stronger place
    -- for that protection -- preserving the flag while re-binding the row
    -- would have kept the audit trail of a correction it had just undone.
    admin_flag       = CASE WHEN a.admin_flag = 'needs-review' THEN NULL
                            ELSE a.admin_flag END,
    updated_at       = now()
FROM eligible e
WHERE a.anilist_id = e.anilist_id
  AND a.bgm_id IS NULL
RETURNING a.anilist_id, e.bgm_id;

-- name: UpdateBangumiV2 :exec
-- Phase 2 result: write bangumi_score + bangumi_votes from Bangumi
-- Subject API.  Also conditionally fills title_chinese if it's still
-- NULL (V1 only writes it on exact native match; V2 has another shot
-- via the Subject's name_cn).  bangumi_version = 2 on completion.
--
-- title_chinese semantics: COALESCE keeps any existing CN string
-- (V1 may have set it from an exact-match search hit).  Pass nil for
-- title_chinese to leave existing value untouched.
--
-- bangumi_subject_unreadable_at is cleared unconditionally.  Reaching this
-- statement means the Subject fetch succeeded, which is the only evidence
-- that could retire an earlier not-found observation; leaving the stamp
-- would let a row that has become readable keep claiming it is not.  The
-- write costs nothing on the overwhelming majority of rows, where the
-- column is already NULL.  See migration 0031.
UPDATE anime_cache
SET bangumi_score  = $2,
    bangumi_votes  = $3,
    title_chinese  = COALESCE(title_chinese, $4),
    bangumi_version = 2,
    bangumi_subject_unreadable_at = NULL,
    updated_at     = now()
WHERE anilist_id = $1;

-- name: MarkBangumiSubjectUnreadable :execrows
-- Terminal state for a binding Bangumi will not serve us.
--
-- V1 binds bgm_ids from the legacy /search/subject endpoint, which shows R18
-- subjects to an anonymous caller; V2 reads /v0/subjects/{id}, which hides
-- them and answers 404.  We hold no Bangumi token, so those rows bind and
-- then never complete V2.  Before this statement existed they stopped at
-- bangumi_version = 1 -- a value no producer selects for, which made them
-- simultaneously unreachable and permanently outstanding.  Migration 0031
-- carries the full account and the evidence.
--
-- GREATEST, not a bare 3.  The write has to be a ratchet because this
-- statement is reached from two directions: a V1-chained job on a version-1
-- row, where 3 is a promotion to terminal, and an id-map-sweep-chained job on
-- a legacy version-3 row, where the row is already terminal and must not be
-- moved.  A bare assignment would be correct for both today and silently
-- wrong the first time anything above 3 exists -- and the sibling statement
-- above, which does assign bare, is exactly how 750 rows were pulled back
-- from 3 to 2 in a single sweep pass.
--
-- Pinned to the binding, same move as UpdateDescriptionCn and
-- UpsertEpisodeTitleSourced make, for the same reason: the 404 we are
-- recording was about ONE subject id, and a rebind landing between the fetch
-- and this write would file that verdict against a subject nobody has
-- asked about yet.  A moved binding makes this statement affect zero rows,
-- which the worker reports rather than swallows.
--
-- bgm_id is deliberately left in place.  The binding is not wrong -- the
-- legacy search found a real subject and the id is correct -- it is merely
-- unreadable by an anonymous client.  Clearing it would throw away work that
-- becomes valuable the moment a token exists, and would hand the id back to
-- the id-map sweep as an unclaimed subject.
UPDATE anime_cache
SET bangumi_version               = GREATEST(bangumi_version, 3),
    bangumi_subject_unreadable_at = now(),
    updated_at                    = now()
WHERE anilist_id = sqlc.arg(anilist_id)::int
  AND bgm_id     = sqlc.arg(bgm_id)::int;

-- name: UpdateBangumiV3 :exec
-- Phase 3 heal-CN: re-fetches Subject's name_cn for v2-completed
-- entries whose title_chinese is still NULL.  Tiny operation —
-- bumps bangumi_version=3 either way (success or null).
--
-- COALESCE, not a plain assignment: a NULL from V3 means "Bangumi still has
-- no Chinese name", never "erase the one we hold".  V2 chains V3 whenever the
-- subject lacks name_cn, including on a re-enrich of a row whose title came
-- from somewhere else (an admin, the dandanplay heal, a donghua's Chinese
-- native name), and a plain assignment wiped those titles.
UPDATE anime_cache
SET title_chinese  = COALESCE($2, title_chinese),
    bangumi_version = 3,
    updated_at     = now()
WHERE anilist_id = $1;

-- name: GetBangumiBindingIdentity :one
-- What a worker holding a freshly fetched Bangumi subject needs to decide
-- whether that subject still describes this row, before copying anything
-- out of it.  Read by V2, V3 and the Bangumi rating sweep; the decision
-- itself is queue.legacyBindingNamesAnotherWork.
--
-- bgm_match_source and admin_flag are here because the check applies only
-- to bindings nothing has ever vouched for.  A NULL source means the row was
-- bound before migration 0011, by the matcher that took list[0] of a
-- Bangumi search whenever no result's name equalled the AniList native
-- title exactly.  Every binding made since records its source, and each of
-- those sources is a check in its own right: the id map, the V1 scorer, a
-- human.
--
-- The comparison titles are the three AniList ones.  title_chinese is
-- deliberately absent, for the reason GetEpisodesBgmGateInputs gives: on a
-- mis-bound row it already holds the wrong subject's name_cn, so comparing
-- it against that subject validates the error with the error.
--
-- season_year and start_date both come back because either can be missing,
-- and the year is one of the check's two signals.  Same precedence as the
-- /year hub: season_year first, then the year of start_date.
--
-- id_map_agrees asks whether the vendored map names THIS pair -- the same
-- test as description_cn_eligible (migration 0016).
SELECT
    ac.bgm_id,
    ac.bgm_match_source,
    ac.admin_flag,
    ac.title_native,
    ac.title_romaji,
    ac.title_english,
    ac.season_year,
    ac.start_date,
    EXISTS (
        SELECT 1 FROM bgm_id_map m
        WHERE m.anilist_id = ac.anilist_id
          AND m.bgm_id = ac.bgm_id
    ) AS id_map_agrees
FROM anime_cache ac
WHERE ac.anilist_id = sqlc.arg(anilist_id);

-- name: RepudiateLegacyBangumiBinding :execrows
-- Withdraw a pre-0011 binding that names another work, and everything that
-- was copied out of it, then hand the row back to V1.
--
-- # Why such bindings exist
--
-- Until migration 0011 the V1 matcher searched Bangumi by the native title
-- and, when no result's name matched exactly, bound list[0].  Bangumi's
-- legacy search matches any token, so for a sequel announced before its own
-- subject existed the query "アオアシ 第2期" returned unrelated shows sharing
-- only "第2期", and the first of them was bound.  Every later step trusted the
-- binding: V2 copied the subject's name_cn into title_chinese and its rating
-- into bangumi_score, the episode list into anime_episode_titles, and the
-- zh-Hant sweep converted the wrong title_chinese with OpenCC.  The result is
-- another show's name, score and episode names on a public, indexed page.
--
-- # What is cleared, and why each one
--
--   bgm_id, title_chinese, bangumi_score/votes   the binding and its copies
--   title_hant* when source = 'opencc'           a conversion of the title
--                                                being cleared; the hant
--                                                sweep re-derives it from the
--                                                next title_chinese
--   episodes_bgm*                                inferred from the subject's
--                                                episode list (same set
--                                                ResetAnimeEnrichment clears)
--   episode_titles_at, bangumi_rating_checked_at stamps that mean "attempted
--   bangumi_subject_unreadable_at                against THIS binding"
--   bangumi_version = 0                          the hourly orphan scan
--                                                re-runs V1, which binds
--                                                through the id map or the
--                                                scorer -- both record a
--                                                source, so this statement
--                                                can never fire on the result
--
-- Episode names are withdrawn by source, the same conservatism
-- ClearEpisodeTitlesBySourceOutside applies: a row holding only Bangumi
-- names (or nothing) is deleted, a row that also holds a 'manual' or 'ddp'
-- name keeps that half and loses only the Bangumi half.  'ddp' names are
-- written only after dandanplay's own AniList cross-link vouches for the
-- pair, so they are not this binding's output.  The two data-modifying CTEs
-- touch disjoint rows, which is what lets them share one statement.
--
-- Bangumi tags go with the subject they were read from.  description_cn is
-- not touched: the Bangumi synopsis channel only writes rows that
-- description_cn_eligible vouches for, and the id-map half of that test is
-- excluded below, so no row this statement reaches can hold one; the LLM
-- tier translates the English description and never reads the binding.
--
-- # Guards
--
-- Pinned to the subject the caller fetched (bgm_id = $2), so a binding that
-- moved between the fetch and this write is left alone.  Scoped to rows
-- whose binding nothing vouches for: no recorded source, no admin
-- correction, no id-map entry naming this pair.  The worker checks the same
-- three before calling, but the statement must be safe for any caller.
WITH target AS (
    SELECT ac.anilist_id
    FROM anime_cache ac
    WHERE ac.anilist_id = sqlc.arg(anilist_id)::int
      AND ac.bgm_id = sqlc.arg(bgm_id)::int
      AND ac.bgm_match_source IS NULL
      AND ac.admin_flag IS DISTINCT FROM 'manually-corrected'
      AND NOT EXISTS (
          SELECT 1 FROM bgm_id_map m
          WHERE m.anilist_id = ac.anilist_id
            AND m.bgm_id = ac.bgm_id
      )
),
dropped_titles AS (
    DELETE FROM anime_episode_titles t
    USING target
    WHERE t.anime_id = target.anilist_id
      AND (t.name IS NULL OR t.name_source = 'bangumi')
      AND (t.name_cn IS NULL OR t.name_cn_source = 'bangumi')
),
cleared_titles AS (
    UPDATE anime_episode_titles t
       SET name_cn        = CASE WHEN t.name_cn_source = 'bangumi' THEN NULL ELSE t.name_cn END,
           name_cn_source = CASE WHEN t.name_cn_source = 'bangumi' THEN NULL ELSE t.name_cn_source END,
           name           = CASE WHEN t.name_source = 'bangumi' THEN NULL ELSE t.name END,
           name_source    = CASE WHEN t.name_source = 'bangumi' THEN NULL ELSE t.name_source END
      FROM target
     WHERE t.anime_id = target.anilist_id
       AND (t.name_source = 'bangumi' OR t.name_cn_source = 'bangumi')
       AND NOT ((t.name IS NULL OR t.name_source = 'bangumi')
                AND (t.name_cn IS NULL OR t.name_cn_source = 'bangumi'))
),
dropped_tags AS (
    DELETE FROM anime_tags g
    USING target
    WHERE g.anime_id = target.anilist_id
      AND g.source = 'bangumi'
)
UPDATE anime_cache a
SET bgm_id                        = NULL,
    title_chinese                 = NULL,
    bangumi_score                 = NULL,
    bangumi_votes                 = NULL,
    title_hant                    = CASE WHEN a.title_hant_source = 'opencc' THEN NULL ELSE a.title_hant END,
    title_hant_source_hash        = CASE WHEN a.title_hant_source = 'opencc' THEN NULL ELSE a.title_hant_source_hash END,
    title_hant_source             = CASE WHEN a.title_hant_source = 'opencc' THEN NULL ELSE a.title_hant_source END,
    episodes_bgm                  = NULL,
    episodes_bgm_at               = NULL,
    episodes_bgm_attempted_at     = NULL,
    episodes_bgm_outcome          = NULL,
    episodes_bgm_reason           = NULL,
    episode_titles_at             = NULL,
    bangumi_rating_checked_at     = NULL,
    bangumi_subject_unreadable_at = NULL,
    -- No version-0 row carries the rebind sweep's stamp; see bgm_rebind.sql.
    bgm_rebind_checked_at         = NULL,
    bangumi_version               = 0,
    updated_at                    = now()
FROM target
WHERE a.anilist_id = target.anilist_id;

-- name: GetAnimeMainByID :one
-- Full main-row read for /:anilistId detail.  Returns every column
-- the response payload needs (vs the trimmed listing shape
-- /completed-gems / /yearly-top use).  Child arrays come from the
-- 6 GetAnime*ByID queries below; service layer assembles them into
-- one nested response.
--
-- description_hant / description_hant_source (migration 0022) appear
-- here and nowhere else, exactly like description_cn above them: a full
-- synopsis per card would roughly double the list payloads for text no
-- card renders.
--
-- episodes and episodes_bgm are two columns here for the same reason they
-- are two columns in GetEpisodeCountsByAnilistIDs below: episodes is
-- AniList's authoritative total, episodes_bgm (migration 0023) is inferred
-- from an external episode source, and nothing may coalesce them on the way
-- out of the database.  This projection feeds the detail page, which is the
-- consumer that emits numberOfEpisodes into schema.org JSON-LD -- so a
-- COALESCE here is the exact mechanism by which a guess would become a
-- factual claim to a search engine about the work.  The page picks; the
-- database does not pick for it.
SELECT
    anilist_id,
    title_romaji,
    title_english,
    title_native,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    cover_image_url,
    cover_image_color,
    poster_accent,
    poster_accent_rgb,
    poster_accent_contrast_on_black,
    banner_image_url,
    description,
    description_cn,
    description_cn_source,
    description_hant,
    description_hant_source,
    episodes,
    episodes_bgm,
    status,
    season,
    season_year,
    average_score,
    format,
    duration,
    source,
    start_date,
    end_date,
    bgm_id,
    bangumi_score,
    bangumi_votes,
    bangumi_version,
    cached_at,
    trailer_id,
    trailer_site,
    -- The detail read is the one that has to tell "asked, none" apart
    -- from "never asked": isStale turns the second into a re-fetch.
    trailer_checked_at,
    detail_fetched_at,
    popularity,
    favourites,
    mal_id,
    is_adult,
    country_of_origin,
    next_airing_at,
    next_airing_episode
FROM anime_cache
WHERE anilist_id = $1;

-- name: GetAnimeGenresByID :many
SELECT genre FROM anime_genres WHERE anime_id = $1 ORDER BY genre;

-- name: GetAnimeSynonymsByID :many
SELECT synonym FROM anime_synonyms WHERE anime_id = $1 ORDER BY synonym;

-- name: GetAnimeStudiosByID :many
-- The main studios only, by name: what the detail page's "Studio" row
-- and the JSON-LD productionCompany have always shown.  The committee
-- and the licensor are in the table since 0038 but not in this answer.
SELECT studio FROM anime_studios WHERE anime_id = $1 AND is_main ORDER BY studio;

-- name: GetAnimeStudioDetailsByID :many
-- Every studio on the title with its id and role, for the studio page
-- links.  Main studios first, then by name.
SELECT studio, studio_id, is_main FROM anime_studios WHERE anime_id = $1 ORDER BY is_main DESC, studio;

-- name: GetAnimeTagsByID :many
-- Both sources, AniList's first (they carry a rank to sort on), then
-- Bangumi's by vote count.
SELECT source, name, rank, is_spoiler
FROM anime_tags
WHERE anime_id = $1
ORDER BY (source = 'anilist') DESC, rank DESC NULLS LAST, name;

-- name: GetAnimeExternalLinksByID :many
SELECT site, url, type FROM anime_external_links WHERE anime_id = $1 ORDER BY type NULLS LAST, site, url;

-- name: GetAnimeRelationsByID :many
SELECT
    anilist_id,
    relation_type,
    title,
    cover_image_url,
    cover_image_color,
    poster_accent,
    poster_accent_rgb,
    poster_accent_contrast_on_black,
    format
FROM anime_relations
WHERE anime_id = $1;

-- name: IsPrintOnlyRelation :one
-- Whether the relation rows know this id only as a print work.  AniList
-- puts manga, novels and one-shots in the same id space as anime, and a
-- relation row records the format of the work it points at, so an id
-- that some row records as MANGA / NOVEL / ONE_SHOT, and no row records
-- as anything else, is not an anime.  "Anything else" includes a NULL
-- format: a row that does not know what the id is must not turn it into
-- a 404.  Served by anime_relations_anilist_id_idx (0056).
SELECT (
    EXISTS (
        SELECT 1 FROM anime_relations p
        WHERE p.anilist_id = sqlc.arg(anilist_id)::integer
          AND p.format IN ('MANGA', 'NOVEL', 'ONE_SHOT')
    )
    AND NOT EXISTS (
        SELECT 1 FROM anime_relations o
        WHERE o.anilist_id = sqlc.arg(anilist_id)::integer
          AND (o.format IS NULL OR o.format NOT IN ('MANGA', 'NOVEL', 'ONE_SHOT'))
    )
)::boolean AS print_only;

-- name: GetAnimeCharactersByID :many
-- Sorted by display_order so the response preserves AniList's order
-- ([ROLE, RELEVANCE, ID]: MAIN → SUPPORTING → BACKGROUND).
--
-- name_cn and voice_actor_cn come from Bangumi through the maps
-- cmd/bgmnames fills (0045): the character's own Chinese name, and that of
-- whoever voice_actor_id names.  A match wins over a name stored on the
-- row (nothing writes those today; a row from the old import may carry
-- one), which still shows where there is no match.  Both joins are by
-- primary key; the response keeps its shape.
--
-- LIMIT 25 is the /api/anime/:id contract, not an accident of storage.
-- The table holds up to 400 characters a title since the credits sweep
-- (0042), while the detail response -- and every consumer that decodes it
-- -- was built on at most AniList's first page.  The detail refresh keeps
-- that page at display_order 0..24 (credits.WriteCast), so these are the
-- 25 AniList lists first.
--
-- Accepted reader edits (entity_overlays, 0047) come first for the names
-- and the images, the character's and its voice's: overlay, then Bangumi,
-- then the row.  Names and images only -- a role or a change of voice an
-- edit made is the character page's, and this response keeps both as
-- AniList has them.  Both joins are by primary key; the shape is
-- unchanged.
SELECT
    COALESCE(co.data->>'nameFull', c.name_en) AS name_en,
    COALESCE(co.data->>'nameNative', c.name_ja) AS name_ja,
    COALESCE(co.data->>'nameCn', cm.name_cn, c.name_cn) AS name_cn,
    COALESCE(co.data->>'image', c.image_url) AS image_url,
    c.role,
    COALESCE(po.data->>'nameFull', c.voice_actor_en) AS voice_actor_en,
    COALESCE(po.data->>'nameNative', c.voice_actor_ja) AS voice_actor_ja,
    COALESCE(po.data->>'nameCn', pm.name_cn, c.voice_actor_cn) AS voice_actor_cn,
    COALESCE(po.data->>'image', c.voice_actor_image_url) AS voice_actor_image_url,
    c.character_id,
    c.voice_actor_id
FROM anime_characters c
LEFT JOIN bgm_character_map cm ON cm.anilist_id = c.character_id
LEFT JOIN bgm_person_map pm ON pm.anilist_id = c.voice_actor_id
LEFT JOIN entity_overlays co ON co.kind = 'character' AND co.entity_id = c.character_id
LEFT JOIN entity_overlays po ON po.kind = 'person' AND po.entity_id = c.voice_actor_id
WHERE c.anime_id = $1
ORDER BY c.display_order, c.id
LIMIT 25;

-- name: GetAnimeStaffByID :many
-- LIMIT 25 for the reason GetAnimeCharactersByID gives, and the accepted
-- edits' names and images first, as there.
SELECT
    COALESCE(o.data->>'nameFull', s.name_en) AS name_en,
    COALESCE(o.data->>'nameNative', s.name_ja) AS name_ja,
    COALESCE(o.data->>'image', s.image_url) AS image_url,
    s.role,
    s.staff_id
FROM anime_staff s
LEFT JOIN entity_overlays o ON o.kind = 'person' AND o.entity_id = s.staff_id
WHERE s.anime_id = $1
ORDER BY s.display_order, s.id
LIMIT 25;

-- name: GetAnimeRecommendationsByID :many
SELECT
    anilist_id,
    title,
    cover_image_url,
    cover_image_color,
    poster_accent,
    poster_accent_rgb,
    poster_accent_contrast_on_black,
    average_score
FROM anime_recommendations
WHERE anime_id = $1;

-- name: GetRelationEnrichmentByIDs :many
-- /:anilistId detail enriches relations[].titleChinese + .coverImageUrl
-- from anime_cache when the relation row itself has stale values.
-- Mirrors server/controllers/detail.controller.js:14-28.
--
-- The hant trio rides along for the same reason title_chinese does: a
-- relation card renders a title, and on /zh-Hant it should render the
-- Traditional one.
SELECT
    anilist_id,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    cover_image_url
FROM anime_cache
WHERE anilist_id = ANY($1::int[]);

-- name: ListUnenrichedAnilistIDs :many
-- Boot-time orphan scan: returns anilist_ids of rows where
-- bangumi_version=0 (never enriched).  Paginated via limit/offset so
-- the caller can batch-enqueue without loading the whole table into
-- memory.  Ordered by anilist_id ASC for deterministic batching.
SELECT anilist_id
FROM anime_cache
WHERE bangumi_version = 0
ORDER BY anilist_id
LIMIT $1 OFFSET $2;

-- -------------------------------------------------------------------------
-- Child-table upsert pairs for /:anilistId AniList re-fetch (P2.1.6).
--
-- The "delete then insert" pattern matches Express's
-- mongoose findOneAndUpdate({...$set:{arrays}}) semantics: each child
-- array is wholly replaced, never merged.  Callers MUST run each
-- Delete+Insert pair as one logical operation; P2.1.6 accepts non-
-- transactional execution because the only observable failure mode is
-- "next read sees partial children" and the next stale-detection sweep
-- re-fetches.
-- -------------------------------------------------------------------------

-- name: DeleteAnimeGenres :exec
DELETE FROM anime_genres WHERE anime_id = $1;

-- name: InsertAnimeGenre :exec
INSERT INTO anime_genres (anime_id, genre) VALUES ($1, $2) ON CONFLICT DO NOTHING;

-- name: DeleteAnimeSynonyms :exec
DELETE FROM anime_synonyms WHERE anime_id = $1;

-- name: InsertAnimeSynonym :exec
INSERT INTO anime_synonyms (anime_id, synonym) VALUES ($1, $2) ON CONFLICT DO NOTHING;

-- name: DeleteAnimeStudios :exec
DELETE FROM anime_studios WHERE anime_id = $1;

-- name: InsertAnimeStudio :exec
INSERT INTO anime_studios (anime_id, studio, studio_id, is_main) VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING;

-- name: DeleteAnimeTagsBySource :exec
-- Scoped to one source on purpose: the AniList set and the Bangumi set
-- are replaced by different writers, and neither may clear the other's.
DELETE FROM anime_tags WHERE anime_id = $1 AND source = $2;

-- name: InsertAnimeTag :exec
INSERT INTO anime_tags (anime_id, source, name, rank, is_spoiler)
VALUES ($1, $2, $3, $4, $5)
ON CONFLICT DO NOTHING;

-- name: DeleteAnimeExternalLinks :exec
DELETE FROM anime_external_links WHERE anime_id = $1;

-- name: InsertAnimeExternalLink :exec
INSERT INTO anime_external_links (anime_id, site, url, type)
VALUES ($1, $2, $3, $4)
ON CONFLICT DO NOTHING;

-- name: DeleteAnimeRelations :exec
DELETE FROM anime_relations WHERE anime_id = $1;

-- name: InsertAnimeRelation :exec
-- Relations have a uuid PK; the table's default gen_random_uuid()
-- assigns the id automatically.  Same anilist_id may appear twice for a
-- parent with two relationship facets (e.g. SEQUEL + ALTERNATIVE) so no
-- ON CONFLICT clause — the uuid PK keeps the rows separate.
INSERT INTO anime_relations (
    anime_id, anilist_id, relation_type, title,
    cover_image_url, cover_image_color,
    poster_accent, poster_accent_rgb, poster_accent_contrast_on_black,
    format
) VALUES (
    $1, $2, $3, $4,
    $5, $6,
    $7, $8, $9,
    $10
);

-- -------------------------------------------------------------------------
-- Characters, voices and staff: addressed rows, not delete + insert.
--
-- These three tables left the delete-then-insert pattern above in 0042.
-- Two writers fill them -- the detail refresh (AniList's first page) and
-- the credits sweep (everything up to 400) -- and a refresh that replaced
-- the table would erase the sweep's rows every 24 hours.  So a write
-- upserts the rows it has, by AniList's key, and then removes only what
-- its mode says it may: see credits.WriteCast for the statement order and
-- the two modes.  Every insert is an upsert because the two writers can
-- meet on the same title; whichever lands second updates the row the
-- first wrote instead of failing on the key.
--
-- Each upsert is ONE statement for the whole list, the rows passed as a
-- jsonb array and unpacked by jsonb_to_recordset.  Row by row, a first
-- page with every voice was some 250 statements, each its own commit and
-- its own WAL flush, inside the 5 seconds a cold detail request has.
-- jsonb rather than parallel arrays because most of these columns are
-- nullable, and a text[] cannot carry a NULL element through sqlc (see
-- ApplyHantDescriptionBatch).  The JSON keys are the column definition
-- list's names; credits.WriteCast builds them.
--
-- A batch must not name the same key twice -- ON CONFLICT DO UPDATE
-- refuses to touch one row twice in a statement -- and the normaliser
-- (credits.CastFromEdges / StaffFromEdges) is what guarantees it.
-- -------------------------------------------------------------------------

-- name: UpsertAnimeCharacters :many
-- A title's character rows, keyed (anime_id, character_id).  A row with
-- no character id (a node AniList sent without one) never conflicts and
-- is always inserted; the prune that follows removes the previous copy.
--
-- name_cn is not written and survives an update: no source fills it yet,
-- and the day one does it should not be erased by a refresh.
-- voice_actor_cn is the Chinese name of whoever voice_actor_id names, so
-- it survives only while that person stays the same.  RETURNING id is
-- how the write knows which rows it touched.
INSERT INTO anime_characters (
    anime_id, display_order,
    name_en, name_ja, image_url, role,
    voice_actor_en, voice_actor_ja, voice_actor_image_url,
    character_id, voice_actor_id
)
SELECT
    sqlc.arg(anime_id)::int, r.display_order,
    r.name_en, r.name_ja, r.image_url, r.role,
    r.voice_actor_en, r.voice_actor_ja, r.voice_actor_image_url,
    r.character_id, r.voice_actor_id
FROM jsonb_to_recordset(sqlc.arg(batch)::jsonb) AS r(
    display_order int,
    name_en text, name_ja text, image_url text, role text,
    voice_actor_en text, voice_actor_ja text, voice_actor_image_url text,
    character_id int, voice_actor_id int
)
ON CONFLICT (anime_id, character_id) WHERE character_id IS NOT NULL DO UPDATE SET
    display_order         = EXCLUDED.display_order,
    name_en               = EXCLUDED.name_en,
    name_ja               = EXCLUDED.name_ja,
    image_url             = EXCLUDED.image_url,
    role                  = EXCLUDED.role,
    voice_actor_en        = EXCLUDED.voice_actor_en,
    voice_actor_ja        = EXCLUDED.voice_actor_ja,
    voice_actor_image_url = EXCLUDED.voice_actor_image_url,
    voice_actor_cn        = CASE
        WHEN anime_characters.voice_actor_id IS NOT DISTINCT FROM EXCLUDED.voice_actor_id
        THEN anime_characters.voice_actor_cn
    END,
    voice_actor_id        = EXCLUDED.voice_actor_id
RETURNING id;

-- name: PruneAnimeCharacters :exec
-- After a write has upserted its rows (keep): in whole-list mode every
-- other row of the title goes -- the write was the whole list.  In
-- first-page mode only the other rows with no character id go: those are
-- pre-0037 rows or an earlier copy of an id-less node, and no later write
-- could ever address them.  The rows beyond the first page stay.
DELETE FROM anime_characters
WHERE anime_id = sqlc.arg(anime_id)
  AND NOT (id = ANY(sqlc.arg(keep)::uuid[]))
  AND (sqlc.arg(whole_list)::boolean OR character_id IS NULL);

-- name: RenumberAnimeCharacters :exec
-- First-page mode only: move every row the write did not touch to
-- display_order first_order, first_order+1, ..., keeping their existing
-- relative order.  After it, the first page is display_order 0..n-1 and
-- nothing else sorts among it -- which is what GetAnimeCharactersByID's
-- LIMIT relies on -- even when a character slipped off the first page
-- and kept the place it used to have.
WITH rest AS (
    SELECT r.id, row_number() OVER (ORDER BY r.display_order, r.id) AS rn
    FROM anime_characters r
    WHERE r.anime_id = sqlc.arg(anime_id)
      AND NOT (r.id = ANY(sqlc.arg(keep)::uuid[]))
)
UPDATE anime_characters c
SET display_order = sqlc.arg(first_order)::int + rest.rn::int - 1
FROM rest
WHERE c.id = rest.id
  AND c.display_order <> sqlc.arg(first_order)::int + rest.rn::int - 1;

-- name: PruneAnimeCharacterVoices :exec
-- Clears the voices a write is about to replace (those of the characters
-- it wrote) and any voice whose character row no longer exists for the
-- title -- left by a whole-list write, an admin reset, or a first page
-- that dropped a character.  Voices of characters the write did not
-- touch stay with them.
DELETE FROM anime_character_voices v
WHERE v.anime_id = sqlc.arg(anime_id)
  AND (v.character_id = ANY(sqlc.arg(character_ids)::int[])
       OR NOT EXISTS (
           SELECT 1 FROM anime_characters c
           WHERE c.anime_id = v.anime_id AND c.character_id = v.character_id
       ));

-- name: UpsertAnimeCharacterVoices :exec
-- A title's voice rows for the characters a write covers, keyed
-- (anime_id, character_id, staff_id).
INSERT INTO anime_character_voices (
    anime_id, character_id, staff_id, display_order,
    language, role_notes, dub_group,
    name_full, name_native, image_url
)
SELECT
    sqlc.arg(anime_id)::int, r.character_id, r.staff_id, r.display_order,
    r.language, r.role_notes, r.dub_group,
    r.name_full, r.name_native, r.image_url
FROM jsonb_to_recordset(sqlc.arg(batch)::jsonb) AS r(
    character_id int, staff_id int, display_order int,
    language text, role_notes text, dub_group text,
    name_full text, name_native text, image_url text
)
ON CONFLICT (anime_id, character_id, staff_id) DO UPDATE SET
    display_order = EXCLUDED.display_order,
    language      = EXCLUDED.language,
    role_notes    = EXCLUDED.role_notes,
    dub_group     = EXCLUDED.dub_group,
    name_full     = EXCLUDED.name_full,
    name_native   = EXCLUDED.name_native,
    image_url     = EXCLUDED.image_url;

-- name: UpsertAnimeStaff :many
-- A title's staff rows, keyed (anime_id, staff_id, role): a person
-- appears once per role.  The index is NULLS NOT DISTINCT, so an empty
-- role is a key like any other.  Same id-less and RETURNING rules as
-- characters.
INSERT INTO anime_staff (
    anime_id, display_order,
    name_en, name_ja, image_url, role,
    staff_id
)
SELECT
    sqlc.arg(anime_id)::int, r.display_order,
    r.name_en, r.name_ja, r.image_url, r.role,
    r.staff_id
FROM jsonb_to_recordset(sqlc.arg(batch)::jsonb) AS r(
    display_order int,
    name_en text, name_ja text, image_url text, role text,
    staff_id int
)
ON CONFLICT (anime_id, staff_id, role) WHERE staff_id IS NOT NULL DO UPDATE SET
    display_order = EXCLUDED.display_order,
    name_en       = EXCLUDED.name_en,
    name_ja       = EXCLUDED.name_ja,
    image_url     = EXCLUDED.image_url
RETURNING id;

-- name: PruneAnimeStaff :exec
-- PruneAnimeCharacters for staff.
DELETE FROM anime_staff
WHERE anime_id = sqlc.arg(anime_id)
  AND NOT (id = ANY(sqlc.arg(keep)::uuid[]))
  AND (sqlc.arg(whole_list)::boolean OR staff_id IS NULL);

-- name: RenumberAnimeStaff :exec
-- RenumberAnimeCharacters for staff.
WITH rest AS (
    SELECT r.id, row_number() OVER (ORDER BY r.display_order, r.id) AS rn
    FROM anime_staff r
    WHERE r.anime_id = sqlc.arg(anime_id)
      AND NOT (r.id = ANY(sqlc.arg(keep)::uuid[]))
)
UPDATE anime_staff s
SET display_order = sqlc.arg(first_order)::int + rest.rn::int - 1
FROM rest
WHERE s.id = rest.id
  AND s.display_order <> sqlc.arg(first_order)::int + rest.rn::int - 1;

-- name: SetAnimeCreditsHasMore :exec
-- What the detail refresh learned about page 2: pageInfo.hasNextPage on
-- the characters and staff connections.  NULL leaves a flag alone (a
-- document that did not say).  updated_at does not move -- the sitemap
-- lastmod is about what the page shows, and this is bookkeeping.
--
-- A flag turning true clears that list's sweep stamp.  The stamp records
-- a sweep that found no second page (or never got an answer); an airing
-- show that has since grown past one page would otherwise wait out the
-- rest of the 30 days before its new characters were fetched.  A flag
-- that was already true leaves the stamp alone -- the sweep's 30-day
-- re-read covers a list that keeps growing.  (In SET, the bare column
-- names are the row's values before this UPDATE.)
UPDATE anime_cache
SET cast_checked_at  = CASE
        WHEN sqlc.narg(cast_has_more)::boolean AND cast_has_more IS DISTINCT FROM true THEN NULL
        ELSE cast_checked_at
    END,
    cast_has_more    = COALESCE(sqlc.narg(cast_has_more)::boolean, cast_has_more),
    staff_checked_at = CASE
        WHEN sqlc.narg(staff_has_more)::boolean AND staff_has_more IS DISTINCT FROM true THEN NULL
        ELSE staff_checked_at
    END,
    staff_has_more   = COALESCE(sqlc.narg(staff_has_more)::boolean, staff_has_more)
WHERE anilist_id = sqlc.arg(anilist_id);

-- name: StampAnimeCastChecked :exec
-- The credits sweep's read stamp for characters, with what page 1 said
-- about page 2 (NULL: unchanged -- a failed or absent read learned
-- nothing).  checked_at comes from the caller because a failed read is
-- stamped back-dated; see queue/anime_credits.go.
UPDATE anime_cache
SET cast_checked_at = sqlc.arg(checked_at),
    cast_has_more   = COALESCE(sqlc.narg(has_more)::boolean, cast_has_more)
WHERE anilist_id = sqlc.arg(anilist_id);

-- name: StampAnimeStaffChecked :exec
-- StampAnimeCastChecked for staff.
UPDATE anime_cache
SET staff_checked_at = sqlc.arg(checked_at),
    staff_has_more   = COALESCE(sqlc.narg(has_more)::boolean, staff_has_more)
WHERE anilist_id = sqlc.arg(anilist_id);

-- name: ListAnimeCastCandidates :many
-- Titles whose characters the credits sweep should fetch in full: AniList
-- said there is a second page, or -- for a title whose flag is still NULL
-- (not read since 0043 added it) -- it holds a full first page, which is
-- what a capped title looks like from here.  Due when never swept or
-- swept longer ago than stale_after.
--
-- Never-swept titles first, so the backfill cannot be starved by
-- re-checks; most popular first within each, because that is the order
-- the missing characters are missed in.  Adult titles are not excluded:
-- they are stored like every other row and filtered where they are read.
SELECT a.anilist_id
FROM anime_cache a
WHERE (a.cast_checked_at IS NULL OR a.cast_checked_at < now() - sqlc.arg(stale_after)::interval)
  AND (a.cast_has_more
       OR (a.cast_has_more IS NULL
           AND (SELECT count(*) FROM anime_characters c WHERE c.anime_id = a.anilist_id) >= sqlc.arg(full_page)::int))
ORDER BY (a.cast_checked_at IS NULL) DESC, a.popularity DESC NULLS LAST, a.anilist_id
LIMIT sqlc.arg(row_limit)::int;

-- name: ListAnimeStaffCandidates :many
-- ListAnimeCastCandidates for staff.
SELECT a.anilist_id
FROM anime_cache a
WHERE (a.staff_checked_at IS NULL OR a.staff_checked_at < now() - sqlc.arg(stale_after)::interval)
  AND (a.staff_has_more
       OR (a.staff_has_more IS NULL
           AND (SELECT count(*) FROM anime_staff s WHERE s.anime_id = a.anilist_id) >= sqlc.arg(full_page)::int))
ORDER BY (a.staff_checked_at IS NULL) DESC, a.popularity DESC NULLS LAST, a.anilist_id
LIMIT sqlc.arg(row_limit)::int;

-- Recommendations are still a whole-set delete + insert: only the detail
-- document fetches them, so there is no second writer whose rows to keep.

-- name: DeleteAnimeRecommendations :exec
DELETE FROM anime_recommendations WHERE anime_id = $1;

-- name: InsertAnimeRecommendation :exec
INSERT INTO anime_recommendations (
    anime_id, anilist_id, title,
    cover_image_url, cover_image_color,
    poster_accent, poster_accent_rgb, poster_accent_contrast_on_black,
    average_score
) VALUES (
    $1, $2, $3,
    $4, $5,
    $6, $7, $8,
    $9
);

-- name: GetAnimeEpisodeTitlesByID :many
-- Backs AnimeDetail.episodeTitles in /:anilistId.  Matches Express's
-- episodeTitles array shape: {episode, name, nameCn}.  Ordered by
-- episode ASC so the response is stable across re-fetches.
SELECT episode, name, name_cn
FROM anime_episode_titles
WHERE anime_id = $1
ORDER BY episode;

-- name: UpdateDescriptionCn :exec
-- Store a Chinese description harvested from Bangumi's Subject.Summary.
--
-- The trust gate lives in this WHERE clause rather than in Go so the check
-- and the write are one statement: a row whose bgm_id is a fuzzy guess can
-- never have a summary written against it, with no window between deciding
-- and writing.
--
-- Why the gate is not simply `bgm_match_source = 'id_map'`: that column
-- records how a binding was *made*, and rows bound before 0011 landed carry
-- NULL even when they are correct. What actually matters is whether an
-- independent authority agrees with the binding we hold, so the gate asks
-- exactly that — does bgm_id_map (refreshed weekly from the vendored
-- AniList->Bangumi map) list this same pair? A 2026-06 audit found the 7,183
-- rows with an authoritative answer agreed 100%, while the known mis-bindings
-- all sit in the no-map tail, which this excludes.
--
-- Stakes: a wrong title is a wrong word, a wrong summary is a whole page
-- describing the wrong show — and it would land in the meta description and
-- JSON-LD too.
--
-- 'manual' is never overwritten: it is the admin override, and an automated
-- sweep must not undo a human correction.
UPDATE anime_cache ac
SET description_cn        = sqlc.arg(description_cn),
    description_cn_source = 'bangumi',
    updated_at            = now()
WHERE ac.anilist_id = sqlc.arg(anilist_id)
  -- Pin the write to the binding the job actually fetched. Without this the
  -- statement only says "this anime", so a rebind landing mid-job would file
  -- the old subject's synopsis against the new one. The window is small but
  -- the failure is a whole page describing a different show.
  AND ac.bgm_id = sqlc.arg(bgm_id)
  AND coalesce(ac.description_cn_source, '') <> 'manual'
  AND EXISTS (
      SELECT 1 FROM description_cn_eligible e
      WHERE e.anilist_id = ac.anilist_id
  );

-- name: ListDescriptionCnCandidates :many
-- Rows still missing a Chinese description that could actually receive one.
--
-- The trust gate is repeated here rather than left to UpdateDescriptionCn
-- alone. Both need it, but for different reasons: the writer needs it for
-- correctness, and this reader needs it so the sweep does not spend an
-- upstream Bangumi request on a row whose write is guaranteed to affect zero
-- rows. On the current catalogue that is ~3,200 rows — bindings we hold but
-- no independent source confirms — which would otherwise be fetched on every
-- pass forever, since nothing about them ever changes.
--
-- Ordering by attempt time, not by id, is what lets the sweep finish. A row
-- whose summary the language gate rejects stays description_cn IS NULL, so
-- under ORDER BY anilist_id it would hold its place at the front of every
-- batch and the sweep would converge to p·B/(1−p) lifetime writes — about 450
-- rows out of ~9,100. Attempt time puts a processed row behind everything not
-- yet tried, whether or not it produced text. See migration 0015.
--
-- The cooldown then doubles as a retry: Bangumi summaries are community
-- written over time, so a subject that is Japanese-only today may carry Chinese
-- prose next quarter, and re-reaching it is how that gets picked up.
-- The description_cn_source = 'llm' arm hands machine-translated rows back
-- to this sweep on its normal 30-day cadence: Bangumi summaries are written
-- by its community over time, and the covenant is manual > bangumi > llm —
-- a human-written synopsis appearing upstream must eventually replace the
-- machine translation.  UpdateDescriptionCn already permits that overwrite
-- (its guard only protects 'manual'); this arm is what gets the row fetched
-- again at all.  Mirror-kept in admin.sql's desc_cn_pending — change one,
-- change both.
SELECT ac.anilist_id, ac.bgm_id
FROM description_cn_eligible ac
WHERE (ac.description_cn IS NULL OR ac.description_cn_source = 'llm')
  AND (
      ac.description_cn_attempted_at IS NULL
      OR ac.description_cn_attempted_at < now() - sqlc.arg(retry_after)::interval
  )
ORDER BY ac.description_cn_attempted_at NULLS FIRST, ac.anilist_id
LIMIT sqlc.arg(row_limit);

-- name: ListDescriptionCnLlmCandidates :many
-- Rows for the LLM translation fallback: an English source text exists, no
-- Chinese landed yet, and the Bangumi channel is done with the row — either
-- it already tried (attempt stamp set; the subject had no usable Chinese) or
-- the row can never enter that channel at all (binding fails the
-- description_cn_eligible trust gate, or there is no bgm_id).  The LLM tier
-- is strictly Bangumi's leftovers; it never races the primary channel.
--
-- Ordering by the LLM attempt stamp gives this sweep the same finish
-- guarantee as the Bangumi one (migration 0015 arithmetic): a row whose
-- translation failed validation goes to the back instead of holding the
-- front of every batch.
SELECT ac.anilist_id
FROM anime_cache ac
WHERE ac.description IS NOT NULL AND ac.description <> ''
  AND ac.description_cn IS NULL
  AND (
      ac.description_cn_llm_attempted_at IS NULL
      OR ac.description_cn_llm_attempted_at < now() - sqlc.arg(retry_after)::interval
  )
  AND (
      ac.description_cn_attempted_at IS NOT NULL
      OR NOT EXISTS (
          SELECT 1 FROM description_cn_eligible e
          WHERE e.anilist_id = ac.anilist_id
      )
  )
ORDER BY ac.description_cn_llm_attempted_at NULLS FIRST, ac.anilist_id
LIMIT sqlc.arg(row_limit);

-- name: GetDescriptionForLlmTranslate :one
-- The per-row worker's re-read.  Job args deliberately carry only the
-- anilist_id (payload dedupe stays cheap, river rows stay small), so the
-- worker fetches the source text at work time — and re-checks description_cn,
-- because the Bangumi channel may have landed a real summary between scan and
-- work.  In that race the LLM worker must stand down, not spend tokens.
SELECT ac.description, ac.description_cn
FROM anime_cache ac
WHERE ac.anilist_id = $1;

-- name: UpdateDescriptionCnLlm :exec
-- Store a machine translation.  The guard is description_cn IS NULL — the
-- LLM tier writes into empty space only and can never overwrite bangumi,
-- manual, or even an earlier llm value.  The reverse covenant (bangumi
-- replacing llm) lives in ListDescriptionCnCandidates + UpdateDescriptionCn.
UPDATE anime_cache
SET description_cn        = sqlc.arg(description_cn),
    description_cn_source = 'llm',
    updated_at            = now()
WHERE anilist_id = sqlc.arg(anilist_id)
  AND description_cn IS NULL;

-- name: MarkDescriptionCnLlmAttempted :exec
-- Stamp a row as tried by the LLM sweep, regardless of outcome — stored,
-- rejected by validation, or skipped because bangumi won the race.  NOT
-- called on transport errors, which river should retry rather than have the
-- sweep treat as decided.  Counterpart to the ordering in
-- ListDescriptionCnLlmCandidates, exactly as migration 0015 is to the
-- Bangumi sweep.
UPDATE anime_cache
SET description_cn_llm_attempted_at = now()
WHERE anilist_id = $1;

-- name: MarkDescriptionCnAttempted :exec
-- Stamp a row as tried, regardless of whether it yielded usable Chinese.
--
-- Called for every outcome the upstream actually answered — text stored,
-- summary rejected by the language gate, subject absent from Bangumi — but NOT
-- for network failures, which river should retry rather than have the sweep
-- treat as a decided outcome.
--
-- This is the counterpart to the ordering in ListDescriptionCnCandidates: the
-- stamp is what moves a row to the back of the queue and lets the sweep reach
-- the rest of the backlog.
UPDATE anime_cache
SET description_cn_attempted_at = now()
WHERE anilist_id = $1;

-- name: GetAnimeEpisodeCount :one
-- Authoritative total-episode count for one title, used by
-- PATCH /api/subscriptions/:anilistId as the upper bound on currentEpisode.
--
-- Deliberately a standalone read rather than a guard folded into
-- UpdateSubscriptionWithActivity's CTE: inside the CTE an out-of-range
-- episode degrades to "0 rows updated", which is indistinguishable from
-- "no such subscription" — one pgx.ErrNoRows for two conditions the API
-- has to answer differently (400 vs 404).
--
-- NULL episodes means "airing / unknown length"; the caller must treat that
-- as "no bound" and let the write through rather than rejecting it.
-- pgx.ErrNoRows means the title isn't cached at all, in which case the FK on
-- subscriptions guarantees there is no subscription to update either.
SELECT episodes
FROM anime_cache
WHERE anilist_id = $1;

-- name: GetEpisodeCountsByAnilistIDs :many
-- Batch episode-count read for GET /api/anime/episodes, which the
-- browser-side library calls once to backfill a per-series total for
-- series it has ALREADY bound.  The binding path short-circuits on an
-- existing binding and returns no episode data, so without a batch read
-- there is no route by which an already-bound series ever learns its
-- length.
--
-- Three columns and no more: this is a hot, wide-fan-in read (up to 200
-- ids per call) whose only job is to answer "how many episodes".  The
-- title trio that rides along on the other ANY($1::int[]) reads in this
-- file is deliberately absent — the caller already has the titles.
--
-- episodes and episodes_bgm are returned as two separate columns and are
-- NOT coalesced here, or anywhere downstream.  episodes is AniList's
-- authoritative value; episodes_bgm (migration 0023) is inferred from an
-- external source.  A downstream consumer emits numberOfEpisodes into
-- schema.org JSON-LD and only the authoritative value may appear there, so
-- a COALESCE in this query would launder an inferred count into structured
-- data.  Callers pick; the database does not pick for them.
--
-- Ids with no anime_cache row simply do not come back.  The handler
-- returns the short list rather than padding it with nulls — an absent id
-- and an id whose counts are both NULL are different facts and the caller
-- can already tell them apart.
SELECT
    anilist_id,
    episodes,
    episodes_bgm
FROM anime_cache
WHERE anilist_id = ANY($1::int[]);

-- name: ListEpisodesBgmCandidates :many
-- Rows whose episode count is unknown to AniList and whose Bangumi binding
-- might be able to supply one.
--
-- `episodes IS NULL` is the anchor, and it is the only conjunct migration
-- 0023's partial index carries.  It is also the one condition this sweep can
-- never satisfy on its own: the worker writes episodes_bgm and NEVER
-- anime_cache.episodes, so a row leaves the candidate set only when an
-- AniList sync finally learns a real total.
--
-- THE COOLDOWN ARMS ARE THE POINT.  The predicate originally specified for
-- this sweep --
--
--   episodes IS NULL
--   AND (episodes_bgm IS NULL
--        OR (status = 'RELEASING' AND episodes_bgm_at < now() - interval '20 hours'))
--
-- -- never terminates.  A row the identity gate rejects, and a row whose
-- upstream returns no episodes, both produce no count, so `episodes_bgm IS
-- NULL` stays true and they hold the front of every later batch forever.
-- Migration 0015 documents that exact stall already happening once on this
-- table, and 0023 added episodes_bgm_attempted_at / _outcome to stop the
-- repeat.  So candidacy is decided by the ATTEMPT stamp plus the recorded
-- outcome, and the ordering is 0015's.
--
-- Every value the 0023 CHECK admits has an arm below.  A value with no arm
-- matches nothing and freezes that row permanently -- which is the failure
-- these columns exist to prevent -- so 'error' gets an arm even though
-- nothing writes it today (transport failures are deliberately left
-- unstamped for river to retry; see MarkEpisodesBgmAttempted).
--
-- Rows at 'ok' or 'empty' whose status is not RELEASING match no arm at all,
-- and that is deliberate rather than an omission: a finished show's episode
-- count is settled, and re-asking upstream forever would spend the shared
-- Bangumi budget to re-learn the same number.
--
-- anilist_ids is an OPTIONAL narrowing.  An EMPTY array means "the whole
-- catalogue" (the hourly sweep); a non-empty one restricts to those ids (the
-- warm-season seed).  One query rather than two so the seed can never enqueue
-- work the sweep itself would not take, and so the two can never drift apart.
SELECT
    ac.anilist_id,
    ac.bgm_id
FROM anime_cache ac
WHERE ac.episodes IS NULL
  AND ac.bgm_id IS NOT NULL
  AND (
      cardinality(sqlc.arg(anilist_ids)::int[]) = 0
      OR ac.anilist_id = ANY(sqlc.arg(anilist_ids)::int[])
  )
  AND (
      -- Never tried.
      ac.episodes_bgm_attempted_at IS NULL
      -- Still airing and upstream last gave a real answer: whatever was
      -- derived is provisional by construction, so re-ask about once a day.
      OR (ac.status = 'RELEASING'
          AND ac.episodes_bgm_outcome IN ('ok', 'empty')
          AND ac.episodes_bgm_attempted_at < now() - sqlc.arg(airing_recheck)::interval)
      -- The gate could not tell.  Only better data changes that, and the
      -- data in question (the id map, an admin correction) moves on its own
      -- schedule.
      OR (ac.episodes_bgm_outcome = 'undecided'
          AND ac.episodes_bgm_attempted_at < now() - sqlc.arg(undecided_retry)::interval)
      -- The gate refused the binding.  Only a RE-BINDING changes that, and
      -- every re-binding path clears these columns outright (admin.sql
      -- ResetAnimeEnrichment / FlagAnimeEnrichment /
      -- UpdateAnimeEnrichmentSelective), which puts the row back at
      -- attempted_at IS NULL and at the front of the queue.  So this arm is
      -- the slow backstop, not the repair mechanism.
      OR (ac.episodes_bgm_outcome = 'rejected'
          AND ac.episodes_bgm_attempted_at < now() - sqlc.arg(rejected_retry)::interval)
      -- Safety arm; see the note above about covering every CHECK value.
      OR (ac.episodes_bgm_outcome = 'error'
          AND ac.episodes_bgm_attempted_at < now() - sqlc.arg(error_retry)::interval)
  )
ORDER BY ac.episodes_bgm_attempted_at NULLS FIRST, ac.anilist_id
LIMIT sqlc.arg(row_limit);

-- name: GetEpisodesBgmGateInputs :one
-- The identity gate's inputs, re-read at work time.
--
-- bgm_id comes back so the worker can compare it against the id its job
-- payload carries.  That comparison is not paranoia: the payload was written
-- when the scan ran, an admin PATCH or reset can land in between, and a job
-- that trusted its own arguments would fetch one subject and file the result
-- against a different binding.
--
-- title_native and title_romaji are the AniList-side titles, and they are the
-- ONLY titles a similarity comparison may use.  title_chinese is deliberately
-- absent from this projection: on a mis-bound row it has already been
-- overwritten with the wrong show's Chinese name by earlier enrichment, so
-- comparing it against the same subject's name_cn passes every time -- it
-- validates the error with the error.  Leaving the column out of the query is
-- a cheaper guarantee than a comment asking a future reader not to use it.
--
-- id_map_agrees asks whether the vendored AniList->Bangumi map lists THIS
-- pair, not merely whether it has a row for this anilist_id.  A map entry
-- naming a different bgm_id is evidence against the binding, so it must not
-- read as authoritative confirmation of it.  Same test as the
-- description_cn_eligible view (migration 0016).
SELECT
    ac.bgm_id,
    ac.bgm_match_source,
    ac.title_native,
    ac.title_romaji,
    EXISTS (
        SELECT 1 FROM bgm_id_map m
        WHERE m.anilist_id = ac.anilist_id
          AND m.bgm_id = ac.bgm_id
    ) AS id_map_agrees
FROM anime_cache ac
WHERE ac.anilist_id = sqlc.arg(anilist_id);

-- name: UpdateEpisodesBgm :execrows
-- Store an inferred episode count, and stamp the attempt in the same
-- statement so the two can never disagree.
--
-- The bgm_id in the WHERE clause pins the write to the binding the job
-- actually fetched -- the same move UpdateDescriptionCn makes, for the same
-- reason.  The Go-side re-read closes most of the rebind window; this closes
-- the rest, and turns the race into an observable zero-row result instead of
-- a wrong number.
--
-- episodes (AniList's authoritative count) is NEVER written here.  An AniList
-- sync UPSERT sets `episodes = EXCLUDED.episodes`, so a value written there
-- would be cleared on the next warm anyway -- and, more to the point, a
-- downstream consumer emits `episodes` into schema.org JSON-LD, where an
-- inferred number must never appear.
UPDATE anime_cache
SET episodes_bgm              = sqlc.arg(episodes_bgm),
    episodes_bgm_at           = now(),
    episodes_bgm_attempted_at = now(),
    episodes_bgm_outcome      = 'ok',
    episodes_bgm_reason       = NULL,
    updated_at                = now()
WHERE anilist_id = sqlc.arg(anilist_id)
  AND bgm_id     = sqlc.arg(bgm_id);

-- name: MarkEpisodesBgmAttempted :execrows
-- Record a decided NON-'ok' outcome so the sweep can move past this row.
--
-- Called for every outcome upstream actually answered -- the gate refused the
-- binding, the gate could not tell, the episode list came back empty -- but
-- NOT for transport failures, which river should retry rather than have the
-- sweep treat as decided.  Counterpart to the ordering in
-- ListEpisodesBgmCandidates, exactly as MarkDescriptionCnAttempted is to the
-- Chinese-description sweep.
--
-- 'rejected' additionally clears any count already on the row, because that
-- outcome is a positive statement that the value's provenance is repudiated.
-- 'undecided', 'empty' and 'error' leave it alone: they are absence of
-- evidence, not evidence of a wrong binding, and nulling a good count on a
-- transiently empty upstream response would be a regression the next pass
-- could not distinguish from never having had one.
--
-- updated_at is deliberately NOT bumped -- this is bookkeeping, not a data
-- change, and MarkDescriptionCnAttempted takes the same stance.  It matters
-- here because an airing row can be stamped every day for months.
UPDATE anime_cache
SET episodes_bgm              = CASE WHEN sqlc.arg(outcome)::text = 'rejected'
                                     THEN NULL ELSE episodes_bgm END,
    episodes_bgm_at           = CASE WHEN sqlc.arg(outcome)::text = 'rejected'
                                     THEN NULL ELSE episodes_bgm_at END,
    episodes_bgm_attempted_at = now(),
    episodes_bgm_outcome      = sqlc.arg(outcome)::text,
    episodes_bgm_reason       = sqlc.narg(reason)
WHERE anilist_id = sqlc.arg(anilist_id)
  AND bgm_id     = sqlc.arg(bgm_id);

-- name: GetAbsoluteEpisodeOffset :one
-- How many episodes precede this season in its franchise's continuous
-- numbering — the number a release group has already counted past before it
-- names this season's first episode.
--
-- A season with no prequel returns known=true, offset 0.  A chain we cannot
-- fully account for returns known=false, and the difference is the whole
-- point: 0 means "nothing precedes this", unknown means "we do not know",
-- and a consumer that treats the second as the first renumbers files against
-- a fabricated origin.
--
-- No new column carries this.  `anime_relations` has stored PREQUEL edges
-- since 0001 -- populated from the `relations` block the AniList detail
-- query already asks for -- so the walk reads data that is in the database
-- and flowing, rather than a denormalised copy with its own backfill and its
-- own way of going stale.
--
-- ─── the coverage gap, stated rather than hidden ────────────────────────
--
-- 13,378 of 17,560 cached anime have relation rows; the remainder have none.
-- For those, "this season has no prequel" and "this row's detail was never
-- fetched" are the same observation, and this query reports the first.  That
-- is why the caller MUST validate: a candidate offset is only safe once it
-- maps every local episode into [1, episode_count], and one that fails must
-- be discarded.  Deriving here and validating there is deliberate -- this
-- query knows the franchise, only the caller knows what is on disk.
--
-- ─── known=false is returned for four truncations ───────────────────────
--
--   * the deepest row names a prequel that is not in this cache.
--     anime_cache holds what has been fetched, not what exists, so this is
--     ordinary rather than exceptional.
--   * the deepest row has TWO prequels.  That is ambiguity, not addition:
--     following either would produce a confident number off by a whole
--     season, so `preq.n = 1` stops the walk instead.
--   * the depth bound was reached.  Nothing in AniList's data forbids a
--     PREQUEL cycle, and a recursive CTE that meets one does not terminate.
--     Ten is far past any real franchise and cheap on the primary key.
--   * a TV ancestor exists but carries no episode count.  Airing and
--     recently-added rows routinely have `episodes` NULL, and summing
--     coalesce(...,0) there would silently under-count the offset — the
--     failure mode that produces a plausible wrong answer instead of no
--     answer.
--
-- Only TV ancestors are summed.  A movie or OVA in the chain does not
-- consume episode numbers, so it is walked THROUGH but not counted, and its
-- own NULL episode count is not treated as a gap.  `format` is a coarse
-- proxy for "is part of the continuous numbering", which is one more reason
-- the caller validates rather than trusts.
WITH RECURSIVE preq AS (
    -- One prequel per anime, plus how many there were. A season with two
    -- PREQUEL edges is ambiguous rather than additive — picking either one
    -- would produce a confident number off by an entire season — so `n` is
    -- carried and the walk stops on it.
    --
    -- Aggregating the whole PREQUEL slice on every call is deliberate: a
    -- recursive term cannot run a correlated subquery, so the mapping has to
    -- exist before the walk starts. The slice is ~4k rows against a 17.5k
    -- catalogue and the walk that consumes it is two or three hops.
    SELECT anime_id,
           min(anilist_id) AS prequel_id,
           count(*)        AS n
    FROM anime_relations
    WHERE relation_type = 'PREQUEL'
    GROUP BY anime_id
),
chain AS (
    SELECT
        a.anilist_id,
        0::integer AS acc,
        TRUE       AS counted_all,
        1          AS depth
    FROM anime_cache a
    WHERE a.anilist_id = sqlc.arg(anilist_id)::int

    UNION ALL

    SELECT
        p.anilist_id,
        c.acc + CASE WHEN p.format = 'TV' THEN coalesce(p.episodes, 0) ELSE 0 END,
        c.counted_all AND (p.format <> 'TV' OR p.episodes IS NOT NULL),
        c.depth + 1
    FROM chain c
    JOIN preq r        ON r.anime_id   = c.anilist_id AND r.n = 1
    JOIN anime_cache p ON p.anilist_id = r.prequel_id
    WHERE c.depth < 10
)
SELECT
    -- Two columns rather than one nullable integer, and not for sqlc's
    -- convenience.  "0 episodes precede this" and "we could not work out
    -- what precedes this" are different answers that a nullable int invites
    -- a caller to collapse with one coalesce — and collapsing them renumbers
    -- files against an origin nobody established.  A bool the caller has to
    -- read first cannot be coalesced away.
    --
    -- The deepest row still having a `preq` entry is the single test for
    -- every way the walk can end early, and it needs no depth term of its
    -- own: an uncached ancestor, an ambiguous pair of prequels, and the
    -- depth cap all leave a row whose prequel was never followed.
    (d.counted_all
     AND NOT EXISTS (SELECT 1 FROM preq r WHERE r.anime_id = d.anilist_id)) AS known,
    d.acc::int AS absolute_offset
FROM chain d
ORDER BY d.depth DESC
LIMIT 1;

-- name: GetAbsoluteEpisodeOffsets :many
-- The batch form of GetAbsoluteEpisodeOffset, for the library's one-shot
-- backfill over series that were bound before offsets existed.
--
-- It exists because the per-id endpoint cannot serve that sweep. A library of
-- 200 series would make 200 requests against a 1 req/s per-IP bucket, which
-- is the shape `/api/anime/episodes` already avoids for episode counts — so
-- this mirrors it rather than inventing a second answer.
--
-- The walk is identical to the single-id version; see its comment for why the
-- chain is read from `anime_relations`, what each `known=false` means, and why
-- the caller must still validate the offset against the files on disk. The
-- only structural difference is `root`: the anchor id is carried down the
-- recursion so the deepest row of each chain can be attributed back to the id
-- that asked for it.
--
-- An id absent from anime_cache produces no row at all rather than a row
-- saying unknown. The caller has to treat "missing from the response" and
-- "known:false" the same way, which is exactly what it already does for the
-- episode-count sweep.
WITH RECURSIVE preq AS (
    SELECT anime_id,
           min(anilist_id) AS prequel_id,
           count(*)        AS n
    FROM anime_relations
    WHERE relation_type = 'PREQUEL'
    GROUP BY anime_id
),
chain AS (
    SELECT
        a.anilist_id AS root,
        a.anilist_id AS cur,
        0::integer   AS acc,
        TRUE         AS counted_all,
        1            AS depth
    FROM anime_cache a
    WHERE a.anilist_id = ANY(sqlc.arg(ids)::int[])

    UNION ALL

    SELECT
        c.root,
        p.anilist_id,
        c.acc + CASE WHEN p.format = 'TV' THEN coalesce(p.episodes, 0) ELSE 0 END,
        c.counted_all AND (p.format <> 'TV' OR p.episodes IS NOT NULL),
        c.depth + 1
    FROM chain c
    JOIN preq r        ON r.anime_id   = c.cur AND r.n = 1
    JOIN anime_cache p ON p.anilist_id = r.prequel_id
    WHERE c.depth < 10
)
SELECT DISTINCT ON (d.root)
    d.root AS anilist_id,
    (d.counted_all
     AND NOT EXISTS (SELECT 1 FROM preq r WHERE r.anime_id = d.cur)) AS known,
    d.acc::int AS absolute_offset
FROM chain d
-- DISTINCT ON keeps the first row per root, and the ORDER BY makes that the
-- deepest one — the end of that chain, which is where completeness is decided.
ORDER BY d.root, d.depth DESC;

-- name: SearchAnimeCacheLocal :many
-- Keyword search over the local catalogue, ranked.
--
-- This is what /api/anime/search consults BEFORE reaching for AniList. It
-- exists because that endpoint used to be a pure AniList proxy, and AniList
-- does not index Chinese titles: measured on production, 進擊的巨人 and
-- 鬼滅之刃 both returned zero results while anime_cache held those exact
-- strings in title_hant. Chinese queries that did work only worked when
-- AniList happened to carry the string as a synonym, which is why the failures
-- looked random -- 葬送的芙莉蓮 found the row and 葬送的芙莉莲 did not.
--
-- Returns ids, not rows. The caller re-reads through GetAnimeByAnilistIDs so
-- there is exactly one definition of the response row shape, and then restores
-- this ordering (that query sorts by average_score, which would discard the
-- ranking below).
--
-- Every predicate is `ILIKE '%needle%'` against a gin_trgm_ops index (0002 for
-- four columns, 0027 for title_hant). The caller escapes %, _ and \ before
-- building the patterns -- unescaped, a search for "50%" would match every row.
--
-- Ranking is three tiers, then popularity, then id:
--
--   0  an entire title equals the query      進擊的巨人 -> 進擊的巨人
--   1  a title starts with it                進擊的巨人 -> 進擊的巨人 3
--   2  a title merely contains it            巨人       -> 進擊的巨人
--
-- Without the tiers, average_score alone puts a high-scoring sequel above the
-- exact title the reader typed -- searching 进击的巨人 answers with 第三季
-- Part.2 first, which is the behaviour the AniList path already has and not
-- one worth reproducing. anilist_id last so the order is total: without it a
-- LIMIT slices an arbitrary heap order out of a tie group and the page a
-- reader sees drifts with vacuum.
SELECT anilist_id
FROM anime_cache
WHERE title_romaji  ILIKE sqlc.arg(contains)::text
   OR title_english ILIKE sqlc.arg(contains)::text
   OR title_native  ILIKE sqlc.arg(contains)::text
   OR title_chinese ILIKE sqlc.arg(contains)::text
   OR title_hant    ILIKE sqlc.arg(contains)::text
   -- The folded keyword, and only against the Traditional column.
   --
   -- The caller runs an incoming Simplified keyword through the vendored
   -- OpenCC s2twp table, so this pattern is Traditional text. Traditional text
   -- can only match a Traditional column, which is why this is one predicate
   -- rather than a second copy of the five above -- those would be five index
   -- scans that structurally cannot return a row.
   --
   -- It reaches the 1,262 rows that have a title_hant and no title_chinese: a
   -- Simplified reader typing 进击的巨人 could not find 進擊的巨人 before, and
   -- that is not a long tail (315 of them are TV, and they include some of the
   -- best-known franchises in the catalogue). Their cause is upstream -- 9.4%
   -- bgm_id coverage against 70.8% for the catalogue, so Bangumi enrichment
   -- had no subject to read a Simplified title from.
   --
   -- How much it actually buys, measured rather than assumed. Over the 5,160
   -- rows carrying BOTH a Simplified title and an AUTHORITATIVE Traditional one
   -- (title_hant_source <> 'opencc'), folding the Simplified title yields a
   -- substring of the stored Traditional title -- exactly the test this
   -- predicate performs -- for 40.7% of them. Without folding it is 7.4%. So
   -- roughly five and a half times the reach, not "solved".
   --
   -- The remaining 59% is NOT a conversion problem, and no table can fix it:
   -- Taiwan and the mainland often publish an anime under different names.
   -- 2,237 of the misses differ in LENGTH from the stored title, i.e. they are
   -- a different translation outright -- 海賊王 against 航海王, 三眼小子
   -- against 三眼神童, 鋼鐵奇兵 against 金屬對決. Reaching those needs an alias
   -- table, which is a different project.
   --
   -- When the keyword has nothing to convert, the caller passes the SAME
   -- pattern it passed above, so this collapses into a duplicate the planner
   -- already dedupes rather than into a branch either side has to remember.
   OR title_hant    ILIKE sqlc.arg(contains_folded)::text
ORDER BY
    CASE
        WHEN lower(title_romaji)  = sqlc.arg(exact)::text
          OR lower(title_english) = sqlc.arg(exact)::text
          OR lower(title_native)  = sqlc.arg(exact)::text
          OR lower(title_chinese) = sqlc.arg(exact)::text
          OR lower(title_hant)    = sqlc.arg(exact)::text
          OR lower(title_hant)    = sqlc.arg(exact_folded)::text THEN 0
        WHEN title_romaji  ILIKE sqlc.arg(prefix)::text
          OR title_english ILIKE sqlc.arg(prefix)::text
          OR title_native  ILIKE sqlc.arg(prefix)::text
          OR title_chinese ILIKE sqlc.arg(prefix)::text
          OR title_hant    ILIKE sqlc.arg(prefix)::text
          OR title_hant    ILIKE sqlc.arg(prefix_folded)::text THEN 1
        ELSE 2
    END,
    average_score DESC NULLS LAST,
    anilist_id
LIMIT sqlc.arg(lim)::int OFFSET sqlc.arg(off)::int;

-- name: CountAnimeCacheLocal :one
-- Total for the pagination envelope, matching SearchAnimeCacheLocal's WHERE
-- clause exactly. Kept as its own query rather than a window function over the
-- page: count(*) OVER () would be computed per returned row and still only
-- describe rows that survived LIMIT, so it cannot answer "how many pages".
--
-- If these two predicates ever drift apart, the last page of a search silently
-- comes back short. SearchLocalKeywordConsistency in search_test.go pins them
-- to the same shape.
SELECT count(*)
FROM anime_cache
WHERE title_romaji  ILIKE sqlc.arg(contains)::text
   OR title_english ILIKE sqlc.arg(contains)::text
   OR title_native  ILIKE sqlc.arg(contains)::text
   OR title_chinese ILIKE sqlc.arg(contains)::text
   OR title_hant    ILIKE sqlc.arg(contains)::text
   OR title_hant    ILIKE sqlc.arg(contains_folded)::text;

-- name: UpsertEpisodeTitleSourced :execrows
-- Write one episode title, honouring both precedence and the binding it was
-- fetched under.  This is the query every episode-title writer is expected to
-- use.  It replaced a pre-0029 statement that set the two value columns and
-- left the source columns untouched, which let one source's value end up
-- wearing another's label; migration 0030 repairs the rows that produced.
--
-- Three guarantees live in this statement rather than in Go, because a rule
-- enforced by the query is inherited by a new writer and a rule enforced by a
-- helper function is only inherited by a writer who remembers to call it.
--
-- 1. THE BINDING IS PINNED.  The INSERT sources its anime_id from anime_cache
--    with `bgm_id = @bgm_id`, so a re-binding that landed between the fetch and
--    this write produces zero rows instead of filing one upstream's episode
--    names under another's subject.  Same move UpdateEpisodesBgm and
--    UpdateDescriptionCn make, for the same reason -- the Go-side re-read
--    closes most of that window, this closes the rest, and the race becomes an
--    observable zero-row result rather than wrong data.
--
-- 2. AN EMPTY VALUE NEVER LANDS.  btrim + NULLIF turn '' and whitespace into
--    NULL on the way in, the WHERE refuses a call where BOTH fields are empty,
--    and the DO UPDATE arms keep the existing value whenever the incoming one
--    is NULL.  Roughly a third of this table is rows whose two payload columns
--    are both NULL -- written, before 0029, by a transform with no name check
--    and an upsert with no COALESCE.  They render exactly like a missing row,
--    so they cost the reader nothing, but they made "does this anime have
--    titles" unanswerable by counting rows.  New writes cannot add to them.
--
-- 3. PRECEDENCE IS PER FIELD.  manual outranks ddp outranks bangumi, scored by
--    position in the array literal; an absent source scores 0, so any real
--    source may fill a column nobody has claimed.  The comparison is >= rather
--    than >, deliberately: a source must be able to correct itself on a later
--    pass, which is the whole mechanism by which an airing show's titles fill
--    in.  Each field is compared against ITS OWN source column, because one
--    row routinely holds a name from one upstream beside a name_cn from
--    another -- see 0029's section A.
--
-- Value and source are always assigned in the same arm of the same CASE.  A
-- row whose name_cn was replaced while name_cn_source was left behind would
-- wear a label that licenses the next writer to overwrite the wrong thing, and
-- no constraint can catch it: a CHECK sees the row after the write, not the
-- transition.
WITH incoming AS (
    -- The trim set is explicit, and every character in it is here because
    -- bare btrim(text) does NOT strip it.  btrim's default set is the ASCII
    -- space and nothing else, so a value of a single tab, newline or -- the
    -- one that makes this reachable rather than theoretical -- U+3000
    -- IDEOGRAPHIC SPACE survives NULLIF and lands as a row.
    --
    -- U+3000 is the ordinary space in Japanese and Chinese text and both
    -- upstreams feeding this table are CJK sources, so "whitespace only"
    -- arrives in that form routinely.  A row that lands that way is worse
    -- than a blank one: it renders as an empty title AND claims the column at
    -- its source's precedence, so the next pass carrying the real name is
    -- scored against a claimed column and a lower-ranked source loses to
    -- nothing at all.
    --
    -- An explicit set rather than a regexp character class because
    -- [[:space:]] resolves through the database's ctype, which makes the
    -- behaviour of this guard depend on how the cluster was initialised.
    -- U+00A0 and U+FEFF are included for the same reason as U+3000: they
    -- survive a naive trim and arrive from scraped upstreams.
    SELECT
        NULLIF(btrim(sqlc.arg(name_cn)::text, E' \t\n\r\u3000\u00a0\ufeff'), '') AS name_cn,
        NULLIF(btrim(sqlc.arg(name)::text,    E' \t\n\r\u3000\u00a0\ufeff'), '') AS name
)
INSERT INTO anime_episode_titles (
    anime_id, episode, name_cn, name, name_cn_source, name_source
)
SELECT
    ac.anilist_id,
    sqlc.arg(episode)::int,
    i.name_cn,
    i.name,
    CASE WHEN i.name_cn IS NULL THEN NULL ELSE sqlc.arg(source)::text END,
    CASE WHEN i.name    IS NULL THEN NULL ELSE sqlc.arg(source)::text END
FROM anime_cache ac
CROSS JOIN incoming i
WHERE ac.anilist_id = sqlc.arg(anime_id)::int
  AND ac.bgm_id     = sqlc.arg(bgm_id)::int
  AND (i.name_cn IS NOT NULL OR i.name IS NOT NULL)
ON CONFLICT (anime_id, episode) DO UPDATE SET
    name_cn = CASE
        WHEN excluded.name_cn IS NULL THEN anime_episode_titles.name_cn
        WHEN coalesce(array_position(ARRAY['bangumi','ddp','manual']::text[], excluded.name_cn_source), 0)
             >= coalesce(array_position(ARRAY['bangumi','ddp','manual']::text[], anime_episode_titles.name_cn_source), 0)
             THEN excluded.name_cn
        ELSE anime_episode_titles.name_cn
    END,
    name_cn_source = CASE
        WHEN excluded.name_cn IS NULL THEN anime_episode_titles.name_cn_source
        WHEN coalesce(array_position(ARRAY['bangumi','ddp','manual']::text[], excluded.name_cn_source), 0)
             >= coalesce(array_position(ARRAY['bangumi','ddp','manual']::text[], anime_episode_titles.name_cn_source), 0)
             THEN excluded.name_cn_source
        ELSE anime_episode_titles.name_cn_source
    END,
    name = CASE
        WHEN excluded.name IS NULL THEN anime_episode_titles.name
        WHEN coalesce(array_position(ARRAY['bangumi','ddp','manual']::text[], excluded.name_source), 0)
             >= coalesce(array_position(ARRAY['bangumi','ddp','manual']::text[], anime_episode_titles.name_source), 0)
             THEN excluded.name
        ELSE anime_episode_titles.name
    END,
    name_source = CASE
        WHEN excluded.name IS NULL THEN anime_episode_titles.name_source
        WHEN coalesce(array_position(ARRAY['bangumi','ddp','manual']::text[], excluded.name_source), 0)
             >= coalesce(array_position(ARRAY['bangumi','ddp','manual']::text[], anime_episode_titles.name_source), 0)
             THEN excluded.name_source
        ELSE anime_episode_titles.name_source
    END;

-- name: ClearEpisodeTitlesBySourceOutside :many
-- Half of the snapshot semantics an upsert cannot provide on its own.
--
-- Upserting a fetch writes the episodes the upstream returned and says nothing
-- about the ones it no longer returns.  So an entry bound to the wrong subject
-- keeps every stale row the old binding left behind, and the new, correct rows
-- simply overwrite the first few.  On a three-episode ONA bound to a full
-- series that is three corrected rows in front of hundreds of wrong ones.
--
-- The retraction is scoped to ONE SOURCE, and that scope is what makes it safe
-- to run automatically.  A writer may withdraw what it previously said; it may
-- not touch a column another source filled, and it may not delete a row
-- outright, because the row may hold a manual correction or the other
-- upstream's value in the other column.  Clearing per field and removing only
-- what is left empty afterwards is the same conservatism the precedence rule
-- above encodes, applied to removal.
--
-- The cardinality guard is load-bearing, not defensive dressing.  With an
-- empty kept-set every row is "outside" it, so a fetch that came back with no
-- usable episodes -- a transient upstream blip, a subject mid-edit -- would
-- retract this source's entire contribution for the anime.  Callers are
-- specified to treat an empty result as 'empty' and never reach this query,
-- but that is a convention, and a convention is the wrong place for the
-- difference between "nothing changed" and "everything erased".
--
-- Returns the episode numbers it touched so the caller can hand exactly those
-- to DeleteEmptyEpisodeTitles.  The pairing is deliberately two statements: a
-- data-modifying CTE cannot see its own effects, so a DELETE in the same
-- statement would test the pre-UPDATE values and delete rows that still hold
-- another source's title.
UPDATE anime_episode_titles t
   SET name_cn        = CASE WHEN t.name_cn_source = sqlc.arg(source)::text
                             THEN NULL ELSE t.name_cn END,
       name_cn_source = CASE WHEN t.name_cn_source = sqlc.arg(source)::text
                             THEN NULL ELSE t.name_cn_source END,
       name           = CASE WHEN t.name_source = sqlc.arg(source)::text
                             THEN NULL ELSE t.name END,
       name_source    = CASE WHEN t.name_source = sqlc.arg(source)::text
                             THEN NULL ELSE t.name_source END
 WHERE t.anime_id = sqlc.arg(anime_id)::int
   AND cardinality(sqlc.arg(kept)::int[]) > 0
   AND NOT (t.episode = ANY(sqlc.arg(kept)::int[]))
   AND (t.name_cn_source = sqlc.arg(source)::text
        OR t.name_source = sqlc.arg(source)::text)
RETURNING t.episode;

-- name: DeleteEmptyEpisodeTitles :execrows
-- Remove rows that ClearEpisodeTitlesBySourceOutside emptied.
--
-- Scoped to the episode numbers that query returned rather than to "every
-- empty row for this anime" on purpose.  The table already holds a large
-- population of rows whose two payload columns were NULL from the day they
-- were written; they are invisible to the reader, but they are the only record
-- that an episode number exists at all for entries whose catalogue episode
-- count is unknown, where the grid infers its size from the highest episode
-- number it holds.  Sweeping them here would quietly shorten those grids as a
-- side effect of an unrelated retraction.
DELETE FROM anime_episode_titles
 WHERE anime_id = sqlc.arg(anime_id)::int
   AND episode = ANY(sqlc.arg(episodes)::int[])
   AND name_cn IS NULL
   AND name IS NULL;

-- name: ListEpisodeTitleEpisodesBySource :many
-- The episode numbers one source currently holds a field on, for one anime.
--
-- ClearEpisodeTitlesBySourceOutside decides what to withdraw from the kept-set
-- alone: everything this source owns and the caller did not re-state goes.
-- That is the right rule for a writer that fetches a whole subject every time
-- and can therefore treat its own silence as a retraction.  It is the wrong
-- rule for one whose list is routinely INCOMPLETE rather than shorter: on
-- 2026-09-06 production held 90,241 Bangumi-sourced rows across 6,041 anime,
-- of which 1,219 already hold fewer rows than their own season's episode
-- count and 282 have holes in the middle.  Sparse is the normal shape, so a
-- fetch that comes back with six of twelve episodes is not evidence that the
-- other six stopped existing.
--
-- Reading the held set first is what lets the caller tell the two apart
-- without guessing: an episode outside the kept-set AND outside the season's
-- window cannot belong to this entry whatever upstream is doing today, while
-- one outside the kept-set but INSIDE the window is exactly the row a partial
-- fetch would erase.  The first is withdrawn; the second is added back to the
-- kept-set and survives.  See internal/queue/episode_titles_retract.go.
--
-- Ordered so the caller's set arithmetic and the logs it emits are stable
-- between passes; the scan is anime_id-prefixed on the primary key.
SELECT episode
  FROM anime_episode_titles
 WHERE anime_id = sqlc.arg(anime_id)::int
   AND (name_cn_source = sqlc.arg(source)::text
        OR name_source = sqlc.arg(source)::text)
 ORDER BY episode;

-- name: ListReleasingEpisodeTitleCandidates :many
-- The airing shows whose episode titles are due another look.
--
-- Anchored on status = 'RELEASING' because that is the population whose titles
-- are still being written upstream: episode 9's name appears in the week
-- episode 9 airs, so one enrichment pass can never finish the job for a show
-- mid-broadcast.  Finished shows are settled and are served by the one-off
-- backfill instead; keeping them out of this predicate is what lets the sweep
-- run on a single timestamp with no outcome bookkeeping (0029, section C).
--
-- The freshness interval is a parameter rather than a literal because it has
-- to stay above the client's episode-response cache TTL.  Asking again sooner
-- than that returns the cached body, writes nothing new, and stamps the row as
-- attempted -- a pass that consumes a slot and cannot make progress.
--
-- ORDER BY matches the partial index (0029) so the scan reads a prefix and
-- stops: never-swept rows first, then oldest-swept, with the recently-swept
-- rows the freshness arm rejects sorting last.
SELECT
    ac.anilist_id,
    ac.bgm_id,
    -- The scope guard's denominator.  Without it the sweep would write an
    -- episode list whose width it cannot check, and the one-shot backfill and
    -- the timer would then disagree about the same anime.
    ac.episodes
FROM anime_cache ac
WHERE ac.status = 'RELEASING'
  AND ac.bgm_id IS NOT NULL
  AND (ac.episode_titles_at IS NULL
       OR ac.episode_titles_at < now() - sqlc.arg(stale_after)::interval)
ORDER BY ac.episode_titles_at NULLS FIRST, ac.anilist_id
LIMIT sqlc.arg(row_limit);

-- name: TouchEpisodeTitlesAt :execrows
-- Stamp the attempt, pinned to the binding the attempt was made against.
--
-- Written on every pass regardless of what the pass produced -- that is what
-- moves a row to the back of the queue and keeps a show whose upstream has
-- nothing from starving the ones that do.  The bgm_id predicate means a row
-- re-bound during the fetch is not stamped, so the next pass re-asks under the
-- binding it now holds instead of resting on an attempt made against the old
-- one.
UPDATE anime_cache
   SET episode_titles_at = now()
 WHERE anilist_id = sqlc.arg(anilist_id)::int
   AND bgm_id     = sqlc.arg(bgm_id)::int;

-- name: ListAnilistRatingCandidates :many
-- Rows due for an AniList rating read, most urgent first.
--
-- Two populations, one query, because they are the same work with
-- different cadences:
--
--   season_year >= :current_year   refreshed on a cycle.  A rating that
--                                  is still moving has to be re-read or
--                                  the row keeps whatever number it
--                                  happened to be born with.
--   everything else                read once, then never again.
--
-- The cutoff is >= rather than = the current year.  Next year's rows are
-- the least settled ratings in the table, not the most; excluding them
-- would freeze a 2027 show at its announcement-week figure for a year.
-- On 2026-09-07 that is 57 extra rows against 401, which is not a cost.
--
-- The back catalogue's "never again" is deliberate and is what
-- anilist_rating_checked_at buys: turning it into a slower cycle later
-- is a change to this WHERE clause and nothing else, and the stamp
-- already records when each row was last read.
--
-- COALESCE(season_year, -1) rather than a bare comparison: 4,500 of
-- 18,458 rows have no season_year, and `NULL >= 2026` is NULL, which
-- neither branch would claim.  They belong to the back catalogue.
--
-- ORDER BY puts the cycling population ahead of the backlog so a
-- multi-day backfill drain cannot delay this season's refresh behind it.
SELECT anilist_id
FROM anime_cache
WHERE (COALESCE(season_year, -1) >= sqlc.arg(current_year)::int
       AND (anilist_rating_checked_at IS NULL
            OR anilist_rating_checked_at < now() - sqlc.arg(stale_after)::interval))
   OR (COALESCE(season_year, -1) < sqlc.arg(current_year)::int
       AND anilist_rating_checked_at IS NULL)
ORDER BY (COALESCE(season_year, -1) >= sqlc.arg(current_year)::int) DESC,
         anilist_rating_checked_at NULLS FIRST,
         anilist_id
LIMIT sqlc.arg(row_limit)::int;

-- name: ListBangumiRatingCandidates :many
-- The Bangumi half of ListAnilistRatingCandidates.  Same two populations
-- and the same ordering; see that query for why they are shaped this way.
--
-- Two queries rather than one parameterised by column name because sqlc
-- resolves columns at generate time.  Keep the WHERE clauses in step.
--
-- bgm_id IS NOT NULL is the extra predicate: an unbound row has no
-- subject to ask about, and stamping it checked would be a lie the
-- binding sweep could never undo.  5,225 of 18,458 rows are unbound.
SELECT anilist_id, bgm_id
FROM anime_cache
WHERE bgm_id IS NOT NULL
  AND ((COALESCE(season_year, -1) >= sqlc.arg(current_year)::int
        AND (bangumi_rating_checked_at IS NULL
             OR bangumi_rating_checked_at < now() - sqlc.arg(stale_after)::interval))
    OR (COALESCE(season_year, -1) < sqlc.arg(current_year)::int
        AND bangumi_rating_checked_at IS NULL))
ORDER BY (COALESCE(season_year, -1) >= sqlc.arg(current_year)::int) DESC,
         bangumi_rating_checked_at NULLS FIRST,
         anilist_id
LIMIT sqlc.arg(row_limit)::int;

-- name: UpdateAnilistRating :execrows
-- Write one row's AniList rating figures and stamp the read.
--
-- average_score is COALESCEd, so a null from this sweep leaves the
-- stored score alone.  The four paths that already write this column
-- (search, seasonal, detail, warm_season) overwrite it unconditionally
-- and should: each is answering for one row a request just named.  This
-- one walks all 18,458 in a couple of passes, so the same null on the
-- same field means something different here -- if it is wrong, it is
-- wrong across the whole catalogue at once, and there is no second
-- source to restore a score from.  A withdrawn score therefore survives
-- here until one of those paths clears it, and anilist_score_votes is
-- the column that says why the number is thin.
--
-- score_votes is NOT coalesced.  It comes from ScoreVotes, which returns
-- nil only when the document did not select `stats` -- something this
-- statement's only caller cannot do -- so a null here is a bug, and
-- writing it is how the CHECK on the column gets to say so.
--
-- updated_at moves only when a figure actually changed.  It is the
-- lastmod ListSitemapShard reports to Google, and a quarterly sweep that
-- touched every row would republish the whole sitemap for nothing.
UPDATE anime_cache
   SET average_score             = COALESCE(sqlc.narg(average_score)::numeric, average_score),
       anilist_score_votes       = sqlc.narg(score_votes)::int,
       anilist_rating_checked_at = now(),
       updated_at = CASE
           WHEN average_score IS DISTINCT FROM COALESCE(sqlc.narg(average_score)::numeric, average_score)
             OR anilist_score_votes IS DISTINCT FROM sqlc.narg(score_votes)::int
           THEN now() ELSE updated_at END
 WHERE anilist_id = sqlc.arg(anilist_id)::int;

-- name: MarkAnilistRatingChecked :execrows
-- Stamp a row AniList declined to return, without touching its figures.
--
-- A batch asks for 50 ids and may get back fewer: AniList omits media it
-- no longer serves (deleted, merged into another entry).  Those rows
-- must still be stamped, or they sort to the head of every subsequent
-- batch on `checked_at NULLS FIRST` and quietly consume the same slots
-- forever while the rows behind them never get read.
--
-- No updated_at bump: nothing about the row changed, and lastmod should
-- not claim otherwise.
UPDATE anime_cache
   SET anilist_rating_checked_at = now()
 WHERE anilist_id = sqlc.arg(anilist_id)::int;

-- name: UpdateBangumiRating :execrows
-- Write one row's Bangumi rating figures and stamp the read.
--
-- The Bangumi counterpart of UpdateAnilistRating, and narrow on purpose.
-- UpdateBangumiV2 writes these same two columns, but it is the tail of a
-- job that also rewrites title_chinese, description_cn and every
-- character row, and can chain V3 -- re-running that on 13,233 bound
-- rows to refresh a score would put far more at risk than it collects.
-- Same argument DescriptionBackfillArgs makes for not reusing V3.
--
-- Both figures are COALESCEd, so a subject whose response carried no
-- rating block leaves the stored pair alone rather than clearing it.
-- Note that a rating of zero is not null: Bangumi sends total=0 for a
-- subject nobody has rated, and that zero is written.
--
-- bgm_id is in the WHERE, not just the payload.  A row re-bound between
-- the scan and this write would otherwise receive another subject's
-- score under its new binding.  The payload is never the authority --
-- same rule as TouchEpisodeTitlesAt and EpisodesBgmArgs.
UPDATE anime_cache
   SET bangumi_score             = COALESCE(sqlc.narg(bangumi_score)::numeric, bangumi_score),
       bangumi_votes             = COALESCE(sqlc.narg(bangumi_votes)::int, bangumi_votes),
       bangumi_rating_checked_at = now(),
       updated_at = CASE
           WHEN bangumi_score IS DISTINCT FROM COALESCE(sqlc.narg(bangumi_score)::numeric, bangumi_score)
             OR bangumi_votes IS DISTINCT FROM COALESCE(sqlc.narg(bangumi_votes)::int, bangumi_votes)
           THEN now() ELSE updated_at END
 WHERE anilist_id = sqlc.arg(anilist_id)::int
   AND bgm_id     = sqlc.arg(bgm_id)::int;

-- name: MarkBangumiRatingChecked :execrows
-- Stamp a subject Bangumi would not serve, without touching its figures.
--
-- The counterpart of MarkAnilistRatingChecked, and needed for the same
-- reason: an unstamped row leads every subsequent pass.  The usual cause
-- is the R18 gating migration 0031 records -- the v0 subject endpoint
-- 404s for an anonymous caller on a binding the legacy search endpoint
-- handed us -- and no number of retries turns into a token.
--
-- This does NOT set bangumi_subject_unreadable_at.  That column is V2's
-- terminal state for a row that never completed enrichment; a row here
-- completed it long ago and is only failing to refresh a number.
UPDATE anime_cache
   SET bangumi_rating_checked_at = now()
 WHERE anilist_id = sqlc.arg(anilist_id)::int
   AND bgm_id     = sqlc.arg(bgm_id)::int;

-- name: ListAnimeFactsCandidates :many
-- Rows the facts sweep (queue/anime_facts.go) should ask AniList about.
--
-- Two populations, one query, same split as ListAnilistRatingCandidates:
--
--   never asked          facts_checked_at IS NULL           -> once, any status
--   still moving         status other than FINISHED          -> again when the stamp ages out
--
-- A finished work's dates, length and source do not change, so one read
-- is the last read.  An airing or announced one has no end date yet by
-- definition and may not have a start date either, so its stamp is
-- allowed to age out and the row is offered again.  CANCELLED rides with
-- the moving population: it is rare and a cancellation can still acquire
-- an end date.
--
-- Never-asked rows come first so a backfill drains oldest-first and the
-- re-check population cannot starve it.
SELECT anilist_id
FROM anime_cache
WHERE facts_checked_at IS NULL
   OR (COALESCE(status, '') <> 'FINISHED'
       AND facts_checked_at < now() - sqlc.arg(stale_after)::interval)
ORDER BY facts_checked_at NULLS FIRST, anilist_id
LIMIT sqlc.arg(row_limit)::int;

-- name: UpdateAnimeFacts :execrows
-- Write one row's four facts and stamp the read.
--
-- Every fact is COALESCEd, for the reason UpdateAnilistRating COALESCEs
-- average_score: this statement walks the whole catalogue, and a null
-- from a document that selected the field means "AniList does not state
-- this" (a year-only date, an unknown source), not "clear what is
-- stored".  The detail upsert applies the same rule (UpsertAnimeCache),
-- so the two writers cannot disagree about what a null means.
--
-- updated_at moves only when a fact actually changed.  It is the lastmod
-- ListSitemapShard reports, and here a change IS content: the page's
-- info rows and its JSON-LD startDate/endDate come from these columns.
-- A re-check that finds nothing new must not republish the row.
--
-- The 0036 scalar block rides along with the same semantics it has in
-- UpsertAnimeCache: plain writes for what the document states outright,
-- COALESCE for mal_id.  is_adult is written plainly because this
-- document selects it.
UPDATE anime_cache
   SET start_date          = COALESCE(sqlc.narg(start_date)::date, start_date),
       end_date            = COALESCE(sqlc.narg(end_date)::date,   end_date),
       duration            = COALESCE(sqlc.narg(duration)::int,    duration),
       source              = COALESCE(sqlc.narg(source)::text,     source),
       popularity          = sqlc.narg(popularity)::int,
       favourites          = sqlc.narg(favourites)::int,
       mal_id              = COALESCE(sqlc.narg(mal_id)::int, mal_id),
       is_adult            = sqlc.arg(is_adult)::boolean,
       country_of_origin   = sqlc.narg(country_of_origin)::text,
       next_airing_at      = sqlc.narg(next_airing_at)::timestamptz,
       next_airing_episode = sqlc.narg(next_airing_episode)::int,
       facts_checked_at    = now(),
       updated_at = CASE
           WHEN start_date IS DISTINCT FROM COALESCE(sqlc.narg(start_date)::date, start_date)
             OR end_date   IS DISTINCT FROM COALESCE(sqlc.narg(end_date)::date,   end_date)
             OR duration   IS DISTINCT FROM COALESCE(sqlc.narg(duration)::int,    duration)
             OR source     IS DISTINCT FROM COALESCE(sqlc.narg(source)::text,     source)
             OR is_adult   IS DISTINCT FROM sqlc.arg(is_adult)::boolean
             OR country_of_origin IS DISTINCT FROM sqlc.narg(country_of_origin)::text
             OR mal_id     IS DISTINCT FROM COALESCE(sqlc.narg(mal_id)::int, mal_id)
             OR next_airing_episode IS DISTINCT FROM sqlc.narg(next_airing_episode)::int
           THEN now() ELSE updated_at END
 WHERE anilist_id = sqlc.arg(anilist_id)::int;

-- name: MarkAnimeFactsChecked :execrows
-- Stamp a row AniList declined to return, without touching its facts.
-- Same role as MarkAnilistRatingChecked: an id absent from the batch
-- response is deleted or merged upstream, and left unstamped it would
-- head every subsequent batch forever.
UPDATE anime_cache
   SET facts_checked_at = now()
 WHERE anilist_id = sqlc.arg(anilist_id)::int;

-- name: BrowseAnime :many
-- One hub page of titles: a genre, a main studio, or a release year,
-- exactly one of which the caller passes (the others NULL).  Same
-- projection as GetSeasonalAnime, column for column, so the page renders
-- the same card and the handler sends both rows through one item type
-- (see seasonalItemFromBrowseRow, which stops compiling if they drift).
--
-- The year is COALESCE(season_year, year of start_date): see migration
-- 0039 for why, and note the expression must stay byte-identical to the
-- index there or the planner will not use it.  year_from and year_to are
-- inclusive bounds on the same expression; a title with no year compares
-- to nothing, so either bound leaves it out.
--
-- Adult titles are excluded twice, by the column and by the genre, for
-- the reason GetSeasonalAnime gives: rows nothing has re-read since the
-- Express migration carry is_adult = false by default.
--
-- with_genre, status and the year bounds narrow a listing and never key
-- one.  with_genre is a second genre the title must carry as well: a genre
-- page's "Action × Fantasy" tile opens that listing.  It is an IN where
-- genre is an EXISTS on purpose.  The two mean the same here (anime_id is
-- NOT NULL), but a second EXISTS doubled the planner's estimate for the
-- count, past the point where Postgres compiles the statement with JIT,
-- and the compiling cost ~50ms a request against the ~13ms the count
-- itself takes; IN keeps the estimate where the genre count's is.
--
-- Popularity first because it is what a visitor arriving at "Action
-- anime" expects to see at the top; score second so the long tail of
-- rows the facts sweep has not reached yet still orders sensibly.
--
-- by_score turns the listing into a ranking: score first, and only titles
-- that have a score and at least score_min_popularity AniList users
-- tracking them.  Below that the average rests on a handful of ratings,
-- and a handful of 9s would head the ranking above every title people
-- actually watched.  The order is one CASE rather than a second statement
-- because sqlc cannot vary ORDER BY, and the genre page's top-ten rail
-- and the full ranking it opens must be the same statement for the one
-- to begin where the other does.
--
-- The page is chosen first, on the ids and the sort keys alone, and only
-- its rows are projected.  Projected in one SELECT, every row the sort and
-- the OFFSET pass over -- thousands, on a deep page of a large genre --
-- ran the per-row subqueries below and was sorted with its synopsis
-- attached.  With this projection that cost about 470ms on the catalogue
-- for a page the hub's old ?page= links reach, JIT compilation included,
-- because the estimate crossed its threshold; chosen first, about 30ms,
-- under what the narrower projection before it cost.  The outer ORDER BY
-- repeats the inner one, which is a total order, so the page comes back in
-- the order it was chosen in.
WITH page AS (
    SELECT anilist_id
    FROM anime_cache
    WHERE NOT is_adult
      AND NOT EXISTS (
            SELECT 1 FROM anime_genres
            WHERE anime_genres.anime_id = anime_cache.anilist_id
              AND anime_genres.genre = 'Hentai'
          )
      AND (sqlc.narg(genre)::text IS NULL OR EXISTS (
            SELECT 1 FROM anime_genres g
            WHERE g.anime_id = anime_cache.anilist_id AND g.genre = sqlc.narg(genre)::text))
      AND (sqlc.narg(with_genre)::text IS NULL OR anime_cache.anilist_id IN (
            SELECT w.anime_id FROM anime_genres w WHERE w.genre = sqlc.narg(with_genre)::text))
      AND (sqlc.narg(studio)::text IS NULL OR EXISTS (
            SELECT 1 FROM anime_studios st
            WHERE st.anime_id = anime_cache.anilist_id AND st.studio = sqlc.narg(studio)::text AND st.is_main))
      AND (sqlc.narg(release_year)::int IS NULL
           OR COALESCE(season_year, EXTRACT(YEAR FROM start_date)::int) = sqlc.narg(release_year)::int)
      AND (sqlc.narg(year_from)::int IS NULL
           OR COALESCE(season_year, EXTRACT(YEAR FROM start_date)::int) >= sqlc.narg(year_from)::int)
      AND (sqlc.narg(year_to)::int IS NULL
           OR COALESCE(season_year, EXTRACT(YEAR FROM start_date)::int) <= sqlc.narg(year_to)::int)
      AND (sqlc.narg(status)::text IS NULL OR status = sqlc.narg(status)::text)
      AND (NOT sqlc.arg(by_score)::boolean
           OR (average_score IS NOT NULL AND popularity >= sqlc.arg(score_min_popularity)::int))
    ORDER BY
        CASE WHEN sqlc.arg(by_score)::boolean THEN average_score END DESC NULLS LAST,
        popularity DESC NULLS LAST,
        average_score DESC NULLS LAST,
        anilist_id
    LIMIT sqlc.arg(row_limit)::int OFFSET sqlc.arg(row_offset)::int
)
SELECT
    anime_cache.anilist_id,
    title_romaji,
    title_english,
    title_native,
    title_chinese,
    title_hant,
    title_hant_source,
    title_hant_seo,
    cover_image_url,
    banner_image_url,
    cover_image_color,
    poster_accent,
    average_score,
    bangumi_score,
    episodes,
    season,
    season_year,
    status,
    format,
    description,
    -- The Chinese synopsis channels, carried for the same reason title_hant is
    -- carried: this endpoint returns every variant and the Next layer picks one
    -- with pickDescription(). Without them the homepage hero — which reads the
    -- top 5 of this list — printed an English synopsis under a Chinese title,
    -- on a site whose whole acquisition channel is Chinese search.
    --
    -- The two *_source columns come along even though nothing renders them yet.
    -- pickDescription() answers a missing source field with null rather than an
    -- error, so omitting them would leave a future source badge silently blank
    -- instead of obviously broken — and they are ten bytes each.
    description_cn,
    description_cn_source,
    description_hant,
    description_hant_source,
    ARRAY(
        SELECT g.genre
        FROM anime_genres g
        WHERE g.anime_id = anime_cache.anilist_id
        ORDER BY g.genre
    )::text[] AS genres,
    (SELECT count(*)::bigint
     FROM episode_comments discussion
     WHERE discussion.anilist_id = anime_cache.anilist_id
    ) AS discussion_count,
    -- See GetCompletedGems for why trailer_checked_at stays out of list
    -- projections.
    trailer_id,
    trailer_site,
    -- From here on, GetSeasonalAnime's columns, which says why each is
    -- here and why the two child-table ones are shaped as they are.
    ARRAY(
        SELECT s.studio
        FROM anime_studios s
        WHERE s.anime_id = anime_cache.anilist_id AND s.is_main
        ORDER BY s.studio
        LIMIT 1
    )::text[] AS main_studio,
    next_airing_at,
    next_airing_episode,
    popularity,
    favourites,
    source,
    start_date,
    duration,
    EXISTS (
        SELECT 1 FROM anime_relations r
        WHERE r.anime_id = anime_cache.anilist_id
          AND r.relation_type = 'PREQUEL'
          AND r.format IN ('TV', 'TV_SHORT', 'MOVIE', 'SPECIAL', 'OVA', 'ONA', 'MUSIC')
    ) AS is_sequel,
    (detail_fetched_at IS NOT NULL)::boolean AS relations_known
FROM page
JOIN anime_cache ON anime_cache.anilist_id = page.anilist_id
ORDER BY
    CASE WHEN sqlc.arg(by_score)::boolean THEN average_score END DESC NULLS LAST,
    popularity DESC NULLS LAST,
    average_score DESC NULLS LAST,
    anime_cache.anilist_id;

-- name: CountBrowseAnime :one
-- Total for BrowseAnime's pagination envelope; same WHERE, by_score's
-- floor included, so a ranking's total counts only what it ranks.
SELECT count(*)::bigint AS total
FROM anime_cache
WHERE NOT is_adult
  AND NOT EXISTS (
        SELECT 1 FROM anime_genres
        WHERE anime_genres.anime_id = anime_cache.anilist_id
          AND anime_genres.genre = 'Hentai'
      )
  AND (sqlc.narg(genre)::text IS NULL OR EXISTS (
        SELECT 1 FROM anime_genres g
        WHERE g.anime_id = anime_cache.anilist_id AND g.genre = sqlc.narg(genre)::text))
  AND (sqlc.narg(with_genre)::text IS NULL OR anime_cache.anilist_id IN (
        SELECT w.anime_id FROM anime_genres w WHERE w.genre = sqlc.narg(with_genre)::text))
  AND (sqlc.narg(studio)::text IS NULL OR EXISTS (
        SELECT 1 FROM anime_studios st
        WHERE st.anime_id = anime_cache.anilist_id AND st.studio = sqlc.narg(studio)::text AND st.is_main))
  AND (sqlc.narg(release_year)::int IS NULL
       OR COALESCE(season_year, EXTRACT(YEAR FROM start_date)::int) = sqlc.narg(release_year)::int)
  AND (sqlc.narg(year_from)::int IS NULL
       OR COALESCE(season_year, EXTRACT(YEAR FROM start_date)::int) >= sqlc.narg(year_from)::int)
  AND (sqlc.narg(year_to)::int IS NULL
       OR COALESCE(season_year, EXTRACT(YEAR FROM start_date)::int) <= sqlc.narg(year_to)::int)
  AND (sqlc.narg(status)::text IS NULL OR status = sqlc.narg(status)::text)
  AND (NOT sqlc.arg(by_score)::boolean
       OR (average_score IS NOT NULL AND popularity >= sqlc.arg(score_min_popularity)::int));

-- name: ListGenreCounts :many
-- Every genre with how many non-adult titles carry it.  Hentai is not a
-- hub and is left out by the same rule the listings apply.
SELECT g.genre, count(*)::bigint AS n
FROM anime_genres g
JOIN anime_cache a ON a.anilist_id = g.anime_id
WHERE NOT a.is_adult AND g.genre <> 'Hentai'
GROUP BY g.genre
ORDER BY n DESC, g.genre;

-- name: ListStudioCounts :many
-- Main studios with at least sqlc.arg(min_titles) non-adult titles.  The
-- floor keeps one-title production companies -- thousands of them --
-- off the sitemap; a hub page of one card is a thin page.
SELECT st.studio, count(*)::bigint AS n
FROM anime_studios st
JOIN anime_cache a ON a.anilist_id = st.anime_id
WHERE st.is_main AND NOT a.is_adult
GROUP BY st.studio
HAVING count(*) >= sqlc.arg(min_titles)::int
ORDER BY n DESC, st.studio;

-- name: ListYearCounts :many
-- Every release year with a non-adult title, by the same expression
-- BrowseAnime filters on.
SELECT COALESCE(season_year, EXTRACT(YEAR FROM start_date)::int)::int AS release_year, count(*)::bigint AS n
FROM anime_cache
WHERE NOT is_adult
  AND COALESCE(season_year, EXTRACT(YEAR FROM start_date)::int) IS NOT NULL
GROUP BY 1
ORDER BY 1 DESC;

-- name: ListSeasonCounts :many
-- Every (season, year) pair with a non-adult title, for the sitemap: the
-- seasonal route already renders all of them, it just never listed more
-- than the current quarter.
SELECT season, season_year, count(*)::bigint AS n
FROM anime_cache
WHERE NOT is_adult AND season IS NOT NULL AND season_year IS NOT NULL
GROUP BY season, season_year
ORDER BY season_year DESC, season;
