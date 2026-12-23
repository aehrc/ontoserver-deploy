-- Sets each request's rate-limit cost, in milliseconds of server time, for the
-- global rules the chart renders from envoygateway.costRateLimit (see
-- templates/envoy-gateway-policies.yaml). The cost is charged in two parts:
--
-- 1. On arrival, an estimate for the kind of request (metadata key "estimate").
--    The rules check the client's budget with this cost, so a client cannot
--    start many expensive requests at once on an empty counter.
-- 2. When the stream ends, the rest (metadata key "topup"): the time to the
--    first response byte (streaming a large body is not counted), capped, minus
--    the estimate. If the client gave up before the response, the cap stands in
--    for the time: a client that gives up can leave Ontoserver still working,
--    and Lua has no hook for a reset stream.
--
-- The cap keeps an overloaded server from charging innocent clients for its own
-- slowness: in load tests without it, normal clients' 60 s timeouts were
-- charged in full and they were refused for the rest of the hour, while the
-- heavy client was not.
--
-- It also sets "served", the request's time up to its cap (the cap if the
-- client gave up), with nothing charged on arrival. The shared rules (per tool,
-- whole server) charge only this, so a refused request costs them only the 1
-- to 2 ms Envoy takes to refuse it: a client retrying after 429 then blocks
-- only itself.
--
-- Settings come from the policy's filterContext; operations not listed use the
-- defaults:
--   estimateMs.<operation>  charged on arrival (default 0)
--   capMs.<operation>       most a request can cost (default capMs.default);
--                           capMs.none is for requests with no $operation
--                           (reads and searches)
--   capMs.default           (2000 if unset)
--   maxRequestMs            most any one request can be estimated or capped
--                           at (120000 if unset). A batch Bundle whose entries'
--                           estimates add up to more is refused with 413, so a
--                           batch cannot buy many expensive calls for the price
--                           of one request. With bundleCeiling "shadow" it goes
--                           through instead, and the metadata key
--                           "would_refuse" is set to "bundle-ceiling".
--   maxBundleScanBytes      Bundles bigger than this (10485760 if unset) are
--                           uploads: not scanned, charged their served time.
-- A ConceptMap/$translate that names no map, in the path, the query or a POST
-- body, is the operation "translate-unscoped".
-- A batch or transaction Bundle (POST to the FHIR base) costs nothing on
-- arrival and pays its served time, capped at the sum of its entries' caps,
-- because Ontoserver already limits batch work with a small thread pool that
-- all batches share. The entries are read from each entry's request url in the
-- body.
--
-- It also sets two request headers for the rules' client selectors, always
-- replacing whatever the client sent:
--   x-ontoserver-ratelimit  "exempt" for a source IP in exemptSources
--                           (comma-separated); "priority" for a browser app
--                           whose Origin is in priorityOrigins (comma-separated,
--                           such as https://app.example.org);
--                           otherwise "limited". Priority requests count only
--                           against their own per-IP budgets, never the shared
--                           ones, so other clients cannot use up their room.
--   x-ontoserver-tool       the User-Agent's product name without its version
--                           (gph-snomed-lookup/0.4.5 -> gph-snomed-lookup), so
--                           a tool spread over many IPs shares one budget. Not
--                           set for products in genericAgents (comma-separated:
--                           browsers, curl, HTTP libraries), which many
--                           unrelated clients share.
--   x-ontoserver-strain     "<state>-<group>", such as "strained-cheap", for the
--                           strain switch and the heavy-call limit. The state
--                           is "strained" or "normal". The group is "heavy" for
--                           an operation in heavyOperations, "cheap" for one in
--                           cheapOperations (both comma-separated), otherwise
--                           "budget". Removed if neither feature is configured.
--
-- The strain switch asks Prometheus whether the server is short of capacity:
--   strainCluster           the Envoy cluster that reaches Prometheus
--   strainQuery             the URL-encoded query; above 0 means strained
--   strainRefreshMs         how often each Envoy worker asks (5000 if unset)
--   strainMaxAgeMs          how long an answer counts (30000 if unset)
--   strainTimeoutMs         longest wait for an answer (250 if unset)
local NS = "ontoserver.ratelimit"
local CLASS_HEADER = "x-ontoserver-ratelimit"
local TOOL_HEADER = "x-ontoserver-tool"
local FALLBACK_CAP_MS = 2000
local FALLBACK_MAX_REQUEST_MS = 120000
local FALLBACK_MAX_BUNDLE_SCAN_BYTES = 10485760

local function context_number(handle, key)
  local ok, value = pcall(function()
    return handle:filterContext():get(key)
  end)
  if ok then
    return tonumber(value)
  end
  return nil
end

-- A filter context value as text, or nil.
local function context_text(handle, key)
  local ok, value = pcall(function()
    return handle:filterContext():get(key)
  end)
  if ok and type(value) == "string" then
    return value
  end
  return nil
end

-- True if `item` is one of the comma-separated entries in context `key`.
local function listed(handle, key, item)
  local ok, list = pcall(function()
    return handle:filterContext():get(key)
  end)
  if not ok or type(list) ~= "string" then
    return false
  end
  for entry in list:gmatch("[^,%s]+") do
    if entry == item then
      return true
    end
  end
  return false
end

-- The client's IP, without the port: "1.2.3.4:5678" or "[::1]:5678".
local function client_ip(handle)
  local address = handle:streamInfo():downstreamRemoteAddress() or ""
  return address:match("^%[(.*)%]:%d+$") or address:match("^(.*):%d+$") or address
end

local function classify(handle)
  local headers = handle:headers()
  local origin = (headers:get("origin") or ""):lower():gsub("/+$", "")
  if listed(handle, "exemptSources", client_ip(handle)) then
    headers:replace(CLASS_HEADER, "exempt")
  elseif origin ~= "" and listed(handle, "priorityOrigins", origin) then
    headers:replace(CLASS_HEADER, "priority")
  else
    headers:replace(CLASS_HEADER, "limited")
  end
  local product = (headers:get("user-agent") or ""):match("^([^%s/;(]+)")
  if product and not listed(handle, "genericAgents", product) then
    headers:replace(TOOL_HEADER, product)
  else
    headers:remove(TOOL_HEADER)
  end
end

-- The FHIR operation in a path ($expand or %24expand), or nil.
local function operation(path)
  local op = path:match("/%$([%w%-]+)") or path:match("/%%24([%w%-]+)")
  if op ~= "translate" then
    return op
  end
  -- Scoped: an instance call (/ConceptMap/<id>/$translate) or a url parameter.
  local instance = path:match("/ConceptMap/[^/?]+/[%$%%]")
  local query = path:match("%?(.*)$") or ""
  if instance or ("&" .. query):find("&url=", 1, true) then
    return "translate"
  end
  return "translate-unscoped"
end

-- True if a POST $translate names its ConceptMap in the body: a url or conceptMap
-- parameter in a Parameters resource (JSON or XML), or url in a form.
local function body_names_map(handle)
  local body = handle:body()
  local max_scan = context_number(handle, "maxBundleScanBytes") or FALLBACK_MAX_BUNDLE_SCAN_BYTES
  if body == nil or body:length() > max_scan then
    return false
  end
  local text = body:getBytes(0, body:length())
  for _, name in ipairs({ "url", "conceptMap" }) do
    if text:find('"name"%s*:%s*"' .. name .. '"') or text:find("<name%s+value=[\"']" .. name .. "[\"']") then
      return true
    end
  end
  local content_type = (handle:headers():get("content-type") or ""):lower()
  return content_type:find("x-www-form-urlencoded", 1, true) ~= nil
    and ("&" .. text):find("&url=", 1, true) ~= nil
end

-- The operation of the request itself, which for a POST can depend on its body.
local function request_operation(handle, path)
  local op = operation(path)
  if op == "translate-unscoped" and handle:headers():get(":method") == "POST" and body_names_map(handle) then
    return "translate"
  end
  return op
end

-- Estimate and cap for one operation (nil for a read or search).
local function limits_for(handle, op)
  local default_cap = context_number(handle, "capMs.default") or FALLBACK_CAP_MS
  if op == nil then
    return 0, context_number(handle, "capMs.none") or default_cap
  end
  local estimate = context_number(handle, "estimateMs." .. op) or 0
  local cap = context_number(handle, "capMs." .. op) or default_cap
  return estimate, math.max(cap, estimate)
end

-- A POST to the FHIR base (/fhir or /fhir/, with or without a query).
local function is_bundle_post(handle, path)
  return handle:headers():get(":method") == "POST"
    and (path:match("^/fhir/?$") or path:match("^/fhir/?%?")) ~= nil
end

-- A Bundle's cap and summed estimate. Ontoserver hands a batch's entries to a
-- thread pool that all batches share and queues the rest, so
-- batches cannot crowd out other requests however many arrive at once. A
-- Bundle is therefore charged nothing on arrival: an arrival estimate is never
-- refunded, and many quick, cached batches would pay for time nobody used. The
-- cap is the sum of the entries' caps, so the time the whole batch takes is
-- charged when it ends. The summed estimate is for the ceiling check. Each entry's request url is relative, e.g.
-- "ConceptMap/$translate?code=..."; JSON and XML are both read.
local function bundle_limits(handle)
  local body = handle:body()
  -- Large Bundles are uploads (CodeSystems and the like; Ontoserver accepts up
  -- to 1000 MB). Copying and scanning them would cost the gateway memory and
  -- time, and a Bundle of costly calls is a few KB. Charge them like any other
  -- request: nothing on arrival, served time up to the ceiling.
  local max_scan = context_number(handle, "maxBundleScanBytes") or FALLBACK_MAX_BUNDLE_SCAN_BYTES
  if body ~= nil and body:length() > max_scan then
    return context_number(handle, "maxRequestMs") or FALLBACK_MAX_REQUEST_MS, 0
  end
  local text = body and body:getBytes(0, body:length()) or ""
  local cap, total, entries = 0, 0, 0
  local function add(url)
    local e, c = limits_for(handle, operation("/" .. url))
    cap, total, entries = cap + c, total + e, entries + 1
  end
  for url in text:gmatch('"url"%s*:%s*"([^"]*)"') do
    add(url)
  end
  for url in text:gmatch('<url%s+value="([^"]*)"') do
    add(url)
  end
  if entries == 0 then
    local estimate
    estimate, cap = limits_for(handle, nil)
    return cap, estimate
  end
  return cap, total
end

-- Strain switch. Each Envoy worker asks Prometheus at most once every
-- strainRefreshMs whether the server is strained, and keeps the answer. Only the
-- request that asks waits for it. No answer for strainMaxAgeMs means "not
-- strained": the switch fails open.
local STRAIN_HEADER = "x-ontoserver-strain"
local strain = { on = false, asked = 0, answered = 0 }

local function refresh_strain(handle, now)
  local cluster = context_text(handle, "strainCluster")
  local query = context_text(handle, "strainQuery")
  if not cluster or not query then
    return
  end
  if now - strain.asked < (context_number(handle, "strainRefreshMs") or 5000) then
    return
  end
  strain.asked = now -- before the call, so requests arriving meanwhile do not ask too
  local ok, headers, body = pcall(function()
    return handle:httpCall(cluster, {
      [":method"] = "GET",
      [":path"] = "/api/v1/query?query=" .. query,
      [":authority"] = "prometheus",
    }, nil, context_number(handle, "strainTimeoutMs") or 250)
  end)
  if not ok or not headers or headers[":status"] ~= "200" then
    return
  end
  -- {"data":{"result":[{"metric":{},"value":[<time>,"1"]}]}}
  local value = tonumber(tostring(body or ""):match('"value":%s*%[[^,]+,%s*"([^"]+)"%]'))
  if value ~= nil then
    strain.on, strain.answered = value > 0, now
  end
end

-- The group of call, for the strain switch and the heavy-call limit. A read of
-- /metadata is the operation "metadata"; a batch is always "budget", because
-- Ontoserver's shared batch pool already limits it.
local function call_group(handle, path, op)
  if op == nil and path:match("^[^?]*"):match("/metadata/?$") then
    op = "metadata"
  end
  if op == nil then
    return "budget"
  end
  if listed(handle, "heavyOperations", op) then
    return "heavy"
  end
  return listed(handle, "cheapOperations", op) and "cheap" or "budget"
end

local function tag_strain(handle, path, op)
  if not context_text(handle, "strainCluster") and not context_text(handle, "heavyOperations") then
    handle:headers():remove(STRAIN_HEADER)
    return
  end
  local now = tonumber(tostring(handle:timestamp())) or 0
  refresh_strain(handle, now)
  local fresh = now - strain.answered <= (context_number(handle, "strainMaxAgeMs") or 30000)
  local state = strain.on and fresh and "strained-" or "normal-"
  handle:headers():replace(STRAIN_HEADER, state .. call_group(handle, path, op))
end

function envoy_on_request(handle)
  classify(handle)
  local path = handle:headers():get(":path") or ""
  local op = request_operation(handle, path)
  tag_strain(handle, path, op)
  local estimate, cap
  local max_ms = context_number(handle, "maxRequestMs") or FALLBACK_MAX_REQUEST_MS
  if is_bundle_post(handle, path) then
    local total
    estimate = 0
    cap, total = bundle_limits(handle)
    if total > max_ms then
      -- Shadow mode (filter context bundleCeiling = "shadow"): let the batch
      -- through, and record that it would be refused.
      if context_text(handle, "bundleCeiling") == "shadow" then
        handle:streamInfo():dynamicMetadata():set(NS, "would_refuse", "bundle-ceiling")
      else
        handle:respond({ [":status"] = "413", ["content-type"] = "text/plain" },
          "This batch would cost more server time than one request may use. Send fewer entries per Bundle.\n")
        return
      end
    end
  else
    estimate, cap = limits_for(handle, op)
  end
  estimate, cap = math.min(estimate, max_ms), math.min(cap, max_ms)
  local metadata = handle:streamInfo():dynamicMetadata()
  metadata:set(NS, "start_ms", handle:timestamp())
  metadata:set(NS, "estimate", estimate)
  metadata:set(NS, "cap", cap)
  -- Stand if the client gives up: the cap, less what was charged on arrival.
  metadata:set(NS, "topup", cap - estimate)
  metadata:set(NS, "served", cap)
end

function envoy_on_response(handle)
  local metadata = handle:streamInfo():dynamicMetadata()
  local values = metadata:get(NS)
  if values == nil or values["start_ms"] == nil then
    return
  end
  local elapsed = math.floor(handle:timestamp() - values["start_ms"])
  local charged = math.min(elapsed, values["cap"] or elapsed)
  metadata:set(NS, "topup", math.max(charged - (values["estimate"] or 0), 0))
  metadata:set(NS, "served", charged)
end
