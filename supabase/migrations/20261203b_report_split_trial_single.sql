-- 実績を「体験の本数」と「都度払いの本数・料金の合計」に分けて返す（都度払いを％で計算できるように）
create or replace function public.trainer_month_report(p_key text, p_month date)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare m0 date := date_trunc('month', p_month)::date; m1 date := (date_trunc('month', p_month) + interval '1 month')::date;
begin
  if p_key is null or p_key <> (select key from public.report_secret where id = 1) then raise exception 'BAD_KEY'; end if;
  return jsonb_build_object(
    'month', m0,
    'trainers', coalesce((select jsonb_agg(jsonb_build_object(
        'id', t.id, 'name', t.name,
        'fixed_sessions', (select count(*) from public.bookings b where b.trainer_id = t.id and b.status = 'done'
                             and b.pay_type in ('trial','single') and b.on_date >= m0 and b.on_date < m1),
        'trial_sessions', (select count(*) from public.bookings b where b.trainer_id = t.id and b.status = 'done'
                             and b.pay_type = 'trial' and b.on_date >= m0 and b.on_date < m1),
        'single_sessions', (select count(*) from public.bookings b where b.trainer_id = t.id and b.status = 'done'
                             and b.pay_type = 'single' and b.on_date >= m0 and b.on_date < m1),
        'single_value', (select coalesce(sum(b.price), 0) from public.bookings b where b.trainer_id = t.id and b.status = 'done'
                             and b.pay_type = 'single' and b.on_date >= m0 and b.on_date < m1),
        'fee_total', (select coalesce(sum(b.fee), 0) from public.bookings b where b.trainer_id = t.id and b.status = 'done'
                        and b.on_date >= m0 and b.on_date < m1),
        'ticket_sessions', (select count(*) from public.bookings b join public.passes p on p.id = b.pass_id
                              where p.seller_id = t.id and b.status = 'done' and b.on_date >= m0 and b.on_date < m1),
        'ticket_value', (select coalesce(sum(pl.price::numeric / nullif(pl.sessions + pl.bonus, 0)), 0)
                           from public.bookings b join public.passes p on p.id = b.pass_id join public.plans pl on pl.id = p.plan_id
                           where p.seller_id = t.id and b.status = 'done' and b.on_date >= m0 and b.on_date < m1),
        'ticket_detail', (select coalesce(jsonb_agg(jsonb_build_object('customer', c.name, 'label', p.label, 'count', x.n,
                              'unit', round(pl.price::numeric / nullif(pl.sessions + pl.bonus, 0), 2)) order by c.name), '[]'::jsonb)
                            from (select b.pass_id, count(*) n from public.bookings b where b.status = 'done' and b.on_date >= m0 and b.on_date < m1 and b.pass_id is not null group by b.pass_id) x
                            join public.passes p on p.id = x.pass_id join public.plans pl on pl.id = p.plan_id join public.customers c on c.id = p.customer_id
                            where p.seller_id = t.id)
      ) order by t.sort, t.created_at) from public.trainers t), '[]'::jsonb),
    'unassigned_ticket_sessions', (select count(*) from public.bookings b join public.passes p on p.id = b.pass_id
                                     where p.seller_id is null and b.status = 'done' and b.on_date >= m0 and b.on_date < m1),
    'unsettled', (select count(*) from public.bookings b where b.status is null and b.on_date >= m0 and b.on_date < m1
                    and b.on_date < (now() at time zone 'Asia/Tokyo')::date)
  );
end $$;

