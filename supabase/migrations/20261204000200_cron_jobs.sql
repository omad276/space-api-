-- =============================================================================
-- Scheduled jobs (pg_cron). Jobs run as the role that schedules them (postgres).
--   expire-bookings   every 5 minutes : requests/holds past expires_at -> expired
--   expire-candidates hourly          : match candidates past expires_at -> expired
-- cron.schedule() with an existing job name updates that job, so this is idempotent.
-- Skipped where pg_cron is not available (plain PostgreSQL test runs).
-- =============================================================================
do $$
begin
  if not exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    raise notice 'pg_cron not available: skipping scheduled jobs';
    return;
  end if;
  create extension if not exists pg_cron;
  perform cron.schedule('expire-bookings',   '*/5 * * * *', 'select marketplace.expire_stale_bookings()');
  perform cron.schedule('expire-candidates', '0 * * * *',   'select matching.expire_stale_candidates()');
end $$;
