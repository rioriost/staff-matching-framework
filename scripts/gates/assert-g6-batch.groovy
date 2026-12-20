import groovy.json.JsonException
import groovy.json.JsonSlurper
import org.apache.jmeter.protocol.http.sampler.HTTPSampleResult

def fail = { String reason ->
    AssertionResult.setFailure(true)
    AssertionResult.setFailureMessage(reason)
}
if (!prev.isSuccessful()) return

if (!(prev instanceof HTTPSampleResult) || prev.responseCode != '200' ||
    prev.HTTPMethod != 'POST' || prev.URL?.path != '/api/v1/matching/global-mcmf' ||
    prev.URL.query != null || prev.queryString?.trim() != '{}' ||
    prev.subResults.length != 0) {
    fail('Expected one HTTP 200 for POST global-mcmf with the literal empty object body')
    return
}

def response
try {
    response = new JsonSlurper().parseText(prev.responseDataAsString)
} catch (JsonException | IllegalArgumentException ignored) {
    fail('Expected a JSON allocation response')
    return
}
def result = response instanceof Map ? response.result : null
def integerIn = { value, low, high ->
    (value instanceof Integer || value instanceof Long) && value >= low && value <= high
}
if (!(result instanceof Map) || !integerIn(result.total_jobs, 500, 500) ||
    !integerIn(result.candidate_staff, 10_000, 25_000) ||
    !integerIn(result.feasible_edges, result.candidate_staff, 25_000) ||
    result.optimality_scope != 'all_eligible_candidates' ||
    !integerIn(result.connected_components, 1, 500) ||
    !integerIn(result.solved_components, result.connected_components, result.connected_components) ||
    !(result.assignments instanceof List) || result.assignments.isEmpty()) {
    fail('Expected a complete scored graph with 500 jobs, at least 10000 eligible staff and every component solved')
    return
}

// Azure's standard worker-log export keeps WARN and ERROR, not INFO.
log.warn('STAFFMATCH_BATCH_OK start_ms={} elapsed_ms={} candidate_staff={}',
    prev.startTime, prev.time, result.candidate_staff)
