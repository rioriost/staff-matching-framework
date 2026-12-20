import assert from "node:assert/strict";

const fact = "'FactPlacements'";
const dimension = "'DimOperator'";
const retention = "Retention Rate 6M %";
const delta = "Operator Retention Delta vs Tenant Avg";
const average = `AVERAGEX(ContributingRows, ${fact} __FIELD__)`;
const baseMeasures = [
  {
    name: retention, field: "retained_180d", type: "int64",
    observation: `${fact} __FIELD__ IN { 0, 1 }`,
    aggregate: `${average} * __SCALE__`,
    scale: 100, divisor: 1,
  },
  {
    name: "Avg Commute Minutes", field: "actual_commute_minutes", type: "double",
    observation: `NOT(ISBLANK(${fact} __FIELD__))`,
    aggregate: average,
    scale: 1, divisor: 1,
  },
  {
    name: "36 Agreement Utilization %", field: "actual_monthly_overtime_min", type: "double",
    observation: `NOT(ISBLANK(${fact} __FIELD__))`,
    aggregate: `DIVIDE(${average}, __DIVISOR__) * __SCALE__`,
    scale: 100, divisor: 2700,
  },
];
const measureNames = [...baseMeasures.map(({ name }) => name), delta];
const factColumns = { tenant_id: "string", operator_id: "string", staff_id: "string",
  ...Object.fromEntries(baseMeasures.map(({ field, type }) => [field, type])) };
const dimensionColumns = { tenant_id: "string", operator_id: "string" };

const prohibitedAnalyticsColumns = [
  "encrypted_pii_class_a", "encrypted_pii_class_b", "legal_full_name", "mobile_phone", "email",
  "my_number", "bank_account_number", "operator_name", "early_termination_reason",
];
const prohibited = new Set(prohibitedAnalyticsColumns);
const projectionAllowed = (columns) => columns.every((name) => !prohibited.has(name.toLowerCase()));

export function assertAnalyticsProjections(mirroring, bim, grounding) {
  const exclusions = new Set(mirroring.securityPolicy.excludedColumnsGlobal.map((name) => name.toLowerCase()));
  for (const column of prohibitedAnalyticsColumns) {
    assert.ok(exclusions.has(column), `Missing required mirror exclusion: ${column}`);
  }
  for (const { sourceSchema, targetDeltaTable, includedColumns } of mirroring.mirroredTables) {
    assert.ok(!["pii_vault", "tenant_pii_vault"].includes(sourceSchema.toLowerCase()),
      `PII vault schema "${sourceSchema}" configured as a mirroring source`);
    assert.ok(Array.isArray(includedColumns) && includedColumns.length > 0 &&
      projectionAllowed(includedColumns) && includedColumns.every((name) => !exclusions.has(name.toLowerCase())),
    `Prohibited or missing mirror projection: ${targetDeltaTable}`);
  }
  for (const table of bim.model.tables) {
    assert.ok(projectionAllowed(table.columns.map(({ name }) => name)),
      `Prohibited model projection: ${table.name}`);
  }
  const fieldNames = (text) => Array.from(text.matchAll(/\[\s*([A-Za-z_]\w*)\s*\]/g), (match) => match[1]);
  const synonyms = Object.values(grounding.linguisticSynonyms).flat();
  assert.ok(projectionAllowed(synonyms.flatMap(fieldNames)), "Prohibited grounding synonym");
  for (const scenario of grounding.goldenAnalyticalScenarios) {
    assert.ok(projectionAllowed(fieldNames(scenario.exampleDaxQuery)),
      `Prohibited analytical example projection: ${scenario.scenarioId}`);
  }
}

export function assertAnalyticsProjectionOracle(oracle) {
  assert.deepEqual(oracle.prohibited_columns, prohibitedAnalyticsColumns, "Lean and JavaScript column exclusions differ");
  assert.ok(Array.isArray(oracle.projection_cases) && oracle.projection_cases.length > 0, "Missing Lean projection cases");
  for (const { columns, allowed } of oracle.projection_cases) {
    assert.equal(projectionAllowed(columns), allowed, `Analytics projection oracle mismatch: ${columns.join(", ")}`);
  }
}

