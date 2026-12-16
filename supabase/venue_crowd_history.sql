-- Venue crowd history (typical busy times).
--
-- pg_cron must be enabled in the Supabase dashboard (Database → Extensions) before this runs.
-- If it is not enabled, CREATE EXTENSION below will fail. Turn it on, then run this file again.
--
-- What this file does and why: snapshot aggregate live + recent counts every 15 minutes
-- so the app can show when a bar is usually busy. Snapshots store counts only —
-- no user ids and no coordinates. Quiet nights still record a run so averages stay honest.
--
-- Checked against the native app before writing:
--   liveLocationCountMaxAgeSeconds   = 18 minutes (heartbeat + 3-minute grace)
--   recentWhileUsingWindowSeconds    = 25 minutes
-- LiveAPIs.venueCounts drops live_locations older than 18 minutes.
-- LiveAPIs.recentWhileUsingCounts reads presence_visits only inside 25 minutes.
-- DayFilter.barNightToday = weekday of (now − 4 hours) in America/New_York (0=Sun).
--
-- Idempotent. Run in the Supabase SQL Editor. Do not run from the app.

CREATE EXTENSION IF NOT EXISTS pg_cron;

CREATE TABLE IF NOT EXISTS public.venue_crowd_history (
  bucket_at timestamptz NOT NULL,
  venue_name text NOT NULL,
  live_count int NOT NULL DEFAULT 0,
  recent_count int NOT NULL DEFAULT 0,
  PRIMARY KEY (bucket_at, venue_name)
);

COMMENT ON TABLE public.venue_crowd_history IS
  '15-minute aggregate crowd snapshots. Counts only: no user ids, no coordinates.';

ALTER TABLE public.venue_crowd_history ENABLE ROW LEVEL SECURITY;
-- No client policies: only SECURITY DEFINER functions touch this table.

REVOKE ALL ON TABLE public.venue_crowd_history FROM PUBLIC, anon, authenticated;

CREATE TABLE IF NOT EXISTS public.venue_crowd_history_runs (
  bucket_at timestamptz PRIMARY KEY
);

COMMENT ON TABLE public.venue_crowd_history_runs IS
  'One row per snapshot run, including quiet buckets with no venue rows.';

ALTER TABLE public.venue_crowd_history_runs ENABLE ROW LEVEL SECURITY;
-- No client policies: only SECURITY DEFINER functions touch this table.

REVOKE ALL ON TABLE public.venue_crowd_history_runs FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.snapshot_venue_crowd()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_bucket timestamptz;
BEGIN
  -- Truncate now() to a 15-minute UTC bucket (America/New_York offset is whole hours).
  v_bucket := to_timestamp(floor(extract(epoch FROM now()) / 900) * 900);

  INSERT INTO public.venue_crowd_history_runs (bucket_at)
  VALUES (v_bucket)
  ON CONFLICT (bucket_at) DO NOTHING;

  INSERT INTO public.venue_crowd_history (bucket_at, venue_name, live_count, recent_count)
  SELECT
    v_bucket,
    counts.venue_name,
    counts.live_count,
    counts.recent_count
  FROM (
    SELECT
      coalesce(live.venue_name, recent.venue_name) AS venue_name,
      coalesce(live.live_count, 0) AS live_count,
      coalesce(recent.recent_count, 0) AS recent_count
    FROM (
      SELECT
        l.venue_name,
        count(DISTINCT l.user_id)::int AS live_count
      FROM public.live_locations l
      LEFT JOIN public.catalog_venues cv ON cv.name = l.venue_name
      WHERE l.is_active = true
        AND l.last_updated > now() - interval '18 minutes'
        AND coalesce(cv.is_test, false) = false
      GROUP BY l.venue_name
    ) live
    FULL OUTER JOIN (
      SELECT
        v.venue_name,
        count(DISTINCT v.user_id)::int AS recent_count
      FROM public.presence_visits v
      LEFT JOIN public.catalog_venues cv ON cv.name = v.venue_name
      WHERE v.mode = 'while_using'
        AND v.last_seen_at > now() - interval '25 minutes'
        AND coalesce(cv.is_test, false) = false
      GROUP BY v.venue_name
    ) recent ON recent.venue_name = live.venue_name
  ) counts
  WHERE counts.live_count + counts.recent_count > 0
  ON CONFLICT (bucket_at, venue_name) DO NOTHING;
END;
$$;

-- The cron job runs as the role that schedules it (SQL editor / postgres).
-- The app and the public key must not call the snapshot function.
REVOKE EXECUTE ON FUNCTION public.snapshot_venue_crowd() FROM PUBLIC, anon, authenticated;

DO $$
DECLARE
  existing_job bigint;
BEGIN
  FOR existing_job IN
    SELECT jobid
    FROM cron.job
    WHERE jobname = 'barfest_crowd_history'
  LOOP
    PERFORM cron.unschedule(existing_job);
  END LOOP;
END $$;

