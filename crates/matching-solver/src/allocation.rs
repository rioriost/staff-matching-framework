use crate::{AllocationError, AllocationPair, ConnectedSubproblem};
use std::cmp::Ordering;
use std::collections::{BinaryHeap, HashSet};

#[derive(Clone, Copy)]
struct Arc {
    tail: usize,
    head: usize,
    capacity: usize,
    cost: i128,
    candidate: Option<(usize, usize, i64)>,
}

struct ComponentGraph<'a> {
    sub: &'a ConnectedSubproblem,
    job_offset: usize,
    sink: usize,
    vertices: usize,
    edge_count: usize,
    shift: i128,
}

impl<'a> ComponentGraph<'a> {
    fn new(sub: &'a ConnectedSubproblem) -> Result<Self, AllocationError> {
        use AllocationError::{ArithmeticOverflow, InvalidComponent};

        let staff = sub.global_staff_indices.len();
        let jobs = sub.local_job_caps.len();
        if sub.global_job_indices.len() != jobs
            || sub
                .global_staff_indices
                .iter()
                .collect::<HashSet<_>>()
                .len()
                != staff
            || sub.global_job_indices.iter().collect::<HashSet<_>>().len() != jobs
        {
            return Err(InvalidComponent);
        }
        let job_offset = staff.checked_add(1).ok_or(ArithmeticOverflow)?;
        let sink = job_offset.checked_add(jobs).ok_or(ArithmeticOverflow)?;
        let vertices = sink.checked_add(1).ok_or(ArithmeticOverflow)?;
        let edge_count = staff
            .checked_add(sub.local_edges.len())
            .and_then(|n| n.checked_add(jobs))
            .ok_or(ArithmeticOverflow)?;
        // One cost shift for all candidate arcs preserves utility order at any fixed value.
        let mut shift = 20_000;
        for &(s, j, cost) in &sub.local_edges {
            if s >= staff || j >= jobs {
                return Err(InvalidComponent);
            }
            shift = shift.max(cost.checked_neg().ok_or(ArithmeticOverflow)?);
        }
        Ok(Self {
            sub,
            job_offset,
            sink,
            vertices,
            edge_count,
            shift: i128::from(shift),
        })
    }

