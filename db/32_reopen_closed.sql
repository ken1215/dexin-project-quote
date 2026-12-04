-- ═══════════════════════════════════════════════════════════════
-- 32_reopen_closed.sql — 副部長「撤回定案」：已定案 → 已核定（回到議價前）
--
-- 【為什麼要有這支】使用者 2026-12-04 要求：議價定案後，副部長仍可把報價單回滾。
--   db/29、db/30 刻意不給定案單重開路徑，這支補上唯一一條、而且只給副部長。
--
-- 【回滾做什麼】reopen_quote_case(單號 id, 理由) 一次做完，任何一步失敗整批不寫：
--   1. 先把定案當下的明細單價、原價、抹零存進 quote_reopens 快照（稽核用，只增不改）
--   2. 有議價改過的明細還原：unit_price ← orig_price，orig_price 清空
--   3. 抹零歸零，狀態 closed → approved；之後副部長照原流程重新議價、定案
--   negotiations 歷程不刪：下次定案回合數接著往上加，舊回合仍可查。
--
-- 【權限】狀態機只在 RPC 內設的交易旗標 dexin.reopen=on 時放行 closed→approved，
--   所以前端或 REST 直接改狀態會被擋，避免「狀態回去了、價格沒還原」。
--
-- 【通知】使用者 2026-12-04 指示：議價結果不通知任何人。
--   通知觸發器排除所有進出「已定案」的異動（定案、撤回定案都不寄信）。
--
-- 【作法】比照 db/30、db/31：兩支 guard 函式整支重建（由 db/31 產生，只多下列標 db/32 的段落），
--   trigger 不重掛；只有通知觸發器重掛以改 when 條件（函式本體含密語，不動）。
-- ═══════════════════════════════════════════════════════════════

-- ═══ 1. 快照表 ═════════════════════════════════════════════════
create table if not exists quote_reopens (
  id             bigint generated always as identity primary key,
  quote_id       uuid not null references quotes(id) on delete cascade,
  reopened_by    uuid not null references profiles(id),
  reopened_at    timestamptz not null default now(),
  reason         text not null check (btrim(reason) <> ''),
  prev_round_off numeric not null,
  prev_lines     jsonb not null   -- [{line_id, name, unit_price, orig_price}]，定案當下的樣子
);
create index if not exists quote_reopens_quote_idx on quote_reopens (quote_id, reopened_at desc);
alter table quote_reopens enable row level security;
-- 看得到這張單的人就看得到它的撤回紀錄（沿用 quotes 的 RLS）；寫入只走 RPC，不開任何寫入政策
drop policy if exists quote_reopens_read on quote_reopens;
create policy quote_reopens_read on quote_reopens for select to authenticated
  using (exists (select 1 from quotes q where q.id = quote_id));


-- ═══ 2. 狀態機：加 closed→approved（只在 RPC 內放行）═════════
create or replace function enforce_quote_transition() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  owner    boolean := (old.created_by = auth.uid()) and is_active_user();
  head     boolean := is_dept_head();
  admin    boolean := is_admin();
  vice     boolean := is_vice_director();
  ok       boolean := false;
  zero_cnt int;
begin
  if new.status = old.status then
    return new;
  end if;

  new.returned_at := null;   -- 只有下方兩個退回分支會重新蓋上

  -- 送審與三個核可都要過零元檢查（db/31 起核可也查，審核者改過明細一樣擋）
  -- ⚠️ 依賴前端 persist() 的順序：明細必須在改狀態**之前**就寫進資料庫（見 db/22）。
  if new.status in ('submitted', 'approved_l1', 'approved')
     and old.status in ('draft', 'rejected', 'submitted', 'approved_l1') then
    zero_cnt := quote_zero_unexplained(new.id);
    if zero_cnt > 0 then
      raise exception '有 % 項明細單價為 0 元且未填理由，請在理由欄註明（贈送／業主自購／待報價）', zero_cnt
        using errcode = 'check_violation';
    end if;
  end if;

  case old.status || '->' || new.status
    -- 送審（含退回後修正重送）
    when 'draft->submitted',   'rejected->submitted' then ok := owner or admin;
    -- 退回後回到草稿：前端存檔時自動做，建立者自己來
    when 'rejected->draft' then ok := owner or admin;
    -- 第一關
    when 'submitted->approved_l1' then
      ok := head or admin;
      if ok then
        new.approved_l1_by := auth.uid();
        new.approved_l1_at := now();
      end if;
    when 'submitted->rejected' then ok := head or admin;
    -- 第二關
    when 'approved_l1->approved' then
      ok := admin;
      if ok then
        new.approved_by := auth.uid();
        new.approved_at := now();
        new.l1_skipped  := false;   -- 走完整兩關，清掉可能殘留的越級註記
      end if;
    when 'approved_l1->rejected' then ok := admin;
    -- 越級核定：處長請假時副部長直接放行，留痕給稽核看
    when 'submitted->approved' then
      ok := admin;
      if ok then
        new.approved_by := auth.uid();
        new.approved_at := now();
        new.l1_skipped  := true;
      end if;
    -- 退回上一層級（db/30）：只有副部長；正常核定退一關，越級核定退回處長
    when 'approved->approved_l1' then
      ok := vice and not old.l1_skipped;
      if ok then
        new.approved_by := null;
        new.approved_at := null;
        new.returned_at := now();
      end if;
    when 'approved->submitted' then
      ok := vice and old.l1_skipped;
      if ok then
        new.approved_by := null;
        new.approved_at := null;
        new.l1_skipped  := false;
        new.returned_at := now();
      end if;
    -- 減價定案：只有副部長（2026-10-06 起部長不能定案）
    when 'approved->closed', 'negotiating->closed' then ok := vice;
    -- db/31：核定後的退回／拉回一律只給副部長（部長不行，與 db/30 口徑一致）
    when 'negotiating->approved' then ok := vice;
    when 'approved->rejected' then ok := vice;
    -- db/32：撤回定案只能經 reopen_quote_case（它先還原定案價、存快照才改狀態），
    --   直接打 REST 把 closed 改回 approved 一律不放行。
    when 'closed->approved' then
      -- coalesce 不可省：旗標沒設時是 NULL，ok 變 NULL，下面 if not ok 就不會擋（乾跑實測過）
      ok := vice and coalesce(current_setting('dexin.reopen', true), '') = 'on';
    else ok := false;
  end case;

  if not ok then
    raise exception '不允許的簽核動作：% → %（權限不足或流程順序不對）', old.status, new.status
      using errcode = 'check_violation';
  end if;
  return new;
