-- =====================================================================
-- smoke_test.sql  -  checks the rules in 01_schema.sql (optional)
-- =====================================================================
-- Needs 01_schema.sql AND 02_seed_example_cwru_universal.sql loaded first.
-- Everything runs as ONE block and finishes by raising an error whose message
-- is the report ("TEST RESULT: 71 passed, 0 failed"). The error is deliberate:
-- it rolls back every change, so nothing is left behind (your real admin
-- password and settings are untouched). The test fakes the clock
-- (mealswipe.fake_now) to check cooldowns, midnight/weekly resets and hours.
-- NOTE: it uses the example CWRU categories/limits, so it assumes those.
-- =====================================================================

do $$
declare
  s jsonb; r jsonb; cj jsonb; ad jsonb; tok text; pw text := 'test-password-1';
  v_subway int; v_starbucks int; v_jolly int; v_road int; v_brb int; v_knight int; v_med int;
  v_cat_portable int; v_cat_scholar int; v_cat_grab int;
  req_dave bigint; req_sam bigint; req_a bigint; req_b bigint; req_z bigint; req_mia bigint; req_c bigint;
  sec_c uuid; sec_a uuid; sec_b uuid; sec_z uuid; sec_dave uuid; sec_sam uuid;
  swipe_id bigint; i int; ok boolean; ok2 boolean;
  v_acc jsonb := '[]'::jsonb; v_pass int; v_fail int; v_report text;
