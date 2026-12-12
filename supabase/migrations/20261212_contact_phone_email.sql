-- お客さんの連絡先を「電話番号」と「メールアドレス」の2つに分けて、予約・申し込み時はどちらも必須にする。
-- 既存の contact 列は「電話 / メール」の表示用として残す（管理画面・通知はそのまま使える）。

alter table public.customers add column if not exists phone text;
alter table public.customers add column if not exists email text;

-- 電話番号：全角を半角にして、記号を除いた数字が10〜15桁（先頭の+は可）
create or replace function public.clean_phone(p text)
returns text language plpgsql immutable set search_path to '' as $$
declare v text := trim(translate(coalesce(p, ''), '０１２３４５６７８９＋－ー−（）　', '0123456789+---() '));
begin
  if v = '' then return null; end if;
  if regexp_replace(v, '[\s\-()]', '', 'g') !~ '^\+?[0-9]{10,15}$' then raise exception 'PHONE_INVALID'; end if;
  return left(v, 30);
end $$;

-- メールアドレス：全角の＠．を半角にして小文字化、xxx@yyy.zz の形
create or replace function public.clean_email(p text)
returns text language plpgsql immutable set search_path to '' as $$
declare v text := lower(trim(translate(coalesce(p, ''), '＠．　', '@. ')));
begin
  if v = '' then return null; end if;
  if length(v) > 254 or v !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'EMAIL_INVALID'; end if;
  return v;
end $$;

-- 予約（新しい引数：p_phone, p_email）
create or replace function public.book(p_token uuid, p_name text, p_phone text, p_email text, p_date date, p_time time, p_trainer uuid, p_pay text, p_pass uuid, p_note text)
returns jsonb language plpgsql security definer set search_path to '' as $function$
declare
  s public.settings; c public.customers; p public.passes; t record;
  v_now timestamp := now() at time zone 'Asia/Tokyo';
  v_min int; v_price int; v_id uuid;
  v_name text := left(trim(coalesce(p_name, '')), 60);
  v_phone text := public.clean_phone(p_phone);
  v_email text := public.clean_email(p_email);
  v_given boolean := v_name <> '' or v_phone is not null or v_email is not null;
begin
  select * into s from public.settings where id = 1;
  if p_token is null or v_given then
    if v_name = '' then raise exception 'NAME_REQUIRED'; end if;
    if v_phone is null or v_email is null then raise exception 'CONTACT_REQUIRED'; end if;
  end if;
  if p_token is not null then
    select * into c from public.customers where token = p_token;
    if not found then raise exception 'CUSTOMER_NOT_FOUND'; end if;
    if v_given then
      update public.customers set name = v_name, phone = v_phone, email = v_email, contact = left(v_phone || ' / ' || v_email, 300)
      where id = c.id returning * into c;
    end if;
  else
    insert into public.customers(name, phone, email, contact) values (v_name, v_phone, v_email, left(v_phone || ' / ' || v_email, 300)) returning * into c;
  end if;
  perform pg_advisory_xact_lock(hashtext(c.id::text));

  if p_date < v_now::date or p_date > v_now::date + (s.days_ahead - 1) then raise exception 'OUT_OF_RANGE'; end if;
  if extract(dow from p_date)::int = any(s.closed_weekdays) or p_date = any(s.closed_dates) then raise exception 'CLOSED'; end if;
  v_min := extract(hour from p_time)::int * 60 + extract(minute from p_time)::int;
  if v_min < s.open_hour * 60 or v_min + s.slot_minutes > s.close_hour * 60 or (v_min - s.open_hour * 60) % s.slot_minutes <> 0 then raise exception 'BAD_TIME'; end if;
  if p_date + p_time <= v_now then raise exception 'PAST'; end if;
  if (select count(*) from public.bookings where customer_id = c.id and status is null and on_date >= v_now::date) >= 10 then raise exception 'TOO_MANY'; end if;
  if exists(select 1 from public.bookings where customer_id = c.id and on_date = p_date and start_time = p_time and status is distinct from 'late') then raise exception 'ALREADY'; end if;

  if not exists(select 1 from public.trainers tr where tr.active and (p_trainer is null or tr.id = p_trainer)
      and public.trainer_open_on(tr, p_date, v_min, s.slot_minutes)) then
    raise exception 'TRAINER_OFF';
  end if;

  if p_pay = 'pass' then
    select * into p from public.passes where id = p_pass and customer_id = c.id;
    if not found then raise exception 'PASS_INVALID'; end if;
    if p_date < p.starts_on or p_date > p.expires_on then raise exception 'PASS_EXPIRED'; end if;
    if public.pass_left(p.id) <= 0 then raise exception 'PASS_EMPTY'; end if;
    v_price := 0;
  elsif p_pay = 'trial' then
    if c.trial_used or exists(select 1 from public.bookings where customer_id = c.id) or exists(select 1 from public.passes where customer_id = c.id) then raise exception 'TRIAL_USED'; end if;
    v_price := s.trial_price;
  elsif p_pay = 'single' then
    v_price := s.single_price;
  else raise exception 'BAD_PAY'; end if;

  for t in
    select tr.id, r.fee from public.trainers tr join public.ranks r on r.id = tr.rank_id
    where tr.active and (p_trainer is null or tr.id = p_trainer)
      and public.trainer_open_on(tr, p_date, v_min, s.slot_minutes)
      and not exists(select 1 from public.blocks bl where bl.trainer_id = tr.id and bl.on_date = p_date and bl.start_time = p_time)
    order by tr.sort, tr.created_at
  loop
    begin
      insert into public.bookings(customer_id, trainer_id, on_date, start_time, nominated, pay_type, pass_id, price, fee, note)
      values (c.id, t.id, p_date, p_time, p_trainer is not null, p_pay, case when p_pay = 'pass' then p.id end,
              v_price, case when p_trainer is not null then t.fee else 0 end, nullif(left(trim(coalesce(p_note,'')),500),''))
      returning id into v_id;
      exit;
    exception when unique_violation then null;
    end;
  end loop;
  if v_id is null then raise exception 'SLOT_TAKEN'; end if;
  if p_pay = 'trial' then update public.customers set trial_used = true where id = c.id; end if;
  return jsonb_build_object('token', c.token, 'booking_id', v_id);
