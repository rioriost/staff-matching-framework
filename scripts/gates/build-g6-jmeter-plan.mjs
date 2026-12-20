import { readFileSync, writeFileSync } from "node:fs";

const usage = "Usage: node scripts/gates/build-g6-jmeter-plan.mjs azure|local OUTPUT_JMX";
const bucketCount = 25;
const bucketSize = 20;
const batchAttempts = 30;
const connectTimeoutMs = 5_000;
const responseTimeoutMs = 20_000;

function dnsHost(host = "") {
  const labels = host.split(".");
  if (host.length <= 253 && labels.length > 1 && /[a-z]/i.test(labels.at(-1)) &&
      labels.every((label) => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(label))) {
    const canonical = host.toLowerCase();
    if (URL.parse(`https://${canonical}`)?.hostname === canonical &&
        canonical !== "localhost" && !canonical.endsWith(".localhost")) return canonical;
  }
  throw new Error("STAFFMATCH_G6_HOST must be the DNS hostname of the approved non-production BFF (no scheme, port or path)");
}

function integerEnv(name, min, max, fallback) {
  const raw = process.env[name] ?? (fallback === undefined ? "" : String(fallback));
  const value = Number(raw);
  if (!Number.isInteger(value) || String(value) !== raw || value < min || value > max) {
    throw new Error(`${name} must be an integer from ${min} to ${max}`);
  }
  return value;
}

function configuration(mode) {
  if (mode === "azure") {
    return {
      host: dnsHost(process.env.STAFFMATCH_G6_HOST), protocol: "https", port: 443,
      ramp: 10, active: 120, batchDelay: 25,
    };
  }
  const config = {
    host: "127.0.0.1", protocol: "http", port: integerEnv("STAFFMATCH_G6_PORT", 1, 65_535),
    ramp: integerEnv("STAFFMATCH_G6_RAMP_SECONDS", 0, 30, 10),
    active: integerEnv("STAFFMATCH_G6_ACTIVE_SECONDS", 2, 180, 120),
    batchDelay: integerEnv("STAFFMATCH_G6_BATCH_DELAY_SECONDS", 1, 179, 25),
  };
  if (config.batchDelay >= config.active) {
    throw new Error("STAFFMATCH_G6_BATCH_DELAY_SECONDS must be less than STAFFMATCH_G6_ACTIVE_SECONDS");
  }
  return config;
}

const xml = (value) => String(value).replace(/[&<>"']/g, (c) => ({
  "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&apos;",
})[c]);
const tag = (name, attrs, content = "") =>
  `<${name}${Object.entries(attrs).map(([key, value]) => ` ${key}="${xml(value)}"`).join("")}>${content}</${name}>\n`;
const prop = (name, value, type = "string") => tag(`${type}Prop`, { name }, xml(value));
const collection = (name, content) => tag("collectionProp", { name }, content);
const element = (elementType, name, content, attrs) => tag("elementProp", { name, elementType, ...attrs }, content);
const classes = (testclass, guiclass, testname) => ({ guiclass, testclass, testname, enabled: true });
const node = (name, gui, label, content, children) =>
  tag(name, classes(name, gui, label), content) + tag("hashTree", {}, children);
const variable = (name) => "${" + name + "}";
const numberLabel = (value) => String(value).padStart(2, "0");

function groovy(type, name, script, children) {
  return node(`JSR223${type}`, "TestBeanGUI", name,
    prop("scriptLanguage", "groovy") + prop("cacheKey", "true") + prop("script", script), children);
}

const helper = (name, script) => groovy("Sampler", name, `SampleResult.setIgnore()\n${script}\nreturn null`);
const assertion = (name, script) => groovy("Assertion", name, script);
const condition = (name, value, children) => node("IfController", "IfControllerPanel", name,
  prop("IfController.condition", variable(value)) +
  prop("IfController.evaluateAll", false, "bool") + prop("IfController.useExpression", true, "bool"), children);
const loopProperties = (loops) =>
  prop("LoopController.continue_forever", false, "bool") + prop("LoopController.loops", loops, "int");
const argumentsProp = (name, args = "", gui = "ArgumentsPanel") =>
  element("Arguments", name, collection("Arguments.arguments", args), classes("Arguments", gui, "Arguments"));