    fn arcs(&self) -> impl Iterator<Item = Arc> + '_ {
        let staff = (0..self.sub.global_staff_indices.len()).map(|s| Arc {
            tail: 0,
            head: 1 + s,
            capacity: 1,
            cost: 0,
            candidate: None,
        });
        let candidates = self.sub.local_edges.iter().map(|&(s, j, cost)| Arc {
            tail: 1 + s,
            head: self.job_offset + j,
            capacity: 1,
            cost: self.shift + i128::from(cost),
            candidate: Some((s, j, -cost)),
        });
        let jobs = self
            .sub
            .local_job_caps
            .iter()
            .enumerate()
            .map(|(j, &cap)| Arc {
                tail: self.job_offset + j,
                head: self.sink,
                capacity: cap,
                cost: 0,
                candidate: None,
            });
        staff.chain(candidates).chain(jobs)
    }

    // The certifier and output projection read the immutable input arcs, not the mutable
    // solver graph. These checks implement AllocationCertificate.checkCertificate.
    fn certify(
        &self,
        certificate: &Certificate,
    ) -> Result<(Vec<AllocationPair>, i128), AllocationError> {
        use AllocationError::{ArithmeticOverflow, InvalidCertificate};

        let Certificate {
            value,
            flow,
            source_side,
            potential,
        } = certificate;
        if flow.len() != self.edge_count
            || source_side.len() != self.vertices
            || potential.len() != self.vertices
            || !source_side[0]
            || source_side[self.sink]
        {
            return Err(InvalidCertificate);
        }
        let value = i128::try_from(*value).map_err(|_| ArithmeticOverflow)?;
        let mut balance = vec![0i128; self.vertices];
        let mut selected = vec![None; self.sub.global_staff_indices.len()];
        let mut cost = 0i128;
        let mut utility = 0i128;
        for (arc, &amount) in self.arcs().zip(flow) {
            if amount > arc.capacity
                || (source_side[arc.tail] && !source_side[arc.head] && amount != arc.capacity)
                || (!source_side[arc.tail] && source_side[arc.head] && amount != 0)
            {
                return Err(InvalidCertificate);
            }
            if amount != 0 || amount < arc.capacity {
                let reduced = reduced_cost(arc.cost, potential[arc.tail], potential[arc.head])?;
                if (amount < arc.capacity && reduced < 0) || (amount > 0 && reduced > 0) {
                    return Err(InvalidCertificate);
                }
            }
            let amount_int = i128::try_from(amount).map_err(|_| ArithmeticOverflow)?;
            balance[arc.tail] = balance[arc.tail]
                .checked_add(amount_int)
                .ok_or(ArithmeticOverflow)?;
            balance[arc.head] = balance[arc.head]
                .checked_sub(amount_int)
                .ok_or(ArithmeticOverflow)?;
            if let Some((s, j, score)) = arc.candidate.filter(|_| amount == 1) {
                if selected[s].replace((j, score)).is_some() {
                    return Err(InvalidCertificate);
                }
                // Candidate capacity is one, and other arcs have zero cost.
                cost = cost.checked_add(arc.cost).ok_or(ArithmeticOverflow)?;
                utility = utility
                    .checked_add(i128::from(score))
                    .ok_or(ArithmeticOverflow)?;
            }
        }
        if balance[0] != value
            || balance[self.sink] != -value
            || balance[1..self.sink].iter().any(|&b| b != 0)
            || self
                .shift
                .checked_mul(value)
                .and_then(|shifted| shifted.checked_sub(utility))
                .ok_or(ArithmeticOverflow)?
                != cost
        {
            return Err(InvalidCertificate);
        }

        // Derive assignments from the checked flow rather than certifying a separate claim.
        let pairs: Vec<_> = selected
            .into_iter()
            .enumerate()
            .filter_map(|(s, entry)| {
                entry.map(|(j, score)| {
                    (
                        self.sub.global_staff_indices[s],
                        self.sub.global_job_indices[j],
                        score,
                    )
                })
            })
            .collect();
        if pairs.len() != certificate.value {
            return Err(InvalidCertificate);
        }
        Ok((pairs, utility))
    }

    fn solve(&self) -> Result<Certificate, AllocationError> {
        use AllocationError::{ArithmeticOverflow, InvalidCertificate};

        let mut residual = vec![Vec::new(); self.vertices];
        let mut original = Vec::with_capacity(self.edge_count);
        for arc in self.arcs() {
            let forward = residual[arc.tail].len();
            let reverse = residual[arc.head].len();
            residual[arc.tail].push(ResidualEdge {
                to: arc.head,
                rev: reverse,
                capacity: arc.capacity,
                cost: arc.cost,
            });
            residual[arc.head].push(ResidualEdge {
                to: arc.tail,
                rev: forward,
                capacity: 0,
                cost: -arc.cost,
            });
            original.push((arc.tail, forward, arc.capacity));
        }

        let mut value = 0usize;
        let mut potential = vec![0; self.vertices];
        let mut dist = vec![i128::MAX; self.vertices];
        let mut predecessor = vec![(0, 0); self.vertices];
        let mut heap = BinaryHeap::new();
        loop {
            dist.fill(i128::MAX);
            dist[0] = 0;
            heap.clear();
            heap.push(DijkstraState { cost: 0, node: 0 });
            while let Some(DijkstraState { cost, node: u }) = heap.pop() {
                if cost > dist[u] {
                    continue;
                }
                if u == self.sink {
                    break;
                }
                for (index, e) in residual[u].iter().enumerate() {
                    if e.capacity == 0 {
                        continue;
                    }
                    let reduced = reduced_cost(e.cost, potential[u], potential[e.to])?;
                    if reduced < 0 {
                        return Err(InvalidCertificate);
                    }
                    let next = cost.checked_add(reduced).ok_or(ArithmeticOverflow)?;
                    if next == i128::MAX {
                        return Err(ArithmeticOverflow);
                    }
                    if next < dist[e.to] {
                        dist[e.to] = next;
                        predecessor[e.to] = (u, index);
                        heap.push(DijkstraState {
                            cost: next,
                            node: e.to,
                        });
                    }
                }
            }

            let sink_distance = dist[self.sink];
            if sink_distance == i128::MAX {
                break;
            }
            if sink_distance > 0 {
                for (p, &d) in potential.iter_mut().zip(&dist) {
                    // Every vertex nearer than the sink has had its outgoing arcs
                    // relaxed. One common delta for all other vertices preserves
                    // nonnegative reduced costs, including on unreachable arcs.
                    let delta = d.min(sink_distance);
                    *p = p.checked_add(delta).ok_or(ArithmeticOverflow)?;
                }
            }

            // Every source arc has unit capacity, so augment exactly one unit.
            let mut cur = self.sink;
            for _ in 0..self.vertices {
                if cur == 0 {
                    break;
                }
                let (prev, index) = predecessor[cur];
                let edge = &mut residual[prev][index];
                let rev = edge.rev;
                edge.capacity = edge.capacity.checked_sub(1).ok_or(InvalidCertificate)?;
                residual[cur][rev].capacity = residual[cur][rev]
                    .capacity
                    .checked_add(1)
                    .ok_or(ArithmeticOverflow)?;
                cur = prev;
            }
            if cur != 0 {
                return Err(InvalidCertificate);
            }
            value = value.checked_add(1).ok_or(ArithmeticOverflow)?;
        }

        let flow = original
            .into_iter()
            .map(|(tail, index, before)| {
                before
                    .checked_sub(residual[tail][index].capacity)
                    .ok_or(InvalidCertificate)
            })
            .collect::<Result<_, _>>()?;
        Ok(Certificate {
            value,
            flow,
            source_side: dist.into_iter().map(|d| d != i128::MAX).collect(),
            potential,
        })
    }
}

