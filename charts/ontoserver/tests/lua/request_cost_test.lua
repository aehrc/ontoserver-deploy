-- Behaviour tests for files/request-cost.lua, run outside Envoy with a stand-in for the
-- Envoy Lua handle. Works with Lua 5.1 (what Envoy's LuaJIT implements) and later.
--
--   lua charts/ontoserver/tests/lua/request_cost_test.lua charts/ontoserver/files/request-cost.lua
--
-- The settings mirror the chart's defaults (values.yaml envoygateway.costRateLimit).

local script = assert(arg[1], "usage: lua request_cost_test.lua <path to request-cost.lua>")
dofile(script)

local DEFAULTS = {
  ["capMs.default"] = 2000,
  ["capMs.none"] = 20000,
  ["capMs.expand"] = 5000,
  ["capMs.translate"] = 7000,
  ["capMs.translate-unscoped"] = 10000,
  ["estimateMs.translate-unscoped"] = 10000,
  maxRequestMs = 120000,
  maxBundleScanBytes = 10485760,
  bundleCeiling = "enforce",
  exemptSources = "192.0.2.10,192.0.2.11",
  priorityOrigins = "https://app.example.org",
  genericAgents = "curl,Mozilla,python-requests",
}

-- One request through the script. opts: method, path, body, ip, agent, context (overrides),
-- elapsed (ms from request to response), headers (extra request headers), now (the clock),
-- prometheus (function that answers the strain query: returns headers, body; may raise an error).
local function request(opts)
  local context = {}
  for k, v in pairs(DEFAULTS) do context[k] = v end
  for k, v in pairs(opts.context or {}) do context[k] = v end
  local headers = { [":method"] = opts.method or "GET", [":path"] = opts.path,
                    ["user-agent"] = opts.agent or "test-tool/1.0" }
  for k, v in pairs(opts.headers or {}) do headers[k] = v end
  local metadata, result, now = {}, { asked = 0 }, opts.now or 1000

  local handle = {}
  function handle:filterContext() return { get = function(_, k) return context[k] end } end
  function handle:headers()
    return { get = function(_, k) return headers[k] end,
             replace = function(_, k, v) headers[k] = v end,
             remove = function(_, k) headers[k] = nil end }
  end
  function handle:streamInfo()
    return {
      downstreamRemoteAddress = function() return (opts.ip or "198.51.100.7") .. ":40000" end,
      dynamicMetadata = function()
        return { set = function(_, ns, k, v) metadata[ns] = metadata[ns] or {}; metadata[ns][k] = v end,
                 get = function(_, ns) return metadata[ns] end }
      end,
    }
  end
  function handle:body()
    if opts.body == nil then return nil end
    return { length = function() return #opts.body end,
             getBytes = function(_, from, length) return opts.body:sub(from + 1, from + length) end }
  end
  function handle:timestamp() return now end
  function handle:httpCall(cluster, h)
    result.asked, result.cluster, result.query = result.asked + 1, cluster, h[":path"]
    return opts.prometheus()
  end
  function handle:respond(h, body) result.status, result.body = h[":status"], body end

  envoy_on_request(handle)
  local md = metadata["ontoserver.ratelimit"] or {}
  result.estimate, result.cap = md.estimate, md.cap
  result.would_refuse = md.would_refuse
  result.class, result.tool = headers["x-ontoserver-ratelimit"], headers["x-ontoserver-tool"]
  result.strain = headers["x-ontoserver-strain"]
  if result.status == nil and opts.elapsed then
    now = now + opts.elapsed
    envoy_on_response(handle)
    result.topup, result.served = md.topup, md.served
  else
    result.topup, result.served = md.topup, md.served
  end
  return result
end

local failures, count = 0, 0
local function check(name, actual, expected)
  count = count + 1
  if actual ~= expected then
    failures = failures + 1
    print(("FAIL %s: expected %s, got %s"):format(name, tostring(expected), tostring(actual)))
  end
end

local function bundle(urls, extra)
  local entries = {}
  for i, url in ipairs(urls) do
    entries[i] = '{"request":{"method":"GET","url":"' .. url .. '"}}'
  end
  return '{"resourceType":"Bundle","type":"batch"' .. (extra or "") .. ',"entry":[' .. table.concat(entries, ",") .. ']}'
end

-- Operations and their estimates and caps.
local r = request { path = "/fhir/ConceptMap/$translate?code=1&system=http://snomed.info/sct" }
check("unscoped translate estimate", r.estimate, 10000)
check("unscoped translate cap", r.cap, 10000)
r = request { path = "/fhir/ConceptMap/%24translate?code=1" }
check("percent-encoded unscoped translate estimate", r.estimate, 10000)
r = request { path = "/fhir/ConceptMap/$translate?code=1&url=http://example.org/cm" }
check("url-scoped translate estimate", r.estimate, 0)
check("url-scoped translate cap", r.cap, 7000)
r = request { path = "/fhir/ConceptMap/my-map/$translate?code=1" }
check("instance translate cap", r.cap, 7000)
r = request { path = "/fhir/ValueSet/$expand?url=http://example.org/vs" }
check("expand estimate", r.estimate, 0)
check("expand cap", r.cap, 5000)
r = request { path = "/fhir/CodeSystem/$lookup?code=1" }
check("unlisted operation cap is capMs.default", r.cap, 2000)
r = request { path = "/fhir/CodeSystem?url=http://snomed.info/sct" }
check("search estimate", r.estimate, 0)
check("search cap is capMs.none", r.cap, 20000)
r = request { path = "/fhir/CodeSystem/$lookup", context = { ["estimateMs.lookup"] = 3000, ["capMs.lookup"] = 1000 } }
check("cap is never below the estimate", r.cap, 3000)
r = request { path = "/fhir/ConceptMap/$translate?code=1", context = { maxRequestMs = 4000 } }
check("estimate is clamped to maxRequestMs", r.estimate, 4000)

-- Charging when the response starts.
r = request { path = "/fhir/ConceptMap/$translate?code=1", elapsed = 3000 }
check("fast unscoped translate: no top-up past the estimate", r.topup, 0)
check("fast unscoped translate: served time", r.served, 3000)
r = request { path = "/fhir/ValueSet/$expand?url=x", elapsed = 1200 }
check("expand: top-up is the time taken", r.topup, 1200)
check("expand: served is the time taken", r.served, 1200)
r = request { path = "/fhir/ValueSet/$expand?url=x", elapsed = 60000 }
check("slow expand: charged only its cap", r.served, 5000)
r = request { path = "/fhir/ValueSet/$expand?url=x" }
check("client gave up: top-up stands at the cap", r.topup, 5000)
check("client gave up: served stands at the cap", r.served, 5000)

-- Client classification.
r = request { path = "/fhir/metadata", ip = "192.0.2.11" }
check("exempt source", r.class, "exempt")
r = request { path = "/fhir/metadata", headers = { ["x-ontoserver-ratelimit"] = "exempt" } }
check("a client cannot exempt itself", r.class, "limited")
-- Browser apps on a listed origin get their own class, which the
-- shared rules do not count.
r = request { path = "/fhir/metadata", headers = { origin = "https://app.example.org" } }
check("listed origin is priority", r.class, "priority")
r = request { path = "/fhir/metadata", headers = { origin = "https://App.EXAMPLE.org/" } }
check("origin match ignores case and a trailing slash", r.class, "priority")
r = request { path = "/fhir/metadata", headers = { origin = "https://app.example.org.evil.example" } }
check("an origin that only starts like a listed one is limited", r.class, "limited")
r = request { path = "/fhir/metadata", ip = "192.0.2.10", headers = { origin = "https://app.example.org" } }
check("an exempt source stays exempt with a listed origin", r.class, "exempt")
r = request { path = "/fhir/metadata", agent = "gph-snomed-lookup/0.4.5 (+https://example.org)" }
check("tool is the product name without its version", r.tool, "gph-snomed-lookup")
r = request { path = "/fhir/metadata", agent = "python-requests/2.32.0", headers = { ["x-ontoserver-tool"] = "spoofed" } }
check("generic agents get no tool budget, and a sent header is removed", r.tool, nil)

-- Batch and transaction Bundles.
local thirteen = {}
for i = 1, 13 do thirteen[i] = "ConceptMap/$translate?code=" .. i end
r = request { method = "POST", path = "/fhir", body = bundle(thirteen) }
check("Bundle over the ceiling is refused", r.status, "413")
r = request { method = "POST", path = "/fhir", body = bundle(thirteen), context = { bundleCeiling = "shadow" }, elapsed = 50 }
check("shadow: Bundle over the ceiling goes through", r.status, nil)
check("shadow: Bundle over the ceiling is marked", r.would_refuse, "bundle-ceiling")
check("shadow: Bundle over the ceiling costs nothing on arrival", r.estimate, 0)
local twelve = {}
for i = 1, 12 do twelve[i] = "ConceptMap/$translate?code=" .. i end
r = request { method = "POST", path = "/fhir/", body = bundle(twelve) }
check("Bundle at the ceiling goes through", r.status, nil)
-- Ontoserver's shared batch thread pool already limits batch work, so a batch
-- pays only its served time: nothing on arrival, however costly its entries.
check("Bundle of costly entries costs nothing on arrival", r.estimate, 0)
check("Bundle cap is the sum of its entries' caps", r.cap, 120000)
r = request { method = "POST", path = "/fhir/", body = bundle(twelve), elapsed = 45000 }
check("slow Bundle is charged its whole served time when it ends", r.topup, 45000)
r = request { method = "POST", path = "/fhir?_format=json", body = bundle({ "ValueSet/$expand?url=x", "CodeSystem/$lookup?code=1" }) }
check("Bundle cap is the sum of its entries' caps", r.cap, 7000)
r = request { method = "POST", path = "/fhir", body = '<Bundle xmlns="http://hl7.org/fhir"><entry><request><url value="ConceptMap/$translate?code=1"/></request></entry></Bundle>' }
check("XML Bundle entries are read", r.cap, 10000)
local padding = ',"meta":{"tag":[{"code":"' .. string.rep("x", 2000) .. '"}]}'
r = request { method = "POST", path = "/fhir", body = bundle(thirteen, padding), context = { maxBundleScanBytes = 1000 } }
check("Bundle over maxBundleScanBytes is not scanned or refused", r.status, nil)
check("Bundle over maxBundleScanBytes is charged nothing on arrival", r.estimate, 0)
check("Bundle over maxBundleScanBytes is capped at the ceiling", r.cap, 120000)
r = request { method = "POST", path = "/fhir/ConceptMap/$translate", body = bundle(thirteen) }
check("a POST to an operation is not a Bundle", r.estimate, 10000)


-- A POST $translate can name its ConceptMap in the body; then it is not the costly kind.
local function translate(body, content_type)
  return request { method = "POST", path = "/fhir/ConceptMap/$translate", body = body,
                   headers = { ["content-type"] = content_type } }.estimate
end
local JSON, XML, FORM = "application/fhir+json", "application/fhir+xml", "application/x-www-form-urlencoded"
check("JSON body with a url parameter is scoped",
  translate('{"resourceType":"Parameters","parameter":[{"name": "url","valueUri":"http://example.org/cm"}]}', JSON), 0)
check("JSON body with an inline ConceptMap is scoped",
  translate('{"resourceType":"Parameters","parameter":[{"name":"conceptMap","resource":{}}]}', JSON), 0)
check("XML body with a url parameter is scoped",
  translate('<Parameters><parameter><name value="url"/><valueUri value="http://example.org/cm"/></parameter></Parameters>', XML), 0)
check("form body with a url field is scoped", translate("code=1&url=http://example.org/cm", FORM), 0)
check("body that names no map is unscoped",
  translate('{"resourceType":"Parameters","parameter":[{"name":"code","valueCode":"1"},{"name":"system","valueUri":"http://snomed.info/sct"}]}', JSON), 10000)
check("form body that names no map is unscoped", translate("code=1&system=http://snomed.info/sct", FORM), 10000)

-- Strain switch and call groups. The script keeps the last answer between requests, as an
-- Envoy worker does, so each step sets the clock.
local function answer(value)
  return function() return { [":status"] = "200" }, '{"data":{"result":[{"metric":{},"value":[1.5,"' .. value .. '"]}]}}' end
end
local STRAIN = { strainCluster = "prom", strainQuery = "up", heavyOperations = "translate-unscoped",
                 cheapOperations = "lookup,translate,metadata" }
local function strained(now, prometheus, path, extra)
  local opts = { now = now, prometheus = prometheus, path = path or "/fhir/ValueSet/$expand?url=x", context = STRAIN }
  for k, v in pairs(extra or {}) do opts[k] = v end
  return request(opts)
end

r = request { path = "/fhir/CodeSystem/$lookup", headers = { ["x-ontoserver-strain"] = "strained-cheap" } }
check("neither feature on: a sent strain header is removed", r.strain, nil)
r = request { path = "/fhir/ConceptMap/$translate?code=1", context = { heavyOperations = "translate-unscoped" } }
check("heavy-call limit alone tags heavy calls", r.strain, "normal-heavy")
check("heavy-call limit alone never asks Prometheus", r.asked, 0)

r = strained(100000, answer("0"))
check("not strained", r.strain, "normal-budget")
check("asks the configured cluster", r.cluster, "prom")
check("asks the configured query", r.query, "/api/v1/query?query=up")
r = strained(104999, answer("1"))
check("does not ask again within strainRefreshMs", r.asked, 0)
r = strained(105000, answer("1"))
check("strained", r.strain, "strained-budget")

for _, case in ipairs({
  { "/fhir/CodeSystem/$lookup?code=1", "strained-cheap" },
  { "/fhir/CodeSystem/%24lookup?code=1", "strained-cheap" },
  { "/fhir/metadata?_format=json", "strained-cheap" },
  { "/fhir/ConceptMap/$translate?code=1&url=http://example.org/cm", "strained-cheap" },
  { "/fhir/ConceptMap/$translate?code=1", "strained-heavy" },
  { "/fhir/CodeSystem/x/_history", "strained-budget" },
}) do
  check("group of " .. case[1], strained(106000, nil, case[1]).strain, case[2])
end
r = strained(106000, nil, "/fhir", { method = "POST", body = bundle({ "CodeSystem/$lookup?code=1" }) })
check("a batch is never cheap", r.strain, "strained-budget")
r = strained(106000, nil, nil, { headers = { ["x-ontoserver-strain"] = "normal-cheap" } })
check("a client cannot set its own strain header", r.strain, "strained-budget")

-- When Prometheus stops answering, the last answer counts for strainMaxAgeMs, then the
-- switch goes off.
local function failing() return { [":status"] = "503" }, "" end
r = strained(130000, failing)
check("Prometheus failing: the last answer still counts", r.strain, "strained-budget")
r = strained(135001, function() error("timed out") end)
check("Prometheus failing for longer: not strained", r.strain, "normal-budget")
r = strained(141000, function() return { [":status"] = "200" }, '{"data":{"result":[]}}' end)
check("an empty result: not strained", r.strain, "normal-budget")
r = strained(147000, answer("1"))
check("Prometheus answers again: strained", r.strain, "strained-budget")

print(("%d checks, %d failed"):format(count, failures))
os.exit(failures == 0 and 0 or 1)