function http(config, name, method, path, children, body) {
  if (config.protocol === "https") return verifiedHttps(config, name, method, path, children, body);
  const args = body === undefined ? "" : element("HTTPArgument", "",
    prop("HTTPArgument.always_encode", false, "bool") +
    prop("Argument.value", body) + prop("Argument.metadata", "="));
  return node("HTTPSamplerProxy", "HttpTestSampleGui", name,
    argumentsProp("HTTPsampler.Arguments", args, "HTTPArgumentsPanel") +
    prop("HTTPSampler.domain", config.host) + prop("HTTPSampler.port", config.port) +
    prop("HTTPSampler.protocol", config.protocol) + prop("HTTPSampler.path", path) +
    prop("HTTPSampler.method", method) + prop("HTTPSampler.connect_timeout", connectTimeoutMs) +
    prop("HTTPSampler.response_timeout", responseTimeoutMs) + prop("HTTPSampler.implementation", "HttpClient4") +
    prop("HTTPSampler.follow_redirects", false, "bool") + prop("HTTPSampler.auto_redirects", false, "bool") +
    prop("HTTPSampler.image_parser", false, "bool") + prop("HTTPSampler.use_keepalive", true, "bool") +
    prop("HTTPSampler.postBodyRaw", body !== undefined, "bool"), children);
}

function verifiedHttps(config, name, method, path, children, body) {
  const endpoint = `https://${config.host}:${config.port}${path.replace(/\$\{(\w+)\}/g, "' + vars.get('$1') + '")}`;
  const bodySetup = body === undefined ? "" :
    `request.setEntity(new org.apache.http.entity.StringEntity('${body}', org.apache.http.entity.ContentType.APPLICATION_JSON))`;
  return groovy("Sampler", name, `
import org.apache.http.HttpEntityEnclosingRequest
import org.apache.http.client.methods.HttpGet
import org.apache.http.client.methods.HttpPost
import org.apache.http.client.protocol.HttpClientContext
import org.apache.http.util.EntityUtils
import org.apache.jmeter.protocol.http.sampler.HTTPSampleResult

def fail = { String code, String message ->
    vars.remove('g6_http_result')
    SampleResult.setSuccessful(false)
    SampleResult.setResponseCode(code)
    SampleResult.setResponseMessage(message)
}
try {
    def request = new ${method === "POST" ? "HttpPost" : "HttpGet"}('${endpoint}')
    ${bodySetup}
    request.setHeader('Accept', 'application/json')
    request.setHeader('Authorization', vars.get('g6_authorization'))
    def context = HttpClientContext.create()
    def response = vars.getObject('g6_http_client').execute(request, context)
    try {
        SampleResult.latencyEnd()
        int status = response.statusLine.statusCode
        SampleResult.setResponseCode(Integer.toString(status))
        SampleResult.setResponseMessage('HTTP ' + status)
        SampleResult.setSuccessful(status == 200)
        byte[] bytes = response.entity == null ? new byte[0] : EntityUtils.toByteArray(response.entity)
        SampleResult.setBytes((long) bytes.length)
        if (status == 200) {
            def executed = context.request
            def uri = URI.create(context.httpRoute.targetHost.toURI()).resolve(executed.requestLine.uri)
            def requestData = executed instanceof HttpEntityEnclosingRequest ?
                EntityUtils.toString(executed.entity, java.nio.charset.StandardCharsets.UTF_8) : uri.rawQuery
            def actual = new HTTPSampleResult()
            actual.setSuccessful(true)
            actual.setResponseCode(SampleResult.responseCode)
            actual.setHTTPMethod(executed.requestLine.method)
            actual.setURL(uri.toURL())
            actual.setQueryString(requestData)
            actual.setDataEncoding('UTF-8')
            actual.setResponseData(bytes)
            vars.putObject('g6_http_result', actual)
        }
    } finally {
        response.close()
    }
} catch (javax.net.ssl.SSLException ignored) {
    fail('G6_TLS_FAILURE', 'Verified HTTPS handshake failed')
} catch (Exception ignored) {
    fail('G6_HTTPS_FAILURE', 'Verified HTTPS request failed')
}
return null`, children);
}

function httpAssertion(mode, name, script) {
  // JSR223Sampler always returns its own SampleResult. Use the executed HTTP metadata
  // and the CSV sample's timestamps for the original assertions, without saving raw data.
  return assertion(name, (mode === "azure" ? `
def actual = vars.remove('g6_http_result')
if (!prev.isSuccessful()) return
if (actual == null) {
    AssertionResult.setFailure(true)
    AssertionResult.setFailureMessage('Missing verified HTTP response')
    return
}
actual.setStampAndTime(prev.startTime, prev.time)
prev = actual
` : "") + script);
}