end $function$;

-- プラン申し込み（新しい引数：p_phone, p_email）
create or replace function public.apply_plan(p_token uuid, p_name text, p_phone text, p_email text, p_plan text)
returns jsonb language plpgsql security definer set search_path to '' as $function$
declare
  c public.customers;
  v_name text := left(trim(coalesce(p_name, '')), 60);
  v_phone text := public.clean_phone(p_phone);
  v_email text := public.clean_email(p_email);
  v_given boolean := v_name <> '' or v_phone is not null or v_email is not null;
begin
  if not exists(select 1 from public.plans where id = p_plan and active) then raise exception 'BAD_PLAN'; end if;
  if p_token is null or v_given then
    if v_name = '' then raise exception 'NAME_REQUIRED'; end if;
    if v_phone is null or v_email is null then raise exception 'CONTACT_REQUIRED'; end if;
  end if;
  if p_token is not null then
    select * into c from public.customers where token = p_token;
    if not found then raise exception 'CUSTOMER_NOT_FOUND'; end if;
    if v_given then
      update public.customers set name = v_name, phone = v_phone, email = v_email, contact = left(v_phone || ' / ' || v_email, 300) where id = c.id;
    end if;
  else
    insert into public.customers(name, phone, email, contact) values (v_name, v_phone, v_email, left(v_phone || ' / ' || v_email, 300)) returning * into c;
  end if;
  if exists(select 1 from public.applications where customer_id = c.id and plan_id = p_plan and status = 'pending') then raise exception 'ALREADY_APPLIED'; end if;
  if (select count(*) from public.applications where customer_id = c.id and status = 'pending') >= 3 then raise exception 'TOO_MANY'; end if;
  insert into public.applications(customer_id, plan_id) values (c.id, p_plan);
  return jsonb_build_object('token', c.token);
end $function$;

grant execute on function public.book(uuid, text, text, text, date, time, uuid, text, uuid, text) to anon, authenticated;
grant execute on function public.apply_plan(uuid, text, text, text, text) to anon, authenticated;

-- マイページに電話・メールを返す（フォームの自動入力用）
create or replace function public.my_page(p_token uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare c public.customers;
begin
  select * into c from public.customers where token = p_token;
  if not found then return null; end if;
  return jsonb_build_object(
    'name', c.name, 'contact', c.contact, 'phone', c.phone, 'email', c.email,
    'trial_eligible', not c.trial_used
        and not exists(select 1 from public.bookings where customer_id = c.id)
        and not exists(select 1 from public.passes where customer_id = c.id),
    'bookings', coalesce((select jsonb_agg(jsonb_build_object(
        'id', b.id, 'on_date', b.on_date, 'start_time', to_char(b.start_time,'HH24:MI'),
        'trainer', t.name, 'nominated', b.nominated, 'pay_type', b.pay_type, 'pass_label', p.label,
        'price', b.price, 'fee', b.fee, 'note', b.note, 'status', b.status) order by b.on_date, b.start_time)
      from public.bookings b join public.trainers t on t.id = b.trainer_id left join public.passes p on p.id = b.pass_id
      where b.customer_id = c.id), '[]'::jsonb),
    'passes', coalesce((select jsonb_agg(jsonb_build_object(
        'id', p.id, 'label', p.label, 'total', p.sessions + p.bonus, 'bonus', p.bonus,
        'starts_on', p.starts_on, 'expires_on', p.expires_on,
        'used', p.carried_used + (select count(*) from public.bookings b where b.pass_id = p.id and b.status is not null),
        'held', (select count(*) from public.bookings b where b.pass_id = p.id and b.status is null),
        'left', public.pass_left(p.id)) order by p.expires_on)
      from public.passes p where p.customer_id = c.id), '[]'::jsonb),
    'applications', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'plan_id', a.plan_id, 'label', pl.label, 'price', pl.price))
      from public.applications a join public.plans pl on pl.id = a.plan_id
      where a.customer_id = c.id and a.status = 'pending'), '[]'::jsonb)
  );
end $function$;

-- 古い引数（p_contact）の関数は、新しいページの公開後に削除する：
-- drop function public.book(uuid, text, text, date, time, uuid, text, uuid, text);
-- drop function public.apply_plan(uuid, text, text, text);