fn reduced_cost(cost: i128, tail: i128, head: i128) -> Result<i128, AllocationError> {
    tail.checked_sub(head)
        .and_then(|delta| cost.checked_add(delta))
        .ok_or(AllocationError::ArithmeticOverflow)
}

struct Certificate {
    value: usize,
    flow: Vec<usize>,
    source_side: Vec<bool>,
    potential: Vec<i128>,
}

#[derive(Clone)]
struct ResidualEdge {
    to: usize,
    rev: usize,
    capacity: usize,
    cost: i128,
}

#[derive(Clone, Copy)]
struct DijkstraState {
    cost: i128,
    node: usize,
}

impl Eq for DijkstraState {}

impl PartialEq for DijkstraState {
    fn eq(&self, other: &Self) -> bool {
        self.cost == other.cost
    }
}

impl Ord for DijkstraState {
    fn cmp(&self, other: &Self) -> Ordering {
        // Keep the historical heap priority for equal costs.
        other.cost.cmp(&self.cost)
    }
}

impl PartialOrd for DijkstraState {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

pub(super) fn solve_component(
    sub: &ConnectedSubproblem,
) -> Result<(Vec<AllocationPair>, i128), AllocationError> {
    let graph = ComponentGraph::new(sub)?;
    let certificate = graph.solve()?;
    graph.certify(&certificate)
}

#[cfg(test)]
#[cfg_attr(coverage_nightly, coverage(off))]
mod tests {
    use super::*;
    use crate::{try_solve_via_min_cost_max_flow, AllocationError::*};
    use serde::Deserialize;

    fn example() -> ConnectedSubproblem {
        ConnectedSubproblem {
            component_id: 0,
            global_staff_indices: vec![17, 3],
            global_job_indices: vec![81, 8],
            local_job_caps: vec![1, 1],
            local_edges: vec![(0, 0, -9500), (0, 1, -9200), (1, 0, -9000), (1, 1, -4000)],
        }
    }

    fn example_certificate() -> Certificate {
        Certificate {
            value: 2,
            flow: vec![1, 1, 0, 1, 1, 0, 1, 1],
            source_side: vec![true, false, false, false, false, false],
            potential: vec![0, 500, 0, 11_000, 11_300, 11_300],
        }
    }

