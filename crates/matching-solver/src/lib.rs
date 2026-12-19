#![cfg_attr(all(test, coverage_nightly), feature(coverage_attribute))]

use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use staff_matching_domain::{
    CommuteRouteInfo, JobCandidateEvaluation, JobRequisition, LaborComplianceStatus, MatchProposal,
    OperatorFeedbackEntry, OperatorWeights, ScoreBreakdown, StaffProfile,
};
use staff_matching_feedback_learning::compute_personalized_score;
use staff_matching_wasm_plugins::WasmPluginSandbox;
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};

mod allocation;

pub const STATUTORY_MONTHLY_LIMIT_MIN: u32 = 2700;
pub const STATUTORY_ANNUAL_LIMIT_MIN: u32 = 21600;
pub const DISPATCH_CONFLICT_LIMIT_DAYS: u32 = 1095;

fn remaining_dispatch_days(days_dispatched: u32) -> i32 {
    let remaining = i64::from(DISPATCH_CONFLICT_LIMIT_DAYS) - i64::from(days_dispatched);
    remaining.max(i64::from(i32::MIN)) as i32
}

/// Demo placement policy inputs; Lean coverage is registered as `INV-LABOR-10`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CandidatePlacementCtx {
    pub is_dispatch_permitted_job: bool,
    pub has_special_clause: bool,
    pub max_monthly_overtime_min: u32,
    pub max_annual_overtime_min: u32,
    pub max_special_months_count: u32,
    pub max_holiday_work_days: u32,
    pub expected_monthly_overtime_min: u32,
    pub expected_annual_overtime_min: u32,
    pub expected_special_months_count: u32,
    pub expected_holiday_work_days: u32,
    pub days_already_dispatched_at_client: u32,
    pub is_former_direct_employee_within_1yr: bool,
}

/// Demo agreement limits checked against Lean `isThreeSixCompliant` (`INV-LABOR-10`).
pub fn is_three_six_compliant(ctx: &CandidatePlacementCtx) -> bool {
    let effective_monthly_cap = if ctx.has_special_clause {
        ctx.max_monthly_overtime_min
    } else {
        ctx.max_monthly_overtime_min
            .min(STATUTORY_MONTHLY_LIMIT_MIN)
    };
    let effective_annual_cap = if ctx.has_special_clause {
        ctx.max_annual_overtime_min
    } else {
        ctx.max_annual_overtime_min.min(STATUTORY_ANNUAL_LIMIT_MIN)
    };
    ctx.expected_monthly_overtime_min <= effective_monthly_cap
        && ctx.expected_annual_overtime_min <= effective_annual_cap
        && ctx.expected_special_months_count <= ctx.max_special_months_count
        && ctx.expected_holiday_work_days <= ctx.max_holiday_work_days
        && ctx.expected_monthly_overtime_min < 6000
}

/// Demo hard placement constraints checked against Lean `isLaborLawCompliant` (`INV-LABOR-10`).
pub fn is_labor_law_compliant(ctx: &CandidatePlacementCtx) -> bool {
    ctx.is_dispatch_permitted_job
        && is_three_six_compliant(ctx)
        && ctx.days_already_dispatched_at_client < DISPATCH_CONFLICT_LIMIT_DAYS
        && !ctx.is_former_direct_employee_within_1yr
}

pub fn build_placement_ctx(staff: &StaffProfile, job: &JobRequisition) -> CandidatePlacementCtx {
    let days_dispatched = *staff
        .current_tenure_days_at_client
        .get(&job.client_id)
        .unwrap_or(&0);
    let is_former_emp = staff.former_direct_employer_ids.contains(&job.client_id);
    CandidatePlacementCtx {
        is_dispatch_permitted_job: job.is_dispatch_permitted_job,
        has_special_clause: job.has_special_clause,
        max_monthly_overtime_min: job.max_monthly_overtime_min,
        max_annual_overtime_min: job.max_annual_overtime_min,
        max_special_months_count: job.max_special_months_count,
        max_holiday_work_days: job.max_holiday_work_days,
        expected_monthly_overtime_min: job.expected_monthly_overtime_min,
        expected_annual_overtime_min: job.expected_annual_overtime_min,
        expected_special_months_count: job.expected_special_months_count,
        expected_holiday_work_days: job.expected_holiday_work_days,
        days_already_dispatched_at_client: days_dispatched,
        is_former_direct_employee_within_1yr: is_former_emp,
    }
}

/// Lean 4 `DispatchComplianceInput` (`INV-LABOR-03`); a conflict date is the first barred day.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DispatchComplianceInput {
    pub dispatch_end_day: u32,
    pub org_unit_conflict_day: u32,
    pub individual_conflict_day: u32,
    pub is_indefinite_employment: bool,
    pub offered_wage_yen: u32,
    pub regional_min_wage_yen: u32,
    pub rest_hours_before_shift: u32,
}

pub fn is_legally_feasible_edge(inp: &DispatchComplianceInput) -> bool {
    let org_ok = inp.dispatch_end_day < inp.org_unit_conflict_day;
    let ind_ok =
        inp.is_indefinite_employment || (inp.dispatch_end_day < inp.individual_conflict_day);
    let wage_ok = meets_minimum_wage(inp.offered_wage_yen, inp.regional_min_wage_yen);
    let rest_ok = inp.rest_hours_before_shift >= 11;
    org_ok && ind_ok && wage_ok && rest_ok
}

/// Calendar endpoints are finite day offsets, or `None` if non-finite.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DispatchTermInput {
    pub start_day: Option<i32>,
    pub end_day: Option<i32>,
    pub recorded_days: i32,
    pub occupation_exempt: bool,
    pub worker_eligible: bool,
    pub worker_verified: bool,
}

/// Models the duration and configured exception rule; production allocation enforces it in SQL.
pub fn is_dispatch_term_eligible(inp: &DispatchTermInput) -> bool {
    let (Some(start), Some(end)) = (inp.start_day, inp.end_day) else {
        return false;
    };
    start <= end
        && inp.recorded_days > 0
        && ((inp.recorded_days >= 31 && i64::from(end) - i64::from(start) >= 30)
            || inp.occupation_exempt
            || (inp.worker_eligible && inp.worker_verified))
}

fn meets_minimum_wage(offered: u32, minimum: u32) -> bool {
    offered >= minimum
}

pub fn meets_job_minimum_wage(job: &JobRequisition, hourly_pay_yen: i32) -> bool {
    job.regional_min_hourly_wage_yen
        .zip(u32::try_from(hourly_pay_yen).ok())
        .is_some_and(|(minimum, offered)| minimum > 0 && meets_minimum_wage(offered, minimum))
}

fn missing_statutory_qualifications(staff: &StaffProfile, job: &JobRequisition) -> bool {
    job.isco_code == "ISCO-2221"
        && job.required_qualifications.iter().any(|req| {
            !staff
                .qualifications
                .iter()
                .any(|qualification| qualification.contains(req.as_str()))
        })
}

pub fn is_candidate_eligible(staff: &StaffProfile, job: &JobRequisition) -> bool {
    staff.tenant_id == job.tenant_id
        && job.headcount_limit > 0
        && (job.status == "open" || job.status.is_empty())
        && meets_job_minimum_wage(job, job.hourly_pay_yen)
        && is_labor_law_compliant(&build_placement_ctx(staff, job))
        && !missing_statutory_qualifications(staff, job)
}

/// Computes the 5-axis hybrid feature breakdown (DiskANN cosine + AGE graph + PostGIS commute + Tariff + Retention).
pub fn evaluate_candidate_features(staff: &StaffProfile, job: &JobRequisition) -> ScoreBreakdown {
    // 1. Cosine similarity on normalized 8-dim projection of 1536-dim text-embedding-3-large
    let mut dot = 0.0;
    let mut norm_s = 0.0;
    let mut norm_j = 0.0;
    for i in 0..8 {
        dot += staff.embedding_proj[i] * job.embedding_proj[i];
        norm_s += staff.embedding_proj[i] * staff.embedding_proj[i];
        norm_j += job.embedding_proj[i] * job.embedding_proj[i];
    }
    let cosine = if norm_s > 0.0 && norm_j > 0.0 {
        (dot / (norm_s.sqrt() * norm_j.sqrt())).clamp(0.0, 1.0)
    } else {
        0.5
    };
    let isco_bonus = if staff.isco_codes.contains(&job.isco_code) {
        0.12
    } else {
        0.0
    };
    let skill_similarity = (cosine * 0.88 + isco_bonus).clamp(0.0, 1.0);

    // 2. Apache AGE Graph credential & prior-client topology score
    let matched_quals = job
        .required_qualifications
        .iter()
        .filter(|req| {
            staff
                .qualifications
                .iter()
                .any(|q| q.contains(req.as_str()))
        })
        .count();
    let qual_ratio = if job.required_qualifications.is_empty() {
        0.85
    } else {
        (matched_quals as f64) / (job.required_qualifications.len() as f64)
    };
    let repeat_client_bonus = if staff.prior_client_ids.contains(&job.client_id) {
        0.15
    } else {
        0.0
    };
    let graph_credential_fit = (qual_ratio * 0.85 + repeat_client_bonus).clamp(0.15, 1.0);

    // 3. PostGIS Commute ergonomics score
    let dist_km = job
        .distance_km_by_station
        .get(&staff.home_station_code)
        .copied()
        .unwrap_or(14.0);
    let commute_ergonomics = (1.0 - (dist_km / 45.0)).clamp(0.15, 0.99);

    // 4. Tariff & Statutory Margin Fit
    let hourly_pay = f64::from(job.hourly_pay_yen);
    let pay_diff = hourly_pay - f64::from(staff.desired_hourly_yen);
    let pay_satisfaction = (0.78 + (pay_diff / 1500.0)).clamp(0.20, 0.98);
    let margin_ratio = if job.client_charge_yen > 0 {
        let charge = f64::from(job.client_charge_yen);
        (charge - hourly_pay) / charge
    } else {
        0.25
    };
    let tariff_margin_fit =
        (pay_satisfaction * 0.70 + margin_ratio.clamp(0.15, 0.40) * 0.75).clamp(0.15, 0.99);

    // 5. Predicted 6-month retention probability
    let predicted_retention =
        (staff.retention_rate_6m * 0.65 + commute_ergonomics * 0.20 + skill_similarity * 0.15)
            .clamp(0.10, 0.99);

    ScoreBreakdown {
        skill_similarity,
        graph_credential_fit,
        commute_ergonomics,
        tariff_margin_fit,
        predicted_retention,
    }
}

/// Ranks candidate proposals for each open requisition in the requested tenant.
/// This does not enforce global assignment capacity across requisitions.
pub fn solve_global_matching(
    tenant_id: &str,
    staff_pool: &[StaffProfile],
    jobs: &[JobRequisition],
    operator_weights: &OperatorWeights,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    top_k_per_job: usize,
) -> Vec<MatchProposal> {
    rank_demo_proposals(
        tenant_id,
        staff_pool,
        jobs,
        DemoOperatorScoring {
            weights: operator_weights,
            feedback_history: &[],
        },
        enabled_plugins,
        plugin_sandbox,
        top_k_per_job,
    )
}

pub struct DemoOperatorScoring<'a> {
    pub weights: &'a OperatorWeights,
    /// Feedback entries in newest-first order.
    pub feedback_history: &'a [OperatorFeedbackEntry],
}

fn direct_feedback_delta(verdict: &str) -> f64 {
    match verdict {
        "ACCEPT" => 0.06,
        "MODIFY" => -0.05,
        "REJECT" => -0.22,
        _ => 0.0,
    }
}

/// Ranks demo proposals using the requesting operator's latest evaluation of each eligible pair.
pub fn rank_demo_proposals(
    tenant_id: &str,
    staff_pool: &[StaffProfile],
    jobs: &[JobRequisition],
    scoring: DemoOperatorScoring<'_>,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    top_k_per_job: usize,
) -> Vec<MatchProposal> {
    let equal_weights = OperatorWeights::default_for(tenant_id, "base", "base", 90.0);
    let mut feedback_deltas = HashMap::new();
    for entry in scoring.feedback_history.iter().filter(|entry| {
        entry.tenant_id == tenant_id && entry.operator_id == scoring.weights.operator_id
    }) {
        feedback_deltas
            .entry((entry.job_id.as_str(), entry.staff_id.as_str()))
            .or_insert_with(|| direct_feedback_delta(&entry.verdict));
    }

    let mut proposals_per_job: Vec<Vec<MatchProposal>> = jobs
        .par_iter()
        .filter(|job| job.tenant_id == tenant_id)
        .map(|job| {
            let mut candidates: Vec<MatchProposal> = Vec::new();
            for staff in staff_pool.iter() {
                if staff.tenant_id != job.tenant_id {
                    continue;
                }
                let ctx = build_placement_ctx(staff, job);
                // Hard Constraint Filter (INV-LABOR-03): Never emit non-compliant candidates!
                if !is_candidate_eligible(staff, job) {
                    continue;
                }

                let breakdown = evaluate_candidate_features(staff, job);
                let base_score = compute_personalized_score(&equal_weights, &breakdown);
                let feedback_delta = feedback_deltas
                    .get(&(job.job_id.as_str(), staff.staff_id.as_str()))
                    .copied()
                    .unwrap_or(0.0);
                let personalized_score = (compute_personalized_score(scoring.weights, &breakdown)
                    + feedback_delta)
                    .clamp(0.0, 1.0);

                let mut total_plugin_delta_bp: i32 = 0;
                let mut applied_plugins = Vec::new();
                for plugin_name in enabled_plugins {
                    let receipt = plugin_sandbox.evaluate_plugin(
                        plugin_name,
                        staff,
                        job,
                        None,
                        false,
                    );
                    if receipt.clamped_delta_bp != 0 {
                        total_plugin_delta_bp += receipt.clamped_delta_bp;
                        applied_plugins.push(format!(
                            "{} ({:+.3})",
                            plugin_name, receipt.clamped_delta_score
                        ));
                    }
                }
                let clamped_total_bp =
                    staff_matching_wasm_plugins::clamp_plugin_delta_bp(total_plugin_delta_bp);
                let plugin_delta = (clamped_total_bp as f64) / 10_000.0;
                let final_score = (personalized_score + plugin_delta).clamp(0.0, 1.0);

                let remaining_days = remaining_dispatch_days(ctx.days_already_dispatched_at_client);
                let margin_ratio_pct = if job.client_charge_yen > 0 {
                    let charge = f64::from(job.client_charge_yen);
                    ((charge - f64::from(job.hourly_pay_yen)) / charge) * 100.0
                } else {
                    0.0
                };

                let explanation_ja = format!(
                    "スキル適合 {:.0}%・グラフ資格適合 {:.0}%・通勤利便性 {:.0}%・6ヶ月定着予測 {:.0}%（36協定適合・抵触日残 {}日）",
                    breakdown.skill_similarity * 100.0,
                    breakdown.graph_credential_fit * 100.0,
                    breakdown.commute_ergonomics * 100.0,
                    breakdown.predicted_retention * 100.0,
                    remaining_days
                );

                candidates.push(MatchProposal {
                    proposal_id: format!("prop-{}-{}", job.job_code, staff.staff_code),
                    tenant_id: tenant_id.to_string(),
                    job_id: job.job_id.clone(),
                    job_title: job.title.clone(),
                    client_name: job.client_name.clone(),
                    staff_id: staff.staff_id.clone(),
                    staff_code: staff.staff_code.clone(),
                    staff_masked_name: staff.masked_display_name.clone(),
                    base_score: (base_score * 1000.0).round() / 1000.0,
                    personalized_score: (personalized_score * 1000.0).round() / 1000.0,
                    plugin_delta: (plugin_delta * 1000.0).round() / 1000.0,
                    final_score: (final_score * 1000.0).round() / 1000.0,
                    breakdown,
                    labor_compliance: LaborComplianceStatus {
                        compliant: true,
                        three_six_status: format!(
                            "適合 (見込残業 {:.1}h / 上限 {:.1}h)",
                            job.expected_monthly_overtime_min as f64 / 60.0,
                            job.max_monthly_overtime_min as f64 / 60.0
                        ),
                        conflict_date_remaining_days: remaining_days,
                        deemed_direct_offer_risk: false,
                        margin_ratio_pct: (margin_ratio_pct * 10.0).round() / 10.0,
                        notes: vec![
                            "労働基準法第36条（時間外上限）・派遣法第40条の2（抵触日）・第40条の6（みなし制度）すべてクリア"
                                .into(),
                        ],
                    },
                    explanation_ja,
                    applied_plugins,
                });
            }

            candidates.sort_by(|a, b| {
                b.final_score
                    .partial_cmp(&a.final_score)
                    .unwrap_or(Ordering::Equal)
            });
            candidates.truncate(top_k_per_job);
            candidates
        })
        .collect();

    let mut flat: Vec<MatchProposal> = proposals_per_job.drain(..).flatten().collect();
    flat.sort_by(|a, b| {
        b.final_score
            .partial_cmp(&a.final_score)
            .unwrap_or(Ordering::Equal)
    });
    // Ensure core seed job-3001 / job-3002 / job-3003 proposals remain visible alongside top global matches
    let max_flat = (top_k_per_job * 15).max(50);
    if flat.len() > max_flat {
        let mut retained: Vec<MatchProposal> = Vec::with_capacity(max_flat + 10);
        for p in &flat {
            if p.job_id == "job-3001"
                || p.job_id == "job-3002"
                || p.job_id == "job-3003"
                || p.job_id == "job-4001"
            {
                retained.push(p.clone());
            }
        }
        for p in flat {
            if retained.len() >= max_flat {
                break;
            }
            if !retained.iter().any(|r| r.proposal_id == p.proposal_id) {
                retained.push(p);
            }
        }
        retained.sort_by(|a, b| {
            b.final_score
                .partial_cmp(&a.final_score)
                .unwrap_or(Ordering::Equal)
        });
        return retained;
    }
    flat
}

