-- =============================================================================
-- 003_master_labor_standards.sql
-- Japanese Labor Standards Act & Worker Dispatching Act Hard Compliance Rules
-- =============================================================================

INSERT INTO master_labor_law_rules (rule_code, law_name_ja, article_ref, rule_summary_ja, hard_constraint, threshold_value, threshold_unit) VALUES
('DISP-ORG-3Y', '労働者派遣法', '第40条の2（事業所単位の期間制限）', '同一の派遣先事業所に対し、過半数労働組合等の意見聴取なく3年（1,095日）を超えて派遣してはならない。', TRUE, 1095, 'days'),
('DISP-IND-3Y', '労働者派遣法', '第40条の3（個人単位の期間制限）', '有期雇用派遣労働者を同一の組織単位（課・グループ）に3年（1,095日）を超えて派遣してはならない（無期雇用派遣は対象外）。', TRUE, 1095, 'days'),
('DISP-FORMER-EMP', '労働者派遣法', '第40条の9（離職後1年以内の派遣禁止）', '派遣先を離職した後1年（365日）を経過しない労働者を当該派遣先へ派遣してはならない（60歳以上定年退職者を除く）。', TRUE, 365, 'days'),
('LSA-ART32-WEEK', '労働基準法', '第32条（法定労働時間上限）', '休憩時間を除き1週間について40時間、1日について8時間を超えて労働させてはならない。', TRUE, 40, 'hours_per_week'),
('LSA-ART36-OT', '労働基準法', '第36条第4項（時間外労働の原則上限）', '36協定における時間外労働の限度時間は原則として月45時間・年360時間以内とする。', TRUE, 45, 'hours_per_month'),
('LSA-INTERVAL-11H', '労働時間等設定改善法', '第2条（勤務間インターバル基準）', '終業時刻から次の始業時刻の間に最低11時間以上の休息時間を確保する。', TRUE, 11, 'hours'),
('MIN-WAGE-PREF', '最低賃金法', '第4条（地域別最低賃金以上の支払義務）', '派遣元は派遣先の事業場の所在地における地域別最低賃金以上の時給を支払わなければならない。', TRUE, 1, 'yen_ratio')
ON CONFLICT (rule_code) DO NOTHING;