const actors = node("CSVDataSet", "TestBeanGUI", "One actor per thread",
  prop("filename", "actors.csv") + prop("fileEncoding", "US-ASCII") +
  prop("variableNames", "actor,job_id,snapshot_id") + prop("delimiter", ",") +
  prop("ignoreFirstLine", false, "bool") + prop("quotedData", false, "bool") +
  prop("recycle", false, "bool") + prop("stopThread", true, "bool") + prop("shareMode", "shareMode.all"));

const headers = node("HeaderManager", "HeaderPanel", "Authenticated JSON requests",
  collection("HeaderManager.headers", Object.entries({
    Authorization: variable("g6_authorization"),
    Accept: "application/json",
    "Content-Type": "application/json",
  }).map(([name, value]) => element("Header", "",
    prop("Header.name", name) + prop("Header.value", value))).join("")));

const initialize = (mode) => helper("Initialize actor session", String.raw`
vars.put('g6_session_ok', 'false')
vars.put('g6_ready', 'false')
if (props.getProperty('sample_variables', '').split(',').any {
    it.trim() == 'g6_authorization' || it.trim().startsWith('g6_token_bucket_')
}) {
    log.error('G6 forbids saving credential variables in sample exports')
    return
}
if (props.getProperty('httpclient4.retrycount', '0') != '0' ||
    props.getProperty('sampleresult.timestamp.start', 'true') != 'true') {
    log.error('G6 requires disabled HTTP Client4 retries and sample-start timestamps')
    return
}
def actor = vars.get('actor')
def uuid = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
if (!(actor ==~ /[0-4][0-9]{2}/) || !(vars.get('job_id') ==~ uuid) ||
    !(vars.get('snapshot_id') ==~ uuid)) {
    log.warn('Invalid G6 actor CSV row')
    return
}
` + (mode === "local" ? `
def token = 'local-g6-only-' + actor + '.synthetic.signature'
` : `
int bucket = Integer.parseInt(actor).intdiv(${bucketSize})
def stored = vars.get('g6_token_bucket_' + Integer.toString(bucket).padLeft(2, '0'))
(0..<${bucketCount}).each { vars.remove('g6_token_bucket_' + Integer.toString(it).padLeft(2, '0')) }
def entries
try {
    entries = stored ? new groovy.json.JsonSlurper().parseText(stored) : null
} catch (IllegalArgumentException | groovy.json.JsonException ignored) {
    entries = null
}
if (!(entries instanceof Map) || entries.size() != ${bucketSize} ||
    !(0..<${bucketSize}).every { i ->
        def value = entries[Integer.toString(${bucketSize} * bucket + i).padLeft(3, '0')]
        if (!(value instanceof String)) return false
        def parts = value.split(/[|]/, -1)
        parts.length == 8 && parts[0] == 'v2' && (parts[1] ==~ uuid) && (parts[2] ==~ uuid) &&
            (parts[3] == 'shared' || parts[3] ==~ uuid) && parts[4] == 'Operator' &&
            (parts[5] ==~ /[1-9][0-9]{0,19}/) && (parts[6] ==~ /[1-9][0-9]{0,18}/) &&
            new BigInteger(parts[5]) <= 18_446_744_073_709_551_615G &&
            new BigInteger(parts[6]) <= Long.MAX_VALUE &&
            (parts[7] ==~ /[0-9a-f]{64}/)
    }) {
    log.warn('Invalid or unavailable G6 actor credential bucket')
    return
}
def token = entries[actor]
try {
    // Do not use JMeter's stock HTTPS sampler: its trust manager does not enforce PKIX.
    def trust = javax.net.ssl.TrustManagerFactory.getInstance('PKIX')
    trust.init((java.security.KeyStore) null)
    def ssl = javax.net.ssl.SSLContext.getInstance('TLS')
    ssl.init(null, trust.trustManagers, null)
    def socketFactory = new org.apache.http.conn.ssl.SSLConnectionSocketFactory(ssl,
        org.apache.http.conn.ssl.SSLConnectionSocketFactory.getDefaultHostnameVerifier())
    def requestConfig = org.apache.http.client.config.RequestConfig.custom()
        .setConnectTimeout(${connectTimeoutMs}).setSocketTimeout(${responseTimeoutMs})
        .setAuthenticationEnabled(false).build()
    def client = org.apache.http.impl.client.HttpClients.custom()
        .setSSLSocketFactory(socketFactory).setDefaultRequestConfig(requestConfig)
        .disableAutomaticRetries().disableRedirectHandling()
        .disableCookieManagement().disableAuthCaching().build()
    vars.putObject('g6_http_client', client)
} catch (Exception ignored) {
    log.warn('Unable to initialize verified G6 HTTPS transport')
    return
}
`) + `
vars.put('g6_authorization', 'Bearer ' + token)
vars.put('g6_session_ok', 'true')`);