    #[test]
    fn certificate_rejects_feasible_nonoptimal_and_mismatched_original_arcs() {
        let mut input = example();
        let graph = ComponentGraph::new(&input).unwrap();
        let mut witness = graph.solve().unwrap();
        assert_eq!(
            graph.certify(&witness).unwrap(),
            (vec![(17, 8, 9200), (3, 81, 9000)], 18_200)
        );
        witness.flow = vec![1, 1, 1, 0, 0, 1, 1, 1];
        assert_eq!(graph.certify(&witness), Err(InvalidCertificate));
        witness.value = 1;
        witness.flow = vec![1, 0, 1, 0, 0, 0, 1, 0];
        assert_eq!(graph.certify(&witness), Err(InvalidCertificate));
        let mut witness = graph.solve().unwrap();
        witness.source_side[graph.job_offset + 1] = true;
        assert_eq!(graph.certify(&witness), Err(InvalidCertificate));
        witness.source_side[graph.job_offset + 1] = false;
        input.local_job_caps[1] = 0;
        let altered_graph = ComponentGraph::new(&input).unwrap();
        assert_eq!(altered_graph.certify(&witness), Err(InvalidCertificate));
    }

    #[test]
    fn certificate_and_component_reject_bad_dimensions_aliases_and_overflow() {
        let mut input = example();
        let graph = ComponentGraph::new(&input).unwrap();
        let mut witness = graph.solve().unwrap();
        witness.flow.pop();
        assert_eq!(graph.certify(&witness), Err(InvalidCertificate));
        let mut witness = graph.solve().unwrap();
        witness.potential[0] = i128::MIN;
        witness.potential[1] = i128::MAX;
        assert_eq!(graph.certify(&witness), Err(ArithmeticOverflow));

        input.global_staff_indices[1] = input.global_staff_indices[0];
        assert_eq!(
            try_solve_via_min_cost_max_flow(&input),
            Err(InvalidComponent)
        );
        input = example();
        input.local_edges[0].1 = input.local_job_caps.len();
        assert_eq!(
            try_solve_via_min_cost_max_flow(&input),
            Err(InvalidComponent)
        );
        input = example();
        input.local_edges[0].2 = i64::MIN;
        assert_eq!(
            try_solve_via_min_cost_max_flow(&input),
            Err(ArithmeticOverflow)
        );
        input.local_edges = vec![(0, 0, -i64::MAX), (1, 1, -i64::MAX)];
        assert_eq!(
            try_solve_via_min_cost_max_flow(&input),
            Err(ArithmeticOverflow)
        );
    }

    #[test]
    fn certificate_rejects_extra_entries_in_each_witness_vector() {
        let input = example();
        let graph = ComponentGraph::new(&input).unwrap();
        let mut witness = example_certificate();

        witness.flow.push(0);
        assert_eq!(graph.certify(&witness), Err(InvalidCertificate), "flow");
        witness.flow.pop();

        witness.source_side.push(false);
        assert_eq!(graph.certify(&witness), Err(InvalidCertificate), "cut");
        witness.source_side.pop();

        witness.potential.push(0);
        assert_eq!(
            graph.certify(&witness),
            Err(InvalidCertificate),
            "potential"
        );
    }

    #[test]
    fn certificate_requires_cut_terminals_and_saturated_outgoing_arcs() {
        let input = example();
        let graph = ComponentGraph::new(&input).unwrap();
        let mut witness = example_certificate();

        witness.source_side[0] = false;
        assert_eq!(
            graph.certify(&witness),
            Err(InvalidCertificate),
            "no source"
        );

        witness.source_side[0] = true;
        witness.source_side[1] = true;
        assert_eq!(
            graph.certify(&witness),
            Err(InvalidCertificate),
            "unused candidate crosses the cut"
        );

        witness.source_side.fill(true);
        witness.source_side[graph.sink] = false;
        assert_eq!(
            graph.certify(&witness),
            Ok((vec![(17, 8, 9200), (3, 81, 9000)], 18_200))
        );
        witness.source_side[graph.sink] = true;
        assert_eq!(
            graph.certify(&witness),
            Err(InvalidCertificate),
            "sink included"
        );
    }

    #[test]
    fn certificate_rejects_nonconservation_with_matching_terminal_balances() {
        let input = example();
        let graph = ComponentGraph::new(&input).unwrap();
        let mut witness = example_certificate();

        // Send staff 0 to job 0 instead of job 1 without changing the jobs' outflow.
        witness.flow[2] = 1;
        witness.flow[3] = 0;
        assert_eq!(graph.certify(&witness), Err(InvalidCertificate));
    }

