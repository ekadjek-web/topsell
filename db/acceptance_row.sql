-- WB пишет «Услугу по обработке Товара» (приёмку) на артикул без размера.
-- app_product_sizes отдаёт acc — сумму приёмки по строке, чтобы сайт назвал такую строку «Оплата за приёмку» (Эка, 2026-12-28).
do $$
declare d text;
begin
  select pg_get_functiondef('app_product_sizes(uuid,date,date)'::regprocedure) into d;
  if position('as acc,' in d) = 0 then
    if position('sum(penalty + storage + acceptance) as ow,' in d) = 0 or position('''lc'', round(lc), ' in d) = 0 then raise exception 'нет места для acc в app_product_sizes'; end if;
    d := replace(d, 'sum(penalty + storage + acceptance) as ow,', 'sum(penalty + storage + acceptance) as ow, sum(acceptance) as acc,');
    d := replace(d, '''lc'', round(lc), ', '''lc'', round(lc), ''acc'', round(acc), ');
    execute d;
  end if;
end $$;
