-- お客さん用ページのアクセス記録。
-- 端末ごとのランダムなID（visitor）で「1日1人1回」だけ数える。名前・IPなどの個人情報は持たない。
-- kind: visit = ページを開いた / avail = 空き状況を見た / booked = 予約を確定した
create table if not exists public.page_views (
  id bigserial primary key,
  day date not null default (now() at time zone 'Asia/Tokyo')::date,
  visitor uuid not null,
  kind text not null check (kind in ('visit','avail','booked')),
  created_at timestamptz not null default now(),
  unique (day, visitor, kind)
);
alter table public.page_views enable row level security;
revoke all on public.page_views from anon, authenticated;

-- お客さんのブラウザから呼ぶ。同じ人の同じ日の同じ記録は1回だけ。荒らし対策で1日の上限あり。
create or replace function public.log_view(p_visitor uuid, p_kind text)
returns void language plpgsql security definer set search_path = '' as $$
declare d date := (now() at time zone 'Asia/Tokyo')::date;
begin
  if p_visitor is null or p_kind not in ('visit','avail','booked') then return; end if;
  if (select count(*) from public.page_views where day = d) >= 20000 then return; end if;
  insert into public.page_views(day, visitor, kind) values (d, p_visitor, p_kind)
    on conflict (day, visitor, kind) do nothing;
end $$;

-- オーナーだけが見られる日別の集計（直近 p_days 日、今日を含む）。
create or replace function public.view_stats(p_days integer)
returns table(day date, visitors integer, avail integer, booked integer)
language plpgsql stable security definer set search_path = '' as $$
declare t date := (now() at time zone 'Asia/Tokyo')::date;
begin
  if not public.is_admin() then raise exception 'NOT_ADMIN'; end if;
  return query
    select g.d::date,
      count(distinct v.visitor) filter (where v.kind = 'visit')::int,
      count(distinct v.visitor) filter (where v.kind = 'avail')::int,
      count(distinct v.visitor) filter (where v.kind = 'booked')::int
    from generate_series(t - (least(greatest(coalesce(p_days, 14), 1), 90) - 1), t, interval '1 day') g(d)
    left join public.page_views v on v.day = g.d::date
    group by g.d order by g.d desc;
end $$;

revoke all on function public.log_view(uuid, text), public.view_stats(integer) from public;
revoke execute on function public.view_stats(integer) from anon;
grant execute on function public.log_view(uuid, text) to anon, authenticated;
grant execute on function public.view_stats(integer) to authenticated;
