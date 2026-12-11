-- ═══════════════════════════════════════════════════════════════
-- 33_renegotiate_once.sql — 副部長「再次議價」：已定案 → 已核定，保留定案價，每單限一次
--
-- 【為什麼要有這支】使用者 2026-12-11 要求：議價定案後可再議價一次，只有副部長、一次為限。
--   與 db/32「撤回定案」的差別：撤回會把單價還原成原報價、抹零歸零；
--   再次議價**不動價格**，從第一輪定案價接著往下議，定案時回合數 +1（close_quote_case 原樣沿用）。
--
-- 【一次為限】quote_reopens 加 kind 欄（reopen／renego），renego 每單只能一筆——
--   RPC 先查、唯一索引再兜底，前端或併發都繞不過。撤回定案不受影響、也不會重置次數。
--
-- 【權限】沿用 db/32 的交易旗標 dexin.reopen：狀態機的 closed→approved 只在旗標開時放行，
--   所以不用重建 guard 函式；抹零沒變，round_off 守門也不會觸發。
-- ═══════════════════════════════════════════════════════════════

alter table quote_reopens add column if not exists kind text not null default 'reopen';
alter table quote_reopens drop constraint if exists quote_reopens_kind_check;
alter table quote_reopens add constraint quote_reopens_kind_check check (kind in ('reopen', 'renego'));
create unique index if not exists quote_reopens_renego_once on quote_reopens (quote_id) where kind = 'renego';

create or replace function renegotiate_quote_case(p_quote_id uuid, p_reason text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_status text;
  v_round  numeric;
  v_lines  jsonb;
begin
  if not is_vice_director() then
    raise exception '只有行政管理部副部長可以再次議價'
      using errcode = 'insufficient_privilege';
  end if;
  if nullif(btrim(coalesce(p_reason, '')), '') is null then
    raise exception '再次議價必須填寫理由' using errcode = 'check_violation';
  end if;

  select status, round_off into v_status, v_round from quotes where id = p_quote_id for update;
  if not found then
    raise exception '查無此報價單：%', p_quote_id using errcode = 'check_violation';
  end if;
  if v_status <> 'closed' then
    raise exception '本單狀態為「%」，只有已定案的單可以再次議價', v_status
      using errcode = 'check_violation';
  end if;
  if exists (select 1 from quote_reopens where quote_id = p_quote_id and kind = 'renego') then
    raise exception '本單已再次議價過，再次議價以一次為限' using errcode = 'check_violation';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'line_id', id, 'name', name, 'unit_price', unit_price, 'orig_price', orig_price)
           order by section_id, sort), '[]'::jsonb)
    into v_lines from quote_lines where quote_id = p_quote_id;

  insert into quote_reopens (quote_id, reopened_by, reason, prev_round_off, prev_lines, kind)
  values (p_quote_id, auth.uid(), btrim(p_reason), coalesce(v_round, 0), v_lines, 'renego');

  -- 價格、抹零都不動，只把狀態放回已核定
  perform set_config('dexin.reopen', 'on', true);
  update quotes set status = 'approved', updated_at = now() where id = p_quote_id;
  perform set_config('dexin.reopen', '', true);

  return jsonb_build_object('ok', true);
end $$;
grant execute on function renegotiate_quote_case(uuid, text) to authenticated;


-- ═══ 驗收（每列 detail 都應是 OK 開頭）══════════════════════════
select 'renegotiate_quote_case 副部長閘門' as item,
       case when count(*) = 1 and bool_and(prosecdef) and bool_and(position('is_vice_director' in prosrc) > 0)
            then 'OK' else '✗' end as detail
  from pg_proc where proname = 'renegotiate_quote_case'
union all
select 'renego 一次唯一索引',
       case when count(*) = 1 then 'OK' else '✗' end
  from pg_indexes where indexname = 'quote_reopens_renego_once';