begin
  select id into v_subway    from mealswipe.locations where name = 'Subway';
  select id into v_starbucks from mealswipe.locations where name = 'BRB Starbucks';
  select id into v_jolly     from mealswipe.locations where name = 'Jolly Scholar';
  select id into v_road      from mealswipe.locations where name = 'Road Scholar';
  select id into v_brb       from mealswipe.locations where name = 'BRB Café';
  select id into v_knight    from mealswipe.locations where name = 'Knight Bytes';
  select id into v_med       from mealswipe.locations where name = 'Med23';
  select id into v_cat_portable from mealswipe.categories where slug = 'portable';
  select id into v_cat_scholar  from mealswipe.categories where slug = 'scholar';
  select id into v_cat_grab     from mealswipe.categories where slug = 'grab-and-go';

  -- Start from a clean slate. Your real data is only hidden inside this test's
  -- transaction; the final "error" rolls everything back, so nothing is lost.
  delete from mealswipe.receipts where true;
  delete from mealswipe.guest_requests where true;
  delete from mealswipe.requests where true;
  delete from mealswipe.swipes where true;
  delete from mealswipe.guest_swipes where true;
  delete from mealswipe.sold_out where true;
  delete from mealswipe.people where true;
  update mealswipe.config set cooldown_seconds = 900, cooldown_buffer_seconds = 30, request_expiry_minutes = 45,
         max_pending_per_person = 2, max_pending_total = 25, guest_swipes_total = 7, timezone = 'America/New_York',
         week_start_dow = 0, reset_offset_minutes = 1, site_closed = false, guest_request_hours = 4 where id;
  delete from mealswipe.location_hours where true;
  update mealswipe.locations set closed_until = null where true;
  update mealswipe.config set guest_period_start = '2026-08-01 00:00-04';
  perform mealswipe.set_admin_password(pw);

  -- ---------- 1. fresh state, Wed Dec 16 2026 12:00 EST ----------
  perform set_config('mealswipe.fake_now', '2026-12-16 12:00:00-05', true);
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('fresh: 5 categories', jsonb_array_length(s->'categories') = 5));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('fresh: no cooldown', (s->'cooldown'->>'active')::boolean = false));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('fresh: week starts Sun 12:01am', (s->'periods'->>'week_start')::timestamptz = '2026-12-13 00:01-05'::timestamptz, s->'periods'->>'week_start'));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('fresh: day starts 12:01am', (s->'periods'->>'day_start')::timestamptz = '2026-12-16 00:01-05'::timestamptz));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('fresh: guest 7 remaining', (s->'guest'->>'remaining')::int = 7));
  -- ---------- 2. permissions ----------
  execute 'set local role anon';
  ok := false; ok2 := false;
  begin perform count(*) from mealswipe.swipes; exception when insufficient_privilege then ok := true; end;
  begin perform mealswipe.build_state(now(), true); exception when insufficient_privilege then ok2 := true; end;
  r := public.get_public_state();
  execute 'reset role';
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('anon cannot read tables', ok));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('anon cannot call internal functions', ok2));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('anon can call public API', (r->>'ok')::boolean));
  -- ---------- 3. login ----------
  r := public.admin_login('wrong');
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('login: wrong password rejected', r->>'reason' = 'bad_password'));
  r := public.admin_login(pw);
  tok := r->>'token';
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('login: correct password gives token', (r->>'ok')::boolean and length(tok) = 64));
  r := public.admin_approve_request('bogus-token', 1);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('admin call without token rejected', r->>'reason' = 'unauthorized'));
  -- ---------- 4. request -> approve, anonymity ----------
  r := public.submit_request('Dave', v_subway, true, 'turkey please');
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('submit ok', (r->>'ok')::boolean, r::text));
  req_dave := (r->>'request_id')::bigint; sec_dave := (r->>'cancel_secret')::uuid;
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('submit: available immediately', (r->>'can_approve_at')::timestamptz = '2026-12-16 12:00-05'::timestamptz));
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('public pending masks anonymous name', s->'pending'->0->>'person' = 'Someone', s->'pending'->>0));
  ad := public.admin_get_state(tok);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('admin pending shows real name + note', ad->'pending'->0->>'person' = 'Dave' and ad->'pending'->0->>'note' = 'turkey please'));
  r := public.admin_approve_request(tok, req_dave);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('approve ok', (r->>'ok')::boolean, r::text));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('cooldown ends in 15m30s', (r->>'cooldown_ends_at')::timestamptz = '2026-12-16 12:15:30-05'::timestamptz, r->>'cooldown_ends_at'));
  s := public.get_public_state();
  select c into cj from jsonb_array_elements(s->'categories') c where c->>'name' = 'Portable';
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('portable used 1/2 today', (cj->>'daily_used')::int = 1 and (cj->>'daily_remaining')::int = 1, cj::text));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('portable status cooldown', cj->>'status' = 'cooldown'));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('public log hides anonymous name', position('Dave' in s::text) = 0));
  ad := public.admin_get_state(tok);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('admin log shows real name', ad->'log'->0->>'person' = 'Dave'));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('public state leaks no secrets', position((select ntfy_topic from mealswipe.config) in s::text) = 0 and position('password' in s::text) = 0));
  -- ---------- 5. queue during cooldown ----------
  r := public.submit_request('Sam', v_starbucks, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('queued during cooldown', (r->>'ok')::boolean and (r->>'can_approve_at')::timestamptz = '2026-12-16 12:15:30-05'::timestamptz, r::text));
  req_sam := (r->>'request_id')::bigint; sec_sam := (r->>'cancel_secret')::uuid;
  r := public.admin_approve_request(tok, req_sam);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('cannot approve before cooldown ends', r->>'reason' = 'not_available_yet', r::text));
  perform set_config('mealswipe.fake_now', '2026-12-16 12:16:00-05', true);
  r := public.admin_approve_request(tok, req_sam);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('approve after cooldown ends', (r->>'ok')::boolean, r::text));
  r := public.request_status(req_sam, sec_sam);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('requester sees approved', r->>'status' = 'approved', r::text));
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('public log shows non-anonymous name', position('Sam' in s::text) > 0));
  -- ---------- 6. daily limit ----------
  perform set_config('mealswipe.fake_now', '2026-12-16 12:20:00-05', true);
  r := public.admin_log_swipe(tok, null, v_med, null, null, 'my own lunch', false);   -- host swipe, no cooldown
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('manual host swipe ok', (r->>'ok')::boolean, r::text));
  perform set_config('mealswipe.fake_now', '2026-12-16 12:40:00-05', true);
  r := public.submit_request('Eve', v_subway, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('daily limit rejects (resets too far away)', r->>'reason' = 'daily_limit', r::text));
  -- ---------- 7. pending request is cut when it becomes impossible ----------
  perform set_config('mealswipe.fake_now', '2026-12-16 13:00:00-05', true);
  r := public.admin_log_swipe(tok, v_cat_scholar, null, null, null, null, false);        -- scholar 1/2 used, weekly
  r := public.submit_request('Ann', v_jolly, false, null);
  req_a := (r->>'request_id')::bigint; sec_a := (r->>'cancel_secret')::uuid;
  r := public.submit_request('Bob', v_road, false, null);
  req_b := (r->>'request_id')::bigint; sec_b := (r->>'cancel_secret')::uuid;
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('two scholar requests pending', (select count(*) from mealswipe.requests where status = 'pending') = 2));
  r := public.admin_approve_request(tok, req_a);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('approve Ann', (r->>'ok')::boolean, r::text));
  r := public.request_status(req_b, sec_b);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Bob auto-cut (weekly scholar limit hit)', r->>'status' = 'expired' and r->>'status_reason' = 'no_longer_possible', r::text));
  r := public.submit_request('Cy', v_jolly, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('weekly limit rejects', r->>'reason' = 'weekly_limit', r::text));
  -- ---------- 8. auto-expiry ----------
  r := public.submit_request('Zed', v_brb, false, null);              -- convenience; cooldown from Ann until 13:15:30
  req_z := (r->>'request_id')::bigint; sec_z := (r->>'cancel_secret')::uuid;
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Zed queued behind cooldown', (r->>'ok')::boolean and (r->>'can_approve_at')::timestamptz = '2026-12-16 13:15:30-05'::timestamptz, r::text));
  perform set_config('mealswipe.fake_now', '2026-12-16 13:44:00-05', true);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('still pending at 44 min', (public.request_status(req_z, sec_z)->>'status') = 'pending'));
  perform set_config('mealswipe.fake_now', '2026-12-16 13:46:00-05', true);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('expired after 45 min', (public.request_status(req_z, sec_z)->>'status') = 'expired'));
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('expired request leaves queue', jsonb_array_length(s->'pending') = 0));
  -- ---------- 9. midnight edge (daily reset at 12:01 AM) ----------
  perform set_config('mealswipe.fake_now', '2026-12-16 23:10:00-05', true);
  r := public.submit_request('Mia', v_subway, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('23:10 rejected (reset is 51 min away)', r->>'reason' = 'daily_limit', r::text));
  perform set_config('mealswipe.fake_now', '2026-12-16 23:50:00-05', true);
  r := public.submit_request('Mia', v_subway, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('23:50 queued until 12:01 AM', (r->>'ok')::boolean and (r->>'can_approve_at')::timestamptz = '2026-12-17 00:01-05'::timestamptz, r::text));
  req_mia := (r->>'request_id')::bigint;
  r := public.admin_approve_request(tok, req_mia);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('cannot approve before midnight reset', r->>'reason' = 'not_available_yet', r::text));
  perform set_config('mealswipe.fake_now', '2026-12-17 00:02:00-05', true);
  r := public.admin_approve_request(tok, req_mia);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('approve after reset', (r->>'ok')::boolean, r::text));
  s := public.get_public_state();
  select c into cj from jsonb_array_elements(s->'categories') c where c->>'name' = 'Portable';
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('new day: portable daily 1 used, weekly 3 used', (cj->>'daily_used')::int = 1 and (cj->>'weekly_used')::int = 3, cj::text));
  -- ---------- 10. week boundary (Sun 12:01 AM) ----------
  perform set_config('mealswipe.fake_now', '2026-12-20 00:00:30-05', true);
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Sun 12:00:30 still old week', (s->'periods'->>'week_start')::timestamptz = '2026-12-13 00:01-05'::timestamptz));
  perform set_config('mealswipe.fake_now', '2026-12-20 00:01:30-05', true);
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Sun 12:01:30 new week', (s->'periods'->>'week_start')::timestamptz = '2026-12-20 00:01-05'::timestamptz));
  select c into cj from jsonb_array_elements(s->'categories') c where c->>'name' = 'Scholar';
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('scholar weekly reset', (cj->>'weekly_used')::int = 0 and cj->>'status' = 'available', cj::text));
  -- ---------- 11. opening hours ----------
  insert into mealswipe.location_hours (location_id, dow, opens, closes) values (v_subway, 1, '11:00', '21:00');          -- Mon only
  insert into mealswipe.location_hours (location_id, dow, opens, closes) values (v_knight, 3, '18:00', '02:00');          -- Wed night, into Thu
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Subway open Mon 12:00', mealswipe.loc_open_at(v_subway, '2026-12-21 12:00-05', mealswipe.get_cfg())));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Subway closed Mon 22:00', not mealswipe.loc_open_at(v_subway, '2026-12-21 22:00-05', mealswipe.get_cfg())));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Subway closed Tue (no hours)', not mealswipe.loc_open_at(v_subway, '2026-12-22 12:00-05', mealswipe.get_cfg())));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Knight Bytes open Wed 23:00', mealswipe.loc_open_at(v_knight, '2026-12-23 23:00-05', mealswipe.get_cfg())));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Knight Bytes open Thu 01:00 (overnight)', mealswipe.loc_open_at(v_knight, '2026-12-24 01:00-05', mealswipe.get_cfg())));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('Knight Bytes closed Thu 02:30', not mealswipe.loc_open_at(v_knight, '2026-12-24 02:30-05', mealswipe.get_cfg())));
  perform set_config('mealswipe.fake_now', '2026-12-21 22:00:00-05', true);
  r := public.submit_request('Hal', v_subway, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('closed location rejected', r->>'reason' = 'closed', r::text));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('closed message names the day', r->>'message' like '%Mon 11:00 AM%', r->>'message'));
  perform set_config('mealswipe.fake_now', '2026-12-21 10:30:00-05', true);
  r := public.submit_request('Hal', v_subway, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('opens in 30 min: queued until 11:00', (r->>'ok')::boolean and (r->>'can_approve_at')::timestamptz = '2026-12-21 11:00-05'::timestamptz, r::text));
  perform set_config('mealswipe.fake_now', '2026-12-21 10:30:00-05', true);
  r := public.admin_set_location_closed(tok, v_subway, '2026-12-21 13:00-05');
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('closed override cuts the queued request', jsonb_array_length(s->'pending') = 0));
  -- ---------- 12. undo / restore ----------
  perform set_config('mealswipe.fake_now', '2026-12-22 12:00:00-05', true);
  r := public.admin_log_swipe(tok, v_cat_grab, null, null, null, null, true);
  swipe_id := (r->>'swipe_id')::bigint;
  s := public.get_public_state();
  select c into cj from jsonb_array_elements(s->'categories') c where c->>'name' = 'Grab & Go';
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('logged: used 1 and cooldown on', (cj->>'daily_used')::int = 1 and (s->'cooldown'->>'active')::boolean));
  r := public.admin_void_swipe(tok, swipe_id, 'oops', false);
  s := public.get_public_state();
  select c into cj from jsonb_array_elements(s->'categories') c where c->>'name' = 'Grab & Go';
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('undo: used 0 and cooldown off', (cj->>'daily_used')::int = 0 and not (s->'cooldown'->>'active')::boolean));
  r := public.admin_void_swipe(tok, swipe_id, null, true);
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('restore brings cooldown back', (s->'cooldown'->>'active')::boolean));
  -- ---------- 13. guest swipes ----------
  r := public.admin_log_guest_swipe(tok, 'Alex', 'Leutner dinner');
  r := public.admin_log_guest_swipe(tok, null, null);
  s := public.get_public_state(); ad := public.admin_get_state(tok);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('guest: 5 of 7 remaining', (s->'guest'->>'remaining')::int = 5 and (s->'guest'->>'used')::int = 2, s->>'guest'));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('guest name hidden from public', position('Alex' in s::text) = 0));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('guest name visible to admin', position('Alex' in ad::text) > 0));
  -- ---------- 14. cancel + caps + names ----------
  perform set_config('mealswipe.fake_now', '2026-12-23 12:00:00-05', true);
  r := public.submit_request('Cat', v_med, false, null);
  req_c := (r->>'request_id')::bigint; sec_c := (r->>'cancel_secret')::uuid;
  r := public.cancel_request(req_c, gen_random_uuid());
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('cancel with wrong secret fails', r->>'reason' = 'not_pending'));
  r := public.cancel_request(req_c, sec_c);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('cancel with right secret works', (r->>'ok')::boolean));
  r := public.submit_request('Dee', v_med, false, null);
  r := public.submit_request('dee ', v_med, false, null);
  r := public.submit_request('  DEE', v_med, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('per-person cap (case-insensitive name)', r->>'reason' = 'too_many_pending', r::text));
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('same person merged', (select count(*) from mealswipe.people where name_key = 'dee') = 1));
  r := public.submit_request('   ', v_med);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('blank name rejected', r->>'reason' = 'bad_name'));
  r := public.submit_request(repeat('x', 31), v_med);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('long name rejected', r->>'reason' = 'bad_name'));
  -- ---------- 15. settings + password lockout ----------
  r := public.admin_update_config(tok, '{"cooldown_seconds": 600}'::jsonb);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('config update ok', (r->>'ok')::boolean and (select cooldown_seconds from mealswipe.config) = 600, r::text));
  r := public.admin_update_config(tok, '{"timezone": "Mars/Olympus"}'::jsonb);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('bad timezone rejected', r->>'reason' = 'invalid', r::text));
  for i in 1..5 loop r := public.admin_login('nope'); end loop;
  r := public.admin_login(pw);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('5 bad passwords lock logins', r->>'reason' = 'locked', r::text));
  perform set_config('mealswipe.fake_now', '2026-12-23 12:11:00-05', true);
  r := public.admin_login(pw);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('lockout ends after 10 minutes', (r->>'ok')::boolean, r::text));


  -- ---------- 16. receipts ----------
  perform set_config('mealswipe.fake_now', '2026-12-28 12:00:00-05', true);
  r := public.admin_login(pw); tok := r->>'token';
  r := public.submit_request('Rae', v_subway, true, null);
  req_c := (r->>'request_id')::bigint; sec_c := (r->>'cancel_secret')::uuid;
  r := public.admin_attach_receipt(tok, req_c, 'data:image/jpeg;base64,AAAA');
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('receipt refused before approval', r->>'reason' = 'not_approved', r::text));
  r := public.admin_approve_request(tok, req_c);
  r := public.admin_attach_receipt(tok, req_c, 'not an image');
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('non-image receipt refused', r->>'reason' = 'bad_image', r::text));
  r := public.admin_attach_receipt(tok, req_c, 'data:image/jpeg;base64,AAAA');
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('receipt attached', (r->>'ok')::boolean, r::text));
  r := public.request_status(req_c, sec_c);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('requester told a receipt exists', (r->>'has_receipt')::boolean, r::text));
  r := public.get_receipt(req_c, sec_c);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('requester can fetch receipt', r->>'image' = 'data:image/jpeg;base64,AAAA', r::text));
  r := public.get_receipt(req_c, gen_random_uuid());
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('wrong secret gets no receipt', r->>'reason' = 'not_found', r::text));
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('receipt not in public state', position('base64' in s::text) = 0));
  perform set_config('mealswipe.fake_now', '2026-12-29 12:30:00-05', true);
  s := public.get_public_state();
  r := public.get_receipt(req_c, sec_c);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('receipt deleted after 24h', r->>'reason' = 'not_found', r::text));

  -- ---------- 17. sold out ----------
  r := public.admin_set_sold_out(tok, v_subway, 'option', 'Tomatoes', true);
  r := public.admin_set_sold_out(tok, v_subway, 'item', '12 Inch Sub Meal', true);
  update mealswipe.locations set menu = '{"categories":[]}'::jsonb where id = v_subway;
  r := public.get_menus();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('sold-out marks reach the menu',
        r->(v_subway::text)->'sold_out'->'options' ? 'Tomatoes' and r->(v_subway::text)->'sold_out'->'items' ? '12 Inch Sub Meal', r::text));
  r := public.admin_set_sold_out(tok, v_subway, 'option', 'Tomatoes', false);
  r := public.get_menus();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('sold-out mark can be cleared', not (r->(v_subway::text)->'sold_out'->'options' ? 'Tomatoes'), r::text));

  -- ---------- 18. off until reopened ----------
  r := public.admin_set_location_closed(tok, v_med, 'infinity');
  s := public.get_public_state();
  select l into cj from jsonb_array_elements(s->'categories') c, jsonb_array_elements(c->'locations') l where l->>'name' = 'Med23';
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('switched-off location closed, no bogus next time',
        cj->>'status' = 'closed' and cj->'next_available_at' = 'null'::jsonb and not (cj->>'requestable')::boolean, cj::text));
  r := public.submit_request('Ike', v_med, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('switched-off location rejects requests', r->>'reason' = 'closed', r::text));

  -- ---------- 19. guest swipe requests ----------
  r := public.submit_guest_request('Lu', false, 'dinner at 6?');
  req_a := (r->>'request_id')::bigint; sec_a := (r->>'cancel_secret')::uuid;
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('guest request sent', (r->>'ok')::boolean, r::text));
  r := public.submit_guest_request('lu', false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('one pending guest request per person', r->>'reason' = 'too_many_pending', r::text));
  ad := public.admin_get_state(tok);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('host sees guest request', ad->'admin'->'guest_requests'->0->>'person' = 'Lu'));
  i := (public.get_public_state()->'guest'->>'used')::int;
  r := public.admin_resolve_guest_request(tok, req_a, true, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('accepting logs a guest swipe',
        (r->>'ok')::boolean and (public.get_public_state()->'guest'->>'used')::int = i + 1, r::text));
  r := public.guest_request_status(req_a, sec_a);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('friend sees accepted', r->>'status' = 'accepted', r::text));
  update mealswipe.config set guest_swipes_total = 0 where id;
  r := public.submit_guest_request('Mo', false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('no guest requests when none left', r->>'reason' = 'no_guest_swipes', r::text));

  -- ---------- 20. closed switch ----------
  update mealswipe.config set guest_swipes_total = 7 where id;
  r := public.admin_update_config(tok, '{"site_closed": true, "closed_message": "Back after finals"}'::jsonb);
  s := public.get_public_state();
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('closed switch shows on public page',
        (s->>'site_closed')::boolean and s->>'closed_message' = 'Back after finals', r::text));
  r := public.submit_request('Nia', v_subway, false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('closed site rejects swipe requests', r->>'reason' = 'site_closed', r::text));
  r := public.submit_guest_request('Nia', false, null);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('closed site rejects guest requests', r->>'reason' = 'site_closed', r::text));
  r := public.admin_update_config(tok, '{"site_closed": false}'::jsonb);
  v_acc := v_acc || jsonb_build_array(jsonb_build_array('reopening works', not (public.get_public_state()->>'site_closed')::boolean));

  select count(*) filter (where e->>1 = 'true'), count(*) filter (where e->>1 is distinct from 'true')
    into v_pass, v_fail from jsonb_array_elements(v_acc) e;
  select string_agg('  FAILED: ' || (e->>0) || coalesce('  ->  ' || (e->>2), ''), E'\n')
    into v_report from jsonb_array_elements(v_acc) e where e->>1 is distinct from 'true';

  -- Raising an error is deliberate: it rolls back every change the test made.
  raise exception E'TEST RESULT: % passed, % failed. (This "error" is the report; nothing was saved.)%',
    v_pass, v_fail, coalesce(E'\n' || v_report, '');
end $$;