end $$;


-- ═══ 3. 抹零守門：撤回時允許歸零 ═════════════════════════════
create or replace function enforce_quote_round_off() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  works numeric;
  sub   numeric;
  gross numeric;
begin
  if new.round_off is distinct from old.round_off then
    -- db/32：撤回定案時抹零歸零（定案前的值存在 quote_reopens 快照）
    if not ((new.status = 'closed' and old.status in ('approved', 'negotiating'))
            or (old.status = 'closed' and new.status = 'approved' and new.round_off = 0)) then
      raise exception '整單折讓只能在定案時寫入'
        using errcode = 'check_violation';
    end if;
    if new.round_off <> 0 and not is_vice_director() then
      raise exception '總價打折取整只有行政管理部副部長可以執行'
        using errcode = 'insufficient_privilege';
    end if;
    if new.round_off > 0 then
      select coalesce(sum(round(unit_price * qty)), 0) into works
        from quote_lines where quote_id = new.id;
      sub   := works + round(works * coalesce(new.mgmt_fee_rate, 0));
      gross := sub + round(sub * coalesce(new.tax_rate, 0));
      if new.round_off >= gross then
        raise exception '整單折讓 % 元已達含稅合計 % 元，抹零後合計不得為 0 元', new.round_off, gross
          using errcode = 'check_violation';
      end if;
    end if;
  end if;
  return new;
end $$;


-- ═══ 4. RPC ═══════════════════════════════════════════════════
create or replace function reopen_quote_case(p_quote_id uuid, p_reason text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_status   text;
  v_round    numeric;
  v_lines    jsonb;
  v_restored int;
begin
  if not is_vice_director() then
    raise exception '只有行政管理部副部長可以撤回定案'
      using errcode = 'insufficient_privilege';
  end if;
  if nullif(btrim(coalesce(p_reason, '')), '') is null then
    raise exception '撤回定案必須填寫理由' using errcode = 'check_violation';
  end if;

  select status, round_off into v_status, v_round from quotes where id = p_quote_id for update;
  if not found then
    raise exception '查無此報價單：%', p_quote_id using errcode = 'check_violation';
  end if;
  if v_status <> 'closed' then
    raise exception '本單狀態為「%」，只有已定案的單可以撤回定案', v_status
      using errcode = 'check_violation';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'line_id', id, 'name', name, 'unit_price', unit_price, 'orig_price', orig_price)
           order by section_id, sort), '[]'::jsonb)
    into v_lines from quote_lines where quote_id = p_quote_id;

  insert into quote_reopens (quote_id, reopened_by, reason, prev_round_off, prev_lines)
  values (p_quote_id, auth.uid(), btrim(p_reason), coalesce(v_round, 0), v_lines);

  update quote_lines
     set unit_price = orig_price, orig_price = null
   where quote_id = p_quote_id and orig_price is not null;
  get diagnostics v_restored = row_count;

  perform set_config('dexin.reopen', 'on', true);
  update quotes set status = 'approved', round_off = 0, updated_at = now()
   where id = p_quote_id;
  perform set_config('dexin.reopen', '', true);

  return jsonb_build_object('lines_restored', v_restored, 'prev_round_off', coalesce(v_round, 0));
end $$;
grant execute on function reopen_quote_case(uuid, text) to authenticated;


-- ═══ 5. 通知：進出「已定案」都不寄信 ═════════════════════════
drop trigger if exists quotes_notify_mail on quotes;
create trigger quotes_notify_mail after update on quotes
  for each row
  when (old.status is distinct from new.status
        and old.status <> 'closed' and new.status <> 'closed')
  execute function notify_quote_status_change();


-- ═══ 驗收（每列 detail 都應是 OK 開頭）══════════════════════════
select 'transition closed->approved 需 RPC 旗標' as item,
       case when position('dexin.reopen' in prosrc) > 0 then 'OK' else '✗' end as detail
  from pg_proc where proname = 'enforce_quote_transition'
union all
select 'round_off 允許撤回歸零',
       case when position('old.status = ''closed'' and new.status = ''approved''' in prosrc) > 0 then 'OK' else '✗' end
  from pg_proc where proname = 'enforce_quote_round_off'
union all
select 'reopen_quote_case 副部長閘門',
       case when count(*) = 1 and bool_and(prosecdef) and bool_and(position('is_vice_director' in prosrc) > 0)
            then 'OK' else '✗' end
  from pg_proc where proname = 'reopen_quote_case'
union all
select 'quotes_notify_mail 排除定案',
       case when bool_and(pg_get_triggerdef(oid) like '%''closed''%') and count(*) = 1 then 'OK' else '✗' end
  from pg_trigger where tgname = 'quotes_notify_mail'
union all
select 'quote_reopens RLS',
       case when bool_and(relrowsecurity) then 'OK' else '✗' end
  from pg_class where relname = 'quote_reopens';