// This is a whole-expression recognizer, not a general DAX interpreter. Quoted names and bracketed
// identifiers are single tokens; unknown operators, comments and unconsumed tokens are rejected.
function tokens(source, label) {
  assert.equal(typeof source, "string", `Expected a DAX expression for ${label}`);
  const token = /[ \t\r\n]+|'[A-Za-z_][A-Za-z_0-9]*'|\[[A-Za-z_0-9 %]+\]|[0-9]+(?:\.[0-9]+)?|[A-Za-z_][A-Za-z_0-9]*|&&|\|\||>=|<>|[(),{}=*-]/y;
  const result = [];
  while (token.lastIndex < source.length) {
    const offset = token.lastIndex;
    const match = token.exec(source);
    assert.ok(match, `Unsupported DAX token at offset ${offset} in ${label}`);
    if (!/^\s/.test(match[0])) result.push(match[0].toLowerCase());
  }
  return result;
}

function recognize(source, template, label) {
  const actual = tokens(source, label);
  const expected = tokens(template, label);
  const parameters = new Map();
  assert.equal(actual.length, expected.length, `Unexpected DAX expression length in ${label}`);
  for (const [index, pattern] of expected.entries()) {
    const word = actual[index];
    if (/^__[a-z]+__$/.test(pattern)) {
      if (parameters.has(pattern)) {
        assert.equal(word, parameters.get(pattern), `Inconsistent ${pattern} in ${label}`);
      }
      parameters.set(pattern, word);
    } else {
      assert.equal(word, pattern, `Unsupported DAX expression in ${label} at token ${index + 1}`);
    }
  }
  return parameters;
}

function numericParameter(parameters, parameter, label, fallback) {
  if (!parameters.has(parameter)) return fallback;
  const token = parameters.get(parameter);
  const value = Number(token);
  assert.ok(/^[0-9]+(?:\.0+)?$/.test(token) && Number.isSafeInteger(value) && value > 0,
    `Unsupported positive integer ${parameter} in ${label}`);
  return value;
}

function onlyKeys(object, keys, label) {
  assert.ok(object && typeof object === "object" && !Array.isArray(object), `Invalid ${label}`);
  for (const key of Object.keys(object)) assert.ok(keys.includes(key), `Unsupported ${label} member ${key}`);
}

function indexed(items, expected, label) {
  assert.ok(Array.isArray(items) && items.length === expected.length, `Unexpected ${label} count`);
  const result = new Map();
  for (const item of items) {
    assert.ok(expected.includes(item?.name) && !result.has(item.name), `Unexpected or duplicate ${label}: ${item?.name}`);
    result.set(item.name, item);
  }
  return result;
}

function columns(table, required) {
  assert.ok(Array.isArray(table.columns), `Missing columns in ${table.name}`);
  const actual = new Map();
  for (const column of table.columns) {
    onlyKeys(column, ["name", "dataType"], `${table.name} column`);
    assert.ok(typeof column.name === "string" && !actual.has(column.name.toLowerCase()),
      `Unexpected or duplicate column in ${table.name}: ${column.name}`);
    actual.set(column.name.toLowerCase(), column.dataType);
  }
  for (const [name, type] of Object.entries(required)) {
    assert.equal(actual.get(name), type, `Unexpected type for ${table.name}[${name}]`);
  }
}