const captureHttp = groovy("PostProcessor", "Record HTTP timing and redact request headers", `
if (prev.sampleLabel in ['staffmatch-evaluate', 'staffmatch-search', 'staffmatch-batch']) {
    prev.setRequestHeaders('')
    long end = prev.startTime + prev.time
    long last = vars.getObject('g6_last_http_end_ms') ?: 0L
    vars.putObject('g6_last_http_end_ms', Math.max(end, last))
    if (prev.sampleLabel == 'staffmatch-batch') {
        vars.putObject('g6_batch_attempts', (vars.getObject('g6_batch_attempts') ?: 0) + 1)
    }
}`);

const jsonValidation = `
def fail = { String reason ->
    AssertionResult.setFailure(true)
    AssertionResult.setFailureMessage(reason)
}
if (!prev.isSuccessful()) return
def data
try {
    data = new groovy.json.JsonSlurper().parseText(prev.responseDataAsString)
} catch (IllegalArgumentException | groovy.json.JsonException ignored) {
    fail('Expected a JSON object')
    return
}
`;

const verdictReceipt = (mode, config) => httpAssertion(mode, "Verify verdict receipt before admitting the actor", jsonValidation + `
if (prev.responseCode != '200' || !(data instanceof Map) ||
    data.snapshot_id != vars.get('snapshot_id') || data.verdict != 'ACCEPT' ||
    data.reason_code != 'VERIFIED_REQUIREMENTS' || !(data.recorded_at instanceof String)) {
    fail('Expected HTTP 200 and the scoped ACCEPT verdict receipt')
    return
}
long recordedUs
try {
    def recorded = java.time.OffsetDateTime.parse(data.recorded_at).toInstant()
    if (recorded.nano % 1000 != 0) {
        fail('Expected PostgreSQL microsecond precision in recorded_at')
        return
    }
    recordedUs = Math.addExact(Math.multiplyExact(recorded.epochSecond, 1_000_000L), recorded.nano.intdiv(1000) as long)
} catch (java.time.format.DateTimeParseException | ArithmeticException ignored) {
    fail('Expected a representable receipt recorded_at')
    return
}
if (recordedUs <= 0 || recordedUs > 9_007_199_254_740_991L) {
    fail('Expected recorded_at to be a positive safe epoch microsecond value')
    return
}
// The database observations establish freshness without comparing server and JMeter clocks.
long now = System.nanoTime()
vars.putObject('g6_end_ns', now + ${config.active}_000_000_000L)
vars.putObject('g6_batch_ns', now + ${config.batchDelay}_000_000_000L)
vars.put('g6_active', 'true')
vars.put('g6_ready', 'true')
log.warn('STAFFMATCH_ACTOR_READY actor={} at_ms={} evaluate_start_ms={} evaluate_elapsed_ms={} snapshot_id={} recorded_us={}',
    vars.get('actor'), Math.max(System.currentTimeMillis(), prev.startTime + prev.time),
    prev.startTime, prev.time, data.snapshot_id, recordedUs)`);

const searchResult = (mode) => httpAssertion(mode, "Verify eligible candidates for the actor's job", jsonValidation + `
if (prev.responseCode != '200' || !(data instanceof Map) || !(data.job instanceof Map) ||
    data.job.job_id != vars.get('job_id') || data.evaluation_scope != 'verified_eligible_only' ||
    !(data.eligible_count instanceof Integer || data.eligible_count instanceof Long) ||
    data.eligible_count <= 0 || !(data.candidates instanceof List) || data.candidates.isEmpty()) {
    fail('Expected HTTP 200 and verified eligible candidates for the actor job')
}`);

const measureSearchStart = groovy("PreProcessor", "Start pacing interval", `
vars.putObject('g6_search_ns', System.nanoTime())`);

const dispatchBatch = helper("Check whether the single batch series is due", `
boolean due = vars.get('actor') == '000' && vars.get('g6_batch_started') != 'true' &&
    System.nanoTime() - (long) vars.getObject('g6_batch_ns') >= 0
vars.put('g6_batch_due', Boolean.toString(due))
if (due) vars.put('g6_batch_started', 'true')`);