/// Builds a privacy-preserving public commute route between the staff's residential area centroid
/// and the job's worksite station (`PostGIS` distance + public transit polyline).
pub fn build_commute_route(staff: &StaffProfile, job: &JobRequisition) -> CommuteRouteInfo {
    let dist_km = job
        .distance_km_by_station
        .get(&staff.home_station_code)
        .copied()
        .unwrap_or(12.5);
    let duration_minutes = ((dist_km * 2.1).round() as u32 + job.worksite.walking_minutes).max(12);

    let home_lat = if staff.home_area_lat != 0.0 {
        staff.home_area_lat
    } else {
        35.689592
    };
    let home_lon = if staff.home_area_lon != 0.0 {
        staff.home_area_lon
    } else {
        139.700413
    };
    let site_lat = if job.worksite.lat != 0.0 {
        job.worksite.lat
    } else {
        35.681236
    };
    let site_lon = if job.worksite.lon != 0.0 {
        job.worksite.lon
    } else {
        139.767125
    };

    let mid1_lat = home_lat * 0.65 + site_lat * 0.35 + 0.004;
    let mid1_lon = home_lon * 0.65 + site_lon * 0.35 - 0.003;
    let mid2_lat = home_lat * 0.30 + site_lat * 0.70 - 0.003;
    let mid2_lon = home_lon * 0.30 + site_lon * 0.70 + 0.004;

    let transfer_station = if staff.home_station_name == job.work_station_name {
        format!("{}駅（直通・徒歩圏）", job.work_station_name)
    } else if staff.prefecture_name == "大阪府" {
        "淀屋橋・本町".to_string()
    } else if staff.home_station_name == "横浜" {
        "品川・新橋".to_string()
    } else {
        "四ツ谷・大手町".to_string()
    };

    let station_path = if staff.home_station_name == job.work_station_name {
        vec![
            format!("{}駅", staff.home_station_name),
            job.worksite.site_name.clone(),
        ]
    } else {
        vec![
            format!("{}駅", staff.home_station_name),
            format!("{}（経由）", transfer_station),
            format!("{}駅", job.work_station_name),
            job.worksite.site_name.clone(),
        ]
    };

    let summary = format!(
        "{}駅 → {}駅（公共交通機関 約{}分 / 直線 {:.1}km・徒歩{}分）",
        staff.home_station_name,
        job.work_station_name,
        duration_minutes,
        dist_km,
        job.worksite.walking_minutes
    );

    CommuteRouteInfo {
        status: "estimated".into(),
        mode: "transit".into(),
        duration_minutes,
        distance_km: (dist_km * 10.0).round() / 10.0,
        summary,
        station_path,
        home_area_label: if staff.home_area_label.is_empty() {
            format!(
                "{}・{}駅周辺エリア",
                staff.prefecture_name, staff.home_station_name
            )
        } else {
            staff.home_area_label.clone()
        },
        home_area_lat: home_lat,
        home_area_lon: home_lon,
        site_name: job.worksite.site_name.clone(),
        site_lat,
        site_lon,
        public_points: vec![
            [home_lat, home_lon],
            [mid1_lat, mid1_lon],
            [mid2_lat, mid2_lon],
            [site_lat, site_lon],
        ],
    }
}

/// Evaluates all staff in the tenant against a single selected `JobRequisition`, returning:
/// - `eligible: true, recommended: true` for eligible pinned candidates and top-ranked candidates within `headcount_limit`
/// - `eligible: true, recommended: false` for remaining eligible candidates available for comparison
/// - `eligible: false, recommended: false` for candidates excluded by statutory, qualification, or job constraints,
///   including jobs with no slots, with explicit Japanese legal/business reasons for every exclusion.
///
/// `feedback_history` is ordered newest first, as in the demo feedback store.
pub fn evaluate_job_candidates(
    job: &JobRequisition,
    staff_pool: &[StaffProfile],
    operator_weights: &OperatorWeights,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    pinned_staff_ids: &[String],
    feedback_history: &[OperatorFeedbackEntry],
) -> Vec<JobCandidateEvaluation> {
    let equal_weights = OperatorWeights::default_for(&job.tenant_id, "base", "base", 90.0);
    let mut results: Vec<JobCandidateEvaluation> = Vec::new();

    for staff in staff_pool.iter() {
        if staff.tenant_id != job.tenant_id {
            continue;
        }
        let ctx = build_placement_ctx(staff, job);
        let commute = build_commute_route(staff, job);
        let breakdown = evaluate_candidate_features(staff, job);
        let remaining_days = remaining_dispatch_days(ctx.days_already_dispatched_at_client);
        let margin_ratio_pct = if job.client_charge_yen > 0 {
            let charge = f64::from(job.client_charge_yen);
            ((charge - f64::from(job.hourly_pay_yen)) / charge) * 100.0
        } else {
            0.0
        };

        let mut ineligibility_reasons: Vec<String> = Vec::new();
        if !ctx.is_dispatch_permitted_job {
            ineligibility_reasons.push(
                "労働者派遣法第4条：禁止業務（建設・港湾運送・警備等）に該当するため派遣配置不可"
                    .into(),
            );
        }
        if !is_three_six_compliant(&ctx) {
            ineligibility_reasons.push(format!(
                "労働基準法第36条：見込残業時間（月{:.1}h/年{:.1}h）が36協定上限を超過するため配置不可",
                job.expected_monthly_overtime_min as f64 / 60.0,
                job.expected_annual_overtime_min as f64 / 60.0
            ));
        }
        if ctx.days_already_dispatched_at_client >= DISPATCH_CONFLICT_LIMIT_DAYS {
            ineligibility_reasons.push(format!(
                "労働者派遣法第40条の2：当派遣先での通算就業日数が{}日（3年抵触日上限1,095日）に到達しているため配置不可",
                ctx.days_already_dispatched_at_client
            ));
        }
        if ctx.is_former_direct_employee_within_1yr {
            ineligibility_reasons.push(
                "労働者派遣法第40条の6：離職後1年以内の元の直接雇用先への派遣禁止規定により配置不可"
                    .into(),
            );
        }

        if !meets_job_minimum_wage(job, job.hourly_pay_yen) {
            ineligibility_reasons
                .push("適用最低賃金の未確認、または提示時給が最低賃金未満のため配置不可".into());
        }
        if job.status != "open" && !job.status.is_empty() {
            ineligibility_reasons.push("募集が終了しているため配置不可".into());
        }
        if job.headcount_limit == 0 {
            ineligibility_reasons.push("募集枠がないため配置不可".into());
        }
        if missing_statutory_qualifications(staff, job) {
            ineligibility_reasons.push("医療・看護職種の必須国家資格未保有のため配置不可".into());
        }

        let eligible = ineligibility_reasons.is_empty();
        let pinned = eligible && pinned_staff_ids.iter().any(|id| id == &staff.staff_id);

        let mut total_plugin_delta_bp: i32 = 0;
        let mut applied_plugins = Vec::new();
        if eligible {
            for plugin_name in enabled_plugins {
                let receipt = plugin_sandbox.evaluate_plugin(plugin_name, staff, job, None, false);
                if receipt.clamped_delta_bp != 0 {
                    total_plugin_delta_bp += receipt.clamped_delta_bp;
                    applied_plugins.push(format!(
                        "{} ({:+.3})",
                        plugin_name, receipt.clamped_delta_score
                    ));
                }
            }
        }
        let clamped_total_bp =
            staff_matching_wasm_plugins::clamp_plugin_delta_bp(total_plugin_delta_bp);
        let plugin_delta = if eligible {
            (clamped_total_bp as f64) / 10_000.0
        } else {
            0.0
        };
        let pair_feedback: Vec<OperatorFeedbackEntry> = feedback_history
            .iter()
            .filter(|f| {
                f.tenant_id == job.tenant_id
                    && f.job_id == job.job_id
                    && f.staff_id == staff.staff_id
            })
            .cloned()
            .collect();

        // Same-operator direct evaluation memory (Requirement 4):
        // The latest evaluation by the same operator on this (job, staff) pair nudges
        // personalized/final score up for ACCEPT and down for MODIFY/REJECT, while never
        // overriding hard legal eligibility (`INV-LABOR-03`).
        let latest_same_op_fb = pair_feedback
            .iter()
            .find(|f| f.operator_id == operator_weights.operator_id);

        let base_score = if eligible {
            (compute_personalized_score(&equal_weights, &breakdown) * 1000.0).round() / 1000.0
        } else {
            0.0
        };
        let personalized_score = if eligible {
            let feedback_delta =
                latest_same_op_fb.map_or(0.0, |f| direct_feedback_delta(&f.verdict));
            (compute_personalized_score(operator_weights, &breakdown) + feedback_delta)
                .clamp(0.0, 1.0)
        } else {
            0.0
        };
        let final_score = if eligible {
            ((personalized_score + plugin_delta).clamp(0.0, 1.0) * 1000.0).round() / 1000.0
        } else {
            0.0
        };

        let mut reasons: Vec<String> = Vec::new();
        if eligible {
            if pinned {
                reasons.push("📌 オペレーターにより優先候補（ピン留め）に指定されています".into());
            }
            if let Some(fb) = latest_same_op_fb {
                let verdict_ja = match fb.verdict.as_str() {
                    "ACCEPT" => "妥当（上位優先反映）",
                    "MODIFY" => "要調整（条件確認反映）",
                    "REJECT" => "見送り（順位引下げ反映）",
                    other => other,
                };
                if fb.note.trim().is_empty() {
                    reasons.push(format!("💬 担当オペレーター評価履歴: [{}]", verdict_ja));
                } else {
                    reasons.push(format!(
                        "💬 担当オペレーター評価 [{}]: 「{}」",
                        verdict_ja,
                        fb.note.trim()
                    ));
                }
            }
            if staff.isco_codes.contains(&job.isco_code) {
                reasons.push(format!(
                    "職種コード {}（{}）の専門スキル・実務経験が一致（適合度 {:.0}%）",
                    job.isco_code,
                    job.isco_label_ja,
                    breakdown.skill_similarity * 100.0
                ));
            } else {
                reasons.push(format!(
                    "ベクトル意味類似度による隣接スキル適合（適合度 {:.0}%）",
                    breakdown.skill_similarity * 100.0
                ));
            }
            let matched_quals: Vec<String> = job
                .required_qualifications
                .iter()
                .filter(|req| {
                    staff
                        .qualifications
                        .iter()
                        .any(|q| q.contains(req.as_str()))
                })
                .cloned()
                .collect();
            if !matched_quals.is_empty() {
                reasons.push(format!(
                    "求人要件資格「{}」を保有（資格・実績適合 {:.0}%）",
                    matched_quals.join("・"),
                    breakdown.graph_credential_fit * 100.0
                ));
            }
            if staff.prior_client_ids.contains(&job.client_id) {
                reasons.push(format!(
                    "過去に当派遣先（{}）での就業・高評価実績あり",
                    job.client_name
                ));
            }
            reasons.push(format!(
                "通勤経路：{}（通勤スコア {:.0}%）",
                commute.summary,
                breakdown.commute_ergonomics * 100.0
            ));
            reasons.push(format!(
                "希望時給 ¥{} に対し提示時給 ¥{}（マージン率 {:.1}%・6ヶ月定着予測 {:.0}%）",
                staff.desired_hourly_yen,
                job.hourly_pay_yen,
                margin_ratio_pct,
                breakdown.predicted_retention * 100.0
            ));
        } else {
            reasons.extend(ineligibility_reasons.clone());
        }

        let mut evidence_notes: Vec<String> = staff
            .evidence_items
            .iter()
            .map(|ev| format!("[{} / {}] {}", ev.kind, ev.verification, ev.note))
            .collect();
        if evidence_notes.is_empty() {
            evidence_notes.push(format!(
                "過去評価スコア {:.2} / 5.00・6ヶ月定着実績 {:.0}%",
                staff.rating_score,
                staff.retention_rate_6m * 100.0
            ));
        }

        results.push(JobCandidateEvaluation {
            proposal_id: format!("prop-{}-{}", job.job_code, staff.staff_code),
            tenant_id: job.tenant_id.clone(),
            job_id: job.job_id.clone(),
            job_title: job.title.clone(),
            client_name: job.client_name.clone(),
            business_type: if job.business_type.is_empty() {
                "dispatch".into()
            } else {
                job.business_type.clone()
            },
            staff_id: staff.staff_id.clone(),
            staff_code: staff.staff_code.clone(),
            staff_masked_name: staff.masked_display_name.clone(),
            home_station_name: staff.home_station_name.clone(),
            home_area_label: commute.home_area_label.clone(),
            desired_hourly_yen: staff.desired_hourly_yen,
            skill_summary: staff.skill_summary.clone(),
            qualifications: staff.qualifications.clone(),
            eligible,
            recommended: false,
            pinned,
            base_score,
            personalized_score: (personalized_score * 1000.0).round() / 1000.0,
            plugin_delta,
            final_score,
            breakdown,
            labor_compliance: LaborComplianceStatus {
                compliant: eligible,
                three_six_status: if is_three_six_compliant(&ctx) {
                    format!(
                        "適合 (見込残業 {:.1}h / 上限 {:.1}h)",
                        job.expected_monthly_overtime_min as f64 / 60.0,
                        job.max_monthly_overtime_min as f64 / 60.0
                    )
                } else {
                    "36協定上限超過".into()
                },
                conflict_date_remaining_days: remaining_days,
                deemed_direct_offer_risk: ctx.is_former_direct_employee_within_1yr,
                margin_ratio_pct: (margin_ratio_pct * 10.0).round() / 10.0,
                notes: if eligible {
                    vec!["労働基準法第36条・派遣法第40条の2（抵触日）・第40条の6（みなし制度）すべてクリア".into()]
                } else {
                    ineligibility_reasons
                },
            },
            commute,
            reasons,
            evidence_notes,
            applied_plugins,
            feedback_history: pair_feedback,
        });
    }

    // Sort: eligible first, then pinned first, then final_score descending
    results.sort_by(|a, b| {
        b.eligible
            .cmp(&a.eligible)
            .then_with(|| b.pinned.cmp(&a.pinned))
            .then_with(|| {
                b.final_score
                    .partial_cmp(&a.final_score)
                    .unwrap_or(Ordering::Equal)
            })
    });

    // Mark top `headcount_limit` eligible candidates (and any pinned eligible candidates) as `recommended = true`
    let limit = job.headcount_limit;
    let mut rec_count = 0usize;
    for cand in results.iter_mut() {
        if cand.eligible && (cand.pinned || rec_count < limit) {
            cand.recommended = true;
            rec_count += 1;
        }
    }

    results
}

/// Edge in a connected-component min-cost flow subproblem.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GlobalFlowEdge {
    pub staff_idx: usize,
    pub job_idx: usize,
    /// Negative scaled utility cost for Min-Cost Max-Flow
    pub unit_cost: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GlobalMcmfSummary {
    pub staff_count: usize,
    pub job_count: usize,
    pub candidate_edges: usize,
    pub connected_components: usize,
    pub assigned_pairs: usize,
    pub total_utility_score: f64,
    pub elapsed_ms: u128,
}

/// Union-Find (Disjoint Set) with path compression and union-by-rank for decomposing
/// the tenant-wide bipartite matching graph into independent connected components.
#[derive(Debug, Clone)]
pub struct DisjointSet {
    parent: Vec<usize>,
    rank: Vec<u8>,
}

impl DisjointSet {
    pub fn with_capacity(n: usize) -> Self {
        Self {
            parent: (0..n).collect(),
            rank: vec![0; n],
        }
    }

    pub fn find(&mut self, x: usize) -> usize {
        if self.parent[x] != x {
            self.parent[x] = self.find(self.parent[x]);
        }
        self.parent[x]
    }

