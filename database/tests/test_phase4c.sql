-- Phase 4c acceptance tests (Moat Evidence level A). Run on a scratch
-- PostgreSQL 15+ after tests/00_supabase_stub.sql, 01 ... 17.
-- TEST ONLY - never on Supabase.
-- R1: the suggestion is evidence; only the user's rating reaches the rules.
\set ON_ERROR_STOP 1
\set QUIET 1
create or replace function pg_temp.assert(cond boolean, label text) returns void language plpgsql as $$
begin
  if cond is not true then raise exception 'FAIL: %', label; end if;
  raise notice 'PASS: %', label;
end $$;
create or replace function pg_temp.act_as(u uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', u::text, false);
  execute 'set role authenticated';
end $$;
create or replace function pg_temp.expect_error(stmt text, prefix text, label text) returns void language plpgsql as $$
begin
  execute stmt;
  raise exception 'FAIL: % (statement succeeded)', label;
exception
  when raise_exception or insufficient_privilege or check_violation then
    if sqlerrm like prefix || '%' then raise notice 'PASS: %', label;
    else raise exception 'FAIL: % (got: %)', label, sqlerrm; end if;
end $$;
create or replace function pg_temp.aid(p_ticker text) returns uuid language sql as $$
  select asset_id from portfolio_assets where ticker = p_ticker and user_id = 'aaaaaaaa-0000-0000-0000-00000000000a' $$;
create or replace function pg_temp.me(p_ticker text) returns ui_moat_evidence language sql as $$
  select * from ui_moat_evidence where ticker = p_ticker and user_id = 'aaaaaaaa-0000-0000-0000-00000000000a' $$;
create or replace function pg_temp.decisions(p_ticker text) returns bigint language sql as $$
  select count(*) from moat_decisions where asset_id = pg_temp.aid(p_ticker) $$;
create or replace function pg_temp.last_decision(p_ticker text) returns moat_decisions language sql as $$
  select * from moat_decisions where asset_id = pg_temp.aid(p_ticker) order by decided_at desc, decision_id limit 1 $$;
create or replace function pg_temp.finding(p_code text, p_ticker text) returns jsonb language sql as $$
  select f from jsonb_array_elements(fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a')->'findings') f
   where f->>'code' = p_code and f->>'ticker' = p_ticker $$;

-- ============ Setup (service role writes the global evidence) ============
insert into fx_rates values ('USD', 'ILS', 3.28, now());
insert into auth.users values ('aaaaaaaa-0000-0000-0000-00000000000a'), ('bbbbbbbb-0000-0000-0000-00000000000b');
insert into fundamentals (symbol, roic_ttm_pct, status) values ('AAA', 40, 'OK'), ('BBB', 20, 'OK'), ('CCC', 30, 'OK');
insert into moat_evidence (symbol, method_version, status, score, suggested_moat, years_used, roic_years_above_15, points) values
  ('AAA', '4c-2', 'OK', 9, 'WIDE', 10, 10, '{"roic_persistence": 3}'),
  ('BBB', '4c-1', 'OK', 6, 'NARROW', 10, 6, '{"roic_persistence": 2}'),
  ('CCC', '4c-1', 'INSUFFICIENT_DATA', 3, null, 4, 4, null);
do $$ begin
  insert into moat_evidence (symbol, method_version, status, score) values ('BAD', '4c-1', 'OK', 7);
  raise exception 'FAIL: OK evidence without a suggestion was accepted';
exception when check_violation then raise notice 'PASS: evidence with status OK must carry a suggestion';
end $$;

select pg_temp.act_as('aaaaaaaa-0000-0000-0000-00000000000a');
select fn_apply_template('HYPER_QUALITY');
select fn_import_portfolio($json${"file_name": "a.xlsx", "holdings": [
  {"row": 2, "ticker": "VOO", "exchange": "ARCA",   "layer_code": "CORE",    "asset_type": "ETF",   "currency": "USD", "units": 10, "avg_cost": 500, "purchase_date": "2024-01-10"},
  {"row": 3, "ticker": "AAA", "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 2, "avg_cost": 100, "purchase_date": "2025-01-10", "moat": "NARROW"},
  {"row": 4, "ticker": "BBB", "exchange": "NASDAQ", "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0},
  {"row": 5, "ticker": "CCC", "exchange": "NYSE",   "layer_code": "QUALITY", "asset_type": "STOCK", "currency": "USD", "units": 0, "moat": "WIDE"}],
  "cash": [{"row": 2, "currency": "USD", "amount": 3000}]}$json$::jsonb, false);

-- ============ 1. Initial ratings are logged with the evidence of the moment ============
select pg_temp.assert(pg_temp.decisions('AAA') = 1 and (pg_temp.last_decision('AAA')).source = 'INITIAL',
                      'import with a rating logs one INITIAL decision');
select pg_temp.assert((pg_temp.last_decision('AAA')).suggested_moat = 'WIDE' and (pg_temp.last_decision('AAA')).agrees = false
                      and ((pg_temp.last_decision('AAA')).evidence->>'score')::int = 9,
                      'the decision stores the suggestion, the score snapshot and that it differs');
select pg_temp.assert(pg_temp.decisions('BBB') = 0, 'an UNRATED import is not a decision');
select pg_temp.assert((pg_temp.last_decision('CCC')).agrees is null, 'no suggestion -> agreement is unknown, not false');

-- ============ 2. The view puts the evidence next to the rating ============
select pg_temp.assert((pg_temp.me('AAA')).review_status = 'DIFFERS', 'AAA: NARROW vs suggested WIDE -> DIFFERS');
select pg_temp.assert((pg_temp.me('BBB')).review_status = 'UNRATED', 'BBB: unrated with a suggestion -> UNRATED');
select pg_temp.assert((pg_temp.me('CCC')).review_status = 'NO_SUGGESTION', 'CCC: insufficient history -> NO_SUGGESTION');
select pg_temp.assert((select count(*) from ui_moat_evidence where ticker = 'VOO') = 0, 'Core ETF is not in the Moat view');

-- ============ 3. R1: the suggestion never reaches the gates ============
select pg_temp.assert((select moat_gate from ui_quality_value_zone where asset_id = pg_temp.aid('BBB')) = 'UNKNOWN',
                      'BBB stays NEEDS-RATING (gate UNKNOWN) despite a NARROW suggestion');
select pg_temp.assert((select moat from portfolio_assets where asset_id = pg_temp.aid('AAA')) = 'NARROW',
                      'AAA keeps the user rating NARROW despite a WIDE suggestion');

-- ============ 4. Review findings are information only ============
select pg_temp.assert(pg_temp.finding('MOAT_SUGGESTION_AVAILABLE', 'BBB')->>'level' = 'INFO'
                      and pg_temp.finding('MOAT_SUGGESTION_AVAILABLE', 'BBB')->>'suggested_moat' = 'NARROW',
                      'BBB: MOAT_SUGGESTION_AVAILABLE (INFO)');
select pg_temp.assert(pg_temp.finding('MOAT_DIFFERS', 'AAA')->>'level' = 'INFO', 'AAA: MOAT_DIFFERS (INFO)');
select pg_temp.assert(pg_temp.finding('MOAT_DIFFERS', 'CCC') is null and pg_temp.finding('MOAT_SUGGESTION_AVAILABLE', 'CCC') is null,
                      'CCC: no Moat finding without a suggestion');
select pg_temp.assert((select h->>'moat_suggested' from jsonb_array_elements(fn_portfolio_review('aaaaaaaa-0000-0000-0000-00000000000a')->'layers') l,
                              jsonb_array_elements(l->'holdings') h where h->>'ticker' = 'AAA') = 'WIDE',
                      'holdings carry moat_suggested');

-- ============ 5. Confirming ============
select pg_temp.assert((fn_confirm_moat(pg_temp.aid('BBB'), ' narrow ', 'network effect checked'))->>'agrees' = 'true',
                      'confirm BBB NARROW -> agrees with the suggestion');
select pg_temp.assert((pg_temp.last_decision('BBB')).source = 'CONFIRM' and (pg_temp.last_decision('BBB')).previous_moat = 'UNRATED'
                      and (pg_temp.last_decision('BBB')).note = 'network effect checked',
                      'confirmation logged with source, previous rating and note');
select pg_temp.assert((pg_temp.me('BBB')).review_status = 'MATCHES' and pg_temp.finding('MOAT_SUGGESTION_AVAILABLE', 'BBB') is null,
                      'BBB now MATCHES and the finding is gone');
select pg_temp.assert((select moat_gate from ui_quality_value_zone where asset_id = pg_temp.aid('BBB')) = 'PASS',
                      'the confirmed rating is what the gate reads');
select pg_temp.assert(coalesce(current_setting('fortfolio.moat_source', true), '') = '', 'confirm leaves no session flag behind');

select fn_confirm_moat(pg_temp.aid('AAA'), 'NARROW', 'two-sided network but regulatory risk');
select pg_temp.assert(pg_temp.decisions('AAA') = 2 and (pg_temp.last_decision('AAA')).previous_moat = 'NARROW'
                      and (pg_temp.last_decision('AAA')).moat = 'NARROW',
                      'confirming the same rating is still logged (reviewed, kept)');
select pg_temp.assert((fn_confirm_moat(pg_temp.aid('AAA'), 'NONE'))->>'message' like '%Your rating is the one the rules use%',
                      'disagreeing confirmation says the user rating rules');
select pg_temp.assert((select moat_gate from ui_quality_value_zone where asset_id = pg_temp.aid('AAA')) = 'FAIL',
                      'AAA rated NONE fails the gate although the data suggests WIDE');

-- ============ 6. Direct edits are logged too; no-op edits are not ============
update portfolio_assets set moat = 'WIDE' where asset_id = pg_temp.aid('AAA');
select pg_temp.assert((pg_temp.last_decision('AAA')).source = 'OTHER' and (pg_temp.last_decision('AAA')).note is null
                      and (pg_temp.last_decision('AAA')).agrees,
                      'a direct edit is logged as OTHER');
select pg_temp.assert(pg_temp.decisions('AAA') = 4, 'AAA has 4 decisions');
update portfolio_assets set moat = moat where asset_id = pg_temp.aid('AAA');
select pg_temp.assert(pg_temp.decisions('AAA') = 4, 'an edit that does not change the rating is not logged');

-- ============ 7. Errors ============
select pg_temp.expect_error($$select fn_confirm_moat(pg_temp.aid('AAA'), 'UNRATED')$$, 'INVALID_MOAT', 'UNRATED is not a confirmation');
select pg_temp.expect_error($$select fn_confirm_moat(pg_temp.aid('AAA'), '')$$, 'INVALID_MOAT', 'empty rating rejected');
select pg_temp.expect_error($$select fn_confirm_moat(pg_temp.aid('VOO'), 'WIDE')$$, 'NOT_A_STOCK', 'no Moat for an ETF');

-- ============ 8. Append-only and read rights ============
select pg_temp.expect_error($$update moat_decisions set note = 'x'$$, 'permission denied', 'user cannot edit decisions');
select pg_temp.expect_error($$delete from moat_decisions$$, 'permission denied', 'user cannot delete decisions');
select pg_temp.expect_error($$insert into moat_decisions (user_id, asset_id, source, moat) values (auth.uid(), pg_temp.aid('AAA'), 'CONFIRM', 'WIDE')$$,
                            'permission denied', 'user cannot write decisions directly');
select pg_temp.expect_error($$update moat_evidence set suggested_moat = 'WIDE' where symbol = 'BBB'$$, 'permission denied',
                            'user cannot write the evidence');
select pg_temp.assert((select count(*) from moat_evidence) = 3, 'user can read the global evidence');

reset role;
select pg_temp.expect_error($$update moat_decisions set note = 'x'$$, 'APPEND_ONLY_VIOLATION', 'even the owner role cannot edit decisions');

select set_config('t.aaa', pg_temp.aid('AAA')::text, false);
select pg_temp.act_as('bbbbbbbb-0000-0000-0000-00000000000b');
select pg_temp.assert((select count(*) from moat_decisions) = 0, 'another user sees none of these decisions');
select pg_temp.expect_error($$select fn_confirm_moat(current_setting('t.aaa')::uuid, 'WIDE')$$,
                            'ASSET_NOT_FOUND', 'cannot rate another user''s asset');
reset role;
select pg_temp.assert(true, 'END');
do $$ begin
  insert into moat_evidence (symbol, method_version, status, score, suggested_moat, cap_reason) values ('BAD2', '4c-2', 'OK', 8, 'NARROW', 'GUESS');
  raise exception 'FAIL: unknown cap reason accepted';
exception when check_violation then raise notice 'PASS: cap_reason only takes the three ROIC rules';
end $$;
insert into moat_evidence (symbol, method_version, status, score, suggested_moat, cap_reason) values ('DDD', '4c-2', 'OK', 8, 'NARROW', 'ROIC_TREND_DOWN');
select pg_temp.assert((select cap_reason from moat_evidence where symbol = 'DDD') = 'ROIC_TREND_DOWN', 'cap_reason stored with the evidence');