export function compileCohortPolicy(bim) {
  const model = bim?.model;
  onlyKeys(bim, ["name", "compatibilityLevel", "model"], "BIM");
  // Do not assume semantics for model relationships, extra roles, calculated columns or tables.
  onlyKeys(model, ["culture", "defaultPowerBIDataSourceVersion", "DirectLakeBehavior", "tables", "roles"], "BIM model");
  assert.equal(bim.compatibilityLevel, 1604, "Unsupported BIM compatibility level");
  assert.equal(model.culture, "ja-JP", "Unsupported BIM culture");
  assert.equal(model.defaultPowerBIDataSourceVersion, "powerBI_V3", "Unsupported BIM data source version");
  assert.equal(model.DirectLakeBehavior, "DirectLakeOnly", "Unsupported BIM Direct Lake behavior");
  const tables = indexed(model.tables, ["FactPlacements", "DimOperator"], "model table");
  const factTable = tables.get("FactPlacements");
  const dimensionTable = tables.get("DimOperator");
  onlyKeys(factTable, ["name", "columns", "measures"], "FactPlacements table");
  onlyKeys(dimensionTable, ["name", "columns"], "DimOperator table");
  columns(factTable, factColumns);
  columns(dimensionTable, dimensionColumns);

  const role = indexed(model.roles, ["TenantIsolatedAnalyticsReader"], "model role")
    .get("TenantIsolatedAnalyticsReader");
  onlyKeys(role, ["name", "modelPermission", "tablePermissions"], "analytics role");
  assert.equal(role.modelPermission, "read", "Expected the isolated analytics read role");
  const tablePermissions = indexed(role.tablePermissions, [...tables.keys()], "analytics table permission");
  for (const [name, permission] of tablePermissions) {
    onlyKeys(permission, ["name", "filterExpression"], `${name} permission`);
    recognize(permission.filterExpression, "[tenant_id] = CUSTOMDATA()", `${name} tenant filter`);
  }

  const measures = indexed(factTable.measures, measureNames, "FactPlacements measure");
  for (const measure of measures.values()) {
    onlyKeys(measure, ["name", "description", "expression"], "FactPlacements measure");
  }
  const guards = baseMeasures.map(({ name, field, observation, aggregate }) => {
    const parameters = recognize(measures.get(name).expression, `
      VAR Operators = SUMMARIZE(${dimension}, ${dimension}[tenant_id], ${dimension}[operator_id])
      VAR ContributingRows = CALCULATETABLE(
        FILTER(${fact}, ${fact}[staff_id] <> BLANK() && ${observation}),
        KEEPFILTERS(TREATAS(Operators, ${fact}[tenant_id], ${fact}[operator_id]))
      )
      VAR ContributingStaff = COUNTROWS(SUMMARIZE(ContributingRows, ${fact}[staff_id]))
      RETURN IF(ContributingStaff >= __MINIMUM__, ${aggregate}, BLANK())
    `, name);
    assert.equal(parameters.get("__field__"), `[${field}]`, `Unexpected observation field in ${name}`);
    return {
      name, field, binary: name === retention,
      minimum: numericParameter(parameters, "__minimum__", name),
      scale: numericParameter(parameters, "__scale__", name, 1),
      divisor: numericParameter(parameters, "__divisor__", name, 1),
    };
  });
  recognize(measures.get(delta).expression, `
    VAR OpRet = [${retention}]
    VAR Tenants = VALUES(${dimension}[tenant_id])
    VAR TenantRet = CALCULATE([${retention}], REMOVEFILTERS(${dimension}), Tenants)
    RETURN IF(ISBLANK(OpRet) || ISBLANK(TenantRet), BLANK(), OpRet - TenantRet)
  `, delta);
  return guards;
}

export function assertDeclaredCohortConstants(guards) {
  for (const [index, guard] of guards.entries()) {
    assert.equal(guard.minimum, 5, `Unexpected contributor threshold in ${guard.name}`);
    assert.equal(guard.scale, baseMeasures[index].scale, `Unexpected multiplier in ${guard.name}`);
    assert.equal(guard.divisor, baseMeasures[index].divisor, `Unexpected divisor in ${guard.name}`);
  }
}

function assertKey(row, label) {
  for (const key of ["tenant_id", "operator_id"]) {
    assert.ok(typeof row?.[key] === "string" && /^[a-z][a-z0-9-]*$/.test(row[key]),
      `Invalid synthetic ${key} in ${label}`);
  }
}

function pair(row) {
  return `${row.tenant_id}/${row.operator_id}`;
}