    pub fn union(&mut self, a: usize, b: usize) {
        let ra = self.find(a);
        let rb = self.find(b);
        if ra == rb {
            return;
        }
        if self.rank[ra] < self.rank[rb] {
            self.parent[ra] = rb;
        } else if self.rank[ra] > self.rank[rb] {
            self.parent[rb] = ra;
        } else {
            self.parent[rb] = ra;
            self.rank[ra] += 1;
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BipartiteCandidateEdge {
    pub staff_idx: usize,
    pub job_idx: usize,
    pub score_bp: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConnectedSubproblem {
    pub component_id: usize,
    pub global_staff_indices: Vec<usize>,
    pub global_job_indices: Vec<usize>,
    pub local_job_caps: Vec<usize>,
    /// `(local_staff_idx, local_job_idx, negative_cost_bp)`
    pub local_edges: Vec<(usize, usize, i64)>,
}

/// Failure to construct or verify an allocation; never represents a partial solution.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AllocationError {
    InvalidComponent,
    ArithmeticOverflow,
    InvalidCertificate,
}

impl std::fmt::Display for AllocationError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::InvalidComponent => "Invalid allocation component",
            Self::ArithmeticOverflow => "Allocation arithmetic overflow",
            Self::InvalidCertificate => "Invalid allocation optimality certificate",
        })
    }
}

impl std::error::Error for AllocationError {}