    #[test]
    fn certificate_requires_nonnegative_residual_cost_in_both_directions() {
        let input = example();
        let graph = ComponentGraph::new(&input).unwrap();
        assert_eq!(
            graph.certify(&example_certificate()),
            Ok((vec![(17, 8, 9200), (3, 81, 9000)], 18_200))
        );

        for (job, delta, direction) in [(0, 1, "forward"), (1, -1, "reverse")] {
            let mut witness = example_certificate();
            witness.potential[graph.job_offset + job] += delta;
            assert_eq!(
                graph.certify(&witness),
                Err(InvalidCertificate),
                "{direction}"
            );
        }
    }

    #[test]
    fn certificate_ignores_reduced_cost_on_zero_capacity_arc() {
        let input = ConnectedSubproblem {
            component_id: 0,
            global_staff_indices: vec![17],
            global_job_indices: vec![81, 8],
            local_job_caps: vec![1, 0],
            local_edges: vec![(0, 0, -19_999), (0, 1, -20_000)],
        };
        let graph = ComponentGraph::new(&input).unwrap();
        let witness = Certificate {
            value: 1,
            flow: vec![1, 1, 0, 1, 0],
            source_side: vec![true, false, false, false, false],
            // Only the disabled job-to-sink arc would overflow.
            potential: vec![0, 0, 1, i128::MIN + 1, 2],
        };
        assert_eq!(
            graph.certify(&witness),
            Ok((vec![(17, 81, 19_999)], 19_999))
        );
    }

    #[test]
    fn exact_flow_handles_signed_extremes_parallel_arcs_and_unreachable_vertices() {
        let m = i64::MAX;
        let input = ConnectedSubproblem {
            component_id: 0,
            global_staff_indices: vec![17, 3, 41, 52],
            global_job_indices: vec![81, 8, 85, 86],
            local_job_caps: vec![usize::MAX, 1, 0, 0],
            local_edges: vec![(0, 0, m), (1, 1, m), (1, 1, -m), (2, 2, -10)],
        };
        assert_eq!(
            try_solve_via_min_cost_max_flow(&input).unwrap(),
            (vec![(17, 81, -m), (3, 8, m)], 0)
        );
    }

    #[test]
    fn lean4_allocation_certificate_matches_actual_checker() {
        let var = "STAFFMATCH_ALLOCATION_CERTIFICATE_ORACLE_PATH";
        let Some(path) = std::env::var_os(var) else {
            assert!(
                std::env::var_os("STAFFMATCH_REQUIRE_LEAN_ORACLES").is_none(),
                "required generated Lean oracle: set {var}"
            );
            return;
        };

        #[derive(Deserialize)]
        struct Oracle {
            schema_version: u32,
            case_count: usize,
            cases: Vec<Case>,
        }
        #[derive(Deserialize)]
        struct Case {
            case: String,
            component: ConnectedSubproblem,
            witness: Witness,
            expected: Option<Expected>,
        }
        #[derive(Deserialize)]
        struct Witness {
            value: usize,
            flow: Vec<usize>,
            source_side: Vec<bool>,
            potential: Vec<i128>,
        }
        #[derive(Deserialize)]
        struct Expected {
            pairs: Vec<AllocationPair>,
            utility: i128,
        }

        let raw = std::fs::read_to_string(path).expect("read generated Lean certificate oracle");
        let oracle: Oracle =
            serde_json::from_str(&raw).expect("valid Lean certificate oracle JSON");
        assert_eq!(oracle.schema_version, 1);
        assert_eq!(oracle.case_count, 17);
        assert_eq!(oracle.case_count, oracle.cases.len());
        let mut outcomes = (0, 0);
        for Case {
            case,
            component,
            witness,
            expected,
        } in oracle.cases
        {
            let graph = ComponentGraph::new(&component).unwrap();
            let actual = graph.certify(&Certificate {
                value: witness.value,
                flow: witness.flow,
                source_side: witness.source_side,
                potential: witness.potential,
            });
            if let Some(expected) = expected {
                outcomes.0 += 1;
                let expected = (expected.pairs, expected.utility);
                assert_eq!(actual, Ok(expected.clone()), "{case}: witness");
                assert_eq!(solve_component(&component), Ok(expected), "{case}: solver");
            } else {
                outcomes.1 += 1;
                assert_eq!(actual, Err(InvalidCertificate), "{case}");
            }
        }
        assert_eq!(outcomes, (4, 13));
    }
}