// `placements` already reflects other fact filters. REMOVEFILTERS(DimOperator) resets only the
// dimension selection, not the fact context or either security filter. Keys use a restricted
// ASCII alphabet; numerical observations are bounded integers, not general DAX data types.
function evaluate(guards, { tenant_id: tenant, dimension: dim, selected_pairs: selected, placements: rows }) {
  const selectedPairs = selected === null ? null : new Set(selected.map(pair));
  const visibleDim = dim.filter((row) => row.tenant_id === tenant);
  const operatorDim = visibleDim.filter((row) => selectedPairs === null || selectedPairs.has(pair(row)));
  const tenantValues = new Set(operatorDim.map((row) => row.tenant_id));
  const baselineDim = visibleDim.filter((row) => tenantValues.has(row.tenant_id));
  const facts = rows.filter((row) => row.tenant_id === tenant);

  function aggregate({ field, binary, minimum, scale, divisor }, operators) {
    const pairs = new Set(operators.map(pair));
    const contributors = facts.filter((row) => pairs.has(pair(row)) &&
      row.staff_id !== null && row.staff_id !== "" &&
      (binary ? row[field] === 0 || row[field] === 1 : row[field] !== null));
    if (new Set(contributors.map((row) => row.staff_id)).size < minimum) return null;
    return contributors.reduce((sum, row) => sum + row[field], 0) / contributors.length / divisor * scale;
  }

  const results = Object.fromEntries(guards.map((guard) => [guard.name, aggregate(guard, operatorDim)]));
  const baseline = aggregate(guards.find(({ name }) => name === retention), baselineDim);
  const current = results[retention];
  results[delta] = current === null || baseline === null ? null : current - baseline;
  return results;
}

export function assertCohortOracle(guards, oracle) {
  assert.equal(oracle?.schema_version, 1, "Expected analytics cohort oracle schema version 1");
  assert.ok(Array.isArray(oracle.cases) && oracle.cases.length > 0 && oracle.cases.length === oracle.case_count,
    "Expected a nonempty analytics cohort oracle with a matching case count");
  const seen = new Set();
  const shown = new Set();
  const suppressed = new Set();
  for (const test of oracle.cases) {
    const { name, tenant_id: tenant, dimension: dim, selected_pairs: selected, placements, expected } = test;
    assert.ok(typeof name === "string" && name.length > 0 && !seen.has(name), `Invalid analytics case ${name}`);
    seen.add(name);
    assert.ok(typeof tenant === "string" && /^[a-z][a-z0-9-]*$/.test(tenant), `Invalid synthetic tenant in ${name}`);
    assert.ok(Array.isArray(dim) && (selected === null || Array.isArray(selected)) && Array.isArray(placements),
      `Invalid synthetic data in ${name}`);
    for (const row of [...dim, ...(selected ?? []), ...placements]) assertKey(row, name);
    for (const row of placements) {
      assert.ok(row.staff_id === null || row.staff_id === "" ||
        (typeof row.staff_id === "string" && /^[a-z][a-z0-9-]*$/.test(row.staff_id)),
      `Invalid synthetic staff ID in ${name}`);
      for (const { field } of baseMeasures) {
        assert.ok(row[field] === null || (Number.isSafeInteger(row[field]) && Math.abs(row[field]) <= 1_000_000),
          `Invalid synthetic ${field} in ${name}`);
      }
    }
    onlyKeys(expected, measureNames, `${name} expected measures`);
    const actual = evaluate(guards, test);
    for (const measure of measureNames) {
      const value = expected[measure];
      const label = `Analytics oracle mismatch for ${name}: ${measure}`;
      if (value === null) {
        assert.equal(actual[measure], null, label);
        suppressed.add(measure);
      } else {
        assert.ok(Number.isSafeInteger(value?.numerator) && Number.isSafeInteger(value?.denominator) &&
          value.denominator > 0, `Invalid oracle amount for ${name}: ${measure}`);
        const ratio = value.numerator / value.denominator;
        assert.ok(typeof actual[measure] === "number" &&
          Math.abs(actual[measure] - ratio) <= 2e-12 * Math.max(1, Math.abs(ratio)),
        `${label} (expected ${ratio}, got ${actual[measure]})`);
        shown.add(measure);
      }
    }
  }
  assert.equal(shown.size, measureNames.length, "Oracle must exercise every measure returning a value");
  assert.equal(suppressed.size, measureNames.length, "Oracle must exercise every measure returning blank");
  return seen.size;
}