/// A verified `(global_staff_idx, global_job_idx, utility_bp)` tuple.
pub type AllocationPair = (usize, usize, i64);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BipartiteAssignment {
    pub component_id: usize,
    pub staff_idx: usize,
    pub job_idx: usize,
    pub score_bp: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BipartiteAllocation {
    /// Count after excluding invalid/zero-capacity endpoints and canonicalizing duplicates.
    pub candidate_edges: usize,
    pub connected_components: usize,
    pub solved_components: usize,
    pub assignments: Vec<BipartiteAssignment>,
    pub total_utility_bp: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GlobalAssignedMatch {
    pub component_id: usize,
    pub job_id: String,
    pub job_code: String,
    pub job_title: String,
    pub staff_id: String,
    pub staff_code: String,
    pub staff_masked_name: String,
    pub final_score: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TenantGlobalMatchResult {
    pub tenant_id: String,
    pub total_staff: usize,
    pub total_jobs: usize,
    pub feasible_edges: usize,
    pub eligible_edges_before_pruning: usize,
    pub optimality_scope: OptimalityScope,
    pub connected_components: usize,
    pub solved_components: usize,
    pub assignments: Vec<GlobalAssignedMatch>,
    pub total_utility_score: f64,
    pub elapsed_micros: u128,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OptimalityScope {
    AllEligibleCandidates,
    RetainedCandidatesOnly,
}

/// Decomposes a bipartite candidate edge set `(staff_idx, job_idx, score_bp)` into independent
/// connected components using `DisjointSet` (Union-Find).
/// Edges to jobs without slots are ignored. Duplicate `(staff_idx, job_idx)` edges are
/// canonicalized by keeping the maximum `score_bp`.
pub fn decompose_bipartite_graph(
    staff_count: usize,
    job_caps: &[usize],
    edges: &[BipartiteCandidateEdge],
) -> Vec<ConnectedSubproblem> {
    try_decompose_bipartite_graph(staff_count, job_caps, edges)
        .expect("allocation graph must be representable")
}

/// Fallible variant of [`decompose_bipartite_graph`]; canonical scores must be negatable.
pub fn try_decompose_bipartite_graph(
    staff_count: usize,
    job_caps: &[usize],
    edges: &[BipartiteCandidateEdge],
) -> Result<Vec<ConnectedSubproblem>, AllocationError> {
    let job_count = job_caps.len();
    let mut deduped: HashMap<(usize, usize), i64> = HashMap::with_capacity(edges.len());
    for e in edges {
        if e.staff_idx < staff_count && job_caps.get(e.job_idx).is_some_and(|&cap| cap > 0) {
            deduped
                .entry((e.staff_idx, e.job_idx))
                .and_modify(|cur| *cur = (*cur).max(e.score_bp))
                .or_insert(e.score_bp);
        }
    }
    let mut canonical_edges: Vec<BipartiteCandidateEdge> = deduped
        .iter()
        .map(
            |(&(staff_idx, job_idx), &score_bp)| BipartiteCandidateEdge {
                staff_idx,
                job_idx,
                score_bp,
            },
        )
        .collect();
    canonical_edges.sort_by(|a, b| {
        a.staff_idx
            .cmp(&b.staff_idx)
            .then_with(|| a.job_idx.cmp(&b.job_idx))
    });

    if canonical_edges.is_empty() {
        return Ok(Vec::new());
    }
    let vertex_count = staff_count
        .checked_add(job_count)
        .filter(|&count| count <= isize::MAX as usize / std::mem::size_of::<usize>())
        .ok_or(AllocationError::ArithmeticOverflow)?;
    let mut dsu = DisjointSet::with_capacity(vertex_count);

    for e in &canonical_edges {
        dsu.union(e.staff_idx, staff_count + e.job_idx);
    }

    let mut comp_map: HashMap<usize, usize> = HashMap::new();
    let mut subproblems: Vec<ConnectedSubproblem> = Vec::new();
    let mut staff_local_idx: Vec<usize> = vec![usize::MAX; staff_count];
    let mut job_local_idx: Vec<usize> = vec![usize::MAX; job_count];

    for e in &canonical_edges {
        let root = dsu.find(e.staff_idx);
        let comp_id = match comp_map.get(&root) {
            Some(&id) => id,
            None => {
                let id = subproblems.len();
                comp_map.insert(root, id);
                subproblems.push(ConnectedSubproblem {
                    component_id: id,
                    global_staff_indices: Vec::new(),
                    global_job_indices: Vec::new(),
                    local_job_caps: Vec::new(),
                    local_edges: Vec::new(),
                });
                id
            }
        };
        let sub = &mut subproblems[comp_id];
        if staff_local_idx[e.staff_idx] == usize::MAX {
            staff_local_idx[e.staff_idx] = sub.global_staff_indices.len();
            sub.global_staff_indices.push(e.staff_idx);
        }
        if job_local_idx[e.job_idx] == usize::MAX {
            job_local_idx[e.job_idx] = sub.global_job_indices.len();
            sub.global_job_indices.push(e.job_idx);
            sub.local_job_caps.push(job_caps[e.job_idx]);
        }
        sub.local_edges.push((
            staff_local_idx[e.staff_idx],
            job_local_idx[e.job_idx],
            e.score_bp
                .checked_neg()
                .ok_or(AllocationError::ArithmeticOverflow)?,
        ));
    }

    verify_component_partition(staff_count, job_caps, deduped, &subproblems)?;
    Ok(subproblems)
}

fn verify_component_partition(
    staff_count: usize,
    job_caps: &[usize],
    mut expected: HashMap<(usize, usize), i64>,
    components: &[ConnectedSubproblem],
) -> Result<(), AllocationError> {
    use AllocationError::InvalidComponent;

    let mut staff_seen = HashSet::new();
    let mut jobs_seen = HashSet::new();
    for (id, sub) in components.iter().enumerate() {
        if sub.component_id != id
            || sub.global_job_indices.len() != sub.local_job_caps.len()
            || sub
                .global_staff_indices
                .iter()
                .any(|&staff| staff >= staff_count || !staff_seen.insert(staff))
            || sub
                .global_job_indices
                .iter()
                .zip(&sub.local_job_caps)
                .any(|(&job, cap)| job_caps.get(job) != Some(cap) || !jobs_seen.insert(job))
        {
            return Err(InvalidComponent);
        }
        for &(staff, job, cost) in &sub.local_edges {
            let staff = *sub
                .global_staff_indices
                .get(staff)
                .ok_or(InvalidComponent)?;
            let job = *sub.global_job_indices.get(job).ok_or(InvalidComponent)?;
            let score = cost.checked_neg().ok_or(InvalidComponent)?;
            if expected.remove(&(staff, job)) != Some(score) {
                return Err(InvalidComponent);
            }
        }
    }
    if !expected.is_empty() {
        return Err(InvalidComponent);
    }
    Ok(())
}

/// Returns a verified exact component allocation.
/// Panics for malformed input, unrepresentable utility or invalid certificates.
/// Use [`try_solve_via_min_cost_max_flow`] to handle these errors.
pub fn solve_via_min_cost_max_flow(sub: &ConnectedSubproblem) -> (Vec<AllocationPair>, i64) {
    try_solve_via_min_cost_max_flow(sub).expect("allocation component must certify")
}

/// Solves and validates an exact min-cost maximum flow before returning its assignments.
pub fn try_solve_via_min_cost_max_flow(
    sub: &ConnectedSubproblem,
) -> Result<(Vec<AllocationPair>, i64), AllocationError> {
    let (pairs, utility) = allocation::solve_component(sub)?;
    let utility = i64::try_from(utility).map_err(|_| AllocationError::ArithmeticOverflow)?;
    Ok((pairs, utility))
}

/// Certifies each selected component of a canonical bipartite input. A target job with
/// no incident component yields no assignments; `None` solves every component.
pub fn try_solve_bipartite_allocation(
    staff_count: usize,
    job_caps: &[usize],
    edges: &[BipartiteCandidateEdge],
    target_job_idx: Option<usize>,
) -> Result<BipartiteAllocation, AllocationError> {
    use AllocationError::ArithmeticOverflow;

    let components = try_decompose_bipartite_graph(staff_count, job_caps, edges)?;
    let candidate_edges = components.iter().try_fold(0usize, |n, component| {
        n.checked_add(component.local_edges.len())
            .ok_or(ArithmeticOverflow)
    })?;
    let selected: Vec<_> = components
        .iter()
        .filter(|sub| target_job_idx.is_none_or(|j| sub.global_job_indices.contains(&j)))
        .collect();
    let certified: Vec<_> = selected
        .par_iter()
        .map(|&sub| allocation::solve_component(sub))
        .collect();
    let mut assignments = Vec::new();
    let mut utility = 0i128;
    for (sub, solution) in selected.iter().zip(certified) {
        let (pairs, component_utility) = solution?;
        utility = utility
            .checked_add(component_utility)
            .ok_or(ArithmeticOverflow)?;
        assignments.extend(pairs.into_iter().map(|(staff_idx, job_idx, score_bp)| {
            BipartiteAssignment {
                component_id: sub.component_id,
                staff_idx,
                job_idx,
                score_bp,
            }
        }));
    }
    Ok(BipartiteAllocation {
        candidate_edges,
        connected_components: components.len(),
        solved_components: selected.len(),
        assignments,
        total_utility_bp: i64::try_from(utility).map_err(|_| ArithmeticOverflow)?,
    })
}

/// Fast numeric-only candidate edge builder for high-scale (`1,000 jobs × 500 staff`)
/// global Min-Cost Max-Flow and incremental component solving.
/// Mirrors `matching_core.fetch_eligible_candidate_edges(top_k_per_job => 4)` in HorizonDB.
fn build_candidate_graph(
    tenant_jobs: &[&JobRequisition],
    tenant_staff: &[&StaffProfile],
    operator_weights: &OperatorWeights,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    pinned_pairs: &[(String, String)],
    approximate: bool,
) -> Result<(Vec<BipartiteCandidateEdge>, usize), AllocationError> {
    let per_job_edges: Vec<_> = tenant_jobs
        .par_iter()
        .enumerate()
        .map(|(j_idx, job)| {
            if job.headcount_limit == 0 || (job.status != "open" && !job.status.is_empty()) {
                return (Vec::new(), 0);
            }
            let pinned_for_job: Vec<&str> = pinned_pairs
                .iter()
                .filter(|(jid, _)| jid == &job.job_id)
                .map(|(_, sid)| sid.as_str())
                .collect();

            let mut local_candidates: Vec<(usize, i64)> = Vec::new();

            for (s_idx, staff) in tenant_staff.iter().enumerate() {
                if !is_candidate_eligible(staff, job) {
                    continue;
                }

                let breakdown = evaluate_candidate_features(staff, job);
                let personalized_score = compute_personalized_score(operator_weights, &breakdown);
                let mut total_plugin_delta_bp = 0i128;
                for plugin_name in enabled_plugins {
                    let receipt =
                        plugin_sandbox.evaluate_plugin(plugin_name, staff, job, None, false);
                    total_plugin_delta_bp += i128::from(receipt.clamped_delta_bp);
                }
                let clamped_bp = staff_matching_wasm_plugins::clamp_plugin_delta_bp(
                    total_plugin_delta_bp.clamp(i128::from(i32::MIN), i128::from(i32::MAX)) as i32,
                );
                let final_score =
                    (personalized_score + (clamped_bp as f64) / 10_000.0).clamp(0.0, 1.0);
                let mut score_bp = (final_score * 10_000.0).round() as i64;
                if pinned_for_job.contains(&staff.staff_id.as_str()) {
                    score_bp += 5_000;
                }
                local_candidates.push((s_idx, score_bp));
            }

            let available = local_candidates.len();
            if approximate {
                local_candidates.sort_unstable_by(|a, b| {
                    b.1.cmp(&a.1)
                        .then_with(|| tenant_staff[a.0].staff_id.cmp(&tenant_staff[b.0].staff_id))
                });
                local_candidates.truncate(job.headcount_limit.saturating_add(2).max(4));
            }
            let edges = local_candidates
                .into_iter()
                .map(|(staff_idx, score_bp)| BipartiteCandidateEdge {
                    staff_idx,
                    job_idx: j_idx,
                    score_bp,
                })
                .collect::<Vec<_>>();
            (edges, available)
        })
        .collect();

    let eligible_edges = per_job_edges.iter().try_fold(0usize, |total, (_, n)| {
        total
            .checked_add(*n)
            .ok_or(AllocationError::ArithmeticOverflow)
    })?;
    Ok((
        per_job_edges
            .into_iter()
            .flat_map(|(edges, _)| edges)
            .collect(),
        eligible_edges,
    ))
}

/// Builds legally feasible candidate edges across all tenant jobs and staff, decomposes the bipartite
/// graph into connected components via `DisjointSet`, and solves all components in parallel via Rayon
/// Min-Cost Max-Flow (`solve_via_min_cost_max_flow`).
pub fn solve_tenant_global_matching(
    tenant_id: &str,
    jobs: &[JobRequisition],
    staff_pool: &[StaffProfile],
    operator_weights: &OperatorWeights,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    pinned_pairs: &[(String, String)],
) -> TenantGlobalMatchResult {
    try_solve_tenant_global_matching(
        tenant_id,
        jobs,
        staff_pool,
        operator_weights,
        enabled_plugins,
        plugin_sandbox,
        pinned_pairs,
    )
    .expect("tenant allocation must certify")
}

/// Fallible variant of [`solve_tenant_global_matching`].
pub fn try_solve_tenant_global_matching(
    tenant_id: &str,
    jobs: &[JobRequisition],
    staff_pool: &[StaffProfile],
    operator_weights: &OperatorWeights,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    pinned_pairs: &[(String, String)],
) -> Result<TenantGlobalMatchResult, AllocationError> {
    solve_tenant_graph(
        tenant_id,
        jobs,
        staff_pool,
        operator_weights,
        enabled_plugins,
        plugin_sandbox,
        pinned_pairs,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn solve_tenant_graph(
    tenant_id: &str,
    jobs: &[JobRequisition],
    staff_pool: &[StaffProfile],
    operator_weights: &OperatorWeights,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    pinned_pairs: &[(String, String)],
    target_job_id: Option<&str>,
) -> Result<TenantGlobalMatchResult, AllocationError> {
    let start = std::time::Instant::now();
    let mut tenant_jobs: Vec<&JobRequisition> =
        jobs.iter().filter(|j| j.tenant_id == tenant_id).collect();
    let mut tenant_staff: Vec<&StaffProfile> = staff_pool
        .iter()
        .filter(|s| s.tenant_id == tenant_id)
        .collect();
    tenant_jobs.sort_unstable_by(|a, b| a.job_id.cmp(&b.job_id));
    tenant_staff.sort_unstable_by(|a, b| a.staff_id.cmp(&b.staff_id));
    if tenant_jobs.windows(2).any(|p| p[0].job_id == p[1].job_id)
        || tenant_staff
            .windows(2)
            .any(|p| p[0].staff_id == p[1].staff_id)
    {
        return Err(AllocationError::InvalidComponent);
    }

    let job_caps: Vec<usize> = tenant_jobs.iter().map(|j| j.headcount_limit).collect();
    // On large demo inputs, bound the flow graph and explicitly report the reduced scope.
    let approximate = tenant_jobs.len().saturating_mul(tenant_staff.len()) > 25_000;
    let (edges, eligible_edges_before_pruning) = build_candidate_graph(
        &tenant_jobs,
        &tenant_staff,
        operator_weights,
        enabled_plugins,
        plugin_sandbox,
        pinned_pairs,
        approximate,
    )?;

    let target_index = target_job_id.map(|id| {
        tenant_jobs
            .binary_search_by(|job| job.job_id.as_str().cmp(id))
            .unwrap_or(tenant_jobs.len())
    });
    let allocation =
        try_solve_bipartite_allocation(tenant_staff.len(), &job_caps, &edges, target_index)?;
    let mut assignments: Vec<_> = allocation
        .assignments
        .into_iter()
        .map(|pair| {
            let staff = tenant_staff[pair.staff_idx];
            let job = tenant_jobs[pair.job_idx];
            let display_score =
                ((pair.score_bp.min(10_000) as f64) / 10_000.0 * 1000.0).round() / 1000.0;
            GlobalAssignedMatch {
                component_id: pair.component_id,
                job_id: job.job_id.clone(),
                job_code: job.job_code.clone(),
                job_title: job.title.clone(),
                staff_id: staff.staff_id.clone(),
                staff_code: staff.staff_code.clone(),
                staff_masked_name: staff.masked_display_name.clone(),
                final_score: display_score,
            }
        })
        .collect();

    assignments.sort_by(|a, b| {
        a.job_code.cmp(&b.job_code).then_with(|| {
            b.final_score
                .partial_cmp(&a.final_score)
                .unwrap_or(Ordering::Equal)
        })
    });

    Ok(TenantGlobalMatchResult {
        tenant_id: tenant_id.to_string(),
        total_staff: tenant_staff.len(),
        total_jobs: tenant_jobs.len(),
        feasible_edges: allocation.candidate_edges,
        eligible_edges_before_pruning,
        optimality_scope: if eligible_edges_before_pruning == allocation.candidate_edges {
            OptimalityScope::AllEligibleCandidates
        } else {
            OptimalityScope::RetainedCandidatesOnly
        },
        connected_components: allocation.connected_components,
        solved_components: allocation.solved_components,
        assignments,
        total_utility_score: (allocation.total_utility_bp as f64) / 10_000.0,
        elapsed_micros: start.elapsed().as_micros(),
    })
}

/// Builds the same candidate graph as a full run, then only solves the target component.
#[allow(clippy::too_many_arguments)]
pub fn solve_incremental_component(
    tenant_id: &str,
    target_job_id: &str,
    jobs: &[JobRequisition],
    staff_pool: &[StaffProfile],
    operator_weights: &OperatorWeights,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    pinned_pairs: &[(String, String)],
) -> TenantGlobalMatchResult {
    try_solve_incremental_component(
        tenant_id,
        target_job_id,
        jobs,
        staff_pool,
        operator_weights,
        enabled_plugins,
        plugin_sandbox,
        pinned_pairs,
    )
    .expect("incremental allocation must certify")
}

/// Fallible variant of [`solve_incremental_component`].
#[allow(clippy::too_many_arguments)]
pub fn try_solve_incremental_component(
    tenant_id: &str,
    target_job_id: &str,
    jobs: &[JobRequisition],
    staff_pool: &[StaffProfile],
    operator_weights: &OperatorWeights,
    enabled_plugins: &[String],
    plugin_sandbox: &WasmPluginSandbox,
    pinned_pairs: &[(String, String)],
) -> Result<TenantGlobalMatchResult, AllocationError> {
    solve_tenant_graph(
        tenant_id,
        jobs,
        staff_pool,
        operator_weights,
        enabled_plugins,
        plugin_sandbox,
        pinned_pairs,
        Some(target_job_id),
    )
}

/// Runs the connected-component parallel Min-Cost Max-Flow benchmark across `staff_count` staff
/// and `job_count` job requisitions using `DisjointSet` decomposition + `rayon` parallel MCMF.
pub fn benchmark_parallel_mcmf(staff_count: usize, job_count: usize) -> GlobalMcmfSummary {
    let start = std::time::Instant::now();
    let num_clusters = 50usize;
    let staff_per_comp = (staff_count / num_clusters).max(1);
    let jobs_per_comp = (job_count / num_clusters).max(1);
    let job_caps = vec![2usize; job_count];

    let mut all_edges = Vec::with_capacity(staff_count * 6);
    for comp_id in 0..num_clusters {
        let s_base = comp_id * staff_per_comp;
        let j_base = comp_id * jobs_per_comp;
        for s_off in 0..staff_per_comp {
            let s = s_base + s_off;
            if s >= staff_count {
                break;
            }
            for k in 0..6 {
                let j = j_base + ((s_off * 3 + k * 7 + comp_id) % jobs_per_comp);
                if j < job_count {
                    let score_bp = 6500 + ((s_off * 31 + j * 17 + comp_id * 13) % 3400) as i64;
                    all_edges.push(BipartiteCandidateEdge {
                        staff_idx: s,
                        job_idx: j,
                        score_bp,
                    });
                }
            }
        }
    }

    let allocation = try_solve_bipartite_allocation(staff_count, &job_caps, &all_edges, None)
        .expect("benchmark allocation must certify");
    let elapsed_ms = start.elapsed().as_millis();

    GlobalMcmfSummary {
        staff_count,
        job_count,
        candidate_edges: all_edges.len(),
        connected_components: allocation.connected_components,
        assigned_pairs: allocation.assignments.len(),
        total_utility_score: (allocation.total_utility_bp as f64) / 10_000.0,
        elapsed_ms,
    }
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;
    use serde::Deserialize;
    use std::collections::HashSet;
    use std::fs;
    use std::path::PathBuf;

    #[derive(Debug, Deserialize)]
    struct LeanOracleFile {
        labor_vectors_count: usize,
        labor_vectors: Vec<LeanLaborVector>,
    }

    #[derive(Debug, Deserialize)]
    struct LeanLaborVector {
        case_id: usize,
        dispatch_end_day: u32,
        org_conflict_day: u32,
        ind_conflict_day: u32,
        is_indefinite: bool,
        offered_wage: u32,
        min_wage: u32,
        rest_hours: u32,
        expected_feasible: bool,
    }

    #[derive(Debug, Deserialize)]
    struct ShortDispatchOracle {
        schema_version: u32,
        case_count: usize,
        cases: Vec<ShortDispatchVector>,
    }

    #[derive(Debug, Deserialize)]
    struct ShortDispatchVector {
        case_id: usize,
        #[serde(flatten)]
        input: DispatchTermInput,
        expected_eligible: bool,
    }

    #[derive(Deserialize)]
    struct AllocationOracle {
        schema_version: u32,
        case_count: usize,
        cases: Vec<AllocationVector>,
    }

    #[derive(Deserialize)]
    struct AllocationVector {
        case_id: usize,
        job_caps: [usize; 2],
        scores_bp: [[Option<i64>; 2]; 2],
        expected_cardinality: usize,
        expected_utility_bp: i64,
    }

    #[derive(Deserialize)]
    struct DemoPlacementOracle {
        schema_version: u32,
        case_count: usize,
        cases: Vec<DemoPlacementVector>,
    }

    #[derive(Deserialize)]
    struct DemoPlacementVector {
        case_id: usize,
        #[serde(flatten)]
        input: CandidatePlacementCtx,
        expected_agreement: bool,
        expected_placement: bool,
    }

    fn generated_lean_oracle_path(variable: &str) -> Option<std::ffi::OsString> {
        let path = std::env::var_os(variable);
        assert!(
            path.is_some() || std::env::var_os("STAFFMATCH_REQUIRE_LEAN_ORACLES").is_none(),
            "required generated Lean oracle: set {variable}"
        );
        path
    }

    #[test]
    fn lean4_demo_placement_matches_actual_policy() {
        let Some(path) = generated_lean_oracle_path("STAFFMATCH_DEMO_PLACEMENT_ORACLE_PATH") else {
            return;
        };
        let raw = fs::read_to_string(path).expect("read generated Lean demo placement oracle");
        let oracle: DemoPlacementOracle =
            serde_json::from_str(&raw).expect("valid Lean demo placement oracle JSON");
        assert_eq!(oracle.schema_version, 1);
        assert_eq!(oracle.case_count, 1008);
        assert_eq!(oracle.cases.len(), oracle.case_count);
        let mut distinct_inputs = HashSet::new();
        for (index, v) in oracle.cases.into_iter().enumerate() {
            assert_eq!(v.case_id, index);
            assert!(distinct_inputs.insert(serde_json::to_string(&v.input).unwrap()));
            assert_eq!(
                (
                    is_three_six_compliant(&v.input),
                    is_labor_law_compliant(&v.input)
                ),
                (v.expected_agreement, v.expected_placement),
                "Lean demo placement case {index}: {:?}",
                v.input
            );
        }
    }

    #[test]
    fn lean4_oracle_labor_law_vectors_match_100_percent() {
        let mut oracle_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        oracle_path.push("../../contracts/lean-oracle-vectors.json");
        verify_labor_oracle(oracle_path, (92, 29));

        if let Some(joint_path) = generated_lean_oracle_path("STAFFMATCH_DISPATCH_ORACLE_PATH") {
            verify_labor_oracle(PathBuf::from(joint_path), (2592, 2592));
            println!("All 5,184 generated Lean dispatch vectors agree with Rust");
        }
    }

    fn verify_labor_oracle(oracle_path: PathBuf, expected_counts: (usize, usize)) {
        let raw = fs::read_to_string(&oracle_path)
            .unwrap_or_else(|error| panic!("read {}: {error}", oracle_path.display()));
        let oracle: LeanOracleFile = serde_json::from_str(&raw).expect("valid labor oracle JSON");
        assert_eq!(oracle.labor_vectors.len(), oracle.labor_vectors_count);
        let fixed_term = oracle
            .labor_vectors
            .iter()
            .filter(|v| !v.is_indefinite)
            .count();
        assert_eq!(
            (fixed_term, oracle.labor_vectors_count - fixed_term),
            expected_counts
        );

        let mut inputs = HashSet::new();
        for (index, v) in oracle.labor_vectors.iter().enumerate() {
            assert_eq!(v.case_id, index, "Labor vector IDs must be contiguous");
            assert!(
                inputs.insert((
                    v.dispatch_end_day,
                    v.org_conflict_day,
                    v.ind_conflict_day,
                    v.is_indefinite,
                    v.offered_wage,
                    v.min_wage,
                    v.rest_hours,
                )),
                "Duplicate labor vector input: {:?}",
                v
            );
            let inp = DispatchComplianceInput {
                dispatch_end_day: v.dispatch_end_day,
                org_unit_conflict_day: v.org_conflict_day,
                individual_conflict_day: v.ind_conflict_day,
                is_indefinite_employment: v.is_indefinite,
                offered_wage_yen: v.offered_wage,
                regional_min_wage_yen: v.min_wage,
                rest_hours_before_shift: v.rest_hours,
            };
            assert_eq!(
                is_legally_feasible_edge(&inp),
                v.expected_feasible,
                "Labor Law vector #{} mismatch: {:?}",
                v.case_id,
                inp
            );
        }
    }

    #[test]
    fn assignment_must_end_before_each_applicable_conflict_date() {
        let input = DispatchComplianceInput {
            dispatch_end_day: 1_094,
            org_unit_conflict_day: 1_095,
            individual_conflict_day: 1_095,
            is_indefinite_employment: false,
            offered_wage_yen: 1_163,
            regional_min_wage_yen: 1_163,
            rest_hours_before_shift: 11,
        };
        assert!(is_legally_feasible_edge(&input));
        assert!(!is_legally_feasible_edge(&DispatchComplianceInput {
            org_unit_conflict_day: input.dispatch_end_day,
            ..input
        }));
        assert!(!is_legally_feasible_edge(&DispatchComplianceInput {
            individual_conflict_day: input.dispatch_end_day,
            ..input
        }));
        assert!(is_legally_feasible_edge(&DispatchComplianceInput {
            individual_conflict_day: input.dispatch_end_day,
            is_indefinite_employment: true,
            ..input
        }));
    }

    #[test]
    fn short_dispatch_requires_verified_exception() {
        let input = DispatchTermInput {
            start_day: Some(0),
            end_day: Some(29),
            recorded_days: 31,
            occupation_exempt: false,
            worker_eligible: true,
            worker_verified: false,
        };
        assert!(!is_dispatch_term_eligible(&input));
        let verified = DispatchTermInput {
            worker_verified: true,
            ..input
        };
        assert!(is_dispatch_term_eligible(&verified));
        assert!(!is_dispatch_term_eligible(&DispatchTermInput {
            worker_eligible: false,
            ..verified
        }));
        let exempt = DispatchTermInput {
            occupation_exempt: true,
            ..input
        };
        assert!(is_dispatch_term_eligible(&exempt));
        for invalid in [
            DispatchTermInput {
                end_day: None,
                ..exempt
            },
            DispatchTermInput {
                start_day: Some(30),
                ..exempt
            },
            DispatchTermInput {
                recorded_days: 0,
                ..exempt
            },
        ] {
            assert!(!is_dispatch_term_eligible(&invalid));
        }
        let ordinary = DispatchTermInput {
            start_day: Some(1),
            end_day: Some(31),
            ..input
        };
        assert!(is_dispatch_term_eligible(&ordinary));
        assert!(!is_dispatch_term_eligible(&DispatchTermInput {
            recorded_days: 30,
            ..ordinary
        }));
        assert!(!is_dispatch_term_eligible(&DispatchTermInput {
            end_day: Some(30),
            ..ordinary
        }));

        if let Some(path) = generated_lean_oracle_path("STAFFMATCH_SHORT_DISPATCH_ORACLE_PATH") {
            let raw = fs::read_to_string(path).expect("read generated short-dispatch oracle");
            let oracle: ShortDispatchOracle =
                serde_json::from_str(&raw).expect("valid short-dispatch oracle JSON");
            assert_eq!(oracle.schema_version, 1);
            assert_eq!(oracle.case_count, 448);
            assert_eq!(oracle.cases.len(), oracle.case_count);
            let mut inputs = HashSet::new();
            for (id, vector) in oracle.cases.into_iter().enumerate() {
                assert_eq!(vector.case_id, id);
                assert!(
                    inputs.insert(vector.input),
                    "Duplicate short-dispatch case {id}"
                );
                assert_eq!(
                    is_dispatch_term_eligible(&vector.input),
                    vector.expected_eligible,
                    "Short dispatch case {id}: {:?}",
                    vector.input
                );
            }
            println!(
                "All {} Lean short-dispatch vectors agree with Rust",
                oracle.case_count
            );
        }
    }

    #[test]
    fn synthetic_disconnected_graph_fills_all_slots() {
        let summary = benchmark_parallel_mcmf(10_000, 1_000);
        assert_eq!(summary.assigned_pairs, 2_000);
    }

    fn matching_fixture(tenant: &str) -> (StaffProfile, JobRequisition) {
        let staff = StaffProfile {
            staff_id: "staff-1".into(),
            tenant_id: tenant.into(),
            stamp_id: None,
            staff_code: "STAFF-1".into(),
            masked_display_name: "Staff".into(),
            unmasked_pii_class_b: None,
            unmasked_pii_class_a: None,
            home_station_code: "A".into(),
            home_station_name: "Station A".into(),
            prefecture_name: "東京都".into(),
            isco_codes: vec!["ISCO-2512".into()],
            skill_summary: "Software development".into(),
            qualifications: vec!["Azure Solutions Architect".into()],
            desired_hourly_yen: 1_500,
            rating_score: 4.0,
            retention_rate_6m: 0.9,
            embedding_proj: [1.0; 8],
            prior_client_ids: Vec::new(),
            current_tenure_days_at_client: Default::default(),
            former_direct_employer_ids: Vec::new(),
            home_area_label: String::new(),
            home_area_lat: 0.0,
            home_area_lon: 0.0,
            max_commute_minutes: 0,
            availability_text: String::new(),
            skill_levels: Default::default(),
            employment_history: Vec::new(),
            evidence_items: Vec::new(),
        };
        let job = JobRequisition {
            job_id: "job-1".into(),
            tenant_id: tenant.into(),
            client_id: "client".into(),
            client_name: "Client".into(),
            job_code: "JOB-1".into(),
            title: "Software engineer".into(),
            isco_code: "ISCO-2512".into(),
            isco_label_ja: "ソフトウェア開発".into(),
            is_dispatch_permitted_job: true,
            work_station_code: "B".into(),
            work_station_name: "Station B".into(),
            hourly_pay_yen: 1_500,
            regional_min_hourly_wage_yen: Some(1_500),
            client_charge_yen: 2_000,
            headcount_limit: 1,
            expected_monthly_overtime_min: 0,
            expected_annual_overtime_min: 0,
            expected_special_months_count: 0,
            expected_holiday_work_days: 0,
            has_special_clause: false,
            max_monthly_overtime_min: 0,
            max_annual_overtime_min: 0,
            max_special_months_count: 0,
            max_holiday_work_days: 0,
            required_qualifications: Vec::new(),
            embedding_proj: [1.0; 8],
            distance_km_by_station: Default::default(),
            business_type: "dispatch".into(),
            status: "open".into(),
            duties: String::new(),
            hourly_pay_max_yen: 1_500,
            schedule_text: String::new(),
            contract_period: String::new(),
            experience_months: 0,
            required_skills: Default::default(),
            preferred_qualifications: Vec::new(),
            worksite: Default::default(),
        };
        (staff, job)
    }

    #[test]
    fn lean4_matching_feature_scores_match_actual_scorer() {
        #[derive(Deserialize)]
        struct Input {
            staff_embedding: [f64; 8],
            job_embedding: [f64; 8],
            staff_isco: Vec<String>,
            job_isco: String,
            held: Vec<String>,
            required: Vec<String>,
            prior_clients: Vec<String>,
            client: String,
            distance: Option<i64>,
            pay: i32,
            desired: i32,
            charge: i32,
            retention: i64,
        }

        impl Input {
            fn fixture(self, scale: f64) -> (StaffProfile, JobRequisition) {
                let (mut staff, mut job) = matching_fixture("tenant");
                staff.embedding_proj = self.staff_embedding;
                staff.isco_codes = self.staff_isco;
                staff.qualifications = self.held;
                staff.prior_client_ids = self.prior_clients;
                staff.desired_hourly_yen = self.desired;
                staff.retention_rate_6m = self.retention as f64 / scale;
                job.embedding_proj = self.job_embedding;
                job.isco_code = self.job_isco;
                job.client_id = self.client;
                job.required_qualifications = self.required;
                job.hourly_pay_yen = self.pay;
                job.client_charge_yen = self.charge;
                job.distance_km_by_station.insert("other".into(), 99.0);
                if let Some(distance) = self.distance {
                    job.distance_km_by_station
                        .insert(staff.home_station_code.clone(), distance as f64 / scale);
                }
                (staff, job)
            }
        }

        #[derive(Deserialize)]
        struct FeatureCase {
            case: String,
            input: Input,
            expected: [i64; 5],
        }

        #[derive(Deserialize)]
        struct WeightCase {
            case: String,
            weights: [u32; 5],
            features: [i64; 5],
            expected: i64,
        }

        #[derive(Deserialize)]
        struct CompositionCase {
            case: String,
            input: Input,
            weights: [u32; 5],
            verdict: String,
            plugins: usize,
            plugin_delta_bp: i32,
            base_milli: i32,
            personalized_milli: i32,
            final_milli: i32,
            allocation_bp: i64,
            pinned_allocation_bp: i64,
        }

        #[derive(Deserialize)]
        struct Demo {
            features: Vec<FeatureCase>,
            weights: Vec<WeightCase>,
            composition: Vec<CompositionCase>,
        }

        #[derive(Deserialize)]
        struct Oracle {
            schema_version: u32,
            scale: i64,
            demo: Demo,
        }

        fn check(actual: f64, expected: f64, name: &str, field: &str) {
            assert!(
                (actual - expected).abs() < 2e-12,
                "{name}: {field}: got {actual}, expected {expected}"
            );
        }

        let Some(path) =
            generated_lean_oracle_path("STAFFMATCH_MATCHING_FEATURE_SCORE_ORACLE_PATH")
        else {
            return;
        };
        let oracle: Oracle =
            serde_json::from_slice(&fs::read(path).expect("matching score oracle"))
                .expect("valid matching score oracle JSON");
        assert_eq!(
            (oracle.schema_version, oracle.scale),
            (2, 1_000_000_000_000_000)
        );
        let scale = oracle.scale as f64;
        let Demo {
            features,
            weights,
            composition,
        } = oracle.demo;
        let counts = (features.len(), weights.len(), composition.len());
        assert_eq!(counts, (55, 15, 8));
        let mut names = HashSet::new();

        for vector in features {
            let (staff, job) = vector.input.fixture(scale);
            let actual = evaluate_candidate_features(&staff, &job);
            for (axis, (actual, expected)) in actual
                .as_array()
                .into_iter()
                .zip(vector.expected)
                .enumerate()
            {
                check(
                    actual,
                    expected as f64 / scale,
                    &vector.case,
                    &format!("axis {axis}"),
                );
            }
            assert!(names.insert(vector.case));
        }

        for vector in weights {
            let weights = OperatorWeights {
                weights_bp: vector.weights,
                ..OperatorWeights::default_for("tenant", "operator", "Operator", 90.0)
            };
            let [skill_similarity, graph_credential_fit, commute_ergonomics, tariff_margin_fit, predicted_retention] =
                vector.features.map(|value| value as f64 / scale);
            let features = ScoreBreakdown {
                skill_similarity,
                graph_credential_fit,
                commute_ergonomics,
                tariff_margin_fit,
                predicted_retention,
            };
            check(
                compute_personalized_score(&weights, &features),
                vector.expected as f64 / scale,
                &vector.case,
                "weighted score",
            );
            assert!(names.insert(vector.case));
        }

        let sandbox = WasmPluginSandbox::new();
        for vector in composition {
            let (staff, job) = vector.input.fixture(scale);
            let weights = OperatorWeights {
                weights_bp: vector.weights,
                ..OperatorWeights::default_for("tenant", "operator", "Operator", 90.0)
            };
            let plugins = vec![String::from("it-cloud-cert-accelerator"); vector.plugins];
            let latest = OperatorFeedbackEntry {
                id: "latest".into(),
                tenant_id: job.tenant_id.clone(),
                job_id: job.job_id.clone(),
                staff_id: staff.staff_id.clone(),
                operator_id: weights.operator_id.clone(),
                operator_name: weights.operator_name.clone(),
                verdict: vector.verdict.clone(),
                reason_code: String::new(),
                note: String::new(),
                extracted_axes: Vec::new(),
                extracted_tags: Vec::new(),
                created_at: "2026-01-02T00:00:00Z".into(),
            };
            let history = [
                OperatorFeedbackEntry {
                    id: "wrong-operator".into(),
                    operator_id: "another-operator".into(),
                    verdict: "REJECT".into(),
                    ..latest.clone()
                },
                latest.clone(),
                OperatorFeedbackEntry {
                    id: "older".into(),
                    verdict: "ACCEPT".into(),
                    created_at: "2026-01-01T00:00:00Z".into(),
                    ..latest
                },
            ];
            let details = evaluate_job_candidates(
                &job,
                std::slice::from_ref(&staff),
                &weights,
                &plugins,
                &sandbox,
                &[],
                &history,
            );
            let proposals = rank_demo_proposals(
                &job.tenant_id,
                std::slice::from_ref(&staff),
                std::slice::from_ref(&job),
                DemoOperatorScoring {
                    weights: &weights,
                    feedback_history: &history,
                },
                &plugins,
                &sandbox,
                1,
            );
            let [detail] = details.as_slice() else {
                panic!("{}: no candidate", vector.case)
            };
            let [proposal] = proposals.as_slice() else {
                panic!("{}: no proposal", vector.case)
            };
            assert!(detail.eligible);
            for (field, raw, ranked, expected) in [
                (
                    "base",
                    detail.base_score,
                    proposal.base_score,
                    vector.base_milli,
                ),
                (
                    "personalized",
                    detail.personalized_score,
                    proposal.personalized_score,
                    vector.personalized_milli,
                ),
                (
                    "final",
                    detail.final_score,
                    proposal.final_score,
                    vector.final_milli,
                ),
            ] {
                check(raw, f64::from(expected) / 1000.0, &vector.case, field);
                check(ranked, f64::from(expected) / 1000.0, &vector.case, field);
            }
            let expected_plugin = f64::from(vector.plugin_delta_bp) / 10_000.0;
            check(
                detail.plugin_delta,
                expected_plugin,
                &vector.case,
                "plugin delta",
            );
            check(
                proposal.plugin_delta,
                expected_plugin,
                &vector.case,
                "ranked plugin delta",
            );
            let pins = [(job.job_id.clone(), staff.staff_id.clone())];
            for (pins, expected) in [
                (&[][..], vector.allocation_bp),
                (&pins[..], vector.pinned_allocation_bp),
            ] {
                let (edges, eligible) = build_candidate_graph(
                    &[&job],
                    &[&staff],
                    &weights,
                    &plugins,
                    &sandbox,
                    pins,
                    false,
                )
                .unwrap();
                assert_eq!(eligible, 1, "{}: allocation eligibility", vector.case);
                let [edge] = edges.as_slice() else {
                    panic!("{}: no allocation edge", vector.case)
                };
                assert_eq!(edge.score_bp, expected, "{}: allocation score", vector.case);
            }
            assert!(names.insert(vector.case));
        }

        println!(
            "Lean score vectors agree with Rust: {} features, {} weights, {} compositions",
            counts.0, counts.1, counts.2
        );
    }

    #[test]
    fn lean4_demo_candidate_matches_actual_solver() {
        #[derive(Debug, Deserialize)]
        struct Case {
            same_tenant: bool,
            labor_compliant: bool,
            status: String,
            slots: usize,
            minimum_wage: Option<u32>,
            offered_wage: i32,
            regulated: bool,
            required: Vec<String>,
            held: Vec<String>,
            expected: bool,
        }
        let Some(path) = generated_lean_oracle_path("STAFFMATCH_DEMO_CANDIDATE_ORACLE_PATH") else {
            return;
        };
        let cases: Vec<Case> = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
        let mut seen = HashSet::new();
        for case in cases {
            assert!(seen.insert((
                case.same_tenant,
                case.labor_compliant,
                case.status.clone(),
                case.slots,
                case.minimum_wage,
                case.offered_wage,
                case.regulated,
                case.required.clone(),
                case.held.clone(),
            )));
            let (mut staff, mut job) = matching_fixture("candidate-fixture");
            if !case.same_tenant {
                staff.tenant_id = "other-tenant".into();
            }
            job.is_dispatch_permitted_job = case.labor_compliant;
            job.status.clone_from(&case.status);
            job.headcount_limit = case.slots;
            job.regional_min_hourly_wage_yen = case.minimum_wage;
            job.hourly_pay_yen = case.offered_wage;
            if case.regulated {
                job.isco_code = "ISCO-2221".into();
            }
            job.required_qualifications.clone_from(&case.required);
            staff.qualifications.clone_from(&case.held);
            assert_eq!(
                is_candidate_eligible(&staff, &job),
                case.expected,
                "{case:?}"
            );
        }
        assert_eq!(seen.len(), 2304);
    }

    #[test]
    fn overtime_caps_distinguish_ordinary_and_special_agreements() {
        let (staff, job) = matching_fixture("tenant");
        let ordinary = CandidatePlacementCtx {
            max_monthly_overtime_min: 6_000,
            max_annual_overtime_min: 43_200,
            expected_monthly_overtime_min: STATUTORY_MONTHLY_LIMIT_MIN,
            expected_annual_overtime_min: STATUTORY_ANNUAL_LIMIT_MIN,
            ..build_placement_ctx(&staff, &job)
        };
        let special = CandidatePlacementCtx {
            has_special_clause: true,
            expected_monthly_overtime_min: 5_999,
            expected_annual_overtime_min: 43_200,
            max_special_months_count: 6,
            expected_special_months_count: 6,
            max_holiday_work_days: 2,
            expected_holiday_work_days: 2,
            ..ordinary
        };
        assert!(is_three_six_compliant(&ordinary));
        assert!(is_three_six_compliant(&special));

        for (boundary, ctx) in [
            (
                "annual statutory cap without a special clause",
                CandidatePlacementCtx {
                    expected_annual_overtime_min: STATUTORY_ANNUAL_LIMIT_MIN + 1,
                    ..ordinary
                },
            ),
            (
                "lower contractual monthly cap",
                CandidatePlacementCtx {
                    max_monthly_overtime_min: STATUTORY_MONTHLY_LIMIT_MIN - 1,
                    ..ordinary
                },
            ),
            (
                "annual contractual cap with a special clause",
                CandidatePlacementCtx {
                    expected_annual_overtime_min: 43_201,
                    ..special
                },
            ),
            (
                "number of special-clause months",
                CandidatePlacementCtx {
                    expected_special_months_count: 7,
                    ..special
                },
            ),
            (
                "holiday work days",
                CandidatePlacementCtx {
                    expected_holiday_work_days: 3,
                    ..special
                },
            ),
            (
                "exclusive monthly ceiling with a special clause",
                CandidatePlacementCtx {
                    expected_monthly_overtime_min: 6_000,
                    ..special
                },
            ),
        ] {
            assert!(!is_three_six_compliant(&ctx), "{boundary}");
        }
    }

    #[test]
    fn blank_status_keeps_qualified_candidates_eligible_but_pins_do_not_expand_allocation() {
        let (mut qualified, mut job) = matching_fixture("tenant");
        job.status.clear();
        job.business_type.clear();
        job.client_charge_yen = 0;
        job.isco_code = "ISCO-2221".into();
        job.required_qualifications = vec!["看護師".into(), "保健師".into()];
        qualified.qualifications = vec!["看護師免許".into(), "保健師免許".into()];
        qualified
            .current_tenure_days_at_client
            .insert(job.client_id.clone(), DISPATCH_CONFLICT_LIMIT_DAYS - 1);
        let mut staff =
            ["preferred", "second-pin", "alternate", "missing", "foreign"].map(|id| StaffProfile {
                staff_id: id.into(),
                staff_code: id.into(),
                ..qualified.clone()
            });
        staff[0].prior_client_ids.push(job.client_id.clone());
        staff[3].qualifications.pop();
        staff[4].tenant_id = "other-tenant".into();
        let weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        let sandbox = WasmPluginSandbox::new();
        let plugins = ["unregistered".into()];
        let pins = [0, 1, 3].map(|index| staff[index].staff_id.clone());

        assert!(is_candidate_eligible(&staff[0], &job));
        assert!(!is_candidate_eligible(&staff[4], &job));
        let candidates =
            evaluate_job_candidates(&job, &staff, &weights, &plugins, &sandbox, &pins, &[]);
        assert_eq!(
            candidates
                .iter()
                .map(|c| (c.staff_id.as_str(), c.eligible, c.pinned, c.recommended))
                .collect::<Vec<_>>(),
            [
                ("preferred", true, true, true),
                ("second-pin", true, true, true),
                ("alternate", true, false, false),
                ("missing", false, false, false),
            ]
        );
        assert_eq!(
            candidates[0].labor_compliance.conflict_date_remaining_days,
            1
        );
        assert_eq!(candidates[0].labor_compliance.margin_ratio_pct, 0.0);
        assert_eq!(candidates[0].business_type, "dispatch");
        assert_eq!(candidates[0].final_score, candidates[0].personalized_score);
        assert!(candidates[0].applied_plugins.is_empty());
        assert!(candidates[0]
            .reasons
            .iter()
            .any(|reason| reason.contains("看護師・保健師")));

        let unpinned =
            evaluate_job_candidates(&job, &staff, &weights, &plugins, &sandbox, &[], &[]);
        assert_eq!(
            unpinned
                .iter()
                .filter(|candidate| candidate.recommended)
                .map(|candidate| candidate.staff_id.as_str())
                .collect::<Vec<_>>(),
            ["preferred"]
        );

        let proposals = solve_global_matching(
            "tenant",
            &staff,
            std::slice::from_ref(&job),
            &weights,
            &plugins,
            &sandbox,
            4,
        );
        assert_eq!(proposals.len(), 3);
        assert_eq!(proposals[0].staff_id, "preferred");
        assert_eq!(proposals[0].final_score, proposals[0].personalized_score);
        assert!(proposals[0].applied_plugins.is_empty());

        let pinned_pairs = pins.map(|staff_id| (job.job_id.clone(), staff_id));
        let allocation = solve_tenant_global_matching(
            "tenant",
            &[job],
            &staff,
            &weights,
            &plugins,
            &sandbox,
            &pinned_pairs,
        );
        assert_eq!(allocation.feasible_edges, 3);
        assert_eq!(allocation.assignments.len(), 1);
        assert_eq!(allocation.assignments[0].staff_id, "preferred");
    }

    #[test]
    fn feature_scores_have_defined_fallbacks_for_zero_embeddings_and_unknown_charge() {
        let (mut staff, mut job) = matching_fixture("tenant");
        let assert_score = |actual: f64, expected: f64| {
            assert!((actual - expected).abs() < 1e-12, "{actual} != {expected}");
        };

        job.client_charge_yen = 0;
        staff.embedding_proj = [0.0; 8];
        let features = evaluate_candidate_features(&staff, &job);
        assert_score(features.skill_similarity, 0.56);
        assert_score(features.graph_credential_fit, 0.7225);
        assert_score(features.commute_ergonomics, 1.0 - 14.0 / 45.0);
        assert_score(features.tariff_margin_fit, 0.7335);

        staff.embedding_proj = [1.0; 8];
        job.embedding_proj = [0.0; 8];
        assert_score(
            evaluate_candidate_features(&staff, &job).skill_similarity,
            0.56,
        );

        job.embedding_proj = [-1.0; 8];
        job.distance_km_by_station
            .insert(staff.home_station_code.clone(), 200.0);
        let features = evaluate_candidate_features(&staff, &job);
        assert_score(features.skill_similarity, 0.12);
        assert_score(features.commute_ergonomics, 0.15);
    }

    #[test]
    fn extreme_signed_wages_do_not_wrap_score_differences() {
        let (mut staff, mut job) = matching_fixture("tenant");
        let weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        let sandbox = WasmPluginSandbox::new();

        staff.desired_hourly_yen = i32::MIN;
        job.hourly_pay_yen = i32::MAX;
        job.client_charge_yen = 0;
        let proposals = solve_global_matching(
            "tenant",
            std::slice::from_ref(&staff),
            std::slice::from_ref(&job),
            &weights,
            &[],
            &sandbox,
            1,
        );
        assert_eq!(proposals.len(), 1);
        assert!((proposals[0].breakdown.tariff_margin_fit - 0.8735).abs() < 1e-12);
        assert_eq!(proposals[0].labor_compliance.margin_ratio_pct, 0.0);

        staff.desired_hourly_yen = i32::MAX;
        job.hourly_pay_yen = i32::MIN;
        job.client_charge_yen = i32::MAX;
        let candidates = evaluate_job_candidates(&job, &[staff], &weights, &[], &sandbox, &[], &[]);
        assert_eq!(candidates.len(), 1);
        assert!(!candidates[0].eligible);
        assert_eq!(candidates[0].final_score, 0.0);
        assert!((candidates[0].breakdown.tariff_margin_fit - 0.44).abs() < 1e-12);
        assert_eq!(candidates[0].labor_compliance.margin_ratio_pct, 200.0);
    }

    #[test]
    fn overdue_dispatch_days_never_wrap_into_remaining_days() {
        let (mut staff, job) = matching_fixture("tenant");
        let weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        let sandbox = WasmPluginSandbox::new();
        for (tenure, remaining) in [
            (DISPATCH_CONFLICT_LIMIT_DAYS, 0),
            (DISPATCH_CONFLICT_LIMIT_DAYS + 1, -1),
            (u32::MAX, i32::MIN),
        ] {
            staff
                .current_tenure_days_at_client
                .insert(job.client_id.clone(), tenure);
            let candidates = evaluate_job_candidates(
                &job,
                std::slice::from_ref(&staff),
                &weights,
                &[],
                &sandbox,
                &[],
                &[],
            );
            assert!(!candidates[0].eligible, "tenure {tenure}");
            assert_eq!(
                candidates[0].labor_compliance.conflict_date_remaining_days, remaining,
                "tenure {tenure}"
            );
        }
    }

    #[test]
    fn proposal_ranking_never_relabels_another_tenants_pair() {
        let (local_staff, local_job) = matching_fixture("tenant");
        let (mut foreign_staff, mut foreign_job) = matching_fixture("other-tenant");
        foreign_staff.staff_id = "foreign-staff".into();
        foreign_job.job_id = "foreign-job".into();
        let staff = [foreign_staff, local_staff];
        let jobs = [foreign_job, local_job];
        let weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        let proposals = solve_global_matching(
            "tenant",
            &staff,
            &jobs,
            &weights,
            &[],
            &WasmPluginSandbox::new(),
            1,
        );

        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].tenant_id, "tenant");
        assert_eq!(proposals[0].job_id, jobs[1].job_id);
        assert_eq!(proposals[0].staff_id, staff[1].staff_id);
    }

    #[test]
    fn forklift_bonus_requires_the_related_job_and_reported_training() {
        let (staff, it_job) = matching_fixture("tenant");
        let forklift_job = JobRequisition {
            isco_code: "ISCO-8344".into(),
            ..it_job.clone()
        };
        let mut unverified_training = staff.clone();
        unverified_training.qualifications = vec!["フォークリフト運転技能講習修了".into()];
        let mut incomplete_training = staff.clone();
        incomplete_training.qualifications = vec!["フォークリフト運転技能講習修了予定".into()];
        let sandbox = WasmPluginSandbox::new();
        let evaluate = |staff, job| {
            sandbox.evaluate_plugin("manufacturing-forklift-safety", staff, job, None, false)
        };

        for (staff, job) in [
            (&staff, &forklift_job),
            (&incomplete_training, &forklift_job),
            (&unverified_training, &it_job),
        ] {
            let receipt = evaluate(staff, job);
            assert_eq!(receipt.clamped_delta_bp, 0);
            assert!(receipt.badge_label_ja.is_none());
        }
        let receipt = evaluate(&unverified_training, &forklift_job);
        assert_eq!(receipt.clamped_delta_bp, 450);
        assert!(receipt.badge_label_ja.is_some());
        assert!(receipt.audit_reason_ja.contains("記載"));
        assert!(!receipt.audit_reason_ja.contains("確認"));
    }

    #[test]
    fn nursing_bonus_requires_a_listed_nursing_or_emergency_entry_and_occupation() {
        let (mut staff, it_job) = matching_fixture("tenant");
        let nursing_job = JobRequisition {
            isco_code: "ISCO-2221".into(),
            ..it_job.clone()
        };
        let sandbox = WasmPluginSandbox::new();

        for (entry, job, expected_bp) in [
            ("看護師免許", &nursing_job, 1_200),
            ("保健師免許", &nursing_job, 1_200),
            ("救急対応研修修了", &nursing_job, 1_200),
            ("医療事務研修修了", &nursing_job, 0),
            ("看護師免許", &it_job, 0),
        ] {
            staff.qualifications = vec![entry.into()];
            let receipt =
                sandbox.evaluate_plugin("nursing-night-shift-bonus", &staff, job, None, false);
            assert_eq!(
                receipt.raw_delta_bp,
                Some(expected_bp),
                "{entry} / {}",
                job.isco_code,
            );
            assert_eq!(receipt.clamped_delta_bp, expected_bp);
            assert!(!receipt.trapped_or_timed_out);
        }
    }

    #[test]
    fn wasm_demo_distinguishes_a_zero_result_from_no_result() {
        let (staff, job) = matching_fixture("tenant");
        let sandbox = WasmPluginSandbox::new();
        let name = "it-cloud-cert-accelerator";
        let zero = sandbox.evaluate_plugin(name, &staff, &job, Some(0), false);
        assert_eq!(serde_json::to_value(&zero).unwrap()["raw_delta_bp"], 0);
        assert!(!zero.trapped_or_timed_out);

        let timeout = sandbox.evaluate_plugin(name, &staff, &job, Some(0), true);
        assert_eq!(
            serde_json::to_value(&timeout).unwrap()["raw_delta_bp"],
            serde_json::Value::Null
        );
        assert!(timeout.trapped_or_timed_out);
        assert_eq!(timeout.clamped_delta_bp, 0);
        assert_eq!(timeout.fuel_consumed, timeout.fuel_budget);

        let unregistered = sandbox.evaluate_plugin("unregistered", &staff, &job, None, false);
        assert!(
            serde_json::to_value(&unregistered).unwrap()["raw_delta_bp"].is_null(),
            "a module that did not execute cannot return a score"
        );
        assert!(!unregistered.trapped_or_timed_out);
        assert_eq!(unregistered.fuel_consumed, 0);
    }

    #[test]
    fn labor_and_job_exclusions_agree_between_candidate_display_and_allocation() {
        type CaseChange = fn(&mut StaffProfile, &mut JobRequisition);
        let cases: [(CaseChange, &str); 9] = [
            (|_, job| job.is_dispatch_permitted_job = false, "禁止業務"),
            (
                |_, job| {
                    job.max_monthly_overtime_min = STATUTORY_MONTHLY_LIMIT_MIN + 1;
                    job.expected_monthly_overtime_min = job.max_monthly_overtime_min;
                },
                "36協定上限",
            ),
            (
                |staff, job| {
                    staff
                        .current_tenure_days_at_client
                        .insert(job.client_id.clone(), DISPATCH_CONFLICT_LIMIT_DAYS);
                },
                "1,095日",
            ),
            (
                |staff, job| staff.former_direct_employer_ids.push(job.client_id.clone()),
                "離職後1年以内",
            ),
            (
                |_, job| job.regional_min_hourly_wage_yen = None,
                "最低賃金の未確認",
            ),
            (
                |_, job| job.regional_min_hourly_wage_yen = Some(0),
                "最低賃金の未確認",
            ),
            (|_, job| job.hourly_pay_yen -= 1, "最低賃金未満"),
            (|_, job| job.status = "closed".into(), "募集が終了"),
            (
                |_, job| {
                    job.isco_code = "ISCO-2221".into();
                    job.required_qualifications.push("看護師".into());
                },
                "必須国家資格",
            ),
        ];
        let weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        let sandbox = WasmPluginSandbox::new();
        for (change, reason) in cases {
            let (mut staff, mut job) = matching_fixture("tenant");
            assert!(is_candidate_eligible(&staff, &job));
            change(&mut staff, &mut job);
            let pins = [staff.staff_id.clone()];
            let staff = [staff];

            let result = evaluate_job_candidates(&job, &staff, &weights, &[], &sandbox, &pins, &[]);
            let [candidate] = result.as_slice() else {
                panic!("missing comparison row for {reason}");
            };
            assert!(
                !candidate.eligible && !candidate.recommended && !candidate.pinned,
                "{reason}"
            );
            assert!(
                candidate.reasons.iter().any(|value| value.contains(reason)),
                "{reason}"
            );

            let pinned_pairs = [(job.job_id.clone(), pins[0].clone())];
            let allocation = solve_tenant_global_matching(
                "tenant",
                &[job],
                &staff,
                &weights,
                &[],
                &sandbox,
                &pinned_pairs,
            );
            assert_eq!(allocation.feasible_edges, 0, "{reason}");
            assert!(allocation.assignments.is_empty(), "{reason}");
        }
    }

    #[test]
    fn zero_headcount_excludes_even_pinned_candidates() {
        let tenant = "tenant";
        let (staff, with_slot) = matching_fixture(tenant);
        let staff = [staff];
        let no_slots = JobRequisition {
            job_id: "no-slots".into(),
            job_code: "NO-SLOTS".into(),
            headcount_limit: 0,
            ..with_slot.clone()
        };
        let weights = OperatorWeights::default_for(tenant, "operator", "Operator", 90.0);
        let sandbox = WasmPluginSandbox::new();
        let enabled = ["it-cloud-cert-accelerator".into()];
        let pins = [staff[0].staff_id.clone()];
        let jobs = [no_slots, with_slot];

        let proposals =
            solve_global_matching(tenant, &staff, &jobs, &weights, &enabled, &sandbox, 1);
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].job_id, jobs[1].job_id);

        for (job, has_slot) in jobs.iter().zip([false, true]) {
            let candidates =
                evaluate_job_candidates(job, &staff, &weights, &enabled, &sandbox, &pins, &[]);
            assert_eq!(candidates.len(), 1);
            let candidate = &candidates[0];
            assert_eq!(candidate.eligible, has_slot);
            assert_eq!(candidate.pinned, has_slot);
            assert_eq!(candidate.recommended, has_slot);
            assert_eq!(candidate.plugin_delta, if has_slot { 0.095 } else { 0.0 });

            let assignments = solve_incremental_component(
                tenant,
                &job.job_id,
                &jobs,
                &staff,
                &weights,
                &enabled,
                &sandbox,
                &[(job.job_id.clone(), pins[0].clone())],
            );
            assert_eq!(assignments.assignments.len(), usize::from(has_slot));
        }
    }

    #[test]
    fn union_find_decomposition_and_mcmf_prevents_staff_double_booking() {
        // Component 0: Staff 0 and Staff 1 compete for Job 0 (cap=1) and Job 1 (cap=1).
        // Staff 0 is best for both Job 0 (9500) and Job 1 (9200), while Staff 1 is 9000 for Job 0 and 4000 for Job 1.
        // Greedy on Job 0 would assign Staff 0 -> Job 0 and Staff 1 -> Job 1 (total = 9500 + 4000 = 13500).
        // Exact MCMF assigns Staff 0 -> Job 1 (9200) and Staff 1 -> Job 0 (9000) for global optimum = 18200!
        // Component 1 (disconnected): Staff 2 -> Job 2 (8800).
        let edges = vec![
            BipartiteCandidateEdge {
                staff_idx: 0,
                job_idx: 0,
                score_bp: 9500,
            },
            BipartiteCandidateEdge {
                staff_idx: 0,
                job_idx: 1,
                score_bp: 9200,
            },
            BipartiteCandidateEdge {
                staff_idx: 1,
                job_idx: 0,
                score_bp: 9000,
            },
            BipartiteCandidateEdge {
                staff_idx: 1,
                job_idx: 1,
                score_bp: 4000,
            },
            BipartiteCandidateEdge {
                staff_idx: 2,
                job_idx: 2,
                score_bp: 8800,
            },
        ];
        let job_caps = vec![1, 1, 1];
        let subs = decompose_bipartite_graph(3, &job_caps, &edges);
        assert_eq!(
            subs.len(),
            2,
            "Must decompose into 2 disconnected components"
        );

        let (pairs0, total0) = solve_via_min_cost_max_flow(&subs[0]);
        assert_eq!(pairs0, [(0, 1, 9200), (1, 0, 9000)]);
        assert_eq!(
            total0, 18200,
            "Global MCMF must find 9200 + 9000 = 18200 instead of greedy 13500"
        );

        let (pairs1, total1) = solve_via_min_cost_max_flow(&subs[1]);
        assert_eq!(pairs1, [(2, 2, 8800)]);
        assert_eq!(total1, 8800);
    }

    #[test]
    fn exact_flow_maximizes_cardinality_before_utility_with_valid_canonical_edges() {
        let edges = [
            (0, 0, 15_000),
            (0, 2, 100),
            (1, 0, 250),
            (1, 0, 200), // Lower-scoring duplicate.
            (2, 3, 8_000),
            (3, 3, 9_000),
            (4, 3, 10_000),
            (2, 1, 15_000), // Job has no slots.
            (2, 4, 15_000), // Unknown job.
            (5, 3, 15_000), // Unknown staff.
        ]
        .map(|(staff_idx, job_idx, score_bp)| BipartiteCandidateEdge {
            staff_idx,
            job_idx,
            score_bp,
        });
        let caps = [1, 0, 1, 2];
        let (count, score, mut pairs) = solve_full_production_mcmf(5, &caps, &edges);
        pairs.sort_unstable();
        assert_eq!(
            pairs,
            [(0, 2, 100), (1, 0, 250), (3, 3, 9_000), (4, 3, 10_000)]
        );
        assert_eq!((count, score), (4, 19_350));

        let mut edges = Vec::from(edges);
        edges.push(BipartiteCandidateEdge {
            staff_idx: 0,
            job_idx: 1,
            score_bp: 15_000,
        });
        // A second edge to the job with no slots cannot connect the components.
        assert_eq!(decompose_bipartite_graph(5, &caps, &edges).len(), 2);
    }

    #[test]
    fn certified_component_partition_rejects_independent_metadata_errors() {
        const STAFF_COUNT: usize = 2;
        const JOB_CAPS: [usize; 2] = [1, 2];
        let scores = [100, 200];
        let required = HashMap::from([((0, 0), scores[0]), ((1, 1), scores[1])]);
        let components = [0, 1].map(|id| ConnectedSubproblem {
            component_id: id,
            global_staff_indices: vec![id],
            global_job_indices: vec![id],
            local_job_caps: vec![JOB_CAPS[id]],
            local_edges: vec![(0, 0, -scores[id])],
        });
        assert_eq!(
            verify_component_partition(STAFF_COUNT, &JOB_CAPS, required.clone(), &components),
            Ok(())
        );

        // Keep every required edge intact so edge validation cannot mask metadata errors.
        let cases: [(&str, fn(&mut ConnectedSubproblem)); 8] = [
            ("nonconsecutive component ID", |sub| sub.component_id = 2),
            ("missing local capacity", |sub| sub.local_job_caps.clear()),
            ("extra local capacity", |sub| sub.local_job_caps.push(1)),
            ("out-of-range global staff", |sub| {
                sub.global_staff_indices.push(STAFF_COUNT);
            }),
            ("repeated global staff", |sub| {
                sub.global_staff_indices.push(0);
            }),
            ("out-of-range global job", |sub| {
                sub.global_job_indices.push(JOB_CAPS.len());
                sub.local_job_caps.push(JOB_CAPS[0]);
            }),
            ("repeated global job", |sub| {
                sub.global_job_indices.push(0);
                sub.local_job_caps.push(JOB_CAPS[0]);
            }),
            ("mismatched local capacity", |sub| {
                sub.local_job_caps[0] = JOB_CAPS[0];
            }),
        ];
        for (case, mutate) in cases {
            let mut components = components.clone();
            mutate(&mut components[1]);
            assert_eq!(
                verify_component_partition(STAFF_COUNT, &JOB_CAPS, required.clone(), &components),
                Err(AllocationError::InvalidComponent),
                "{case}"
            );
        }
    }

    #[test]
    fn certified_component_partition_rejects_missing_or_aliased_edges() {
        let edges = [
            BipartiteCandidateEdge {
                staff_idx: 0,
                job_idx: 0,
                score_bp: 100,
            },
            BipartiteCandidateEdge {
                staff_idx: 1,
                job_idx: 1,
                score_bp: 200,
            },
        ];
        let required = HashMap::from([((0, 0), 100), ((1, 1), 200)]);
        let mut components = try_decompose_bipartite_graph(2, &[1, 1], &edges).unwrap();
        assert_eq!(
            verify_component_partition(2, &[1, 1], required.clone(), &components[..1]),
            Err(AllocationError::InvalidComponent)
        );
        components[1].global_staff_indices[0] = 0;
        assert_eq!(
            verify_component_partition(2, &[1, 1], required, &components),
            Err(AllocationError::InvalidComponent)
        );
    }

    #[test]
    fn empty_flow_side_or_no_candidate_edges_means_zero_assignments() {
        for (staff, jobs) in [(vec![], vec![7]), (vec![5], vec![]), (vec![5], vec![7])] {
            let sub = ConnectedSubproblem {
                component_id: 0,
                global_staff_indices: staff,
                local_job_caps: vec![1; jobs.len()],
                global_job_indices: jobs,
                local_edges: Vec::new(),
            };
            assert_eq!(solve_via_min_cost_max_flow(&sub), (Vec::new(), 0));
        }
    }

    #[test]
    fn large_candidate_space_reports_pruning_and_preserves_the_pinned_edge() {
        let (staff_template, mut open_job) = matching_fixture("tenant");
        open_job.headcount_limit = 2;
        let jobs: Vec<_> = std::iter::once(open_job.clone())
            .chain((1..100).map(|i| JobRequisition {
                job_id: format!("closed-{i}"),
                status: "closed".into(),
                ..open_job.clone()
            }))
            .collect();
        let staff: Vec<_> = (0..=250)
            .map(|i| {
                let mut staff = staff_template.clone();
                staff.staff_id = format!("staff-{i:03}");
                if i != 1 {
                    staff.embedding_proj = [-1.0; 8];
                    staff.isco_codes.clear();
                }
                staff
            })
            .collect();
        let pinned = [(open_job.job_id, staff[249].staff_id.clone())];
        let weights = OperatorWeights::default_for("tenant", "operator", "Operator", 90.0);
        let sandbox = WasmPluginSandbox::new();

        for (staff_count, expected_edges, scope) in [
            (250, 250, OptimalityScope::AllEligibleCandidates),
            (251, 4, OptimalityScope::RetainedCandidatesOnly),
        ] {
            let result = solve_tenant_global_matching(
                "tenant",
                &jobs,
                &staff[..staff_count],
                &weights,
                &[],
                &sandbox,
                &pinned,
            );
            assert_eq!(result.eligible_edges_before_pruning, staff_count);
            assert_eq!(result.feasible_edges, expected_edges);
            assert_eq!(result.optimality_scope, scope);
            assert_eq!(result.connected_components, 1);
            assert_eq!(
                result
                    .assignments
                    .iter()
                    .map(|a| (a.job_id.as_str(), a.staff_id.as_str(), a.final_score))
                    .collect::<Vec<_>>(),
                [("job-1", "staff-249", 1.0), ("job-1", "staff-001", 0.804)]
            );
            assert_eq!(result.total_utility_score, 1.877);
        }
    }

    #[test]
    fn tenant_allocation_reassigns_the_pinned_worker_to_fill_both_jobs() {
        let tenant = "tenant";
        let (flexible, shared_job) = matching_fixture(tenant);
        let restricted_job = JobRequisition {
            job_id: "job-2".into(),
            job_code: "JOB-2".into(),
            client_id: "other-client".into(),
            ..shared_job.clone()
        };
        let mut restricted = StaffProfile {
            staff_id: "staff-2".into(),
            staff_code: "STAFF-2".into(),
            embedding_proj: [1.0, -1.0, 1.0, -1.0, 1.0, -1.0, 1.0, -1.0],
            qualifications: Vec::new(),
            ..flexible.clone()
        };
        restricted
            .former_direct_employer_ids
            .push(restricted_job.client_id.clone());
        let pins = [(shared_job.job_id.clone(), flexible.staff_id.clone())];
        let weights = OperatorWeights {
            weights_bp: [3000, 500, 500, 500, 500],
            ..OperatorWeights::default_for(tenant, "operator", "Operator", 90.0)
        };

        let jobs = [restricted_job, shared_job];
        let staff = [restricted, flexible];
        let plugins = ["it-cloud-cert-accelerator".into()];
        let sandbox = WasmPluginSandbox::new();
        let full = solve_tenant_global_matching(
            tenant, &jobs, &staff, &weights, &plugins, &sandbox, &pins,
        );
        let incremental = solve_incremental_component(
            tenant, "job-1", &jobs, &staff, &weights, &plugins, &sandbox, &pins,
        );

        for result in [full, incremental] {
            assert_eq!(
                result.optimality_scope,
                OptimalityScope::AllEligibleCandidates
            );
            assert_eq!(result.eligible_edges_before_pruning, 3);
            assert_eq!(result.feasible_edges, 3);
            assert_eq!(result.solved_components, 1);
            assert_eq!(
                result
                    .assignments
                    .iter()
                    .map(|a| (a.job_id.as_str(), a.staff_id.as_str(), a.final_score))
                    .collect::<Vec<_>>(),
                [("job-1", "staff-2", 0.376), ("job-2", "staff-1", 0.997)]
            );
            // Utility retains basis-point precision even though assignment scores are rounded.
            assert_eq!(result.total_utility_score, 1.3724);
        }
    }

    #[test]
    fn incremental_allocation_solves_only_the_targets_connected_component() {
        let tenant = "tenant";
        let (mut east_staff, mut east_job) = matching_fixture(tenant);
        east_job.client_id = "east-client".into();
        let west_job = JobRequisition {
            job_id: "job-2".into(),
            job_code: "JOB-2".into(),
            client_id: "west-client".into(),
            headcount_limit: 2,
            status: String::new(),
            ..east_job.clone()
        };
        let west_staff = StaffProfile {
            staff_id: "staff-2".into(),
            staff_code: "STAFF-2".into(),
            former_direct_employer_ids: vec![east_job.client_id.clone()],
            ..east_staff.clone()
        };
        let second_west_staff = StaffProfile {
            staff_id: "staff-3".into(),
            staff_code: "STAFF-3".into(),
            retention_rate_6m: 0.5,
            ..west_staff.clone()
        };
        east_staff
            .former_direct_employer_ids
            .push(west_job.client_id.clone());
        let closed_job = JobRequisition {
            job_id: "closed".into(),
            client_id: "other-client".into(),
            status: "closed".into(),
            ..east_job.clone()
        };
        let no_slots_job = JobRequisition {
            job_id: "no-slots".into(),
            headcount_limit: 0,
            status: "open".into(),
            ..closed_job.clone()
        };
        let foreign_job = JobRequisition {
            job_id: "foreign".into(),
            tenant_id: "other-tenant".into(),
            ..east_job.clone()
        };
        let foreign_staff = StaffProfile {
            staff_id: "foreign-staff".into(),
            tenant_id: "other-tenant".into(),
            ..east_staff.clone()
        };
        let pins = [(no_slots_job.job_id.clone(), east_staff.staff_id.clone())];
        let jobs = [west_job, closed_job, foreign_job, no_slots_job, east_job];
        let staff = [second_west_staff, foreign_staff, east_staff, west_staff];
        let weights = OperatorWeights::default_for(tenant, "operator", "Operator", 90.0);
        let sandbox = WasmPluginSandbox::new();

        let full =
            solve_tenant_global_matching(tenant, &jobs, &staff, &weights, &[], &sandbox, &pins);
        assert_eq!((full.total_staff, full.total_jobs), (3, 4));
        assert_eq!(
            (full.eligible_edges_before_pruning, full.feasible_edges),
            (3, 3)
        );
        assert_eq!((full.connected_components, full.solved_components), (2, 2));
        assert_eq!(
            full.assignments
                .iter()
                .map(|a| (a.job_id.as_str(), a.staff_id.as_str()))
                .collect::<Vec<_>>(),
            [
                ("job-1", "staff-1"),
                ("job-2", "staff-2"),
                ("job-2", "staff-3")
            ]
        );
        assert_eq!(
            full.assignments[1].component_id,
            full.assignments[2].component_id
        );
        assert_ne!(
            full.assignments[0].component_id,
            full.assignments[1].component_id
        );

        for (target, expected, utility) in [
            ("job-1", &full.assignments[..1], 0.8035),
            ("job-2", &full.assignments[1..], 1.555),
            ("closed", &[][..], 0.0),
            ("no-slots", &[][..], 0.0),
            ("foreign", &[][..], 0.0),
            ("missing", &[][..], 0.0),
        ] {
            let incremental = solve_incremental_component(
                tenant,
                target,
                &jobs,
                &staff,
                &weights,
                &[],
                &sandbox,
                &pins,
            );
            assert_eq!(incremental.connected_components, 2, "{target}");
            assert_eq!(
                incremental.solved_components,
                usize::from(!expected.is_empty()),
                "{target}"
            );
            assert_eq!(incremental.assignments.len(), expected.len(), "{target}");
            for (actual, full) in incremental.assignments.iter().zip(expected) {
                assert_eq!(
                    (
                        &actual.job_id,
                        &actual.staff_id,
                        actual.component_id,
                        actual.final_score
                    ),
                    (
                        &full.job_id,
                        &full.staff_id,
                        full.component_id,
                        full.final_score
                    ),
                    "{target}"
                );
            }
            assert_eq!(incremental.total_utility_score, utility, "{target}");
        }
        assert_eq!(full.total_utility_score, 2.3585);
    }

    #[test]
    fn feature_scores_use_vector_direction_partial_credentials_and_hourly_margin() {
        let (mut staff, mut job) = matching_fixture("tenant");
        staff.isco_codes.clear();
        staff.embedding_proj = [2.0, 2.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];
        job.embedding_proj = [3.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];
        job.required_qualifications = ["Azure", "Rust", "AWS", "CNC"].map(String::from).to_vec();
        staff.prior_client_ids.push(job.client_id.clone());
        job.hourly_pay_yen = 1_800;
        staff.desired_hourly_yen = 1_650;
        job.client_charge_yen = 2_400;

        let features = evaluate_candidate_features(&staff, &job);
        assert!((features.skill_similarity - 0.622_253_967).abs() < 1e-9);
        assert!((features.graph_credential_fit - 0.3625).abs() < 1e-9);
        assert!((features.tariff_margin_fit - 0.8035).abs() < 1e-9);

        staff.embedding_proj = staff.embedding_proj.map(|x| x * 3.0);
        job.embedding_proj = job.embedding_proj.map(|x| x * 0.5);
        assert!(
            (evaluate_candidate_features(&staff, &job).skill_similarity
                - features.skill_similarity)
                .abs()
                < 1e-9
        );
    }

    #[test]
    fn commute_estimate_preserves_public_endpoints_and_a_local_transit_path() {
        let (mut staff, mut job) = matching_fixture("tenant");
        staff.home_area_lat = 34.700;
        staff.home_area_lon = 135.490;
        job.worksite.lat = 34.630;
        job.worksite.lon = 135.575;
        job.worksite.site_name = "Worksite".into();
        job.worksite.walking_minutes = 7;
        job.distance_km_by_station
            .insert(staff.home_station_code.clone(), 17.25);

        for (prefecture, home, transfer) in [
            ("大阪府", "梅田", Some("淀屋橋・本町（経由）")),
            ("神奈川県", "横浜", Some("品川・新橋（経由）")),
            ("東京都", "新宿", Some("四ツ谷・大手町（経由）")),
            ("大阪府", "Station B", None),
        ] {
            staff.prefecture_name = prefecture.into();
            staff.home_station_name = home.into();
            let commute = build_commute_route(&staff, &job);
            assert_eq!((commute.duration_minutes, commute.distance_km), (43, 17.3));
            let expected = if let Some(station) = transfer {
                vec![
                    format!("{home}駅"),
                    station.into(),
                    "Station B駅".into(),
                    "Worksite".into(),
                ]
            } else {
                vec![format!("{home}駅"), "Worksite".into()]
            };
            assert_eq!(commute.station_path, expected);
        }

        let commute = build_commute_route(&staff, &job);
        let [home, first, second, site] = commute.public_points.as_slice() else {
            panic!("expected a four-point route");
        };
        assert_eq!(*home, [34.700, 135.490]);
        assert_eq!(*site, [34.630, 135.575]);
        assert!((34.677..34.682).contains(&first[0]) && (135.514..135.519).contains(&first[1]));
        assert!((34.645..34.651).contains(&second[0]) && (135.551..135.556).contains(&second[1]));

        let (staff, job) = matching_fixture("tenant");
        let fallback = build_commute_route(&staff, &job);
        assert_eq!(
            (fallback.duration_minutes, fallback.distance_km),
            (31, 12.5)
        );
        for [lat, lon] in fallback.public_points {
            assert!((35.6..35.8).contains(&lat) && (139.6..139.8).contains(&lon));
        }
    }

    #[test]
    fn ranked_proposals_keep_seed_jobs_within_the_global_limit() {
        let tenant = "tenant";
        let (staff_template, mut job_template) = matching_fixture(tenant);
        job_template.expected_monthly_overtime_min = 80;
        job_template.max_monthly_overtime_min = 120;
        let protected_ids = ["job-3001", "job-3002", "job-3003", "job-4001"];
        let jobs: Vec<_> = (0..16)
            .map(|i| (format!("ordinary-{i}"), job_template.embedding_proj))
            .chain(protected_ids.map(|id| (id.into(), [-1.0; 8])))
            .map(|(job_id, embedding_proj)| JobRequisition {
                job_code: job_id.clone(),
                job_id,
                embedding_proj,
                ..job_template.clone()
            })
            .collect();
        let staff: Vec<_> = (0..5)
            .map(|i| StaffProfile {
                staff_id: format!("staff-{i}"),
                staff_code: format!("STAFF-{i}"),
                retention_rate_6m: if i == 4 { 0.5 } else { 0.9 },
                ..staff_template.clone()
            })
            .collect();
        let weights = OperatorWeights {
            weights_bp: [3000, 500, 500, 500, 500],
            ..OperatorWeights::default_for(tenant, "operator", "Operator", 90.0)
        };
        let proposals = solve_global_matching(
            tenant,
            &staff,
            &jobs,
            &weights,
            &["it-cloud-cert-accelerator".into()],
            &WasmPluginSandbox::new(),
            4,
        );

        assert_eq!(proposals.len(), 60);
        let unique: std::collections::HashSet<_> =
            proposals.iter().map(|p| &p.proposal_id).collect();
        assert_eq!(unique.len(), proposals.len());
        assert!(proposals
            .windows(2)
            .all(|pair| pair[0].final_score >= pair[1].final_score));
        assert!(proposals.iter().all(|p| p.staff_id != "staff-4"));
        for id in protected_ids {
            assert_eq!(
                proposals.iter().filter(|p| p.job_id == id).count(),
                4,
                "{id}"
            );
        }
        let top = &proposals[0];
        assert_eq!(
            (
                top.base_score,
                top.personalized_score,
                top.plugin_delta,
                top.final_score
            ),
            (0.804, 0.902, 0.095, 0.997)
        );
        assert_eq!(top.labor_compliance.margin_ratio_pct, 25.0);
        assert!(top
            .labor_compliance
            .three_six_status
            .contains("1.3h / 上限 2.0h"));
    }

    #[test]
    fn candidate_feedback_uses_the_latest_verdict_for_the_same_operator_and_pair() {
        let tenant = "tenant";
        let (staff, job) = matching_fixture(tenant);
        let weights = OperatorWeights {
            weights_bp: [3000, 500, 500, 500, 500],
            ..OperatorWeights::default_for(tenant, "operator", "Operator", 90.0)
        };
        let sandbox = WasmPluginSandbox::new();
        let plugins = ["it-cloud-cert-accelerator".into()];
        let older = OperatorFeedbackEntry {
            id: "older".into(),
            tenant_id: tenant.into(),
            job_id: job.job_id.clone(),
            staff_id: staff.staff_id.clone(),
            operator_id: weights.operator_id.clone(),
            operator_name: weights.operator_name.clone(),
            verdict: "REJECT".into(),
            reason_code: String::new(),
            note: String::new(),
            extracted_axes: Vec::new(),
            extracted_tags: Vec::new(),
            created_at: "2026-01-01T00:00:00Z".into(),
        };

        for (verdict, personalized, final_score) in [
            ("ACCEPT", 0.962, 1.0),
            ("MODIFY", 0.852, 0.947),
            ("REJECT", 0.682, 0.777),
        ] {
            let history = [
                OperatorFeedbackEntry {
                    id: "other-operator".into(),
                    operator_id: "another-operator".into(),
                    verdict: "ACCEPT".into(),
                    created_at: "2026-01-03T00:00:00Z".into(),
                    ..older.clone()
                },
                OperatorFeedbackEntry {
                    id: "latest-same-operator".into(),
                    verdict: verdict.into(),
                    created_at: "2026-01-02T00:00:00Z".into(),
                    ..older.clone()
                },
                older.clone(),
                OperatorFeedbackEntry {
                    tenant_id: "foreign".into(),
                    ..older.clone()
                },
                OperatorFeedbackEntry {
                    job_id: "other-job".into(),
                    ..older.clone()
                },
                OperatorFeedbackEntry {
                    staff_id: "other-staff".into(),
                    ..older.clone()
                },
            ];
            let result = evaluate_job_candidates(
                &job,
                std::slice::from_ref(&staff),
                &weights,
                &plugins,
                &sandbox,
                &[],
                &history,
            );
            let [candidate] = result.as_slice() else {
                panic!("expected exactly one candidate");
            };
            assert_eq!(
                candidate
                    .feedback_history
                    .iter()
                    .map(|f| f.id.as_str())
                    .collect::<Vec<_>>(),
                ["other-operator", "latest-same-operator", "older"]
            );
            assert_eq!(
                (
                    candidate.base_score,
                    candidate.personalized_score,
                    candidate.final_score
                ),
                (0.804, personalized, final_score),
                "{verdict}"
            );
            let proposals = rank_demo_proposals(
                tenant,
                std::slice::from_ref(&staff),
                std::slice::from_ref(&job),
                DemoOperatorScoring {
                    weights: &weights,
                    feedback_history: &history,
                },
                &plugins,
                &sandbox,
                1,
            );
            assert_eq!(proposals.len(), 1);
            assert_eq!(
                proposals[0].personalized_score,
                candidate.personalized_score
            );
            assert_eq!(proposals[0].final_score, candidate.final_score);
        }
    }

    /// Independent exact reference solver implemented via exhaustive branch-and-bound
    /// backtracking over staff assignments. Shares zero code with `DisjointSet` or
    /// `solve_via_min_cost_max_flow`, serving as a ground-truth optimality oracle.
    fn solve_via_exact_backtracking_reference(
        staff_count: usize,
        job_caps: &[usize],
        edges: &[BipartiteCandidateEdge],
    ) -> (usize, i64, Vec<(usize, usize, i64)>) {
        let job_count = job_caps.len();
        let mut adj: Vec<Vec<(usize, i64)>> = vec![Vec::new(); staff_count];
        let mut dedup: HashMap<(usize, usize), i64> = HashMap::new();
        for e in edges {
            if e.staff_idx < staff_count && e.job_idx < job_count {
                dedup
                    .entry((e.staff_idx, e.job_idx))
                    .and_modify(|v| *v = (*v).max(e.score_bp))
                    .or_insert(e.score_bp);
            }
        }
        for ((s, j), score_bp) in dedup {
            adj[s].push((j, score_bp));
        }
        for list in &mut adj {
            list.sort_by_key(|a| std::cmp::Reverse(a.1));
        }

        let mut rem_caps = job_caps.to_vec();
        let mut cur_pairs: Vec<(usize, usize, i64)> = Vec::new();
        let mut best_card = 0usize;
        let mut best_score = i64::MIN;
        let mut best_pairs: Vec<(usize, usize, i64)> = Vec::new();

        #[allow(clippy::too_many_arguments)]
        fn dfs(
            s: usize,
            staff_count: usize,
            adj: &[Vec<(usize, i64)>],
            rem_caps: &mut [usize],
            cur_card: usize,
            cur_score: i64,
            cur_pairs: &mut Vec<(usize, usize, i64)>,
            best_card: &mut usize,
            best_score: &mut i64,
            best_pairs: &mut Vec<(usize, usize, i64)>,
        ) {
            if s == staff_count {
                if cur_card > *best_card || (cur_card == *best_card && cur_score > *best_score) {
                    *best_card = cur_card;
                    *best_score = cur_score;
                    *best_pairs = cur_pairs.clone();
                }
                return;
            }
            let remaining_staff = staff_count - s;
            if cur_card + remaining_staff < *best_card {
                return;
            }

            // Branch 1: try assigning staff `s` to each available adjacent job `j`
            for &(j, score_bp) in &adj[s] {
                if rem_caps[j] > 0 {
                    rem_caps[j] -= 1;
                    cur_pairs.push((s, j, score_bp));
                    dfs(
                        s + 1,
                        staff_count,
                        adj,
                        rem_caps,
                        cur_card + 1,
                        cur_score + score_bp,
                        cur_pairs,
                        best_card,
                        best_score,
                        best_pairs,
                    );
                    cur_pairs.pop();
                    rem_caps[j] += 1;
                }
            }

            // Branch 2: leave staff `s` unassigned
            dfs(
                s + 1,
                staff_count,
                adj,
                rem_caps,
                cur_card,
                cur_score,
                cur_pairs,
                best_card,
                best_score,
                best_pairs,
            );
        }

        dfs(
            0,
            staff_count,
            &adj,
            &mut rem_caps,
            0,
            0,
            &mut cur_pairs,
            &mut best_card,
            &mut best_score,
            &mut best_pairs,
        );
        if best_card == 0 {
            best_score = 0;
        }
        (best_card, best_score, best_pairs)
    }

    fn solve_full_production_mcmf(
        staff_count: usize,
        job_caps: &[usize],
        edges: &[BipartiteCandidateEdge],
    ) -> (usize, i64, Vec<AllocationPair>) {
        let result = try_solve_bipartite_allocation(staff_count, job_caps, edges, None).unwrap();
        let all_pairs = result
            .assignments
            .iter()
            .map(|a| (a.staff_idx, a.job_idx, a.score_bp))
            .collect();
        (result.assignments.len(), result.total_utility_bp, all_pairs)
    }

    #[test]
    fn certified_graph_result_binds_canonical_edges_components_and_signed_utility() {
        let m = i64::MAX;
        let mut edges = [(2, 1, -m), (1, 0, m), (0, 0, m), (1, 0, 30), (2, 2, m)].map(
            |(staff_idx, job_idx, score_bp)| BipartiteCandidateEdge {
                staff_idx,
                job_idx,
                score_bp,
            },
        );
        let caps = [2, 1, 0];
        let all = try_solve_bipartite_allocation(3, &caps, &edges, None).unwrap();
        assert_eq!(
            (
                all.candidate_edges,
                all.connected_components,
                all.solved_components
            ),
            (3, 2, 2)
        );
        assert_eq!(all.total_utility_bp, m);
        assert_eq!(
            all.assignments
                .iter()
                .map(|a| (a.component_id, a.staff_idx, a.job_idx, a.score_bp))
                .collect::<Vec<_>>(),
            [(0, 0, 0, m), (0, 1, 0, m), (1, 2, 1, -m)]
        );
        edges.reverse();
        assert_eq!(
            try_solve_bipartite_allocation(3, &caps, &edges, None),
            Ok(all)
        );

        let delta = try_solve_bipartite_allocation(3, &caps, &edges, Some(1)).unwrap();
        assert_eq!(delta.solved_components, 1);
        assert_eq!(delta.total_utility_bp, -m);
        assert_eq!(delta.assignments.len(), 1);
        assert_eq!(delta.assignments[0].component_id, 1);
        assert_eq!(
            try_solve_bipartite_allocation(3, &caps, &edges, Some(0)),
            Err(AllocationError::ArithmeticOverflow)
        );
    }

    #[test]
    fn lean4_allocation_objective_matches_actual_solver() {
        let Some(path) = generated_lean_oracle_path("STAFFMATCH_ALLOCATION_ORACLE_PATH") else {
            return;
        };
        let raw = fs::read_to_string(path).expect("read generated Lean allocation oracle");
        let oracle: AllocationOracle =
            serde_json::from_str(&raw).expect("valid Lean allocation oracle JSON");
        assert_eq!(oracle.schema_version, 1);
        assert_eq!(oracle.case_count, 2304);
        assert_eq!(oracle.cases.len(), oracle.case_count);

        let mut distinct_inputs = HashSet::new();
        for (index, v) in oracle.cases.into_iter().enumerate() {
            assert_eq!(v.case_id, index);
            assert!(v.job_caps.into_iter().all(|cap| cap <= 2));
            assert!(v
                .scores_bp
                .iter()
                .flatten()
                .all(|score| matches!(score, None | Some(0 | 1 | 10_000))));
            assert!(distinct_inputs.insert((v.job_caps, v.scores_bp)));
            let edges: Vec<_> = v
                .scores_bp
                .iter()
                .enumerate()
                .flat_map(|(staff_idx, row)| {
                    row.iter().enumerate().filter_map(move |(job_idx, &score)| {
                        score.map(|score_bp| BipartiteCandidateEdge {
                            staff_idx,
                            job_idx,
                            score_bp,
                        })
                    })
                })
                .collect();
            let (cardinality, utility, pairs) = solve_full_production_mcmf(2, &v.job_caps, &edges);
            assert_eq!(
                (cardinality, utility),
                (v.expected_cardinality, v.expected_utility_bp),
                "Lean allocation case {index}"
            );
            let mut used = [false; 2];
            let mut loads = [0; 2];
            let mut returned_utility = 0;
            for (staff, job, score) in pairs {
                assert!(
                    !used[staff],
                    "double booking in Lean allocation case {index}"
                );
                used[staff] = true;
                loads[job] += 1;
                assert!(
                    loads[job] <= v.job_caps[job],
                    "headcount in Lean allocation case {index}"
                );
                assert_eq!(
                    v.scores_bp[staff][job],
                    Some(score),
                    "edge in Lean allocation case {index}"
                );
                returned_utility += score;
            }
            assert_eq!(
                returned_utility, utility,
                "reported utility in Lean allocation case {index}"
            );
        }
    }

    mod proptests {
        use super::*;
        use proptest::prelude::*;
        use std::collections::HashSet;

        fn arb_candidate_edge(
            max_staff: usize,
            max_jobs: usize,
        ) -> impl Strategy<Value = BipartiteCandidateEdge> {
            (0..max_staff, 0..max_jobs, -25_000i64..=30_000i64).prop_map(
                |(staff_idx, job_idx, score_bp)| BipartiteCandidateEdge {
                    staff_idx,
                    job_idx,
                    score_bp,
                },
            )
        }

        proptest! {
            #[test]
            fn prop_labor_law_hard_constraints_hold_for_all_inputs(
                dispatch_end_day in 1u32..=2000,
                org_unit_conflict_day in 1u32..=2000,
                individual_conflict_day in 1u32..=2000,
                is_indefinite_employment in any::<bool>(),
                offered_wage_yen in 700u32..=5000,
                regional_min_wage_yen in 800u32..=1500,
                rest_hours_before_shift in 0u32..=24,
            ) {
                let inp = DispatchComplianceInput {
                    dispatch_end_day,
                    org_unit_conflict_day,
                    individual_conflict_day,
                    is_indefinite_employment,
                    offered_wage_yen,
                    regional_min_wage_yen,
                    rest_hours_before_shift,
                };
                let feasible = is_legally_feasible_edge(&inp);

                // Theorem 3: labour_law_conflict_hard_constraint
                if org_unit_conflict_day <= dispatch_end_day {
                    prop_assert!(!feasible);
                }
                // Theorem 3b: individual_conflict_date_hard_constraint
                if !is_indefinite_employment && individual_conflict_day <= dispatch_end_day {
                    prop_assert!(!feasible);
                }
                // Theorem 3c: minimum_wage_hard_constraint
                if offered_wage_yen < regional_min_wage_yen {
                    prop_assert!(!feasible);
                }
                // Rest hours constraint
                if rest_hours_before_shift < 11 {
                    prop_assert!(!feasible);
                }
            }

            #[test]
            fn prop_mcmf_matches_exact_backtracking_reference_and_respects_capacities(
                staff_count in 1usize..=7,
                job_caps in proptest::collection::vec(0usize..=3, 1..=6),
                edges in proptest::collection::vec(arb_candidate_edge(7, 6), 0..=28),
            ) {
                let filtered_edges: Vec<BipartiteCandidateEdge> = edges
                    .into_iter()
                    .filter(|e| e.staff_idx < staff_count && e.job_idx < job_caps.len())
                    .collect();

                let (prod_card, prod_score, prod_pairs) =
                    solve_full_production_mcmf(staff_count, &job_caps, &filtered_edges);
                let (ref_card, ref_score, _) =
                    solve_via_exact_backtracking_reference(staff_count, &job_caps, &filtered_edges);

                // 1. Exact optimality agreement with independent reference solver
                prop_assert_eq!(prod_card, ref_card, "Cardinality mismatch vs exact reference solver");
                prop_assert_eq!(prod_score, ref_score, "Total utility score mismatch vs exact reference solver");

                // 2. Zero staff double-booking invariant
                let mut seen_staff = HashSet::new();
                let mut job_counts = vec![0usize; job_caps.len()];
                for &(s, j, _) in &prod_pairs {
                    prop_assert!(seen_staff.insert(s), "Staff {} double-booked!", s);
                    job_counts[j] += 1;
                    prop_assert!(job_counts[j] <= job_caps[j], "Job {} exceeded headcount cap!", j);
                }
            }

            #[test]
            fn prop_metamorphic_permutation_invariance_and_disjoint_additivity(
                staff_a in 1usize..=5,
                job_caps_a in proptest::collection::vec(1usize..=2, 1..=4),
                edges_a in proptest::collection::vec(arb_candidate_edge(5, 4), 1..=14),
                staff_b in 1usize..=5,
                job_caps_b in proptest::collection::vec(1usize..=2, 1..=4),
                edges_b in proptest::collection::vec(arb_candidate_edge(5, 4), 1..=14),
            ) {
                let edges_a: Vec<BipartiteCandidateEdge> = edges_a
                    .into_iter()
                    .filter(|e| e.staff_idx < staff_a && e.job_idx < job_caps_a.len())
                    .collect();
                let edges_b: Vec<BipartiteCandidateEdge> = edges_b
                    .into_iter()
                    .filter(|e| e.staff_idx < staff_b && e.job_idx < job_caps_b.len())
                    .collect();

                // Metamorphic 1: Reversing edge order leaves optimal cardinality & score unchanged
                let mut reversed_a = edges_a.clone();
                reversed_a.reverse();
                let (card_a, score_a, pairs_a) =
                    solve_full_production_mcmf(staff_a, &job_caps_a, &edges_a);
                let (card_rev, score_rev, _) =
                    solve_full_production_mcmf(staff_a, &job_caps_a, &reversed_a);
                prop_assert_eq!(card_a, card_rev);
                prop_assert_eq!(score_a, score_rev);

                // Metamorphic 2: Disjoint union G_A ⊔ G_B is strictly additive
                let (card_b, score_b, _) =
                    solve_full_production_mcmf(staff_b, &job_caps_b, &edges_b);
                let mut combined_caps = job_caps_a.clone();
                combined_caps.extend_from_slice(&job_caps_b);
                let mut combined_edges = edges_a.clone();
                for e in &edges_b {
                    combined_edges.push(BipartiteCandidateEdge {
                        staff_idx: staff_a + e.staff_idx,
                        job_idx: job_caps_a.len() + e.job_idx,
                        score_bp: e.score_bp,
                    });
                }
                let (card_ab, score_ab, _) = solve_full_production_mcmf(
                    staff_a + staff_b,
                    &combined_caps,
                    &combined_edges,
                );
                prop_assert_eq!(card_ab, card_a + card_b);
                prop_assert_eq!(score_ab, score_a + score_b);

                // Metamorphic 3: Boosting an already-selected optimal edge by +delta increases optimal score by +delta
                if let Some(&(win_s, win_j, _)) = pairs_a.first() {
                    let delta = 500i64;
                    let mut boosted_edges = edges_a.clone();
                    for e in &mut boosted_edges {
                        if e.staff_idx == win_s && e.job_idx == win_j {
                            e.score_bp += delta;
                        }
                    }
                    let (boost_card, boost_score, boost_pairs) =
                        solve_full_production_mcmf(staff_a, &job_caps_a, &boosted_edges);
                    prop_assert_eq!(boost_card, card_a);
                    prop_assert_eq!(boost_score, score_a + delta);
                    prop_assert!(boost_pairs.iter().any(|&(s, j, _)| s == win_s && j == win_j));
                }
            }
        }
    }
}