const pace = helper("Pace search starts and close the active window", `
long now = System.nanoTime()
long remaining = (long) vars.getObject('g6_end_ns') - now
long untilNext = (long) vars.getObject('g6_search_ns') + 1_000_000_000L - now
long sleepNs = Math.min(remaining, untilNext)
if (sleepNs > 0) java.util.concurrent.TimeUnit.NANOSECONDS.sleep(sleepNs)
vars.put('g6_active', Boolean.toString(System.nanoTime() - (long) vars.getObject('g6_end_ns') < 0))`);

const finish = helper("Close actor session", `
vars.remove('g6_authorization')
try {
    vars.remove('g6_http_client')?.close()
} catch (Exception ignored) {
    log.warn('Unable to close G6 HTTPS transport cleanly')
}
if (vars.get('g6_ready') != 'true') return
def actor = vars.get('actor')
if (actor == '000' && vars.getObject('g6_batch_attempts') != ${batchAttempts}) {
    log.warn('Incomplete G6 batch series')
    return
}
log.warn('STAFFMATCH_ACTOR_END actor={} at_ms={}', actor,
    Math.max(System.currentTimeMillis(), (long) vars.getObject('g6_last_http_end_ms')))`);

function plan(mode, config) {
  const batchAssertion = readFileSync(new URL("./assert-g6-batch.groovy", import.meta.url), "utf8");
  const batch = http(config, "staffmatch-batch", "POST", "/api/v1/matching/global-mcmf",
    httpAssertion(mode, "Verify complete global allocation", batchAssertion), "{}");
  const search = http(config, "staffmatch-search", "GET", `/api/v1/jobs/${variable("job_id")}/candidates`,
    measureSearchStart + searchResult(mode));
  const active = node("WhileController", "WhileControllerGui", "Active actor window",
    prop("WhileController.condition", variable("g6_active")), search + dispatchBatch +
    condition("Batch issuer only", "g6_batch_due",
      node("LoopController", "LoopControlPanel", "Sequential batch attempts", loopProperties(batchAttempts), batch)) +
    pace);
  const verdict = http(config, "staffmatch-evaluate", "POST",
    `/api/v1/matching/evaluation-snapshots/${variable("snapshot_id")}/verdict`, verdictReceipt(mode, config),
    '{"verdict":"ACCEPT","reason_code":"VERIFIED_REQUIREMENTS"}');
  const group = node("ThreadGroup", "ThreadGroupGui", "100 staff-matching actors per engine",
    prop("ThreadGroup.on_sample_error", "continue") + prop("ThreadGroup.num_threads", 100, "int") +
    prop("ThreadGroup.ramp_time", config.ramp, "int") + prop("ThreadGroup.scheduler", false, "bool") +
    element("LoopController", "ThreadGroup.main_controller", loopProperties(1),
      classes("LoopController", "LoopControlPanel", "Actor row")),
    actors + (mode === "local" ? headers : "") + captureHttp + initialize(mode) +
    condition("Valid actor session only", "g6_session_ok", verdict +
      condition("Accepted and verified receipt only", "g6_ready", active)) + finish);
  const secrets = mode === "azure" ? Array.from({ length: bucketCount }, (_, i) => {
    const suffix = numberLabel(i);
    const name = `g6_token_bucket_${suffix}`;
    return element("Argument", name, prop("Argument.name", name) +
      prop("Argument.value", variable(`__GetSecret(staffmatch-tokens-${suffix})`)) + prop("Argument.metadata", "="));
  }).join("") : "";
  const test = node("TestPlan", "TestPlanGui", `StaffMatch G6 (${mode})`,
    argumentsProp("TestPlan.user_defined_variables", secrets), group);
  return '<?xml version="1.0" encoding="UTF-8"?>\n' +
    tag("jmeterTestPlan", { version: "1.2", properties: "5.0", jmeter: "5.6.3" }, tag("hashTree", {}, test));
}

try {
  const [, , mode, output, ...rest] = process.argv;
  if (!["azure", "local"].includes(mode) || !output || rest.length > 0) throw new Error(usage);
  writeFileSync(output, plan(mode, configuration(mode)), { flag: "wx", mode: 0o600 });
} catch (error) {
  console.error(error.code === "EEXIST" ? "G6 plan output already exists; refusing to overwrite it" : error.message);
  process.exitCode = 1;
}