SELECT cron.schedule(
  'barfest_crowd_history',
  '*/15 * * * *',
  $job$
  SELECT public.snapshot_venue_crowd();

  DELETE FROM public.venue_crowd_history
  WHERE bucket_at < now() - interval '400 days';

  DELETE FROM public.venue_crowd_history_runs
  WHERE bucket_at < now() - interval '400 days';
  $job$
);

CREATE OR REPLACE FUNCTION public.venue_typical_crowd(
  p_weeks int DEFAULT 8
)
RETURNS TABLE (
  venue_name text,
  bar_weekday int,
  slot_minutes int,
  avg_count numeric,
  sample_nights int
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH params AS (
    SELECT greatest(coalesce(p_weeks, 8), 1) AS weeks
  ),
  runs AS (
    SELECT
      r.bucket_at,
      ((r.bucket_at AT TIME ZONE 'America/New_York') - interval '4 hours')::date AS bar_night_date,
      extract(
        dow FROM ((r.bucket_at AT TIME ZONE 'America/New_York') - interval '4 hours')::date
      )::int AS bar_weekday,
      least(
        1410,
        greatest(
          0,
          (
            floor(
              extract(
                epoch FROM (
                  (r.bucket_at AT TIME ZONE 'America/New_York')
                  - (
                    ((r.bucket_at AT TIME ZONE 'America/New_York') - interval '4 hours')::date
                    + time '04:00'
                  )
                )
              ) / 60.0 / 30.0
            ) * 30
          )::int
        )
      ) AS slot_minutes
    FROM public.venue_crowd_history_runs r
    CROSS JOIN params
    WHERE r.bucket_at >= now() - make_interval(weeks => params.weeks)
  ),
  slot_nights AS (
    SELECT
      runs.bar_weekday,
      runs.slot_minutes,
      count(DISTINCT runs.bar_night_date)::int AS nights_recorded
    FROM runs
    GROUP BY runs.bar_weekday, runs.slot_minutes
  ),
  history AS (
    SELECT
      h.venue_name,
      ((h.bucket_at AT TIME ZONE 'America/New_York') - interval '4 hours')::date AS bar_night_date,
      extract(
        dow FROM ((h.bucket_at AT TIME ZONE 'America/New_York') - interval '4 hours')::date
      )::int AS bar_weekday,
      least(
        1410,
        greatest(
          0,
          (
            floor(
              extract(
                epoch FROM (
                  (h.bucket_at AT TIME ZONE 'America/New_York')
                  - (
                    ((h.bucket_at AT TIME ZONE 'America/New_York') - interval '4 hours')::date
                    + time '04:00'
                  )
                )
              ) / 60.0 / 30.0
            ) * 30
          )::int
        )
      ) AS slot_minutes,
      (h.live_count + h.recent_count) AS crowd
    FROM public.venue_crowd_history h
    CROSS JOIN params
    WHERE h.bucket_at >= now() - make_interval(weeks => params.weeks)
  ),
  per_night AS (
    SELECT
      history.venue_name,
      history.bar_weekday,
      history.slot_minutes,
      history.bar_night_date,
      max(history.crowd)::numeric AS night_value
    FROM history
    GROUP BY
      history.venue_name,
      history.bar_weekday,
      history.slot_minutes,
      history.bar_night_date
  ),
  venue_slots AS (
    SELECT
      per_night.venue_name,
      per_night.bar_weekday,
      per_night.slot_minutes,
      sum(per_night.night_value) AS night_sum
    FROM per_night
    GROUP BY per_night.venue_name, per_night.bar_weekday, per_night.slot_minutes
  )
  SELECT
    venue_slots.venue_name,
    venue_slots.bar_weekday,
    venue_slots.slot_minutes,
    round(venue_slots.night_sum / slot_nights.nights_recorded, 1) AS avg_count,
    slot_nights.nights_recorded AS sample_nights
  FROM venue_slots
  JOIN slot_nights
    ON slot_nights.bar_weekday = venue_slots.bar_weekday
   AND slot_nights.slot_minutes = venue_slots.slot_minutes
  WHERE slot_nights.nights_recorded > 0
    AND round(venue_slots.night_sum / slot_nights.nights_recorded, 1) > 0
  ORDER BY venue_slots.venue_name, venue_slots.bar_weekday, venue_slots.slot_minutes;
$$;

GRANT EXECUTE ON FUNCTION public.venue_typical_crowd(int) TO anon, authenticated;

-- Verification (run after the first 15-minute tick, or call the statements by hand):
-- select jobname, schedule, active from cron.job where jobname = 'barfest_crowd_history';
-- select status, return_message, start_time from cron.job_run_details where jobid = (select jobid from cron.job where jobname = 'barfest_crowd_history') order by start_time desc limit 5;
-- select public.snapshot_venue_crowd();
-- select * from venue_crowd_history_runs order by bucket_at desc limit 5;
-- select * from venue_crowd_history order by bucket_at desc, venue_name limit 20;
-- select * from venue_typical_crowd(8) order by avg_count desc limit 20;
