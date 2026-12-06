


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE EXTENSION IF NOT EXISTS "pg_cron" WITH SCHEMA "pg_catalog";






COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_net" WITH SCHEMA "public";






CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE OR REPLACE FUNCTION "public"."activate_vip"("p_user_id" "uuid", "p_plan" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_interval interval;
begin
  v_interval := case p_plan when 'yearly' then interval '1 year' else interval '1 month' end;
  update users
  set is_vip = true,
      vip_plan = p_plan,
      vip_expires_at = greatest(coalesce(vip_expires_at, now()), now()) + v_interval
  where id = p_user_id;
end;
$$;


ALTER FUNCTION "public"."activate_vip"("p_user_id" "uuid", "p_plan" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."can_create_channel"("p_user_id" "uuid") RETURNS boolean
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_count int;
  v_is_vip boolean;
begin
  select count(*) into v_count from channels where owner_id = p_user_id;
  select coalesce(is_vip, false) into v_is_vip from users where id = p_user_id;

  if v_is_vip then
    return true; -- no cap for VIP, change to `return v_count < N` if you want one
  end if;

  return v_count < 2;
end;
$$;


ALTER FUNCTION "public"."can_create_channel"("p_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."channel_follow_count_sync"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  if TG_OP = 'INSERT' then
    update channels set follower_count = follower_count + 1 where id = new.channel_id;
  elsif TG_OP = 'DELETE' then
    update channels set follower_count = greatest(follower_count - 1, 0) where id = old.channel_id;
  end if;
  return null;
end;
$$;


ALTER FUNCTION "public"."channel_follow_count_sync"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."channel_like_count_sync"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if TG_OP = 'INSERT' then
    update channel_posts set like_count = like_count + 1 where id = new.post_id;
  elsif TG_OP = 'DELETE' then
    update channel_posts set like_count = greatest(like_count - 1, 0) where id = old.post_id;
  end if;
  return null;
end;
$$;


ALTER FUNCTION "public"."channel_like_count_sync"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."channel_post_count_sync"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  if TG_OP = 'INSERT' then
    update channels set post_count = post_count + 1 where id = new.channel_id;
  elsif TG_OP = 'DELETE' then
    update channels set post_count = greatest(post_count - 1, 0) where id = old.channel_id;
  end if;
  return null;
end;
$$;


ALTER FUNCTION "public"."channel_post_count_sync"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."channel_tip_apply"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
begin
  update channel_posts set tip_total_dg = tip_total_dg + new.amount_dg where id = new.post_id;

  update users set wallet_balance_dg = wallet_balance_dg - new.amount_dg where id = new.from_user_id;
  update users set wallet_balance_dg = wallet_balance_dg + (new.amount_dg - new.platform_cut_dg) where id = new.to_user_id;

  return new;
end;
$$;


ALTER FUNCTION "public"."channel_tip_apply"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."check_login_lock"("p_email" "text") RETURNS TABLE("locked" boolean, "locked_until" timestamp with time zone, "attempts_remaining" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_email text := lower(p_email);
  v_row login_attempts%rowtype;
  v_max int := 5;
begin
  select * into v_row from login_attempts where email = v_email;

  if not found then
    return query select false, null::timestamptz, v_max;
    return;
  end if;

  if v_row.locked_until is not null and v_row.locked_until > now() then
    return query select true, v_row.locked_until, 0;
    return;
  end if;

  return query select false, null::timestamptz, greatest(0, v_max - v_row.attempt_count);
end;
$$;


ALTER FUNCTION "public"."check_login_lock"("p_email" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."claim_pack_unlock"("p_session" "uuid") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_uid uuid := auth.uid(); s record; v_recent int;
begin
  if v_uid is null then raise exception 'not signed in'; end if;
  if exists (select 1 from ad_blocks where user_id = v_uid and blocked_until > now()) then
    return 'flagged';
  end if;
  select * into s from ad_sessions where id = p_session and user_id = v_uid for update;
  if not found or s.used or now() - s.started_at > interval '15 minutes' then
    return 'invalid';
  end if;
  if now() - s.started_at < interval '10 seconds' then
    insert into abuse_log (user_id, event, detail) values (v_uid, 'too_fast', s.pack_id);
    return 'too_fast';
  end if;
  select count(*) into v_recent from ad_sessions
   where user_id = v_uid and used and started_at > now() - interval '1 hour';
  if v_recent >= 8 then
    perform public.flag_account(v_uid, 'too many unlocks in 1 hour');
    return 'flagged';
  end if;
  update ad_sessions set used = true where id = s.id;
  perform public.grant_pack_from_ad(v_uid, s.pack_id, 'session:' || s.id::text);
  return 'ok';
end $$;


ALTER FUNCTION "public"."claim_pack_unlock"("p_session" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."clear_login_lock"("p_email" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  delete from login_attempts where email = lower(p_email);
end;
$$;


ALTER FUNCTION "public"."clear_login_lock"("p_email" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."complete_topup"("p_payment_reference" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_user_id uuid;
  v_amount_dg integer;
  v_status text;
begin
  -- Lock the topup row so two webhook retries can't double-credit.
  select user_id, amount_dg, status
    into v_user_id, v_amount_dg, v_status
  from topups
  where payment_reference = p_payment_reference
  for update;

  if not found then
    raise exception 'No topup found for reference %', p_payment_reference;
  end if;

  if v_status = 'completed' then
    -- Already processed (webhook retried) — do nothing, no error.
    return;
  end if;

  update topups
    set status = 'completed'
  where payment_reference = p_payment_reference;

  update wallets
    set balance = balance + v_amount_dg,
        updated_at = now()
  where user_id = v_user_id;
end;
$$;


ALTER FUNCTION "public"."complete_topup"("p_payment_reference" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_wallet_for_new_user"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  begin
    insert into wallets (user_id, balance) values (new.id, 0)
    on conflict (user_id) do nothing;
  exception when others then
    raise warning 'create_wallet_for_new_user failed for user %: %', new.id, sqlerrm;
  end;
  return new;
end;
$$;


ALTER FUNCTION "public"."create_wallet_for_new_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."expire_channel_subscription"("p_user_id" "uuid", "p_channel_id" "uuid") RETURNS "void"
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  update channel_subscriptions
  set status = 'expired'
  where channel_id = p_channel_id
    and user_id = p_user_id
    and status = 'active'
    and expires_at <= now();
$$;


ALTER FUNCTION "public"."expire_channel_subscription"("p_user_id" "uuid", "p_channel_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."flag_account"("p_user" "uuid", "p_reason" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  insert into ad_blocks (user_id, blocked_until, reason)
  values (p_user, now() + interval '24 hours', p_reason)
  on conflict (user_id) do update set blocked_until = excluded.blocked_until, reason = excluded.reason;

  insert into abuse_log (user_id, event, detail) values (p_user, 'flagged', p_reason);

  if not exists (select 1 from jamb_messages
                 where sender_id = '00000000-0000-0000-0000-00000000d9a5'
                   and receiver_id = p_user and created_at > now() - interval '24 hours') then
    insert into jamb_messages (sender_id, receiver_id, content) values (
      '00000000-0000-0000-0000-00000000d9a5', p_user,
      'Notice: this looks like an unofficial copy of DGV Scholar. Your account may be banned. ' ||
      'To keep your account, delete this app and install the original DGV Scholar from: ' ||
      'https://dgreatversegamedev.github.io/Nightfall-releases/');
  end if;
end $$;


ALTER FUNCTION "public"."flag_account"("p_user" "uuid", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_pack_content"("p_pack_id" "text") RETURNS TABLE("id" "text", "title" "text", "subject" "text", "topic" "text", "kind" "text", "description" "text", "questions" "jsonb", "pdf_url" "text", "expires_at" timestamp with time zone)
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'not signed in'; end if;
  if exists (select 1 from ad_blocks b where b.user_id = v_uid and b.blocked_until > now()) then
    raise exception 'account_flagged';
  end if;
  return query
    select p.id, p.title, p.subject, p.topic, p.kind, p.description, p.questions, p.pdf_url, u.expires_at
    from public.jamb_packs p
    join public.jamb_unlocks u on u.pack_id = p.id and u.user_id = v_uid
    where p.id = p_pack_id and p.active
      and (u.expires_at is null or u.expires_at > now());
end $$;


ALTER FUNCTION "public"."get_pack_content"("p_pack_id" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."grant_pack_from_ad"("p_user" "uuid", "p_pack" "text", "p_oid" "text") RETURNS timestamp with time zone
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_days int; v_exp timestamptz;
begin
  select unlock_days into v_days from public.jamb_packs where id = p_pack and active;
  if not found then raise exception 'pack not available'; end if;
  insert into public.ad_grants(oid, user_id, pack_id) values (p_oid, p_user, p_pack);  -- duplicate oid raises
  v_exp := case when v_days is null then null else now() + make_interval(days => v_days) end;
  insert into public.jamb_unlocks(user_id, pack_id, unlocked_at, expires_at)
  values (p_user, p_pack, now(), v_exp)
  on conflict (user_id, pack_id) do update set unlocked_at = now(), expires_at = excluded.expires_at;
  return v_exp;
end $$;


ALTER FUNCTION "public"."grant_pack_from_ad"("p_user" "uuid", "p_pack" "text", "p_oid" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_channel_follow_count"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if (tg_op = 'INSERT') then
    update channels
      set follower_count = coalesce(follower_count, 0) + 1
      where id = new.channel_id;
    return new;
  elsif (tg_op = 'DELETE') then
    update channels
      set follower_count = greatest(coalesce(follower_count, 0) - 1, 0)
      where id = old.channel_id;
    return old;
  end if;
  return null;
end;
$$;


ALTER FUNCTION "public"."handle_channel_follow_count"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_channel_post_comment_count"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if (tg_op = 'INSERT') then
    update channel_posts
      set comment_count = coalesce(comment_count, 0) + 1
      where id = new.post_id;
    return new;
  elsif (tg_op = 'DELETE') then
    update channel_posts
      set comment_count = greatest(coalesce(comment_count, 0) - 1, 0)
      where id = old.post_id;
    return old;
  end if;
  return null;
end;
$$;


ALTER FUNCTION "public"."handle_channel_post_comment_count"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_channel_post_like_count"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if (tg_op = 'INSERT') then
    update channel_posts
      set like_count = coalesce(like_count, 0) + 1
      where id = new.post_id;
    return new;
  elsif (tg_op = 'DELETE') then
    update channel_posts
      set like_count = greatest(coalesce(like_count, 0) - 1, 0)
      where id = old.post_id;
    return old;
  end if;
  return null;
end;
$$;


ALTER FUNCTION "public"."handle_channel_post_like_count"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_group_admin"("p_group_id" "uuid", "p_user_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select exists (
    select 1 from public.group_members
    where group_id = p_group_id and user_id = p_user_id and is_admin = true
  );
$$;


ALTER FUNCTION "public"."is_group_admin"("p_group_id" "uuid", "p_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_group_member"("p_group_id" "uuid", "p_user_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select exists (
    select 1 from public.group_members
    where group_id = p_group_id and user_id = p_user_id
  );
$$;


ALTER FUNCTION "public"."is_group_member"("p_group_id" "uuid", "p_user_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jamb_add_default_bot"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare b uuid;
begin
  select bot_id into b from public.jamb_bot_config where id = 1;
  if b is null or new.id in (b, '00000000-0000-0000-0000-00000000d9a5') then
    return new;
  end if;
  if not exists (
    select 1 from public.jamb_friendships
     where (requester_id = b and addressee_id = new.id)
        or (requester_id = new.id and addressee_id = b)
  ) then
    insert into public.jamb_friendships (requester_id, addressee_id, status)
    values (b, new.id, 'accepted');
  end if;
  return new;
end
$$;


ALTER FUNCTION "public"."jamb_add_default_bot"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jamb_are_friends"("a" "uuid", "b" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select exists (
    select 1 from public.jamb_friendships
    where status='accepted'
      and ((requester_id=a and addressee_id=b) or (requester_id=b and addressee_id=a))
  );
$$;


ALTER FUNCTION "public"."jamb_are_friends"("a" "uuid", "b" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jamb_bot_tick"() RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  cfg public.jamb_bot_config%rowtype;
  r record;
  p numeric;
  acc numeric;
begin
  select * into cfg from public.jamb_bot_config where id = 1;
  if not found then return; end if;

  -- accept every group test invite straight away
  update public.jamb_group_members
     set status = 'joined', name = 'Test Bot'
   where user_id = cfg.bot_id and status = 'invited';

  -- chance the bot finishes one question during this tick (average thinking time)
  p := least(1, cfg.tick_s::numeric / greatest(1, (cfg.think_min_s + cfg.think_max_s) / 2.0));

  for r in
    select m.group_id, jsonb_array_length(g.qids) as total
      from public.jamb_group_members m
      join public.jamb_groups g on g.id = m.group_id
     where m.user_id = cfg.bot_id
       and m.status = 'joined'
       and m.finished = false
       and g.status = 'running'
  loop
    if r.total = 0 then continue; end if;
    if random() > p then continue; end if;

    -- each test gets its own "form of the day" around the base accuracy
    acc := least(0.9, greatest(0.35,
             cfg.accuracy + ((abs(hashtext(r.group_id::text)) % 21) - 10) / 100.0));

    update public.jamb_group_members
       set answered = answered + 1,
           score    = score + (random() < acc)::int,
           finished = (answered + 1 >= r.total)
     where group_id = r.group_id and user_id = cfg.bot_id;
  end loop;
end
$$;


ALTER FUNCTION "public"."jamb_bot_tick"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jamb_in_group"("g" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select exists (select 1 from jamb_group_members where group_id = g and user_id = auth.uid())
$$;


ALTER FUNCTION "public"."jamb_in_group"("g" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jamb_otp_fail"("p_email" "text") RETURNS TABLE("locked" boolean, "locked_until" timestamp with time zone, "attempts_remaining" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r public.jamb_otp_lock%rowtype; e text := lower(trim(p_email));
        f int; lv int; lu timestamptz;
begin
  select * into r from public.jamb_otp_lock where email = e;
  if found and r.locked_until is not null and r.locked_until > now() then
    return query select true, r.locked_until, 0; return;
  end if;
  f := coalesce(r.fails, 0) + 1;
  lv := coalesce(r.level, 0);
  lu := null;
  if f >= 5 then
    lv := lv + 1;
    lu := now() + make_interval(mins => 5 * lv);  -- 5, 10, 15, 20 ... minutes
    f := 0;
  end if;
  insert into public.jamb_otp_lock(email, fails, level, locked_until, updated_at)
  values (e, f, lv, lu, now())
  on conflict (email) do update
    set fails = excluded.fails, level = excluded.level,
        locked_until = excluded.locked_until, updated_at = now();
  if lu is not null then return query select true, lu, 0;
  else return query select false, null::timestamptz, 5 - f; end if;
end $$;


ALTER FUNCTION "public"."jamb_otp_fail"("p_email" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jamb_otp_ok"("p_email" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if lower(coalesce(auth.jwt() ->> 'email','')) = lower(trim(p_email)) then
    delete from public.jamb_otp_lock where email = lower(trim(p_email));
  end if;
end $$;


ALTER FUNCTION "public"."jamb_otp_ok"("p_email" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jamb_otp_status"("p_email" "text") RETURNS TABLE("locked" boolean, "locked_until" timestamp with time zone, "attempts_remaining" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r public.jamb_otp_lock%rowtype; e text := lower(trim(p_email));
begin
  select * into r from public.jamb_otp_lock where email = e;
  if not found then return query select false, null::timestamptz, 5; return; end if;
  if r.locked_until is not null and r.locked_until > now() then
    return query select true, r.locked_until, 0; return;
  end if;
  return query select false, null::timestamptz, greatest(0, 5 - r.fails);
end $$;


ALTER FUNCTION "public"."jamb_otp_status"("p_email" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."jamb_send_request"("code" "text") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare target uuid; me uuid := auth.uid();
begin
  if me is null then return 'not_signed_in'; end if;
  select id into target from public.jamb_profiles where friend_code = upper(trim(code));
  if target is null then return 'not_found'; end if;
  if target = me then return 'self'; end if;
  if exists (select 1 from public.jamb_friendships
             where (requester_id=me and addressee_id=target) or (requester_id=target and addressee_id=me)) then
    return 'exists';
  end if;
  insert into public.jamb_friendships(requester_id, addressee_id) values (me, target);
  return 'sent';
end $$;


ALTER FUNCTION "public"."jamb_send_request"("code" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."list_packs"() RETURNS TABLE("id" "text", "title" "text", "subject" "text", "topic" "text", "kind" "text", "description" "text", "unlock_days" integer, "sort_order" integer, "question_count" integer, "has_pdf" boolean)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select p.id, p.title, p.subject, p.topic, p.kind, p.description,
         p.unlock_days, p.sort_order, p.question_count, (p.pdf_url is not null)
  from public.jamb_packs p where p.active order by p.sort_order;
$$;


ALTER FUNCTION "public"."list_packs"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."my_active_unlocks"() RETURNS TABLE("pack_id" "text", "unlocked_at" timestamp with time zone, "expires_at" timestamp with time zone)
    LANGUAGE "sql" STABLE
    SET "search_path" TO 'public'
    AS $$
  select u.pack_id, u.unlocked_at, u.expires_at
  from public.jamb_unlocks u
  where u.user_id = (select auth.uid())
    and (u.expires_at is null or u.expires_at > now());
$$;


ALTER FUNCTION "public"."my_active_unlocks"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."next_ad_indices"("p_count" integer, "p_total" integer) RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_start integer;
begin
  if p_total is null or p_total <= 0 then
    return 0;
  end if;
  select next_index into v_start from ad_rotation_state where id = true for update;
  update ad_rotation_state set next_index = next_index + p_count where id = true;
  return v_start % p_total;
end;
$$;


ALTER FUNCTION "public"."next_ad_indices"("p_count" integer, "p_total" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."next_zone_ad_indices"("p_count" integer, "p_total" integer) RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_start integer;
begin
  if p_total is null or p_total <= 0 then
    return 0;
  end if;
  select next_index into v_start from ad_rotation_state where id = false for update;
  update ad_rotation_state set next_index = next_index + p_count where id = false;
  return v_start % p_total;
end;
$$;


ALTER FUNCTION "public"."next_zone_ad_indices"("p_count" integer, "p_total" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_new_group_message_push"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  sender_name text;
  group_name text;
  member_id uuid;
begin
  select name into sender_name from users where id = new.sender_id;
  select name into group_name from groups where id = new.group_id;
  for member_id in
    select user_id from group_members where group_id = new.group_id and user_id <> new.sender_id
  loop
    perform net.http_post(
      url := 'https://azmbhcyoubsnvxiyvdro.supabase.co/functions/v1/send-fcm-push',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', 'rrXkrAyKJqFVtXbXb6h-ZzkPfCFJLklaJGG6b8A2h4g'),
      body := jsonb_build_object(
        'user_id', member_id,
        'title', coalesce(group_name, 'New group message'),
        'body', coalesce(sender_name, 'Someone') || ' sent a message',
        'url', '/Dgreatverse/?group=' || new.group_id
      ),
      timeout_milliseconds := 5000
    );
  end loop;
  return new;
end;
$$;


ALTER FUNCTION "public"."notify_new_group_message_push"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."notify_new_private_message_push"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  sender_name text;
begin
  select name into sender_name from users where id = new.sender_id;
  perform net.http_post(
    url := 'https://azmbhcyoubsnvxiyvdro.supabase.co/functions/v1/send-fcm-push',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', 'rrXkrAyKJqFVtXbXb6h-ZzkPfCFJLklaJGG6b8A2h4g'),
    body := jsonb_build_object(
      'user_id', new.receiver_id,
      'title', coalesce(sender_name, 'New message'),
      'body', 'Sent you a message',
      'url', '/Dgreatverse/?chat=' || new.sender_id
    ),
    timeout_milliseconds := 5000
  );
  return new;
end;
$$;


ALTER FUNCTION "public"."notify_new_private_message_push"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."protect_channel_protected_columns"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if auth.role() = 'service_role' then
    return new;
  end if;

  if new.is_verified is distinct from old.is_verified
     or new.maintenance_paid_until is distinct from old.maintenance_paid_until
     or new.is_snoozed is distinct from old.is_snoozed
  then
    raise exception 'protected channel columns can only be changed by a trusted backend function';
  end if;

  return new;
end;
$$;


ALTER FUNCTION "public"."protect_channel_protected_columns"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_login_attempt"("p_email" "text", "p_success" boolean) RETURNS TABLE("locked" boolean, "locked_until" timestamp with time zone, "attempts_remaining" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_email text := lower(p_email);
  v_row login_attempts%rowtype;
  v_max int := 5;
  v_lock_duration interval := interval '1 hour';
  v_new_count int;
  v_new_locked_until timestamptz;
begin
  select * into v_row from login_attempts where email = v_email;

  if p_success then
    delete from login_attempts where email = v_email;
    return query select false, null::timestamptz, v_max;
    return;
  end if;

  if found and v_row.locked_until is not null and v_row.locked_until > now() then
    return query select true, v_row.locked_until, 0;
    return;
  end if;

  if not found or (v_row.locked_until is not null and v_row.locked_until <= now()) then
    v_new_count := 1;
  else
    v_new_count := v_row.attempt_count + 1;
  end if;

  if v_new_count >= v_max then
    v_new_locked_until := now() + v_lock_duration;
  else
    v_new_locked_until := null;
  end if;

  insert into login_attempts (email, attempt_count, locked_until, last_attempt_at)
  values (v_email, v_new_count, v_new_locked_until, now())
  on conflict (email) do update
    set attempt_count = excluded.attempt_count,
        locked_until = excluded.locked_until,
        last_attempt_at = excluded.last_attempt_at;

  if v_new_locked_until is not null then
    return query select true, v_new_locked_until, 0;
  else
    return query select false, null::timestamptz, greatest(0, v_max - v_new_count);
  end if;
end;
$$;


ALTER FUNCTION "public"."record_login_attempt"("p_email" "text", "p_success" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."start_ad_session"("p_pack_id" "text") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_uid uuid := auth.uid(); v_id uuid;
begin
  if v_uid is null then raise exception 'not signed in'; end if;
  if exists (select 1 from ad_blocks where user_id = v_uid and blocked_until > now()) then
    return 'flagged';
  end if;
  if not exists (select 1 from jamb_packs where id = p_pack_id and active) then
    raise exception 'pack not available';
  end if;
  insert into ad_sessions (user_id, pack_id) values (v_uid, p_pack_id) returning id into v_id;
  return v_id::text;
end $$;


ALTER FUNCTION "public"."start_ad_session"("p_pack_id" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."subscribe_to_channel"("p_user_id" "uuid", "p_channel_id" "uuid", "p_plan" "text") RETURNS TABLE("amount_charged_usd" numeric, "expires_at" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_owner_id uuid;
  v_has_subscription boolean;
  v_currency text;
  v_price_monthly numeric;
  v_price_yearly numeric;
  v_price numeric;
  v_price_usd numeric;
  v_ngn_per_usd numeric := 1500; -- must match NGN_PER_USD in index.html
  v_subscriber_balance numeric;
  v_existing_expiry timestamptz;
  v_base timestamptz;
  v_expires timestamptz;
begin
  if p_plan not in ('monthly', 'yearly') then
    raise exception 'plan must be monthly or yearly';
  end if;

  select owner_id, has_subscription, sub_currency, sub_price_monthly_ngn, sub_price_yearly_ngn
    into v_owner_id, v_has_subscription, v_currency, v_price_monthly, v_price_yearly
    from channels where id = p_channel_id for update;

  if v_owner_id is null then raise exception 'channel not found'; end if;
  if not v_has_subscription then raise exception 'this channel does not offer subscriptions'; end if;
  if v_owner_id = p_user_id then raise exception 'you own this channel — no need to subscribe to it'; end if;

  v_price := case when p_plan = 'yearly' then v_price_yearly else v_price_monthly end;
  if v_price is null or v_price <= 0 then
    raise exception 'this channel has no subscription price configured';
  end if;

  v_price_usd := case when v_currency = 'USD' then v_price else round(v_price / v_ngn_per_usd, 2) end;

  select cash_balance_usd into v_subscriber_balance from users where id = p_user_id for update;
  if v_subscriber_balance is null or v_subscriber_balance < v_price_usd then
    raise exception 'insufficient wallet balance';
  end if;

  update users set cash_balance_usd = cash_balance_usd - v_price_usd where id = p_user_id;
  update users set cash_balance_usd = coalesce(cash_balance_usd, 0) + v_price_usd where id = v_owner_id;

  select cs.expires_at into v_existing_expiry
    from channel_subscriptions cs where cs.channel_id = p_channel_id and cs.user_id = p_user_id;

  v_base := case when v_existing_expiry is not null and v_existing_expiry > now() then v_existing_expiry else now() end;
  v_expires := case when p_plan = 'yearly' then v_base + interval '1 year' else v_base + interval '1 month' end;

  insert into channel_subscriptions (channel_id, user_id, plan, price_ngn, currency, amount_charged_usd, started_at, expires_at, status)
  values (p_channel_id, p_user_id, p_plan, v_price, v_currency, v_price_usd, now(), v_expires, 'active')
  on conflict (channel_id, user_id)
  do update set plan = excluded.plan, price_ngn = excluded.price_ngn, currency = excluded.currency,
                amount_charged_usd = excluded.amount_charged_usd, expires_at = excluded.expires_at, status = 'active';

  return query select v_price_usd, v_expires;
end;
$$;


ALTER FUNCTION "public"."subscribe_to_channel"("p_user_id" "uuid", "p_channel_id" "uuid", "p_plan" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."subscribe_to_channel"("p_user_id" "uuid", "p_channel_id" "uuid", "p_plan" "text", "p_auto_renew" boolean DEFAULT NULL::boolean) RETURNS TABLE("amount_charged_usd" numeric, "expires_at" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_owner_id uuid;
  v_has_subscription boolean;
  v_currency text;
  v_price_monthly numeric;
  v_price_yearly numeric;
  v_price numeric;
  v_price_usd numeric;
  v_ngn_per_usd numeric := 1500; -- must match NGN_PER_USD in index.html / both handlers
  v_subscriber_balance numeric;
  v_existing_expiry timestamptz;
  v_base timestamptz;
  v_expires timestamptz;
begin
  if p_plan not in ('monthly', 'yearly') then
    raise exception 'plan must be monthly or yearly';
  end if;

  select owner_id, has_subscription, sub_currency, sub_price_monthly_ngn, sub_price_yearly_ngn
    into v_owner_id, v_has_subscription, v_currency, v_price_monthly, v_price_yearly
    from channels where id = p_channel_id for update;

  if v_owner_id is null then raise exception 'channel not found'; end if;
  if not v_has_subscription then raise exception 'this channel does not offer subscriptions'; end if;
  if v_owner_id = p_user_id then raise exception 'you own this channel — no need to subscribe to it'; end if;

  v_price := case when p_plan = 'yearly' then v_price_yearly else v_price_monthly end;
  if v_price is null or v_price <= 0 then
    raise exception 'this channel has no subscription price configured';
  end if;

  v_price_usd := case when v_currency = 'USD' then v_price else round(v_price / v_ngn_per_usd, 2) end;

  select cash_balance_usd into v_subscriber_balance from users where id = p_user_id for update;
  if v_subscriber_balance is null or v_subscriber_balance < v_price_usd then
    raise exception 'insufficient wallet balance';
  end if;

  update users set cash_balance_usd = cash_balance_usd - v_price_usd where id = p_user_id;
  update users set cash_balance_usd = coalesce(cash_balance_usd, 0) + v_price_usd where id = v_owner_id;

  select cs.expires_at into v_existing_expiry
    from channel_subscriptions cs where cs.channel_id = p_channel_id and cs.user_id = p_user_id;

  v_base := case when v_existing_expiry is not null and v_existing_expiry > now() then v_existing_expiry else now() end;
  v_expires := case when p_plan = 'yearly' then v_base + interval '1 year' else v_base + interval '1 month' end;

  insert into channel_subscriptions (channel_id, user_id, plan, currency, amount_charged_usd, expires_at, status, auto_renew)
  values (p_channel_id, p_user_id, p_plan, v_currency, v_price_usd, v_expires, 'active', coalesce(p_auto_renew, true))
  on conflict (channel_id, user_id)
  do update set plan = excluded.plan, currency = excluded.currency,
                amount_charged_usd = excluded.amount_charged_usd, expires_at = excluded.expires_at,
                status = 'active',
                auto_renew = coalesce(p_auto_renew, channel_subscriptions.auto_renew);

  return query select v_price_usd, v_expires;
end;
$$;


ALTER FUNCTION "public"."subscribe_to_channel"("p_user_id" "uuid", "p_channel_id" "uuid", "p_plan" "text", "p_auto_renew" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."sync_community_verification"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if new.is_vip is distinct from old.is_vip then
    update communities
    set is_verified = new.is_vip
    where created_by = new.id;
  end if;
  return new;
end;
$$;


ALTER FUNCTION "public"."sync_community_verification"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_channel_follower_count"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    UPDATE channels SET follower_count = COALESCE(follower_count, 0) + 1 WHERE id = NEW.channel_id;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    UPDATE channels SET follower_count = GREATEST(COALESCE(follower_count, 0) - 1, 0) WHERE id = OLD.channel_id;
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;


ALTER FUNCTION "public"."update_channel_follower_count"() OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."abuse_log" (
    "id" bigint NOT NULL,
    "user_id" "uuid" NOT NULL,
    "event" "text" NOT NULL,
    "detail" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."abuse_log" OWNER TO "postgres";


ALTER TABLE "public"."abuse_log" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."abuse_log_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."ad_blocks" (
    "user_id" "uuid" NOT NULL,
    "blocked_until" timestamp with time zone NOT NULL,
    "reason" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."ad_blocks" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."ad_grants" (
    "oid" "text" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "pack_id" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."ad_grants" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."ad_rotation_state" (
    "id" boolean DEFAULT true NOT NULL,
    "next_index" integer DEFAULT 0 NOT NULL,
    CONSTRAINT "ad_rotation_single_row" CHECK (("id" IS NOT NULL))
);


ALTER TABLE "public"."ad_rotation_state" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."ad_sessions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "pack_id" "text" NOT NULL,
    "started_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "used" boolean DEFAULT false NOT NULL
);


ALTER TABLE "public"."ad_sessions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."app_info" (
    "id" integer DEFAULT 1 NOT NULL,
    "creator_name" "text",
    "email" "text",
    "tiktok" "text",
    CONSTRAINT "single_row" CHECK (("id" = 1))
);


ALTER TABLE "public"."app_info" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."app_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "key" "text" NOT NULL,
    "value" "text",
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."app_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."brand_deals" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "creator_id" "uuid" NOT NULL,
    "brand_id" "uuid" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "amount" integer,
    "amount_dg" integer,
    "stripe_payment_intent_id" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "description" "text",
    "post_id" "uuid",
    "posted_at" timestamp with time zone,
    "approved_at" timestamp with time zone,
    "declined_post_at" timestamp with time zone,
    "released_at" timestamp with time zone
);


ALTER TABLE "public"."brand_deals" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."cash_tips" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "sender_id" "uuid" NOT NULL,
    "receiver_id" "uuid" NOT NULL,
    "amount_usd" numeric(10,2) NOT NULL,
    "story_id" "uuid",
    "message_id" "uuid",
    "post_id" "uuid",
    "group_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "cash_tips_amount_usd_check" CHECK (("amount_usd" > (0)::numeric))
);


ALTER TABLE "public"."cash_tips" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_follow_payments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "channel_id" "uuid" NOT NULL,
    "follower_id" "uuid" NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "amount_usd" numeric(10,2) NOT NULL,
    "price_dg_at_purchase" integer,
    "provider" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "price_ngn_at_purchase" numeric,
    CONSTRAINT "channel_follow_payments_amount_usd_check" CHECK (("amount_usd" > (0)::numeric)),
    CONSTRAINT "channel_follow_payments_price_dg_at_purchase_check" CHECK (("price_dg_at_purchase" > 0)),
    CONSTRAINT "channel_follow_payments_price_ngn_at_purchase_check" CHECK ((("price_ngn_at_purchase" IS NULL) OR ("price_ngn_at_purchase" > (0)::numeric))),
    CONSTRAINT "channel_follow_payments_provider_check" CHECK (("provider" = ANY (ARRAY['stripe'::"text", 'paystack'::"text"])))
);


ALTER TABLE "public"."channel_follow_payments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_follows" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "channel_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."channel_follows" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_join_requests" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "channel_id" "uuid" NOT NULL,
    "from_user" "uuid" NOT NULL,
    "to_user" "uuid" NOT NULL,
    "message" "text" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "channel_join_requests_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'accepted'::"text", 'declined'::"text"])))
);


ALTER TABLE "public"."channel_join_requests" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_post_comments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "post_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "body" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "parent_comment_id" "uuid"
);


ALTER TABLE "public"."channel_post_comments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_post_likes" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "post_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."channel_post_likes" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_post_tips" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "post_id" "uuid" NOT NULL,
    "from_user_id" "uuid" NOT NULL,
    "to_user_id" "uuid" NOT NULL,
    "amount_dg" integer NOT NULL,
    "platform_cut_dg" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "channel_post_tips_amount_dg_check" CHECK (("amount_dg" > 0))
);


ALTER TABLE "public"."channel_post_tips" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_posts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "channel_id" "uuid" NOT NULL,
    "caption" "text",
    "media_url" "text",
    "media_public_id" "text",
    "media_type" "text",
    "like_count" integer DEFAULT 0 NOT NULL,
    "comment_count" integer DEFAULT 0 NOT NULL,
    "tip_total_dg" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "media_urls" "text",
    "price_dg" integer,
    "preview_text" "text",
    "expires_at" timestamp with time zone,
    "sponsor_deal_id" "uuid",
    "sponsor_name" "text",
    "cta_url" "text",
    "cta_label" "text",
    "price_usd" numeric,
    "price_ngn" numeric,
    "preview_media_url" "text",
    "preview_media_public_id" "text",
    CONSTRAINT "channel_posts_media_type_check" CHECK ((("media_type" = ANY (ARRAY['image'::"text", 'video'::"text", 'voice'::"text", 'file'::"text"])) OR ("media_type" IS NULL)))
);


ALTER TABLE "public"."channel_posts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_subscriptions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "channel_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "status" "text" DEFAULT 'active'::"text" NOT NULL,
    "expires_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "plan" "text",
    "currency" "text",
    "amount_charged_usd" numeric(10,2),
    "auto_renew" boolean DEFAULT true NOT NULL,
    CONSTRAINT "channel_subscriptions_plan_check" CHECK (("plan" = ANY (ARRAY['monthly'::"text", 'yearly'::"text"]))),
    CONSTRAINT "channel_subscriptions_status_check" CHECK (("status" = ANY (ARRAY['active'::"text", 'cancelled'::"text", 'expired'::"text"])))
);


ALTER TABLE "public"."channel_subscriptions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channels" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "handle" "text",
    "about" "text",
    "avatar_url" "text",
    "avatar_public_id" "text",
    "banner_url" "text",
    "banner_public_id" "text",
    "is_gated" boolean DEFAULT false NOT NULL,
    "price_usd" numeric(10,2),
    "price_ngn" numeric(10,2),
    "follower_count" integer DEFAULT 0 NOT NULL,
    "post_count" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "is_paid" boolean DEFAULT false NOT NULL,
    "price_dg" integer,
    "is_private" boolean DEFAULT false NOT NULL,
    "has_subscription" boolean DEFAULT false NOT NULL,
    "sub_price_monthly_ngn" numeric(10,2),
    "sub_price_yearly_ngn" numeric(10,2),
    "sub_currency" "text" DEFAULT 'NGN'::"text" NOT NULL,
    "is_ad_master" boolean DEFAULT false NOT NULL,
    "is_verified" boolean DEFAULT false NOT NULL,
    "maintenance_paid_until" timestamp with time zone,
    "is_snoozed" boolean DEFAULT false NOT NULL,
    CONSTRAINT "channels_paid_xor_private" CHECK ((NOT ("is_paid" AND "is_private"))),
    CONSTRAINT "channels_price_dg_positive" CHECK ((("price_dg" IS NULL) OR ("price_dg" > 0))),
    CONSTRAINT "channels_private_paid_exclusive" CHECK ((NOT ("is_private" AND "is_paid"))),
    CONSTRAINT "channels_sub_monthly_cap" CHECK ((("sub_price_monthly_ngn" IS NULL) OR (("sub_price_monthly_ngn" > (0)::numeric) AND ("sub_price_monthly_ngn" <= (7000)::numeric)))),
    CONSTRAINT "channels_sub_yearly_positive" CHECK ((("sub_price_yearly_ngn" IS NULL) OR ("sub_price_yearly_ngn" > (0)::numeric)))
);


ALTER TABLE "public"."channels" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."paid_unlocks" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "content_type" "text" NOT NULL,
    "content_id" "text" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "price_dg" integer,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "price_usd" numeric
);


ALTER TABLE "public"."paid_unlocks" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."channel_posts_secure" WITH ("security_invoker"='false') AS
 SELECT "cp"."id",
    "cp"."channel_id",
    "cp"."caption",
    "cp"."media_type",
    "cp"."like_count",
    "cp"."comment_count",
    "cp"."tip_total_dg",
    "cp"."created_at",
    "cp"."preview_text",
    "cp"."preview_media_url",
    "cp"."expires_at",
    "cp"."sponsor_deal_id",
    "cp"."sponsor_name",
    "cp"."cta_url",
    "cp"."cta_label",
    "cp"."price_dg",
    "cp"."price_usd",
    "cp"."price_ngn",
        CASE
            WHEN "perm"."mask" THEN NULL::"text"
            ELSE "cp"."media_url"
        END AS "media_url",
        CASE
            WHEN "perm"."mask" THEN NULL::"text"
            ELSE "cp"."media_urls"
        END AS "media_urls",
        CASE
            WHEN "perm"."mask" THEN NULL::"text"
            ELSE "cp"."media_public_id"
        END AS "media_public_id",
    (("cp"."media_url" IS NOT NULL) OR ("cp"."media_urls" IS NOT NULL)) AS "has_media"
   FROM ((("public"."channel_posts" "cp"
     JOIN "public"."channels" "c" ON (("c"."id" = "cp"."channel_id")))
     CROSS JOIN LATERAL ( SELECT ((COALESCE("cp"."price_ngn", (0)::numeric) > (0)::numeric) OR (COALESCE("cp"."price_usd", (0)::numeric) > (0)::numeric)) AS "is_paid",
            (("auth"."uid"() IS NOT NULL) AND ("c"."owner_id" = "auth"."uid"())) AS "is_owner",
            (("auth"."uid"() IS NOT NULL) AND (EXISTS ( SELECT 1
                   FROM "public"."paid_unlocks" "pu"
                  WHERE (("pu"."content_type" = 'channel_post'::"text") AND ("pu"."content_id" = ("cp"."id")::"text") AND ("pu"."user_id" = "auth"."uid"()))))) AS "is_unlocked_row") "base")
     CROSS JOIN LATERAL ( SELECT ("base"."is_paid" AND (NOT "base"."is_owner") AND (NOT "base"."is_unlocked_row")) AS "mask") "perm")
  WHERE ((NOT ("c"."is_gated" OR "c"."has_subscription")) OR (("auth"."uid"() IS NOT NULL) AND ("c"."owner_id" = "auth"."uid"())) OR (("auth"."uid"() IS NOT NULL) AND (EXISTS ( SELECT 1
           FROM "public"."channel_subscriptions" "s"
          WHERE (("s"."channel_id" = "cp"."channel_id") AND ("s"."user_id" = "auth"."uid"()) AND ("s"."status" = 'active'::"text") AND ("s"."expires_at" > "now"()))))));


ALTER VIEW "public"."channel_posts_secure" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."channel_subscription_payments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "channel_id" "uuid" NOT NULL,
    "subscriber_id" "uuid" NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "plan" "text" NOT NULL,
    "amount_usd" numeric(10,2) NOT NULL,
    "price_ngn_at_purchase" numeric(10,2),
    "provider" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "channel_subscription_payments_plan_check" CHECK (("plan" = ANY (ARRAY['monthly'::"text", 'yearly'::"text"]))),
    CONSTRAINT "channel_subscription_payments_provider_check" CHECK (("provider" = ANY (ARRAY['stripe'::"text", 'paystack'::"text"])))
);


ALTER TABLE "public"."channel_subscription_payments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."chat_requests" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "from_user" "uuid" NOT NULL,
    "to_user" "uuid" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "message" "text"
);


ALTER TABLE "public"."chat_requests" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."comments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "message_id" "uuid",
    "group_message_id" "uuid",
    "user_id" "uuid" NOT NULL,
    "content" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."comments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."communities" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "about" "text",
    "avatar_url" "text",
    "avatar_public_id" "text",
    "created_by" "uuid",
    "invite_code" "text",
    "invite_enabled" boolean DEFAULT true NOT NULL,
    "is_verified" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."communities" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."contact_settings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "contact_id" "uuid" NOT NULL,
    "archived" boolean DEFAULT false,
    "hidden" boolean DEFAULT false,
    "hide_pin" "text",
    "blocked" boolean DEFAULT false,
    "disappear_seconds" integer DEFAULT 0,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"(),
    "cleared_before" timestamp with time zone
);


ALTER TABLE "public"."contact_settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."contacts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "contact_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."contacts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."fcm_tokens" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "token" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "updated_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."fcm_tokens" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."group_announcements" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "group_id" "uuid" NOT NULL,
    "community_id" "uuid" NOT NULL,
    "body" "text" NOT NULL,
    "event_time" timestamp with time zone,
    "created_by" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "group_announcements_body_check" CHECK ((("char_length"("body") > 0) AND ("char_length"("body") <= 300)))
);


ALTER TABLE "public"."group_announcements" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."group_invites" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "group_id" "uuid" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "from_user" "uuid",
    "to_user" "uuid"
);


ALTER TABLE "public"."group_invites" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."group_members" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "group_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "joined_at" timestamp with time zone DEFAULT "now"(),
    "is_admin" boolean DEFAULT false
);


ALTER TABLE "public"."group_members" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."group_messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "group_id" "uuid" NOT NULL,
    "sender_id" "uuid" NOT NULL,
    "content" "text",
    "file_url" "text",
    "file_type" "text",
    "reply_to_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "public_id" "text",
    "expiry_warned" boolean DEFAULT false,
    "file_urls" "text",
    "price_dg" integer,
    "preview_text" "text",
    "price_usd" numeric,
    "price_ngn" numeric,
    "preview_media_url" "text",
    "preview_media_public_id" "text"
);


ALTER TABLE "public"."group_messages" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."group_messages_secure" WITH ("security_invoker"='false') AS
 SELECT "gm"."id",
    "gm"."group_id",
    "gm"."sender_id",
    "gm"."content",
    "gm"."file_type",
    "gm"."reply_to_id",
    "gm"."created_at",
    "gm"."expiry_warned",
    "gm"."preview_text",
    "gm"."price_usd",
    "gm"."price_ngn",
        CASE
            WHEN "perm"."mask" THEN NULL::"text"
            ELSE "gm"."file_url"
        END AS "file_url",
        CASE
            WHEN "perm"."mask" THEN NULL::"text"
            ELSE "gm"."file_urls"
        END AS "file_urls",
        CASE
            WHEN "perm"."mask" THEN NULL::"text"
            ELSE "gm"."public_id"
        END AS "public_id",
    (("gm"."file_url" IS NOT NULL) OR ("gm"."file_urls" IS NOT NULL)) AS "has_media",
    "gm"."preview_media_url",
    "gm"."preview_media_public_id"
   FROM (("public"."group_messages" "gm"
     CROSS JOIN LATERAL ( SELECT ((COALESCE("gm"."price_usd", (0)::numeric) > (0)::numeric) OR (COALESCE("gm"."price_ngn", (0)::numeric) > (0)::numeric)) AS "is_paid",
            (("auth"."uid"() IS NOT NULL) AND ("gm"."sender_id" = "auth"."uid"())) AS "is_sender",
            (("auth"."uid"() IS NOT NULL) AND (EXISTS ( SELECT 1
                   FROM "public"."paid_unlocks" "pu"
                  WHERE (("pu"."content_type" = 'group_message'::"text") AND ("pu"."content_id" = ("gm"."id")::"text") AND ("pu"."user_id" = "auth"."uid"()))))) AS "is_unlocked") "base")
     CROSS JOIN LATERAL ( SELECT ("base"."is_paid" AND (NOT "base"."is_sender") AND (NOT "base"."is_unlocked")) AS "mask") "perm")
  WHERE ((("auth"."uid"() IS NOT NULL) AND "public"."is_group_member"("gm"."group_id", "auth"."uid"())) OR (("auth"."uid"() IS NOT NULL) AND ("gm"."sender_id" = "auth"."uid"())));


ALTER VIEW "public"."group_messages_secure" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."group_poll_votes" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "poll_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "option_index" integer NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."group_poll_votes" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."group_polls" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "group_id" "uuid" NOT NULL,
    "sender_id" "uuid" NOT NULL,
    "question" "text" NOT NULL,
    "options" "jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."group_polls" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."group_reads" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "group_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "last_read_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."group_reads" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."groups" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "description" "text",
    "avatar_url" "text",
    "created_by" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "about" "text",
    "msg_permission" "text" DEFAULT 'everyone'::"text",
    "invite_code" "text",
    "invite_enabled" boolean DEFAULT true,
    "avatar_public_id" "text",
    "community_id" "uuid",
    "add_member_permission" "text" DEFAULT 'admin'::"text"
);


ALTER TABLE "public"."groups" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."hidden_messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "message_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."hidden_messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_about" (
    "id" integer DEFAULT 1 NOT NULL,
    "credit" "text" DEFAULT 'Created by DGreatVerse'::"text" NOT NULL,
    "name" "text" DEFAULT ''::"text" NOT NULL,
    "role" "text" DEFAULT ''::"text" NOT NULL,
    "bio" "text" DEFAULT ''::"text" NOT NULL,
    "email" "text" DEFAULT ''::"text" NOT NULL,
    "instagram" "text" DEFAULT ''::"text" NOT NULL,
    "tiktok" "text" DEFAULT ''::"text" NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "jamb_about_id_check" CHECK (("id" = 1))
);


ALTER TABLE "public"."jamb_about" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_bot_config" (
    "id" integer DEFAULT 1 NOT NULL,
    "bot_id" "uuid" NOT NULL,
    "accuracy" numeric DEFAULT 0.65 NOT NULL,
    "think_min_s" integer DEFAULT 8 NOT NULL,
    "think_max_s" integer DEFAULT 35 NOT NULL,
    "tick_s" integer DEFAULT 5 NOT NULL,
    CONSTRAINT "jamb_bot_config_id_check" CHECK (("id" = 1))
);


ALTER TABLE "public"."jamb_bot_config" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_events" (
    "id" bigint NOT NULL,
    "user_id" "uuid",
    "kind" "text" NOT NULL,
    "name" "text" NOT NULL,
    "detail" "text" DEFAULT ''::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "jamb_events_kind_check" CHECK (("kind" = ANY (ARRAY['screen'::"text", 'ad'::"text", 'action'::"text"])))
);


ALTER TABLE "public"."jamb_events" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."jamb_event_summary" WITH ("security_invoker"='true') AS
 SELECT "kind",
    "name",
    "detail",
    "count"(*) AS "events",
    "count"(DISTINCT "user_id") AS "users",
    "count"(*) FILTER (WHERE ("created_at" > ("now"() - '7 days'::interval))) AS "last_7_days"
   FROM "public"."jamb_events"
  GROUP BY "kind", "name", "detail"
  ORDER BY ("count"(*)) DESC;


ALTER VIEW "public"."jamb_event_summary" OWNER TO "postgres";


ALTER TABLE "public"."jamb_events" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."jamb_events_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."jamb_friendships" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "requester_id" "uuid" NOT NULL,
    "addressee_id" "uuid" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "jamb_friendships_check" CHECK (("requester_id" <> "addressee_id")),
    CONSTRAINT "jamb_friendships_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'accepted'::"text"])))
);


ALTER TABLE "public"."jamb_friendships" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_group_members" (
    "group_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "name" "text" DEFAULT ''::"text",
    "status" "text" DEFAULT 'invited'::"text" NOT NULL,
    "score" integer DEFAULT 0 NOT NULL,
    "answered" integer DEFAULT 0 NOT NULL,
    "finished" boolean DEFAULT false NOT NULL
);


ALTER TABLE "public"."jamb_group_members" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_groups" (
    "id" "uuid" NOT NULL,
    "host_id" "uuid" NOT NULL,
    "title" "text" DEFAULT ''::"text",
    "status" "text" DEFAULT 'lobby'::"text" NOT NULL,
    "qids" "jsonb" DEFAULT '[]'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."jamb_groups" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "sender_id" "uuid" NOT NULL,
    "receiver_id" "uuid" NOT NULL,
    "content" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "read_at" timestamp with time zone,
    CONSTRAINT "jamb_messages_content_check" CHECK ((("char_length"("content") >= 1) AND ("char_length"("content") <= 2000)))
);


ALTER TABLE "public"."jamb_messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_more_explanations" (
    "question_id" "text" NOT NULL,
    "body" "text" NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."jamb_more_explanations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_otp_lock" (
    "email" "text" NOT NULL,
    "fails" integer DEFAULT 0 NOT NULL,
    "level" integer DEFAULT 0 NOT NULL,
    "locked_until" timestamp with time zone,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."jamb_otp_lock" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_packs" (
    "id" "text" NOT NULL,
    "title" "text" NOT NULL,
    "subject" "text" NOT NULL,
    "topic" "text" DEFAULT ''::"text" NOT NULL,
    "kind" "text" DEFAULT 'questions'::"text" NOT NULL,
    "description" "text" DEFAULT ''::"text",
    "questions" "jsonb" DEFAULT '[]'::"jsonb" NOT NULL,
    "pdf_url" "text",
    "unlock_days" integer,
    "sort_order" integer DEFAULT 0 NOT NULL,
    "active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "question_count" integer GENERATED ALWAYS AS ("jsonb_array_length"("questions")) STORED,
    CONSTRAINT "jamb_packs_kind_check" CHECK (("kind" = ANY (ARRAY['questions'::"text", 'lesson'::"text"])))
);


ALTER TABLE "public"."jamb_packs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_profiles" (
    "id" "uuid" NOT NULL,
    "display_name" "text" DEFAULT 'Student'::"text" NOT NULL,
    "bio" "text" DEFAULT ''::"text" NOT NULL,
    "avatar_url" "text",
    "friend_code" "text" DEFAULT "upper"("substr"("md5"((("random"())::"text" || ("clock_timestamp"())::"text")), 1, 6)) NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."jamb_profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_stats" (
    "user_id" "uuid" NOT NULL,
    "streak" integer DEFAULT 0 NOT NULL,
    "tests_taken" integer DEFAULT 0 NOT NULL,
    "best_score" integer DEFAULT 0 NOT NULL,
    "study_seconds" bigint DEFAULT 0 NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "total_days" integer DEFAULT 0 NOT NULL,
    "avg_score" integer DEFAULT 0 NOT NULL,
    "last_active_day" "text" DEFAULT ''::"text" NOT NULL
);


ALTER TABLE "public"."jamb_stats" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."jamb_unlocks" (
    "user_id" "uuid" NOT NULL,
    "pack_id" "text" NOT NULL,
    "unlocked_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "expires_at" timestamp with time zone
);


ALTER TABLE "public"."jamb_unlocks" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."likes" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "message_id" "uuid",
    "group_message_id" "uuid",
    "user_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "emoji" "text" DEFAULT '👍'::"text" NOT NULL
);


ALTER TABLE "public"."likes" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."login_attempts" (
    "email" "text" NOT NULL,
    "attempt_count" integer DEFAULT 0 NOT NULL,
    "locked_until" timestamp with time zone,
    "last_attempt_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."login_attempts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."media_expiry_warnings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "message_id" "uuid",
    "group_message_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."media_expiry_warnings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."messages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "sender_id" "uuid" NOT NULL,
    "receiver_id" "uuid" NOT NULL,
    "content" "text",
    "file_url" "text",
    "file_type" "text",
    "reply_to_id" "uuid",
    "read_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"(),
    "public_id" "text",
    "expiry_warned" boolean DEFAULT false,
    "expires_at" timestamp with time zone,
    "file_urls" "text"
);


ALTER TABLE "public"."messages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."private_reads" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "contact_id" "uuid" NOT NULL,
    "last_read_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."private_reads" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."pup_facts" (
    "id" integer NOT NULL,
    "question" "text",
    "answer" "text",
    "category" "text",
    "keywords" "text"
);


ALTER TABLE "public"."pup_facts" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."pup_facts_id_seq"
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."pup_facts_id_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."pup_facts_id_seq" OWNED BY "public"."pup_facts"."id";



CREATE TABLE IF NOT EXISTS "public"."pup_knowledge" (
    "word" "text" NOT NULL,
    "definition" "text",
    "example" "text",
    "type" "text",
    "reply_tag" "text",
    "Function" "text",
    "word_role" "text"
);


ALTER TABLE "public"."pup_knowledge" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."push_subscriptions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "endpoint" "text" NOT NULL,
    "p256dh" "text" NOT NULL,
    "auth" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."push_subscriptions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."status_exclusions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "excluded_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."status_exclusions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."stickers" (
    "id" bigint NOT NULL,
    "pack" "text" NOT NULL,
    "file_name" "text" NOT NULL,
    "label" "text",
    "sort_order" integer DEFAULT 0
);


ALTER TABLE "public"."stickers" OWNER TO "postgres";


ALTER TABLE "public"."stickers" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."stickers_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."stories" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "media_url" "text",
    "media_type" "text",
    "caption" "text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "expires_at" timestamp with time zone DEFAULT ("now"() + '24:00:00'::interval),
    "public_id" "text",
    "cta_url" "text",
    "cta_label" "text"
);


ALTER TABLE "public"."stories" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."story_likes" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "story_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."story_likes" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."story_views" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "story_id" "uuid" NOT NULL,
    "user_id" "uuid" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."story_views" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."suspicious_accounts" WITH ("security_invoker"='true') AS
 SELECT "user_id",
    "count"(*) FILTER (WHERE ("event" = 'flagged'::"text")) AS "times_flagged",
    "count"(*) FILTER (WHERE ("event" = 'too_fast'::"text")) AS "too_fast_tries",
    "min"("created_at") AS "first_seen",
    "max"("created_at") AS "last_seen",
    ( SELECT "count"(*) AS "count"
           FROM "public"."ad_sessions" "s"
          WHERE (("s"."user_id" = "l"."user_id") AND "s"."used")) AS "total_unlocks",
    (EXISTS ( SELECT 1
           FROM "public"."ad_blocks" "b"
          WHERE (("b"."user_id" = "l"."user_id") AND ("b"."blocked_until" > "now"())))) AS "blocked_now",
    ("max"("created_at") > ("min"("created_at") + '3 days'::interval)) AS "still_active_after_3_days"
   FROM "public"."abuse_log" "l"
  GROUP BY "user_id"
  ORDER BY ("max"("created_at")) DESC;


ALTER VIEW "public"."suspicious_accounts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tips" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "sender_id" "uuid",
    "receiver_id" "uuid",
    "amount_dg" integer NOT NULL,
    "platform_fee_dg" integer DEFAULT 0 NOT NULL,
    "story_id" "uuid",
    "message_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "post_id" "uuid"
);


ALTER TABLE "public"."tips" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."topups" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid",
    "amount_dg" integer NOT NULL,
    "currency" "text" NOT NULL,
    "amount_paid" numeric NOT NULL,
    "payment_provider" "text" NOT NULL,
    "payment_reference" "text",
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."topups" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."users" (
    "id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "email" "text",
    "chat_code" "text",
    "avatar_url" "text",
    "about" "text" DEFAULT 'Hey there! I am using DgreatVerse.'::"text",
    "created_at" timestamp with time zone DEFAULT "now"(),
    "avatar_public_id" "text",
    "is_vip" boolean DEFAULT false NOT NULL,
    "vip_plan" "text",
    "vip_expires_at" timestamp with time zone,
    "dg_balance" integer DEFAULT 0 NOT NULL,
    "cash_balance_usd" numeric(10,2) DEFAULT 0 NOT NULL,
    CONSTRAINT "users_vip_plan_check" CHECK (("vip_plan" = ANY (ARRAY['monthly'::"text", 'yearly'::"text"])))
);


ALTER TABLE "public"."users" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."wallet_topups" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "reference" "text" NOT NULL,
    "amount_ngn" numeric NOT NULL,
    "amount_usd" numeric NOT NULL,
    "provider" "text" DEFAULT 'paystack'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."wallet_topups" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."wallets" (
    "user_id" "uuid" NOT NULL,
    "balance" integer DEFAULT 0 NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."wallets" OWNER TO "postgres";


ALTER TABLE ONLY "public"."pup_facts" ALTER COLUMN "id" SET DEFAULT "nextval"('"public"."pup_facts_id_seq"'::"regclass");



ALTER TABLE ONLY "public"."abuse_log"
    ADD CONSTRAINT "abuse_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."ad_blocks"
    ADD CONSTRAINT "ad_blocks_pkey" PRIMARY KEY ("user_id");



ALTER TABLE ONLY "public"."ad_grants"
    ADD CONSTRAINT "ad_grants_pkey" PRIMARY KEY ("oid");



ALTER TABLE ONLY "public"."ad_rotation_state"
    ADD CONSTRAINT "ad_rotation_state_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."ad_sessions"
    ADD CONSTRAINT "ad_sessions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."app_info"
    ADD CONSTRAINT "app_info_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."app_settings"
    ADD CONSTRAINT "app_settings_key_key" UNIQUE ("key");



ALTER TABLE ONLY "public"."app_settings"
    ADD CONSTRAINT "app_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."brand_deals"
    ADD CONSTRAINT "brand_deals_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."cash_tips"
    ADD CONSTRAINT "cash_tips_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_follow_payments"
    ADD CONSTRAINT "channel_follow_payments_channel_id_follower_id_key" UNIQUE ("channel_id", "follower_id");



ALTER TABLE ONLY "public"."channel_follow_payments"
    ADD CONSTRAINT "channel_follow_payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_follows"
    ADD CONSTRAINT "channel_follows_channel_id_user_id_key" UNIQUE ("channel_id", "user_id");



ALTER TABLE ONLY "public"."channel_follows"
    ADD CONSTRAINT "channel_follows_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_join_requests"
    ADD CONSTRAINT "channel_join_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_post_comments"
    ADD CONSTRAINT "channel_post_comments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_post_likes"
    ADD CONSTRAINT "channel_post_likes_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_post_likes"
    ADD CONSTRAINT "channel_post_likes_post_id_user_id_key" UNIQUE ("post_id", "user_id");



ALTER TABLE ONLY "public"."channel_post_tips"
    ADD CONSTRAINT "channel_post_tips_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_posts"
    ADD CONSTRAINT "channel_posts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_subscription_payments"
    ADD CONSTRAINT "channel_subscription_payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channel_subscriptions"
    ADD CONSTRAINT "channel_subscriptions_channel_id_user_id_key" UNIQUE ("channel_id", "user_id");



ALTER TABLE ONLY "public"."channel_subscriptions"
    ADD CONSTRAINT "channel_subscriptions_channel_user_unique" UNIQUE ("channel_id", "user_id");



ALTER TABLE ONLY "public"."channel_subscriptions"
    ADD CONSTRAINT "channel_subscriptions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."channels"
    ADD CONSTRAINT "channels_handle_key" UNIQUE ("handle");



ALTER TABLE ONLY "public"."channels"
    ADD CONSTRAINT "channels_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."chat_requests"
    ADD CONSTRAINT "chat_requests_from_user_to_user_key" UNIQUE ("from_user", "to_user");



ALTER TABLE ONLY "public"."chat_requests"
    ADD CONSTRAINT "chat_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."comments"
    ADD CONSTRAINT "comments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."communities"
    ADD CONSTRAINT "communities_invite_code_key" UNIQUE ("invite_code");



ALTER TABLE ONLY "public"."communities"
    ADD CONSTRAINT "communities_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."contact_settings"
    ADD CONSTRAINT "contact_settings_owner_id_contact_id_key" UNIQUE ("owner_id", "contact_id");



ALTER TABLE ONLY "public"."contact_settings"
    ADD CONSTRAINT "contact_settings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."contacts"
    ADD CONSTRAINT "contacts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."contacts"
    ADD CONSTRAINT "contacts_user_id_contact_id_key" UNIQUE ("user_id", "contact_id");



ALTER TABLE ONLY "public"."fcm_tokens"
    ADD CONSTRAINT "fcm_tokens_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."fcm_tokens"
    ADD CONSTRAINT "fcm_tokens_token_key" UNIQUE ("token");



ALTER TABLE ONLY "public"."group_announcements"
    ADD CONSTRAINT "group_announcements_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."group_invites"
    ADD CONSTRAINT "group_invites_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."group_members"
    ADD CONSTRAINT "group_members_group_id_user_id_key" UNIQUE ("group_id", "user_id");



ALTER TABLE ONLY "public"."group_members"
    ADD CONSTRAINT "group_members_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."group_messages"
    ADD CONSTRAINT "group_messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."group_poll_votes"
    ADD CONSTRAINT "group_poll_votes_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."group_poll_votes"
    ADD CONSTRAINT "group_poll_votes_poll_id_user_id_key" UNIQUE ("poll_id", "user_id");



ALTER TABLE ONLY "public"."group_polls"
    ADD CONSTRAINT "group_polls_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."group_reads"
    ADD CONSTRAINT "group_reads_group_id_user_id_key" UNIQUE ("group_id", "user_id");



ALTER TABLE ONLY "public"."group_reads"
    ADD CONSTRAINT "group_reads_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."groups"
    ADD CONSTRAINT "groups_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."hidden_messages"
    ADD CONSTRAINT "hidden_messages_owner_id_message_id_key" UNIQUE ("owner_id", "message_id");



ALTER TABLE ONLY "public"."hidden_messages"
    ADD CONSTRAINT "hidden_messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_about"
    ADD CONSTRAINT "jamb_about_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_bot_config"
    ADD CONSTRAINT "jamb_bot_config_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_events"
    ADD CONSTRAINT "jamb_events_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_friendships"
    ADD CONSTRAINT "jamb_friendships_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_group_members"
    ADD CONSTRAINT "jamb_group_members_pkey" PRIMARY KEY ("group_id", "user_id");



ALTER TABLE ONLY "public"."jamb_groups"
    ADD CONSTRAINT "jamb_groups_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_messages"
    ADD CONSTRAINT "jamb_messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_more_explanations"
    ADD CONSTRAINT "jamb_more_explanations_pkey" PRIMARY KEY ("question_id");



ALTER TABLE ONLY "public"."jamb_otp_lock"
    ADD CONSTRAINT "jamb_otp_lock_pkey" PRIMARY KEY ("email");



ALTER TABLE ONLY "public"."jamb_packs"
    ADD CONSTRAINT "jamb_packs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_profiles"
    ADD CONSTRAINT "jamb_profiles_friend_code_key" UNIQUE ("friend_code");



ALTER TABLE ONLY "public"."jamb_profiles"
    ADD CONSTRAINT "jamb_profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."jamb_stats"
    ADD CONSTRAINT "jamb_stats_pkey" PRIMARY KEY ("user_id");



ALTER TABLE ONLY "public"."jamb_unlocks"
    ADD CONSTRAINT "jamb_unlocks_pkey" PRIMARY KEY ("user_id", "pack_id");



ALTER TABLE ONLY "public"."likes"
    ADD CONSTRAINT "likes_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."login_attempts"
    ADD CONSTRAINT "login_attempts_pkey" PRIMARY KEY ("email");



ALTER TABLE ONLY "public"."media_expiry_warnings"
    ADD CONSTRAINT "media_expiry_warnings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."paid_unlocks"
    ADD CONSTRAINT "paid_unlocks_content_type_content_id_user_id_key" UNIQUE ("content_type", "content_id", "user_id");



ALTER TABLE ONLY "public"."paid_unlocks"
    ADD CONSTRAINT "paid_unlocks_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."private_reads"
    ADD CONSTRAINT "private_reads_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."private_reads"
    ADD CONSTRAINT "private_reads_user_id_contact_id_key" UNIQUE ("user_id", "contact_id");



ALTER TABLE ONLY "public"."pup_facts"
    ADD CONSTRAINT "pup_facts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."pup_knowledge"
    ADD CONSTRAINT "pup_knowledge_pkey" PRIMARY KEY ("word");



ALTER TABLE ONLY "public"."push_subscriptions"
    ADD CONSTRAINT "push_subscriptions_endpoint_key" UNIQUE ("endpoint");



ALTER TABLE ONLY "public"."push_subscriptions"
    ADD CONSTRAINT "push_subscriptions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."status_exclusions"
    ADD CONSTRAINT "status_exclusions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."status_exclusions"
    ADD CONSTRAINT "status_exclusions_user_id_excluded_user_id_key" UNIQUE ("owner_id", "excluded_id");



ALTER TABLE ONLY "public"."stickers"
    ADD CONSTRAINT "stickers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."stories"
    ADD CONSTRAINT "stories_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."story_likes"
    ADD CONSTRAINT "story_likes_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."story_likes"
    ADD CONSTRAINT "story_likes_story_id_user_id_key" UNIQUE ("story_id", "user_id");



ALTER TABLE ONLY "public"."story_views"
    ADD CONSTRAINT "story_views_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."story_views"
    ADD CONSTRAINT "story_views_story_id_user_id_key" UNIQUE ("story_id", "user_id");



ALTER TABLE ONLY "public"."tips"
    ADD CONSTRAINT "tips_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."topups"
    ADD CONSTRAINT "topups_payment_reference_key" UNIQUE ("payment_reference");



ALTER TABLE ONLY "public"."topups"
    ADD CONSTRAINT "topups_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_chat_code_key" UNIQUE ("chat_code");



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."wallet_topups"
    ADD CONSTRAINT "wallet_topups_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."wallet_topups"
    ADD CONSTRAINT "wallet_topups_reference_key" UNIQUE ("reference");



ALTER TABLE ONLY "public"."wallets"
    ADD CONSTRAINT "wallets_pkey" PRIMARY KEY ("user_id");



CREATE INDEX "abuse_log_user_idx" ON "public"."abuse_log" USING "btree" ("user_id", "created_at" DESC);



CREATE INDEX "ad_sessions_user_idx" ON "public"."ad_sessions" USING "btree" ("user_id", "started_at" DESC);



CREATE INDEX "idx_brand_deals_approved_at" ON "public"."brand_deals" USING "btree" ("approved_at") WHERE ("status" = 'approved'::"text");



CREATE INDEX "idx_cash_tips_receiver_created" ON "public"."cash_tips" USING "btree" ("receiver_id", "created_at" DESC);



CREATE INDEX "idx_channel_comments_post" ON "public"."channel_post_comments" USING "btree" ("post_id", "created_at");



CREATE INDEX "idx_channel_follows_channel" ON "public"."channel_follows" USING "btree" ("channel_id");



CREATE INDEX "idx_channel_follows_user" ON "public"."channel_follows" USING "btree" ("user_id");



CREATE INDEX "idx_channel_join_requests_channel_status" ON "public"."channel_join_requests" USING "btree" ("channel_id", "status");



CREATE INDEX "idx_channel_join_requests_from_user" ON "public"."channel_join_requests" USING "btree" ("from_user", "status");



CREATE INDEX "idx_channel_post_comments_parent" ON "public"."channel_post_comments" USING "btree" ("parent_comment_id");



CREATE INDEX "idx_channel_posts_channel" ON "public"."channel_posts" USING "btree" ("channel_id", "created_at" DESC);



CREATE INDEX "idx_channel_posts_expires_at" ON "public"."channel_posts" USING "btree" ("expires_at");



CREATE INDEX "idx_channel_subs_channel" ON "public"."channel_subscriptions" USING "btree" ("channel_id");



CREATE INDEX "idx_channel_subs_user" ON "public"."channel_subscriptions" USING "btree" ("user_id");



CREATE INDEX "idx_channel_subscriptions_channel_user" ON "public"."channel_subscriptions" USING "btree" ("channel_id", "user_id", "status");



CREATE INDEX "idx_channel_tips_owner" ON "public"."channel_post_tips" USING "btree" ("to_user_id");



CREATE INDEX "idx_channel_tips_post" ON "public"."channel_post_tips" USING "btree" ("post_id");



CREATE INDEX "idx_channels_owner" ON "public"."channels" USING "btree" ("owner_id");



CREATE INDEX "idx_fcm_tokens_user_id" ON "public"."fcm_tokens" USING "btree" ("user_id");



CREATE INDEX "idx_group_announcements_community_created" ON "public"."group_announcements" USING "btree" ("community_id", "created_at" DESC);



CREATE INDEX "idx_group_announcements_group_created" ON "public"."group_announcements" USING "btree" ("group_id", "created_at" DESC);



CREATE INDEX "idx_groups_community_id" ON "public"."groups" USING "btree" ("community_id");



CREATE INDEX "jamb_events_kind_name_idx" ON "public"."jamb_events" USING "btree" ("kind", "name", "created_at" DESC);



CREATE UNIQUE INDEX "jamb_friendships_pair_idx" ON "public"."jamb_friendships" USING "btree" (LEAST("requester_id", "addressee_id"), GREATEST("requester_id", "addressee_id"));



CREATE INDEX "jamb_group_members_user_idx" ON "public"."jamb_group_members" USING "btree" ("user_id");



CREATE INDEX "jamb_messages_pair_idx" ON "public"."jamb_messages" USING "btree" ("sender_id", "receiver_id", "created_at" DESC);



CREATE INDEX "jamb_messages_recv_idx" ON "public"."jamb_messages" USING "btree" ("receiver_id", "created_at" DESC);



CREATE INDEX "private_reads_lookup" ON "public"."private_reads" USING "btree" ("user_id", "contact_id");



CREATE OR REPLACE TRIGGER "cash_tips" AFTER INSERT ON "public"."cash_tips" FOR EACH ROW EXECUTE FUNCTION "supabase_functions"."http_request"('https://azmbhcyoubsnvxiyvdro.supabase.co/functions/v1/send-notification', 'POST', '{"Content-type":"application/json","Authorization":"Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImF6bWJoY3lvdWJzbnZ4aXl2ZHJvIiwicm9sZSI6InNlcnZpY2Vfcm9sZSIsImlhdCI6MTc4MzE0ODEwMCwiZXhwIjoyMDk4NzI0MTAwfQ.5IWx8v2aqgwghSZhl9-_OGYUHOB3QwaOzQ4iF2-b0pE","x-webhook-secret":"dgreat-secret-2026-a1b2c3"}', '{}', '5000');



CREATE OR REPLACE TRIGGER "jamb_default_bot_on_signup" AFTER INSERT ON "public"."jamb_profiles" FOR EACH ROW EXECUTE FUNCTION "public"."jamb_add_default_bot"();



CREATE OR REPLACE TRIGGER "send_notification_on_new_group_message" AFTER INSERT ON "public"."group_messages" FOR EACH ROW EXECUTE FUNCTION "supabase_functions"."http_request"('https://azmbhcyoubsnvxiyvdro.supabase.co/functions/v1/send-notification', 'POST', '{"Content-type":"application/json","Authorization":"Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImF6bWJoY3lvdWJzbnZ4aXl2ZHJvIiwicm9sZSI6InNlcnZpY2Vfcm9sZSIsImlhdCI6MTc4MzE0ODEwMCwiZXhwIjoyMDk4NzI0MTAwfQ.5IWx8v2aqgwghSZhl9-_OGYUHOB3QwaOzQ4iF2-b0pE","x-webhook-secret":"dgreat-secret-2026-a1b2c3"}', '{}', '5000');



CREATE OR REPLACE TRIGGER "send_notification_on_new_message" AFTER INSERT ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "supabase_functions"."http_request"('https://azmbhcyoubsnvxiyvdro.supabase.co/functions/v1/send-notification', 'POST', '{"Content-type":"application/json","Authorization":"Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImF6bWJoY3lvdWJzbnZ4aXl2ZHJvIiwicm9sZSI6InNlcnZpY2Vfcm9sZSIsImlhdCI6MTc4MzE0ODEwMCwiZXhwIjoyMDk4NzI0MTAwfQ.5IWx8v2aqgwghSZhl9-_OGYUHOB3QwaOzQ4iF2-b0pE","x-webhook-secret":"dgreat-secret-2026-a1b2c3"}', '{}', '5000');



CREATE OR REPLACE TRIGGER "trg_channel_follows_count" AFTER INSERT OR DELETE ON "public"."channel_follows" FOR EACH ROW EXECUTE FUNCTION "public"."update_channel_follower_count"();



CREATE OR REPLACE TRIGGER "trg_channel_like_count" AFTER INSERT OR DELETE ON "public"."channel_post_likes" FOR EACH ROW EXECUTE FUNCTION "public"."channel_like_count_sync"();



CREATE OR REPLACE TRIGGER "trg_channel_post_comment_count" AFTER INSERT OR DELETE ON "public"."channel_post_comments" FOR EACH ROW EXECUTE FUNCTION "public"."handle_channel_post_comment_count"();



CREATE OR REPLACE TRIGGER "trg_channel_post_count" AFTER INSERT OR DELETE ON "public"."channel_posts" FOR EACH ROW EXECUTE FUNCTION "public"."channel_post_count_sync"();



CREATE OR REPLACE TRIGGER "trg_channel_tip_apply" AFTER INSERT ON "public"."channel_post_tips" FOR EACH ROW EXECUTE FUNCTION "public"."channel_tip_apply"();



CREATE OR REPLACE TRIGGER "trg_create_wallet" AFTER INSERT ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."create_wallet_for_new_user"();



CREATE OR REPLACE TRIGGER "trg_notify_group_message_push" AFTER INSERT ON "public"."group_messages" FOR EACH ROW EXECUTE FUNCTION "public"."notify_new_group_message_push"();



CREATE OR REPLACE TRIGGER "trg_notify_private_message_push" AFTER INSERT ON "public"."messages" FOR EACH ROW EXECUTE FUNCTION "public"."notify_new_private_message_push"();



CREATE OR REPLACE TRIGGER "trg_protect_channel_columns" BEFORE UPDATE ON "public"."channels" FOR EACH ROW EXECUTE FUNCTION "public"."protect_channel_protected_columns"();



CREATE OR REPLACE TRIGGER "trg_sync_community_verification" AFTER UPDATE OF "is_vip" ON "public"."users" FOR EACH ROW EXECUTE FUNCTION "public"."sync_community_verification"();



ALTER TABLE ONLY "public"."brand_deals"
    ADD CONSTRAINT "brand_deals_brand_id_fkey" FOREIGN KEY ("brand_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."brand_deals"
    ADD CONSTRAINT "brand_deals_creator_id_fkey" FOREIGN KEY ("creator_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."brand_deals"
    ADD CONSTRAINT "brand_deals_post_id_fkey" FOREIGN KEY ("post_id") REFERENCES "public"."channel_posts"("id");



ALTER TABLE ONLY "public"."cash_tips"
    ADD CONSTRAINT "cash_tips_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."groups"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."cash_tips"
    ADD CONSTRAINT "cash_tips_receiver_id_fkey" FOREIGN KEY ("receiver_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."cash_tips"
    ADD CONSTRAINT "cash_tips_sender_id_fkey" FOREIGN KEY ("sender_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_follow_payments"
    ADD CONSTRAINT "channel_follow_payments_channel_id_fkey" FOREIGN KEY ("channel_id") REFERENCES "public"."channels"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_follow_payments"
    ADD CONSTRAINT "channel_follow_payments_follower_id_fkey" FOREIGN KEY ("follower_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_follow_payments"
    ADD CONSTRAINT "channel_follow_payments_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."channel_follows"
    ADD CONSTRAINT "channel_follows_channel_id_fkey" FOREIGN KEY ("channel_id") REFERENCES "public"."channels"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_follows"
    ADD CONSTRAINT "channel_follows_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_join_requests"
    ADD CONSTRAINT "channel_join_requests_channel_id_fkey" FOREIGN KEY ("channel_id") REFERENCES "public"."channels"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_join_requests"
    ADD CONSTRAINT "channel_join_requests_from_user_fkey" FOREIGN KEY ("from_user") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_join_requests"
    ADD CONSTRAINT "channel_join_requests_to_user_fkey" FOREIGN KEY ("to_user") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_post_comments"
    ADD CONSTRAINT "channel_post_comments_parent_comment_id_fkey" FOREIGN KEY ("parent_comment_id") REFERENCES "public"."channel_post_comments"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_post_comments"
    ADD CONSTRAINT "channel_post_comments_post_id_fkey" FOREIGN KEY ("post_id") REFERENCES "public"."channel_posts"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_post_comments"
    ADD CONSTRAINT "channel_post_comments_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_post_likes"
    ADD CONSTRAINT "channel_post_likes_post_id_fkey" FOREIGN KEY ("post_id") REFERENCES "public"."channel_posts"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_post_likes"
    ADD CONSTRAINT "channel_post_likes_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_post_tips"
    ADD CONSTRAINT "channel_post_tips_from_user_id_fkey" FOREIGN KEY ("from_user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_post_tips"
    ADD CONSTRAINT "channel_post_tips_post_id_fkey" FOREIGN KEY ("post_id") REFERENCES "public"."channel_posts"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_post_tips"
    ADD CONSTRAINT "channel_post_tips_to_user_id_fkey" FOREIGN KEY ("to_user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_posts"
    ADD CONSTRAINT "channel_posts_channel_id_fkey" FOREIGN KEY ("channel_id") REFERENCES "public"."channels"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_posts"
    ADD CONSTRAINT "channel_posts_sponsor_deal_id_fkey" FOREIGN KEY ("sponsor_deal_id") REFERENCES "public"."brand_deals"("id");



ALTER TABLE ONLY "public"."channel_subscription_payments"
    ADD CONSTRAINT "channel_subscription_payments_channel_id_fkey" FOREIGN KEY ("channel_id") REFERENCES "public"."channels"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_subscription_payments"
    ADD CONSTRAINT "channel_subscription_payments_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_subscription_payments"
    ADD CONSTRAINT "channel_subscription_payments_subscriber_id_fkey" FOREIGN KEY ("subscriber_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_subscriptions"
    ADD CONSTRAINT "channel_subscriptions_channel_id_fkey" FOREIGN KEY ("channel_id") REFERENCES "public"."channels"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channel_subscriptions"
    ADD CONSTRAINT "channel_subscriptions_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."channels"
    ADD CONSTRAINT "channels_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."chat_requests"
    ADD CONSTRAINT "chat_requests_from_user_fkey" FOREIGN KEY ("from_user") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."chat_requests"
    ADD CONSTRAINT "chat_requests_to_user_fkey" FOREIGN KEY ("to_user") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."comments"
    ADD CONSTRAINT "comments_group_message_id_fkey" FOREIGN KEY ("group_message_id") REFERENCES "public"."group_messages"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."comments"
    ADD CONSTRAINT "comments_message_id_fkey" FOREIGN KEY ("message_id") REFERENCES "public"."messages"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."comments"
    ADD CONSTRAINT "comments_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."communities"
    ADD CONSTRAINT "communities_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."contact_settings"
    ADD CONSTRAINT "contact_settings_contact_id_fkey" FOREIGN KEY ("contact_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."contact_settings"
    ADD CONSTRAINT "contact_settings_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."contacts"
    ADD CONSTRAINT "contacts_contact_id_fkey" FOREIGN KEY ("contact_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."contacts"
    ADD CONSTRAINT "contacts_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."fcm_tokens"
    ADD CONSTRAINT "fcm_tokens_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_announcements"
    ADD CONSTRAINT "group_announcements_community_id_fkey" FOREIGN KEY ("community_id") REFERENCES "public"."communities"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_announcements"
    ADD CONSTRAINT "group_announcements_created_by_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_announcements"
    ADD CONSTRAINT "group_announcements_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."groups"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_invites"
    ADD CONSTRAINT "group_invites_from_user_fkey" FOREIGN KEY ("from_user") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_invites"
    ADD CONSTRAINT "group_invites_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."groups"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_invites"
    ADD CONSTRAINT "group_invites_to_user_fkey" FOREIGN KEY ("to_user") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_members"
    ADD CONSTRAINT "group_members_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."groups"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_members"
    ADD CONSTRAINT "group_members_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_messages"
    ADD CONSTRAINT "group_messages_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."groups"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_messages"
    ADD CONSTRAINT "group_messages_reply_to_id_fkey" FOREIGN KEY ("reply_to_id") REFERENCES "public"."group_messages"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."group_messages"
    ADD CONSTRAINT "group_messages_sender_id_fkey" FOREIGN KEY ("sender_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_poll_votes"
    ADD CONSTRAINT "group_poll_votes_poll_id_fkey" FOREIGN KEY ("poll_id") REFERENCES "public"."group_polls"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_poll_votes"
    ADD CONSTRAINT "group_poll_votes_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_polls"
    ADD CONSTRAINT "group_polls_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."groups"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_polls"
    ADD CONSTRAINT "group_polls_sender_id_fkey" FOREIGN KEY ("sender_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_reads"
    ADD CONSTRAINT "group_reads_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."groups"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."group_reads"
    ADD CONSTRAINT "group_reads_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."groups"
    ADD CONSTRAINT "groups_community_id_fkey" FOREIGN KEY ("community_id") REFERENCES "public"."communities"("id");



ALTER TABLE ONLY "public"."groups"
    ADD CONSTRAINT "groups_owner_id_fkey" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."hidden_messages"
    ADD CONSTRAINT "hidden_messages_message_id_fkey" FOREIGN KEY ("message_id") REFERENCES "public"."messages"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."hidden_messages"
    ADD CONSTRAINT "hidden_messages_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_friendships"
    ADD CONSTRAINT "jamb_friendships_addressee_id_fkey" FOREIGN KEY ("addressee_id") REFERENCES "public"."jamb_profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_friendships"
    ADD CONSTRAINT "jamb_friendships_requester_id_fkey" FOREIGN KEY ("requester_id") REFERENCES "public"."jamb_profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_group_members"
    ADD CONSTRAINT "jamb_group_members_group_id_fkey" FOREIGN KEY ("group_id") REFERENCES "public"."jamb_groups"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_messages"
    ADD CONSTRAINT "jamb_messages_receiver_id_fkey" FOREIGN KEY ("receiver_id") REFERENCES "public"."jamb_profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_messages"
    ADD CONSTRAINT "jamb_messages_sender_id_fkey" FOREIGN KEY ("sender_id") REFERENCES "public"."jamb_profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_profiles"
    ADD CONSTRAINT "jamb_profiles_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_stats"
    ADD CONSTRAINT "jamb_stats_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."jamb_profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_unlocks"
    ADD CONSTRAINT "jamb_unlocks_pack_id_fkey" FOREIGN KEY ("pack_id") REFERENCES "public"."jamb_packs"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."jamb_unlocks"
    ADD CONSTRAINT "jamb_unlocks_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."likes"
    ADD CONSTRAINT "likes_group_message_id_fkey" FOREIGN KEY ("group_message_id") REFERENCES "public"."group_messages"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."likes"
    ADD CONSTRAINT "likes_message_id_fkey" FOREIGN KEY ("message_id") REFERENCES "public"."messages"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."likes"
    ADD CONSTRAINT "likes_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."media_expiry_warnings"
    ADD CONSTRAINT "media_expiry_warnings_group_message_id_fkey" FOREIGN KEY ("group_message_id") REFERENCES "public"."group_messages"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."media_expiry_warnings"
    ADD CONSTRAINT "media_expiry_warnings_message_id_fkey" FOREIGN KEY ("message_id") REFERENCES "public"."messages"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."media_expiry_warnings"
    ADD CONSTRAINT "media_expiry_warnings_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_receiver_id_fkey" FOREIGN KEY ("receiver_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_reply_to_id_fkey" FOREIGN KEY ("reply_to_id") REFERENCES "public"."messages"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."messages"
    ADD CONSTRAINT "messages_sender_id_fkey" FOREIGN KEY ("sender_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."private_reads"
    ADD CONSTRAINT "private_reads_contact_id_fkey" FOREIGN KEY ("contact_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."private_reads"
    ADD CONSTRAINT "private_reads_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."push_subscriptions"
    ADD CONSTRAINT "push_subscriptions_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."status_exclusions"
    ADD CONSTRAINT "status_exclusions_excluded_user_id_fkey" FOREIGN KEY ("excluded_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."status_exclusions"
    ADD CONSTRAINT "status_exclusions_user_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."stories"
    ADD CONSTRAINT "stories_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."story_likes"
    ADD CONSTRAINT "story_likes_story_id_fkey" FOREIGN KEY ("story_id") REFERENCES "public"."stories"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."story_likes"
    ADD CONSTRAINT "story_likes_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."story_views"
    ADD CONSTRAINT "story_views_story_id_fkey" FOREIGN KEY ("story_id") REFERENCES "public"."stories"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."story_views"
    ADD CONSTRAINT "story_views_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tips"
    ADD CONSTRAINT "tips_receiver_id_fkey" FOREIGN KEY ("receiver_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tips"
    ADD CONSTRAINT "tips_sender_id_fkey" FOREIGN KEY ("sender_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."topups"
    ADD CONSTRAINT "topups_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."users"
    ADD CONSTRAINT "users_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."wallet_topups"
    ADD CONSTRAINT "wallet_topups_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id");



ALTER TABLE ONLY "public"."wallets"
    ADD CONSTRAINT "wallets_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE CASCADE;



CREATE POLICY "Admins can update member roles" ON "public"."group_members" FOR UPDATE TO "authenticated" USING (true) WITH CHECK (true);



CREATE POLICY "Anyone can read app settings" ON "public"."app_settings" FOR SELECT USING (true);



CREATE POLICY "Anyone can read app_info" ON "public"."app_info" FOR SELECT TO "authenticated", "anon" USING (true);



CREATE POLICY "Anyone can read comments" ON "public"."comments" FOR SELECT USING (true);



CREATE POLICY "Anyone can read group members" ON "public"."group_members" FOR SELECT USING (true);



CREATE POLICY "Anyone can read group polls" ON "public"."group_polls" FOR SELECT USING (true);



CREATE POLICY "Anyone can read groups" ON "public"."groups" FOR SELECT USING (true);



CREATE POLICY "Anyone can read likes" ON "public"."likes" FOR SELECT USING (true);



CREATE POLICY "Anyone can read poll votes" ON "public"."group_poll_votes" FOR SELECT USING (true);



CREATE POLICY "Anyone can read stickers" ON "public"."stickers" FOR SELECT USING (true);



CREATE POLICY "Anyone can read stories" ON "public"."stories" FOR SELECT USING (true);



CREATE POLICY "Anyone can read story likes" ON "public"."story_likes" FOR SELECT USING (true);



CREATE POLICY "Anyone can read story views" ON "public"."story_views" FOR SELECT USING (true);



CREATE POLICY "Anyone signed in can view stories" ON "public"."stories" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "Communities are viewable by everyone" ON "public"."communities" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "Enable read access for all users" ON "public"."pup_facts" FOR SELECT USING (true);



CREATE POLICY "Enable read access for all users" ON "public"."pup_knowledge" FOR SELECT USING (true);



CREATE POLICY "Group members can read messages" ON "public"."group_messages" FOR SELECT USING ("public"."is_group_member"("group_id", "auth"."uid"()));



CREATE POLICY "Members can insert their own votes" ON "public"."group_poll_votes" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Members can read group_members" ON "public"."group_members" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "Members can read votes" ON "public"."group_poll_votes" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "Members can update their own votes" ON "public"."group_poll_votes" FOR UPDATE TO "authenticated" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Owner can delete group" ON "public"."groups" FOR DELETE USING (("auth"."uid"() = "created_by"));



CREATE POLICY "Owner can update and delete group" ON "public"."groups" FOR UPDATE USING (("auth"."uid"() = "created_by"));



CREATE POLICY "Owners can delete their own communities" ON "public"."communities" FOR DELETE TO "authenticated" USING (("created_by" = "auth"."uid"()));



CREATE POLICY "Owners can update their own communities" ON "public"."communities" FOR UPDATE TO "authenticated" USING (("created_by" = "auth"."uid"())) WITH CHECK (("created_by" = "auth"."uid"()));



CREATE POLICY "Receiver can update invite status" ON "public"."group_invites" FOR UPDATE USING (("auth"."uid"() = "to_user"));



CREATE POLICY "Users can create group polls" ON "public"."group_polls" FOR INSERT WITH CHECK (("auth"."uid"() = "sender_id"));



CREATE POLICY "Users can create groups" ON "public"."groups" FOR INSERT WITH CHECK (("auth"."uid"() = "created_by"));



CREATE POLICY "Users can create their own communities" ON "public"."communities" FOR INSERT TO "authenticated" WITH CHECK (("created_by" = "auth"."uid"()));



CREATE POLICY "Users can delete invites" ON "public"."group_invites" FOR DELETE USING ((("auth"."uid"() = "from_user") OR ("auth"."uid"() = "to_user")));



CREATE POLICY "Users can delete own group messages" ON "public"."group_messages" FOR DELETE USING (("auth"."uid"() = "sender_id"));



CREATE POLICY "Users can delete their invites" ON "public"."group_invites" FOR DELETE USING ((("auth"."uid"() = "to_user") OR ("auth"."uid"() = "from_user")));



CREATE POLICY "Users can delete their own channel post comments" ON "public"."channel_post_comments" FOR DELETE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can dismiss their own warnings" ON "public"."media_expiry_warnings" FOR DELETE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can insert invites" ON "public"."group_invites" FOR INSERT WITH CHECK (("auth"."uid"() = "from_user"));



CREATE POLICY "Users can insert own profile" ON "public"."users" FOR INSERT WITH CHECK (("auth"."uid"() = "id"));



CREATE POLICY "Users can insert own stories" ON "public"."stories" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "Users can insert own wallet" ON "public"."wallets" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "Users can insert tips they send" ON "public"."cash_tips" FOR INSERT WITH CHECK (("auth"."uid"() = "sender_id"));



CREATE POLICY "Users can join groups as themselves" ON "public"."group_members" FOR INSERT TO "authenticated" WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage chat requests" ON "public"."chat_requests" USING ((("auth"."uid"() = "from_user") OR ("auth"."uid"() = "to_user")));



CREATE POLICY "Users can manage own comments" ON "public"."comments" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage own contacts" ON "public"."contacts" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage own exclusions" ON "public"."status_exclusions" USING (("auth"."uid"() = "owner_id"));



CREATE POLICY "Users can manage own group reads" ON "public"."group_reads" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage own likes" ON "public"."likes" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage own membership" ON "public"."group_members" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage own messages" ON "public"."messages" USING ((("auth"."uid"() = "sender_id") OR ("auth"."uid"() = "receiver_id")));



CREATE POLICY "Users can manage own push subscriptions" ON "public"."push_subscriptions" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage own stories" ON "public"."stories" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage own votes" ON "public"."group_poll_votes" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage story likes" ON "public"."story_likes" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can manage story views" ON "public"."story_views" USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can read all profiles" ON "public"."users" FOR SELECT USING (true);



CREATE POLICY "Users can read invites sent to them" ON "public"."group_invites" FOR SELECT USING ((("auth"."uid"() = "from_user") OR ("auth"."uid"() = "to_user")));



CREATE POLICY "Users can see contacts where they appear" ON "public"."contacts" FOR SELECT USING (("auth"."uid"() = "contact_id"));



CREATE POLICY "Users can send group messages" ON "public"."group_messages" FOR INSERT WITH CHECK (("auth"."uid"() = "sender_id"));



CREATE POLICY "Users can send invites" ON "public"."group_invites" FOR INSERT WITH CHECK (("auth"."uid"() = "from_user"));



CREATE POLICY "Users can update invites" ON "public"."group_invites" FOR UPDATE USING ((("auth"."uid"() = "from_user") OR ("auth"."uid"() = "to_user")));



CREATE POLICY "Users can update own profile" ON "public"."users" FOR UPDATE USING (("auth"."uid"() = "id"));



CREATE POLICY "Users can update own wallet" ON "public"."wallets" FOR UPDATE TO "authenticated" USING (("user_id" = "auth"."uid"())) WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "Users can update their own channel post comments" ON "public"."channel_post_comments" FOR UPDATE USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can view own topups" ON "public"."topups" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can view own wallet" ON "public"."wallets" FOR SELECT TO "authenticated" USING (("user_id" = "auth"."uid"()));



CREATE POLICY "Users can view own wallet topups" ON "public"."wallet_topups" FOR SELECT USING (("auth"."uid"() = "user_id"));



CREATE POLICY "Users can view their invites" ON "public"."group_invites" FOR SELECT USING ((("auth"."uid"() = "to_user") OR ("auth"."uid"() = "from_user")));



CREATE POLICY "Users can view their own tips" ON "public"."cash_tips" FOR SELECT USING ((("auth"."uid"() = "sender_id") OR ("auth"."uid"() = "receiver_id")));



CREATE POLICY "Users can view their own warnings" ON "public"."media_expiry_warnings" FOR SELECT USING (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."abuse_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."ad_blocks" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."ad_grants" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."ad_rotation_state" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."ad_sessions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "admins can delete any group message" ON "public"."group_messages" FOR DELETE USING ("public"."is_group_admin"("group_id", "auth"."uid"()));



CREATE POLICY "admins can remove other members" ON "public"."group_members" FOR DELETE USING (((EXISTS ( SELECT 1
   FROM "public"."groups" "g"
  WHERE (("g"."id" = "group_members"."group_id") AND ("g"."created_by" = "auth"."uid"())))) OR (EXISTS ( SELECT 1
   FROM "public"."group_members" "gm"
  WHERE (("gm"."group_id" = "group_members"."group_id") AND ("gm"."user_id" = "auth"."uid"()) AND ("gm"."is_admin" = true))))));



ALTER TABLE "public"."app_info" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."app_settings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."brand_deals" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "brands can create their own deals" ON "public"."brand_deals" FOR INSERT TO "authenticated" WITH CHECK (("brand_id" = "auth"."uid"()));



CREATE POLICY "brands can view their own deals" ON "public"."brand_deals" FOR SELECT TO "authenticated" USING (("brand_id" = "auth"."uid"()));



ALTER TABLE "public"."cash_tips" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "channel_comments_delete_own" ON "public"."channel_post_comments" FOR DELETE USING (("user_id" = "auth"."uid"()));



CREATE POLICY "channel_comments_insert_own" ON "public"."channel_post_comments" FOR INSERT WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "channel_comments_select_all" ON "public"."channel_post_comments" FOR SELECT USING (true);



ALTER TABLE "public"."channel_follow_payments" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "channel_follow_payments_select_own" ON "public"."channel_follow_payments" FOR SELECT USING ((("follower_id" = "auth"."uid"()) OR ("owner_id" = "auth"."uid"())));



ALTER TABLE "public"."channel_follows" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "channel_follows_delete" ON "public"."channel_follows" FOR DELETE USING (("user_id" = "auth"."uid"()));



CREATE POLICY "channel_follows_delete_own" ON "public"."channel_follows" FOR DELETE USING (("user_id" = "auth"."uid"()));



CREATE POLICY "channel_follows_insert_guarded" ON "public"."channel_follows" FOR INSERT WITH CHECK (((("user_id" = "auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."channels" "c"
  WHERE (("c"."id" = "channel_follows"."channel_id") AND ("c"."is_paid" IS NOT TRUE))))) OR (EXISTS ( SELECT 1
   FROM ("public"."channel_join_requests" "r"
     JOIN "public"."channels" "c" ON (("c"."id" = "r"."channel_id")))
  WHERE (("r"."channel_id" = "channel_follows"."channel_id") AND ("r"."from_user" = "channel_follows"."user_id") AND ("r"."to_user" = "auth"."uid"()) AND ("r"."status" = 'accepted'::"text") AND ("c"."is_paid" IS NOT TRUE))))));



CREATE POLICY "channel_follows_select" ON "public"."channel_follows" FOR SELECT USING ((("user_id" = "auth"."uid"()) OR (EXISTS ( SELECT 1
   FROM "public"."channels" "c"
  WHERE (("c"."id" = "channel_follows"."channel_id") AND ("c"."owner_id" = "auth"."uid"()))))));



CREATE POLICY "channel_follows_select_all" ON "public"."channel_follows" FOR SELECT USING (true);



ALTER TABLE "public"."channel_join_requests" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "channel_join_requests_insert_own" ON "public"."channel_join_requests" FOR INSERT WITH CHECK (("from_user" = "auth"."uid"()));



CREATE POLICY "channel_join_requests_select_own" ON "public"."channel_join_requests" FOR SELECT USING ((("from_user" = "auth"."uid"()) OR ("to_user" = "auth"."uid"())));



CREATE POLICY "channel_join_requests_select_own_or_owner" ON "public"."channel_join_requests" FOR SELECT USING ((("from_user" = "auth"."uid"()) OR ("to_user" = "auth"."uid"())));



CREATE POLICY "channel_join_requests_update_owner" ON "public"."channel_join_requests" FOR UPDATE USING (("to_user" = "auth"."uid"()));



CREATE POLICY "channel_likes_delete_own" ON "public"."channel_post_likes" FOR DELETE USING (("user_id" = "auth"."uid"()));



CREATE POLICY "channel_likes_insert_own" ON "public"."channel_post_likes" FOR INSERT WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "channel_likes_select_all" ON "public"."channel_post_likes" FOR SELECT USING (true);



ALTER TABLE "public"."channel_post_comments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."channel_post_likes" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."channel_post_tips" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."channel_posts" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "channel_posts_delete_owner" ON "public"."channel_posts" FOR DELETE USING (("channel_id" IN ( SELECT "channels"."id"
   FROM "public"."channels"
  WHERE ("channels"."owner_id" = "auth"."uid"()))));



CREATE POLICY "channel_posts_insert_owner" ON "public"."channel_posts" FOR INSERT WITH CHECK (("channel_id" IN ( SELECT "channels"."id"
   FROM "public"."channels"
  WHERE ("channels"."owner_id" = "auth"."uid"()))));



CREATE POLICY "channel_posts_select_gated" ON "public"."channel_posts" FOR SELECT USING (((NOT (EXISTS ( SELECT 1
   FROM "public"."channels" "c"
  WHERE (("c"."id" = "channel_posts"."channel_id") AND ("c"."is_gated" OR "c"."has_subscription"))))) OR (EXISTS ( SELECT 1
   FROM "public"."channels" "c"
  WHERE (("c"."id" = "channel_posts"."channel_id") AND ("c"."owner_id" = "auth"."uid"())))) OR (EXISTS ( SELECT 1
   FROM "public"."channel_subscriptions" "s"
  WHERE (("s"."channel_id" = "channel_posts"."channel_id") AND ("s"."user_id" = "auth"."uid"()) AND ("s"."status" = 'active'::"text") AND ("s"."expires_at" > "now"()))))));



CREATE POLICY "channel_posts_update_owner" ON "public"."channel_posts" FOR UPDATE USING (("channel_id" IN ( SELECT "channels"."id"
   FROM "public"."channels"
  WHERE ("channels"."owner_id" = "auth"."uid"()))));



CREATE POLICY "channel_sub_payments_select_own_or_owner" ON "public"."channel_subscription_payments" FOR SELECT USING ((("subscriber_id" = "auth"."uid"()) OR ("owner_id" = "auth"."uid"())));



ALTER TABLE "public"."channel_subscription_payments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."channel_subscriptions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "channel_subscriptions_select_own_or_owner" ON "public"."channel_subscriptions" FOR SELECT USING ((("user_id" = "auth"."uid"()) OR (EXISTS ( SELECT 1
   FROM "public"."channels" "c"
  WHERE (("c"."id" = "channel_subscriptions"."channel_id") AND ("c"."owner_id" = "auth"."uid"()))))));



CREATE POLICY "channel_tips_insert_own" ON "public"."channel_post_tips" FOR INSERT WITH CHECK (("from_user_id" = "auth"."uid"()));



CREATE POLICY "channel_tips_select_own" ON "public"."channel_post_tips" FOR SELECT USING ((("from_user_id" = "auth"."uid"()) OR ("to_user_id" = "auth"."uid"())));



ALTER TABLE "public"."channels" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "channels_delete_own" ON "public"."channels" FOR DELETE USING (("owner_id" = "auth"."uid"()));



CREATE POLICY "channels_insert_own" ON "public"."channels" FOR INSERT WITH CHECK ((("owner_id" = "auth"."uid"()) AND "public"."can_create_channel"("auth"."uid"())));



CREATE POLICY "channels_select_all" ON "public"."channels" FOR SELECT USING (true);



CREATE POLICY "channels_update_own" ON "public"."channels" FOR UPDATE USING (("owner_id" = "auth"."uid"()));



ALTER TABLE "public"."chat_requests" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."comments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."communities" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."contact_settings" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "contact_settings_delete" ON "public"."contact_settings" FOR DELETE USING (("auth"."uid"() = "owner_id"));



CREATE POLICY "contact_settings_insert" ON "public"."contact_settings" FOR INSERT WITH CHECK (("auth"."uid"() = "owner_id"));



CREATE POLICY "contact_settings_select" ON "public"."contact_settings" FOR SELECT USING ((("auth"."uid"() = "owner_id") OR ("auth"."uid"() = "contact_id")));



CREATE POLICY "contact_settings_update" ON "public"."contact_settings" FOR UPDATE USING (("auth"."uid"() = "owner_id"));



ALTER TABLE "public"."contacts" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "creators can respond to their own deals" ON "public"."brand_deals" FOR UPDATE TO "authenticated" USING (("creator_id" = "auth"."uid"())) WITH CHECK (("creator_id" = "auth"."uid"()));



CREATE POLICY "creators can view deals sent to them" ON "public"."brand_deals" FOR SELECT TO "authenticated" USING (("creator_id" = "auth"."uid"()));



CREATE POLICY "delete own hidden_messages" ON "public"."hidden_messages" FOR DELETE USING (("owner_id" = "auth"."uid"()));



ALTER TABLE "public"."fcm_tokens" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "fcm_tokens_delete_own" ON "public"."fcm_tokens" FOR DELETE USING (("user_id" = "auth"."uid"()));



CREATE POLICY "fcm_tokens_insert_own" ON "public"."fcm_tokens" FOR INSERT WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "fcm_tokens_select_own" ON "public"."fcm_tokens" FOR SELECT USING (("user_id" = "auth"."uid"()));



CREATE POLICY "fcm_tokens_update_own" ON "public"."fcm_tokens" FOR UPDATE USING (("user_id" = "auth"."uid"()));



CREATE POLICY "g_ins" ON "public"."jamb_groups" FOR INSERT WITH CHECK (("host_id" = "auth"."uid"()));



CREATE POLICY "g_sel" ON "public"."jamb_groups" FOR SELECT USING ((("host_id" = "auth"."uid"()) OR "public"."jamb_in_group"("id")));



CREATE POLICY "g_upd" ON "public"."jamb_groups" FOR UPDATE USING (("host_id" = "auth"."uid"()));



ALTER TABLE "public"."group_announcements" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "group_announcements_delete_owner" ON "public"."group_announcements" FOR DELETE USING ((EXISTS ( SELECT 1
   FROM "public"."communities" "c"
  WHERE (("c"."id" = "group_announcements"."community_id") AND ("c"."created_by" = "auth"."uid"())))));



CREATE POLICY "group_announcements_insert_owner" ON "public"."group_announcements" FOR INSERT WITH CHECK ((("created_by" = "auth"."uid"()) AND (EXISTS ( SELECT 1
   FROM "public"."communities" "c"
  WHERE (("c"."id" = "group_announcements"."community_id") AND ("c"."created_by" = "auth"."uid"()))))));



CREATE POLICY "group_announcements_select" ON "public"."group_announcements" FOR SELECT USING (true);



ALTER TABLE "public"."group_invites" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."group_members" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."group_messages" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."group_poll_votes" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."group_polls" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."group_reads" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."groups" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."hidden_messages" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "insert own hidden_messages" ON "public"."hidden_messages" FOR INSERT WITH CHECK (("owner_id" = "auth"."uid"()));



ALTER TABLE "public"."jamb_about" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "jamb_about_read" ON "public"."jamb_about" FOR SELECT TO "authenticated", "anon" USING (true);



ALTER TABLE "public"."jamb_bot_config" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."jamb_events" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "jamb_events_insert" ON "public"."jamb_events" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "jamb_fr_accept" ON "public"."jamb_friendships" FOR UPDATE TO "authenticated" USING (("addressee_id" = "auth"."uid"())) WITH CHECK (("addressee_id" = "auth"."uid"()));



CREATE POLICY "jamb_fr_delete" ON "public"."jamb_friendships" FOR DELETE TO "authenticated" USING ((("requester_id" = "auth"."uid"()) OR ("addressee_id" = "auth"."uid"())));



CREATE POLICY "jamb_fr_read" ON "public"."jamb_friendships" FOR SELECT TO "authenticated" USING ((("requester_id" = "auth"."uid"()) OR ("addressee_id" = "auth"."uid"())));



ALTER TABLE "public"."jamb_friendships" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."jamb_group_members" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."jamb_groups" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."jamb_messages" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."jamb_more_explanations" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "jamb_more_explanations_read" ON "public"."jamb_more_explanations" FOR SELECT TO "authenticated", "anon" USING (true);



CREATE POLICY "jamb_msg_read" ON "public"."jamb_messages" FOR SELECT TO "authenticated" USING ((("sender_id" = "auth"."uid"()) OR ("receiver_id" = "auth"."uid"())));



CREATE POLICY "jamb_msg_read_mark" ON "public"."jamb_messages" FOR UPDATE TO "authenticated" USING (("receiver_id" = "auth"."uid"())) WITH CHECK (("receiver_id" = "auth"."uid"()));



CREATE POLICY "jamb_msg_send" ON "public"."jamb_messages" FOR INSERT TO "authenticated" WITH CHECK ((("sender_id" = "auth"."uid"()) AND "public"."jamb_are_friends"("sender_id", "receiver_id")));



ALTER TABLE "public"."jamb_otp_lock" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."jamb_packs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."jamb_profiles" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "jamb_profiles_insert" ON "public"."jamb_profiles" FOR INSERT TO "authenticated" WITH CHECK (("id" = "auth"."uid"()));



CREATE POLICY "jamb_profiles_read" ON "public"."jamb_profiles" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "jamb_profiles_update" ON "public"."jamb_profiles" FOR UPDATE TO "authenticated" USING (("id" = "auth"."uid"())) WITH CHECK (("id" = "auth"."uid"()));



ALTER TABLE "public"."jamb_stats" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "jamb_stats_insert" ON "public"."jamb_stats" FOR INSERT TO "authenticated" WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "jamb_stats_read" ON "public"."jamb_stats" FOR SELECT TO "authenticated" USING ((("user_id" = "auth"."uid"()) OR "public"."jamb_are_friends"("auth"."uid"(), "user_id")));



CREATE POLICY "jamb_stats_update" ON "public"."jamb_stats" FOR UPDATE TO "authenticated" USING (("user_id" = "auth"."uid"())) WITH CHECK (("user_id" = "auth"."uid"()));



ALTER TABLE "public"."jamb_unlocks" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."likes" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."login_attempts" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "m_ins" ON "public"."jamb_group_members" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."jamb_groups" "g"
  WHERE (("g"."id" = "jamb_group_members"."group_id") AND ("g"."host_id" = "auth"."uid"())))));



CREATE POLICY "m_sel" ON "public"."jamb_group_members" FOR SELECT USING ("public"."jamb_in_group"("group_id"));



CREATE POLICY "m_upd" ON "public"."jamb_group_members" FOR UPDATE USING (("user_id" = "auth"."uid"()));



ALTER TABLE "public"."media_expiry_warnings" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "members can delete own group message" ON "public"."group_messages" FOR DELETE USING (("sender_id" = "auth"."uid"()));



ALTER TABLE "public"."messages" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "only channel owner can post" ON "public"."channel_posts" FOR INSERT WITH CHECK (("channel_id" IN ( SELECT "channels"."id"
   FROM "public"."channels"
  WHERE ("channels"."owner_id" = "auth"."uid"()))));



CREATE POLICY "own push subscriptions" ON "public"."push_subscriptions" USING (("auth"."uid"() = "user_id")) WITH CHECK (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."paid_unlocks" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "paid_unlocks_select_own" ON "public"."paid_unlocks" FOR SELECT USING (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."private_reads" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "private_reads_insert" ON "public"."private_reads" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "private_reads_select" ON "public"."private_reads" FOR SELECT USING ((("auth"."uid"() = "user_id") OR ("auth"."uid"() = "contact_id")));



CREATE POLICY "private_reads_update" ON "public"."private_reads" FOR UPDATE USING (("auth"."uid"() = "user_id"));



ALTER TABLE "public"."pup_facts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."pup_knowledge" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."push_subscriptions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "select own hidden_messages" ON "public"."hidden_messages" FOR SELECT USING (("owner_id" = "auth"."uid"()));



CREATE POLICY "select_own_channel_subscription" ON "public"."channel_subscriptions" FOR SELECT TO "authenticated" USING (("user_id" = "auth"."uid"()));



CREATE POLICY "status exclusions are viewable by all authenticated users" ON "public"."status_exclusions" FOR SELECT TO "authenticated" USING (true);



ALTER TABLE "public"."status_exclusions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."stickers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."stories" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "stories are viewable by all authenticated users" ON "public"."stories" FOR SELECT TO "authenticated" USING (true);



ALTER TABLE "public"."story_likes" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "story_likes_delete_own" ON "public"."story_likes" FOR DELETE USING (("auth"."uid"() = "user_id"));



CREATE POLICY "story_likes_insert_own" ON "public"."story_likes" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "story_likes_select_all" ON "public"."story_likes" FOR SELECT USING (("auth"."role"() = 'authenticated'::"text"));



ALTER TABLE "public"."story_views" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "story_views_insert_own" ON "public"."story_views" FOR INSERT WITH CHECK (("auth"."uid"() = "user_id"));



CREATE POLICY "story_views_select_all" ON "public"."story_views" FOR SELECT USING (("auth"."role"() = 'authenticated'::"text"));



ALTER TABLE "public"."tips" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."topups" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."users" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "users can only post own stories" ON "public"."stories" FOR INSERT WITH CHECK (("user_id" = "auth"."uid"()));



CREATE POLICY "users read own unlocks" ON "public"."jamb_unlocks" FOR SELECT TO "authenticated" USING (("user_id" = ( SELECT "auth"."uid"() AS "uid")));



CREATE POLICY "users see tips involving them" ON "public"."tips" FOR SELECT USING ((("auth"."uid"() = "sender_id") OR ("auth"."uid"() = "receiver_id")));



ALTER TABLE "public"."wallet_topups" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."wallets" ENABLE ROW LEVEL SECURITY;




ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";






ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."chat_requests";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."contacts";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."group_invites";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."group_members";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."group_messages";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."group_poll_votes";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."groups";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."jamb_friendships";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."jamb_group_members";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."jamb_groups";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."jamb_messages";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."jamb_more_explanations";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."jamb_profiles";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."jamb_unlocks";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."messages";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."pup_knowledge";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."stories";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."users";






GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";














































































































































































REVOKE ALL ON FUNCTION "public"."activate_vip"("p_user_id" "uuid", "p_plan" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."activate_vip"("p_user_id" "uuid", "p_plan" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."can_create_channel"("p_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."can_create_channel"("p_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."channel_follow_count_sync"() TO "anon";
GRANT ALL ON FUNCTION "public"."channel_follow_count_sync"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."channel_follow_count_sync"() TO "service_role";



GRANT ALL ON FUNCTION "public"."channel_like_count_sync"() TO "anon";
GRANT ALL ON FUNCTION "public"."channel_like_count_sync"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."channel_like_count_sync"() TO "service_role";



GRANT ALL ON FUNCTION "public"."channel_post_count_sync"() TO "anon";
GRANT ALL ON FUNCTION "public"."channel_post_count_sync"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."channel_post_count_sync"() TO "service_role";



GRANT ALL ON FUNCTION "public"."channel_tip_apply"() TO "anon";
GRANT ALL ON FUNCTION "public"."channel_tip_apply"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."channel_tip_apply"() TO "service_role";



GRANT ALL ON FUNCTION "public"."check_login_lock"("p_email" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."check_login_lock"("p_email" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."check_login_lock"("p_email" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."claim_pack_unlock"("p_session" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."claim_pack_unlock"("p_session" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."claim_pack_unlock"("p_session" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."clear_login_lock"("p_email" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."clear_login_lock"("p_email" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."complete_topup"("p_payment_reference" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."complete_topup"("p_payment_reference" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."create_wallet_for_new_user"() TO "anon";
GRANT ALL ON FUNCTION "public"."create_wallet_for_new_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_wallet_for_new_user"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."expire_channel_subscription"("p_user_id" "uuid", "p_channel_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."expire_channel_subscription"("p_user_id" "uuid", "p_channel_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."flag_account"("p_user" "uuid", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."flag_account"("p_user" "uuid", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_pack_content"("p_pack_id" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_pack_content"("p_pack_id" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_pack_content"("p_pack_id" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."grant_pack_from_ad"("p_user" "uuid", "p_pack" "text", "p_oid" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."grant_pack_from_ad"("p_user" "uuid", "p_pack" "text", "p_oid" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."handle_channel_follow_count"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."handle_channel_follow_count"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."handle_channel_post_comment_count"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."handle_channel_post_comment_count"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."handle_channel_post_like_count"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."handle_channel_post_like_count"() TO "service_role";



GRANT ALL ON FUNCTION "public"."is_group_admin"("p_group_id" "uuid", "p_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_group_admin"("p_group_id" "uuid", "p_user_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."is_group_member"("p_group_id" "uuid", "p_user_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_group_member"("p_group_id" "uuid", "p_user_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."jamb_add_default_bot"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."jamb_add_default_bot"() TO "service_role";



GRANT ALL ON FUNCTION "public"."jamb_are_friends"("a" "uuid", "b" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."jamb_are_friends"("a" "uuid", "b" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."jamb_are_friends"("a" "uuid", "b" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."jamb_bot_tick"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."jamb_bot_tick"() TO "service_role";



GRANT ALL ON FUNCTION "public"."jamb_in_group"("g" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."jamb_in_group"("g" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."jamb_in_group"("g" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."jamb_otp_fail"("p_email" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."jamb_otp_fail"("p_email" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."jamb_otp_fail"("p_email" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."jamb_otp_fail"("p_email" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."jamb_otp_ok"("p_email" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."jamb_otp_ok"("p_email" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."jamb_otp_ok"("p_email" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."jamb_otp_ok"("p_email" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."jamb_otp_status"("p_email" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."jamb_otp_status"("p_email" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."jamb_otp_status"("p_email" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."jamb_otp_status"("p_email" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."jamb_send_request"("code" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."jamb_send_request"("code" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."jamb_send_request"("code" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."list_packs"() TO "anon";
GRANT ALL ON FUNCTION "public"."list_packs"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."list_packs"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."my_active_unlocks"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."my_active_unlocks"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."my_active_unlocks"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."next_ad_indices"("p_count" integer, "p_total" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."next_ad_indices"("p_count" integer, "p_total" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."next_zone_ad_indices"("p_count" integer, "p_total" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."next_zone_ad_indices"("p_count" integer, "p_total" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."notify_new_group_message_push"() TO "anon";
GRANT ALL ON FUNCTION "public"."notify_new_group_message_push"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."notify_new_group_message_push"() TO "service_role";



GRANT ALL ON FUNCTION "public"."notify_new_private_message_push"() TO "anon";
GRANT ALL ON FUNCTION "public"."notify_new_private_message_push"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."notify_new_private_message_push"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."protect_channel_protected_columns"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."protect_channel_protected_columns"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."record_login_attempt"("p_email" "text", "p_success" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."record_login_attempt"("p_email" "text", "p_success" boolean) TO "service_role";



REVOKE ALL ON FUNCTION "public"."start_ad_session"("p_pack_id" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."start_ad_session"("p_pack_id" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."start_ad_session"("p_pack_id" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."subscribe_to_channel"("p_user_id" "uuid", "p_channel_id" "uuid", "p_plan" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."subscribe_to_channel"("p_user_id" "uuid", "p_channel_id" "uuid", "p_plan" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."subscribe_to_channel"("p_user_id" "uuid", "p_channel_id" "uuid", "p_plan" "text", "p_auto_renew" boolean) TO "authenticated";
GRANT ALL ON FUNCTION "public"."subscribe_to_channel"("p_user_id" "uuid", "p_channel_id" "uuid", "p_plan" "text", "p_auto_renew" boolean) TO "service_role";



GRANT ALL ON FUNCTION "public"."sync_community_verification"() TO "anon";
GRANT ALL ON FUNCTION "public"."sync_community_verification"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."sync_community_verification"() TO "service_role";



GRANT ALL ON FUNCTION "public"."update_channel_follower_count"() TO "anon";
GRANT ALL ON FUNCTION "public"."update_channel_follower_count"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_channel_follower_count"() TO "service_role";
























GRANT ALL ON TABLE "public"."abuse_log" TO "service_role";



GRANT ALL ON SEQUENCE "public"."abuse_log_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."abuse_log_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."abuse_log_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."ad_blocks" TO "service_role";



GRANT ALL ON TABLE "public"."ad_grants" TO "anon";
GRANT ALL ON TABLE "public"."ad_grants" TO "authenticated";
GRANT ALL ON TABLE "public"."ad_grants" TO "service_role";



GRANT ALL ON TABLE "public"."ad_rotation_state" TO "anon";
GRANT ALL ON TABLE "public"."ad_rotation_state" TO "authenticated";
GRANT ALL ON TABLE "public"."ad_rotation_state" TO "service_role";



GRANT ALL ON TABLE "public"."ad_sessions" TO "service_role";



GRANT ALL ON TABLE "public"."app_info" TO "anon";
GRANT ALL ON TABLE "public"."app_info" TO "authenticated";
GRANT ALL ON TABLE "public"."app_info" TO "service_role";



GRANT ALL ON TABLE "public"."app_settings" TO "anon";
GRANT ALL ON TABLE "public"."app_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."app_settings" TO "service_role";



GRANT ALL ON TABLE "public"."brand_deals" TO "anon";
GRANT ALL ON TABLE "public"."brand_deals" TO "authenticated";
GRANT ALL ON TABLE "public"."brand_deals" TO "service_role";



GRANT ALL ON TABLE "public"."cash_tips" TO "anon";
GRANT ALL ON TABLE "public"."cash_tips" TO "authenticated";
GRANT ALL ON TABLE "public"."cash_tips" TO "service_role";



GRANT ALL ON TABLE "public"."channel_follow_payments" TO "anon";
GRANT ALL ON TABLE "public"."channel_follow_payments" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_follow_payments" TO "service_role";



GRANT ALL ON TABLE "public"."channel_follows" TO "anon";
GRANT ALL ON TABLE "public"."channel_follows" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_follows" TO "service_role";



GRANT ALL ON TABLE "public"."channel_join_requests" TO "anon";
GRANT ALL ON TABLE "public"."channel_join_requests" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_join_requests" TO "service_role";



GRANT ALL ON TABLE "public"."channel_post_comments" TO "anon";
GRANT ALL ON TABLE "public"."channel_post_comments" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_post_comments" TO "service_role";



GRANT ALL ON TABLE "public"."channel_post_likes" TO "anon";
GRANT ALL ON TABLE "public"."channel_post_likes" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_post_likes" TO "service_role";



GRANT ALL ON TABLE "public"."channel_post_tips" TO "anon";
GRANT ALL ON TABLE "public"."channel_post_tips" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_post_tips" TO "service_role";



GRANT INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN,UPDATE ON TABLE "public"."channel_posts" TO "anon";
GRANT INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN,UPDATE ON TABLE "public"."channel_posts" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_posts" TO "service_role";



GRANT SELECT("id") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("id") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("channel_id") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("channel_id") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("caption") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("caption") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("media_type") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("media_type") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("like_count") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("like_count") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("comment_count") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("comment_count") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("tip_total_dg") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("tip_total_dg") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("created_at") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("created_at") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("price_dg") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("price_dg") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("preview_text") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("preview_text") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("expires_at") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("expires_at") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("sponsor_deal_id") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("sponsor_deal_id") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("sponsor_name") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("sponsor_name") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("cta_url") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("cta_url") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("cta_label") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("cta_label") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("price_usd") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("price_usd") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("price_ngn") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("price_ngn") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT SELECT("preview_media_url") ON TABLE "public"."channel_posts" TO "anon";
GRANT SELECT("preview_media_url") ON TABLE "public"."channel_posts" TO "authenticated";



GRANT ALL ON TABLE "public"."channel_subscriptions" TO "anon";
GRANT ALL ON TABLE "public"."channel_subscriptions" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_subscriptions" TO "service_role";



GRANT SELECT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."channels" TO "anon";
GRANT SELECT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."channels" TO "authenticated";
GRANT ALL ON TABLE "public"."channels" TO "service_role";



GRANT INSERT("id"),UPDATE("id") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("id"),UPDATE("id") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("owner_id"),UPDATE("owner_id") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("owner_id"),UPDATE("owner_id") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("name"),UPDATE("name") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("name"),UPDATE("name") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("handle"),UPDATE("handle") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("handle"),UPDATE("handle") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("about"),UPDATE("about") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("about"),UPDATE("about") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("avatar_url"),UPDATE("avatar_url") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("avatar_url"),UPDATE("avatar_url") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("avatar_public_id"),UPDATE("avatar_public_id") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("avatar_public_id"),UPDATE("avatar_public_id") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("banner_url"),UPDATE("banner_url") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("banner_url"),UPDATE("banner_url") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("banner_public_id"),UPDATE("banner_public_id") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("banner_public_id"),UPDATE("banner_public_id") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("is_gated"),UPDATE("is_gated") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("is_gated"),UPDATE("is_gated") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("price_usd"),UPDATE("price_usd") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("price_usd"),UPDATE("price_usd") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("price_ngn"),UPDATE("price_ngn") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("price_ngn"),UPDATE("price_ngn") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("post_count"),UPDATE("post_count") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("post_count"),UPDATE("post_count") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("created_at"),UPDATE("created_at") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("created_at"),UPDATE("created_at") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("is_paid"),UPDATE("is_paid") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("is_paid"),UPDATE("is_paid") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("price_dg"),UPDATE("price_dg") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("price_dg"),UPDATE("price_dg") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("is_private"),UPDATE("is_private") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("is_private"),UPDATE("is_private") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("has_subscription"),UPDATE("has_subscription") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("has_subscription"),UPDATE("has_subscription") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("sub_price_monthly_ngn"),UPDATE("sub_price_monthly_ngn") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("sub_price_monthly_ngn"),UPDATE("sub_price_monthly_ngn") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("sub_price_yearly_ngn"),UPDATE("sub_price_yearly_ngn") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("sub_price_yearly_ngn"),UPDATE("sub_price_yearly_ngn") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("sub_currency"),UPDATE("sub_currency") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("sub_currency"),UPDATE("sub_currency") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("is_ad_master"),UPDATE("is_ad_master") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("is_ad_master"),UPDATE("is_ad_master") ON TABLE "public"."channels" TO "anon";



GRANT INSERT("is_verified"),UPDATE("is_verified") ON TABLE "public"."channels" TO "authenticated";
GRANT INSERT("is_verified"),UPDATE("is_verified") ON TABLE "public"."channels" TO "anon";



GRANT ALL ON TABLE "public"."paid_unlocks" TO "anon";
GRANT ALL ON TABLE "public"."paid_unlocks" TO "authenticated";
GRANT ALL ON TABLE "public"."paid_unlocks" TO "service_role";



GRANT ALL ON TABLE "public"."channel_posts_secure" TO "anon";
GRANT ALL ON TABLE "public"."channel_posts_secure" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_posts_secure" TO "service_role";



GRANT ALL ON TABLE "public"."channel_subscription_payments" TO "anon";
GRANT ALL ON TABLE "public"."channel_subscription_payments" TO "authenticated";
GRANT ALL ON TABLE "public"."channel_subscription_payments" TO "service_role";



GRANT ALL ON TABLE "public"."chat_requests" TO "anon";
GRANT ALL ON TABLE "public"."chat_requests" TO "authenticated";
GRANT ALL ON TABLE "public"."chat_requests" TO "service_role";



GRANT ALL ON TABLE "public"."comments" TO "anon";
GRANT ALL ON TABLE "public"."comments" TO "authenticated";
GRANT ALL ON TABLE "public"."comments" TO "service_role";



GRANT ALL ON TABLE "public"."communities" TO "anon";
GRANT ALL ON TABLE "public"."communities" TO "authenticated";
GRANT ALL ON TABLE "public"."communities" TO "service_role";



GRANT ALL ON TABLE "public"."contact_settings" TO "anon";
GRANT ALL ON TABLE "public"."contact_settings" TO "authenticated";
GRANT ALL ON TABLE "public"."contact_settings" TO "service_role";



GRANT ALL ON TABLE "public"."contacts" TO "anon";
GRANT ALL ON TABLE "public"."contacts" TO "authenticated";
GRANT ALL ON TABLE "public"."contacts" TO "service_role";



GRANT ALL ON TABLE "public"."fcm_tokens" TO "anon";
GRANT ALL ON TABLE "public"."fcm_tokens" TO "authenticated";
GRANT ALL ON TABLE "public"."fcm_tokens" TO "service_role";



GRANT ALL ON TABLE "public"."group_announcements" TO "anon";
GRANT ALL ON TABLE "public"."group_announcements" TO "authenticated";
GRANT ALL ON TABLE "public"."group_announcements" TO "service_role";



GRANT ALL ON TABLE "public"."group_invites" TO "anon";
GRANT ALL ON TABLE "public"."group_invites" TO "authenticated";
GRANT ALL ON TABLE "public"."group_invites" TO "service_role";



GRANT ALL ON TABLE "public"."group_members" TO "anon";
GRANT ALL ON TABLE "public"."group_members" TO "authenticated";
GRANT ALL ON TABLE "public"."group_members" TO "service_role";



GRANT INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN,UPDATE ON TABLE "public"."group_messages" TO "anon";
GRANT INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN,UPDATE ON TABLE "public"."group_messages" TO "authenticated";
GRANT ALL ON TABLE "public"."group_messages" TO "service_role";



GRANT SELECT("id") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("group_id") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("sender_id") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("content") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("file_type") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("reply_to_id") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("created_at") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("expiry_warned") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("preview_text") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("price_usd") ON TABLE "public"."group_messages" TO "authenticated";



GRANT SELECT("price_ngn") ON TABLE "public"."group_messages" TO "authenticated";



GRANT ALL ON TABLE "public"."group_messages_secure" TO "anon";
GRANT ALL ON TABLE "public"."group_messages_secure" TO "authenticated";
GRANT ALL ON TABLE "public"."group_messages_secure" TO "service_role";



GRANT ALL ON TABLE "public"."group_poll_votes" TO "anon";
GRANT ALL ON TABLE "public"."group_poll_votes" TO "authenticated";
GRANT ALL ON TABLE "public"."group_poll_votes" TO "service_role";



GRANT ALL ON TABLE "public"."group_polls" TO "anon";
GRANT ALL ON TABLE "public"."group_polls" TO "authenticated";
GRANT ALL ON TABLE "public"."group_polls" TO "service_role";



GRANT ALL ON TABLE "public"."group_reads" TO "anon";
GRANT ALL ON TABLE "public"."group_reads" TO "authenticated";
GRANT ALL ON TABLE "public"."group_reads" TO "service_role";



GRANT ALL ON TABLE "public"."groups" TO "anon";
GRANT ALL ON TABLE "public"."groups" TO "authenticated";
GRANT ALL ON TABLE "public"."groups" TO "service_role";



GRANT ALL ON TABLE "public"."hidden_messages" TO "anon";
GRANT ALL ON TABLE "public"."hidden_messages" TO "authenticated";
GRANT ALL ON TABLE "public"."hidden_messages" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_about" TO "anon";
GRANT ALL ON TABLE "public"."jamb_about" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_about" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_bot_config" TO "anon";
GRANT ALL ON TABLE "public"."jamb_bot_config" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_bot_config" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_events" TO "service_role";
GRANT INSERT ON TABLE "public"."jamb_events" TO "authenticated";



GRANT ALL ON TABLE "public"."jamb_event_summary" TO "service_role";



GRANT ALL ON SEQUENCE "public"."jamb_events_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."jamb_events_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."jamb_events_id_seq" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."jamb_friendships" TO "anon";
GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."jamb_friendships" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_friendships" TO "service_role";



GRANT UPDATE("status") ON TABLE "public"."jamb_friendships" TO "authenticated";



GRANT ALL ON TABLE "public"."jamb_group_members" TO "anon";
GRANT ALL ON TABLE "public"."jamb_group_members" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_group_members" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_groups" TO "anon";
GRANT ALL ON TABLE "public"."jamb_groups" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_groups" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_messages" TO "anon";
GRANT ALL ON TABLE "public"."jamb_messages" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_messages" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_more_explanations" TO "anon";
GRANT ALL ON TABLE "public"."jamb_more_explanations" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_more_explanations" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_otp_lock" TO "anon";
GRANT ALL ON TABLE "public"."jamb_otp_lock" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_otp_lock" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_packs" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_profiles" TO "anon";
GRANT ALL ON TABLE "public"."jamb_profiles" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_profiles" TO "service_role";



GRANT ALL ON TABLE "public"."jamb_stats" TO "anon";
GRANT ALL ON TABLE "public"."jamb_stats" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_stats" TO "service_role";



GRANT SELECT,MAINTAIN ON TABLE "public"."jamb_unlocks" TO "anon";
GRANT SELECT,MAINTAIN ON TABLE "public"."jamb_unlocks" TO "authenticated";
GRANT ALL ON TABLE "public"."jamb_unlocks" TO "service_role";



GRANT ALL ON TABLE "public"."likes" TO "anon";
GRANT ALL ON TABLE "public"."likes" TO "authenticated";
GRANT ALL ON TABLE "public"."likes" TO "service_role";



GRANT ALL ON TABLE "public"."login_attempts" TO "service_role";



GRANT ALL ON TABLE "public"."media_expiry_warnings" TO "anon";
GRANT ALL ON TABLE "public"."media_expiry_warnings" TO "authenticated";
GRANT ALL ON TABLE "public"."media_expiry_warnings" TO "service_role";



GRANT ALL ON TABLE "public"."messages" TO "anon";
GRANT ALL ON TABLE "public"."messages" TO "authenticated";
GRANT ALL ON TABLE "public"."messages" TO "service_role";



GRANT ALL ON TABLE "public"."private_reads" TO "anon";
GRANT ALL ON TABLE "public"."private_reads" TO "authenticated";
GRANT ALL ON TABLE "public"."private_reads" TO "service_role";



GRANT ALL ON TABLE "public"."pup_facts" TO "anon";
GRANT ALL ON TABLE "public"."pup_facts" TO "authenticated";
GRANT ALL ON TABLE "public"."pup_facts" TO "service_role";



GRANT ALL ON SEQUENCE "public"."pup_facts_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."pup_facts_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."pup_facts_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."pup_knowledge" TO "anon";
GRANT ALL ON TABLE "public"."pup_knowledge" TO "authenticated";
GRANT ALL ON TABLE "public"."pup_knowledge" TO "service_role";



GRANT ALL ON TABLE "public"."push_subscriptions" TO "anon";
GRANT ALL ON TABLE "public"."push_subscriptions" TO "authenticated";
GRANT ALL ON TABLE "public"."push_subscriptions" TO "service_role";



GRANT ALL ON TABLE "public"."status_exclusions" TO "anon";
GRANT ALL ON TABLE "public"."status_exclusions" TO "authenticated";
GRANT ALL ON TABLE "public"."status_exclusions" TO "service_role";



GRANT ALL ON TABLE "public"."stickers" TO "anon";
GRANT ALL ON TABLE "public"."stickers" TO "authenticated";
GRANT ALL ON TABLE "public"."stickers" TO "service_role";



GRANT ALL ON SEQUENCE "public"."stickers_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."stickers_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."stickers_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."stories" TO "anon";
GRANT ALL ON TABLE "public"."stories" TO "authenticated";
GRANT ALL ON TABLE "public"."stories" TO "service_role";



GRANT ALL ON TABLE "public"."story_likes" TO "anon";
GRANT ALL ON TABLE "public"."story_likes" TO "authenticated";
GRANT ALL ON TABLE "public"."story_likes" TO "service_role";



GRANT ALL ON TABLE "public"."story_views" TO "anon";
GRANT ALL ON TABLE "public"."story_views" TO "authenticated";
GRANT ALL ON TABLE "public"."story_views" TO "service_role";



GRANT ALL ON TABLE "public"."suspicious_accounts" TO "service_role";



GRANT ALL ON TABLE "public"."tips" TO "anon";
GRANT ALL ON TABLE "public"."tips" TO "authenticated";
GRANT ALL ON TABLE "public"."tips" TO "service_role";



GRANT ALL ON TABLE "public"."topups" TO "anon";
GRANT ALL ON TABLE "public"."topups" TO "authenticated";
GRANT ALL ON TABLE "public"."topups" TO "service_role";



GRANT SELECT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."users" TO "anon";
GRANT SELECT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."users" TO "authenticated";
GRANT ALL ON TABLE "public"."users" TO "service_role";



GRANT INSERT("id") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("id") ON TABLE "public"."users" TO "anon";



GRANT INSERT("name"),UPDATE("name") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("name"),UPDATE("name") ON TABLE "public"."users" TO "anon";



GRANT INSERT("email") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("email") ON TABLE "public"."users" TO "anon";



GRANT INSERT("chat_code"),UPDATE("chat_code") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("chat_code"),UPDATE("chat_code") ON TABLE "public"."users" TO "anon";



GRANT INSERT("avatar_url"),UPDATE("avatar_url") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("avatar_url"),UPDATE("avatar_url") ON TABLE "public"."users" TO "anon";



GRANT INSERT("about"),UPDATE("about") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("about"),UPDATE("about") ON TABLE "public"."users" TO "anon";



GRANT INSERT("created_at") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("created_at") ON TABLE "public"."users" TO "anon";



GRANT INSERT("avatar_public_id"),UPDATE("avatar_public_id") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("avatar_public_id"),UPDATE("avatar_public_id") ON TABLE "public"."users" TO "anon";



GRANT INSERT("is_vip"),UPDATE("is_vip") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("is_vip"),UPDATE("is_vip") ON TABLE "public"."users" TO "anon";



GRANT INSERT("vip_plan"),UPDATE("vip_plan") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("vip_plan"),UPDATE("vip_plan") ON TABLE "public"."users" TO "anon";



GRANT INSERT("vip_expires_at"),UPDATE("vip_expires_at") ON TABLE "public"."users" TO "authenticated";
GRANT INSERT("vip_expires_at"),UPDATE("vip_expires_at") ON TABLE "public"."users" TO "anon";



GRANT ALL ON TABLE "public"."wallet_topups" TO "anon";
GRANT ALL ON TABLE "public"."wallet_topups" TO "authenticated";
GRANT ALL ON TABLE "public"."wallet_topups" TO "service_role";



GRANT SELECT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."wallets" TO "anon";
GRANT SELECT,INSERT,REFERENCES,DELETE,TRIGGER,TRUNCATE,MAINTAIN ON TABLE "public"."wallets" TO "authenticated";
GRANT ALL ON TABLE "public"."wallets" TO "service_role";



GRANT INSERT("user_id"),UPDATE("user_id") ON TABLE "public"."wallets" TO "authenticated";
GRANT INSERT("user_id"),UPDATE("user_id") ON TABLE "public"."wallets" TO "anon";



GRANT INSERT("updated_at"),UPDATE("updated_at") ON TABLE "public"."wallets" TO "authenticated";
GRANT INSERT("updated_at"),UPDATE("updated_at") ON TABLE "public"."wallets" TO "anon";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";































