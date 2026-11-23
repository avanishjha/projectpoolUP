-- ============================================================================
-- CONQR · Migration 0036 · The watermark sweeper (F11.1, pass 2)
-- ----------------------------------------------------------------------------
-- The happy path is the client calling watermark-check-in itself the moment it
-- has submitted, so the photo is usually stamped before the success screen has
-- finished animating. This is the safety net for everything else: the app was
-- killed mid-flight, the phone lost signal, the function was redeploying.
--
-- It is explicitly NOT how a check-in counts. The day was decided by
-- submit_check_in; this only decides when the picture appears. A sweeper that
-- never runs costs nobody a rupee — which is the same contract the fine
-- charger has with the CRON.
--
-- Unconfigured is a silent no-op, exactly like cron_heartbeat: local dev and
-- CI have no function URL, and that must not raise.
-- ============================================================================

alter table public.anti_cheat_config
  add column if not exists watermark_function_url text,
  add column if not exists watermark_service_key  text;

comment on column public.anti_cheat_config.watermark_service_key is
  'Service-role key the sweeper presents to the Edge Function. Service role only — anti_cheat_config is granted to nobody.';

create or replace function public.process_check_in_images(p_limit integer default 20)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_cfg     public.anti_cheat_config%rowtype;
  r         record;
  v_queued  integer := 0;
  v_pending integer;
begin
  select * into v_cfg from public.anti_cheat_config where id;

  select count(*) into v_pending
    from public.check_ins where image_status = 'pending';

  if v_cfg.watermark_function_url is null then
    -- Nothing configured: say so honestly rather than reporting success.
    return jsonb_build_object(
      'ok', true, 'configured', false, 'queued', 0, 'pending', v_pending
    );
  end if;

  for r in select * from public.pending_check_in_images(p_limit) loop
    begin
      perform net.http_post(
        url := v_cfg.watermark_function_url,
        headers := jsonb_build_object(
          'Content-Type', 'application/json',
          'Authorization', 'Bearer ' || coalesce(v_cfg.watermark_service_key, '')
        ),
        body := jsonb_build_object('check_in_id', r.check_in_id),
        timeout_milliseconds := 15000
      );
      v_queued := v_queued + 1;
    exception when others then
      -- One bad row must not stop the sweep; the attempt counter in
      -- fail_check_in_image is what eventually gives up.
      perform public.fail_check_in_image(r.check_in_id, 'sweeper: ' || sqlerrm);
    end;
  end loop;

  return jsonb_build_object(
    'ok', true, 'configured', true, 'queued', v_queued, 'pending', v_pending
  );
end;
$$;

revoke execute on function public.process_check_in_images(integer)
  from anon, authenticated, public;

-- Every two minutes: often enough that a dropped photo appears while the user
-- is still in the app, rare enough to be invisible.
do $$
begin
  perform cron.unschedule('conqr-watermark-sweeper');
exception when others then null;
end $$;

select cron.schedule(
  'conqr-watermark-sweeper',
  '*/2 * * * *',
  $$select public.process_check_in_images(20);$$
);

-- Registered with the watchdog, but NOT critical: a silent sweeper delays a
-- photo, it does not touch anyone's money.
insert into public.cron_jobs_expected (job_name, every_minutes, grace_minutes, is_critical, enabled, note)
values ('watermark-sweeper', 2, 15, false, true,
        'Retries unstamped check-in photos. A check-in counts without it.')
on conflict (job_name) do update
  set every_minutes = excluded.every_minutes,
      grace_minutes = excluded.grace_minutes,
      is_critical = excluded.is_critical,
      note = excluded.note;
