--!nocheck

-- RAKNET SPY 3.3
-- v3.3: lower capture overhead, cached filter normalization, and throttled row rendering.
-- Cross-executor Wireshark-style Roblox RakNet packet inspector.
-- v3.0: bounded rings, incremental filters, analysis, bookmarks, CSV and rerun cleanup.
-- Existing protocol labels are best-effort heuristics, not verified wire schemas.
-- Capture pause leaves existing intercept rules active. This script never auto-starts replay.

local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer
-- Capability discovery is read-only: no probe sends and no retry after a mutating call.
local Compat = { environments = {}, diagnostics = {}, readOnlyPackets = 0 }
function Compat.member(object, key)
    if object == nil then return nil end
    local ok, result = pcall(function() return object[key] end)
    if ok then return result end -- Preserve false, especially disabled API flags.
end
function Compat.addEnvironment(env)
    if type(env) ~= "table" then return end
    for _, existing in ipairs(Compat.environments) do if existing == env then return end end
    table.insert(Compat.environments, env)
end
if type(getgenv) == "function" then
    local ok, env = pcall(getgenv)
    if ok then Compat.addEnvironment(env) end
end
Compat.addEnvironment(_G)
if type(getfenv) == "function" then
    local ok, env = pcall(getfenv)
    if ok then Compat.addEnvironment(env) end
end
Compat.environment = Compat.environments[1] or {}
Compat.config = Compat.member(Compat.environment, "RakNetSpyConfig")
if type(Compat.config) ~= "table" then Compat.config = {} end
local LIVE_STATE = Compat.member(Compat.environment, "STATE")

function Compat.first(object, names)
    for _, name in ipairs(names) do
        local fn = Compat.member(object, name)
        if type(fn) == "function" then return fn, name end
    end
end
function Compat.style(fn, argumentCount, preferred, override)
    if override == "dot" or override == "method" then return override end
    local info = Compat.member(debug, "info")
    if type(info) == "function" then
        local ok, count, variadic = pcall(info, fn, "a")
        if ok and not variadic then
            if count == argumentCount + 1 then return "method" end
            if count == argumentCount then return "dot" end
        end
    end
    return preferred
end
function Compat.call(fn, owner, preferred, override, ...)
    if type(fn) ~= "function" then return false, "API capability unavailable" end
    if Compat.style(fn, select("#", ...), preferred, override) == "method" then
        return pcall(fn, owner, ...)
    end
    return pcall(fn, ...)
end
function Compat.parentGui(gui)
    local candidates, seen = {}, {}
    local function add(parent)
        if parent and not seen[parent] then seen[parent] = true; table.insert(candidates, parent) end
    end
    for _, env in ipairs(Compat.environments) do
        for _, name in ipairs({ "gethui", "gethiddenui", "gethiddengui", "get_hidden_ui", "get_hidden_gui" }) do
            local fn = Compat.member(env, name)
            if type(fn) == "function" then local ok, parent = pcall(fn); if ok then add(parent) end end
        end
    end
    -- Some executors expose this directly but not in getgenv().
    if type(gethui) == "function" then local ok, parent = pcall(gethui); if ok then add(parent) end end
    add(CoreGui)
    local ok, playerGui = pcall(function() return LocalPlayer:FindFirstChildOfClass("PlayerGui") end)
    if ok then add(playerGui) end
    for _, parent in ipairs(candidates) do
        local attached = pcall(function() gui.Parent = parent end)
        if attached and gui.Parent == parent then return parent end
    end
    return nil
end

function Compat.popup(reason)
    local gui = Instance.new("ScreenGui")
    gui.Name, gui.ResetOnSpawn, gui.IgnoreGuiInset = "RakNetSpyError", false, true
    gui.DisplayOrder = 2147483001
    local panel = Instance.new("Frame")
    panel.Name, panel.AnchorPoint = "ErrorPanel", Vector2.new(0.5, 0.5)
    panel.Position, panel.Size = UDim2.fromScale(0.5, 0.5), UDim2.new(0.9, 0, 0, 264)
    panel.BackgroundColor3, panel.BorderSizePixel = Color3.fromRGB(15, 22, 31), 0
    panel.Parent = gui
    local limit = Instance.new("UISizeConstraint")
    limit.MaxSize, limit.Parent = Vector2.new(560, 264), panel
    local corner = Instance.new("UICorner"); corner.CornerRadius = UDim.new(0, 10); corner.Parent = panel
    local function label(name, text, y, height, size, color)
        local item = Instance.new("TextLabel")
        item.Name, item.Text, item.RichText = name, text, false
        item.BackgroundTransparency, item.Font, item.TextSize = 1, Enum.Font.Code, size
        item.TextColor3, item.TextWrapped = color, true
        item.TextXAlignment, item.TextYAlignment = Enum.TextXAlignment.Left, Enum.TextYAlignment.Top
        item.Position, item.Size, item.Parent = UDim2.fromOffset(20, y), UDim2.new(1, -60, 0, height), panel
    end
    label("ErrorTitle", "RAKNET SPY 3.3", 20, 26, 18, Color3.fromRGB(61, 201, 255))
    label("ErrorHeading", "RAKNET API UNAVAILABLE", 54, 25, 14, Color3.fromRGB(255, 115, 115))
    label("ErrorReason", tostring(reason):sub(1, 460), 86, 98, 12, Color3.fromRGB(225, 234, 243))
    label("ErrorHelp", "Enable your executor's RakNet feature, or use an executor with packet capture support. No inspector callbacks remain active.", 184, 40, 11, Color3.fromRGB(135, 151, 168))
    local connections, closed, session = {}, false, nil
    local function close()
        if closed then return end
        closed = true
        for _, connection in ipairs(connections) do connection:Disconnect() end
        if Compat.environment.__RakNetSpyBetaSession == session then Compat.environment.__RakNetSpyBetaSession = nil end
        gui:Destroy()
    end
    local function button(name, text, position, size)
        local item = Instance.new("TextButton")
        item.Name, item.Text, item.Font, item.TextSize = name, text, Enum.Font.Code, 12
        item.BackgroundColor3, item.TextColor3 = Color3.fromRGB(24, 94, 122), Color3.fromRGB(225, 234, 243)
        item.Position, item.Size, item.Parent = position, size, panel
        table.insert(connections, item.MouseButton1Click:Connect(close))
    end
    button("ErrorDismissX", "X", UDim2.new(1, -42, 0, 12), UDim2.fromOffset(30, 28))
    button("ErrorClose", "CLOSE", UDim2.new(1, -108, 1, -34), UDim2.fromOffset(88, 26))
    table.insert(connections, gui.Destroying:Connect(close))
    session = { shutdown = close, version = "3.3.0", error = tostring(reason) }
    Compat.environment.__RakNetSpyBetaSession = session
    if LIVE_STATE and type(LIVE_STATE.onCleanup) == "function" then LIVE_STATE.onCleanup(close) end
    if not Compat.parentGui(gui) then close(); warn("[RAKNET SPY 3.3] GUI parenting failed: " .. tostring(reason)) end
end

function Compat.detect()
    local executorName = "Unknown executor"
    for _, env in ipairs(Compat.environments) do
        local fn = Compat.first(env, { "getexecutorname", "identifyexecutor", "getexecutor" })
        if fn then local ok, name = pcall(fn); if ok and type(name) == "string" then executorName = name; break end end
    end
    local config, seen, candidates = Compat.config, {}, {}
    local function candidate(name, library, explicit)
        if library == nil or seen[library] then return end
        if type(library) ~= "table" and type(library) ~= "userdata" then return end
        seen[library] = true
        local enabled = Compat.member(library, "is_enabled")
        if enabled == nil then enabled = Compat.member(library, "IsEnabled") end
        if enabled == nil then enabled = Compat.member(library, "enabled") end
        if type(enabled) == "function" then
            local ok, result = Compat.call(enabled, library, "dot", config.callStyle)
            if not ok then table.insert(Compat.diagnostics, name .. ": enabled check failed"); return end
            enabled = result
        end
        if enabled == false then table.insert(Compat.diagnostics, name .. ": RakNet disabled in executor settings"); return end
        local adapter = { library = library, globalName = name, executorName = executorName, routes = {}, attached = {} }
        for _, direction in ipairs({ "out", "in" }) do
            local verb = direction == "out" and "send" or "receive"
            local pascal = direction == "out" and "Send" or "Receive"
            local add, addName = Compat.first(library, { "add_" .. verb .. "_hook", "add" .. pascal .. "Hook", "Add" .. pascal .. "Hook", "add_" .. verb .. "_callback", "Add" .. pascal .. "Callback" })
            local remove = Compat.first(library, { "remove_" .. verb .. "_hook", "remove" .. pascal .. "Hook", "Remove" .. pascal .. "Hook", "remove_" .. verb .. "_callback", "Remove" .. pascal .. "Callback" })
            local signal = Compat.member(library, "OnPacket" .. pascal) or Compat.member(library, "on_packet_" .. verb)
            local connect = Compat.first(signal, { "Connect", "connect" })
            if add or connect then
                adapter.routes[direction] = { add = add, remove = remove, signal = signal, connect = connect, name = addName or "OnPacket" .. pascal }
            end
        end
        if not adapter.routes.out and not adapter.routes["in"] then table.insert(Compat.diagnostics, name .. ": no capture callbacks/signals"); return end
        adapter.sendFunction, adapter.sendName = Compat.first(library, { "send", "Send", "send_packet", "SendPacket" })
        adapter.canSend = adapter.sendFunction ~= nil
        local knownReal = executorName:lower() == "real" or executorName:lower():match("^real[%s%-]") ~= nil
        adapter.sendSignature = config.sendSignature or (knownReal and "packet" or "positional")
        adapter.deliveryReplay = adapter.canSend and adapter.sendSignature == "packet" and (knownReal or config.deliveryReplay == true)
        adapter.label = executorName .. " · " .. name
        adapter.hookSummary = (adapter.routes.out and adapter.routes.out.name or "no OUT") .. "/" .. (adapter.routes["in"] and adapter.routes["in"].name or "no IN")
        function adapter:connect(direction, callback)
            local route = self.routes[direction]
            if not route then error(direction .. " capture unavailable", 0) end
            local subscription = { active = true, route = route, handler = callback }
            subscription.callback = function(...) if subscription.active and subscription.handler then subscription.handler(...) end end
            local ok, returned
            if route.add then ok, returned = Compat.call(route.add, self.library, "dot", config.callStyle, subscription.callback)
            else ok, returned = pcall(route.connect, route.signal, subscription.callback) end
            if not ok or returned == false then
                subscription.active = false
                subscription.handler = nil
                if route.remove then Compat.call(route.remove, self.library, "dot", config.callStyle, subscription.callback) end
                error(direction .. " attach failed: " .. tostring(returned), 0)
            end
            subscription.returned = returned
            self.attached[direction] = true
            return subscription
        end
        function adapter:disconnect(subscription)
            if not subscription or not subscription.active then return end
            subscription.active = false -- Guard before native removal; stale callbacks become inert.
            subscription.handler = nil -- Release the inspector closure even when the executor offers no remover.
            local disconnect = Compat.first(subscription.returned, { "Disconnect", "disconnect", "Destroy" })
            if disconnect then pcall(disconnect, subscription.returned)
            elseif subscription.route.remove then
                Compat.call(subscription.route.remove, self.library, "dot", config.callStyle, subscription.callback)
            elseif type(subscription.returned) == "function" and subscription.returned ~= subscription.callback then
                pcall(subscription.returned)
            else table.insert(Compat.diagnostics, "Native hook has no remover; callback deactivated") end
        end
        function adapter:connectSend(fn) return self:connect("out", fn) end
        function adapter:connectReceive(fn) return self:connect("in", fn) end
        function adapter:disconnectSend(sub) self:disconnect(sub) end
        function adapter:disconnectReceive(sub) self:disconnect(sub) end
        function adapter:sendPacket(packet)
            local ok, result = Compat.call(self.sendFunction, self.library, "dot", config.callStyle, packet)
            if not ok or result == false then error(tostring(result), 0) end
        end
        function adapter:send(bytes, priority, reliability, channel)
            if not self.canSend then error("Capture-only API: sending is unavailable", 0) end
            if self.sendSignature == "packet" then
                return self:sendPacket({ Data = bytes, Priority = priority, Reliability = reliability, OrderingChannel = channel })
            end
            local ok, result = Compat.call(self.sendFunction, self.library, "dot", config.callStyle, bytes, priority, reliability, channel)
            if not ok or result == false then error(tostring(result), 0) end
        end
        adapter.score = (explicit and 100 or 0) + (adapter.routes.out and 4 or 0) + (adapter.routes["in"] and 4 or 0) + (adapter.canSend and 1 or 0)
        table.insert(candidates, adapter)
    end
    candidate("RakNetSpyConfig.raknet", config.raknet, true)
    for _, env in ipairs(Compat.environments) do
        for _, alias in ipairs({ "RakNet", "raknet", "Raknet", "RAKNET" }) do
            candidate(alias, Compat.member(env, alias))
            for _, namespace in ipairs({ "syn", "executor", "api" }) do
                candidate(namespace .. "." .. alias, Compat.member(Compat.member(env, namespace), alias))
            end
        end
    end
    table.sort(candidates, function(a, b) return a.score > b.score end)
    if candidates[1] then return candidates[1] end
    return nil, #Compat.diagnostics > 0 and table.concat(Compat.diagnostics, "; ") or "No RakNet packet capture API found. Checked common global aliases and syn/executor/api namespaces."
end

-- BEGIN INSPECTOR CORE (embedded; no runtime require)
local Extras = {
    version = "3.3.0", maxPackets = 10000, maxBytes = 8 * 1024 * 1024,
    retainedBytes = 0, evicted = 0, dropped = 0, revision = 0,
    dirty = true, follow = true, filterError = nil, lastFilterRefresh = 0,
    endian = "LE", reference = nil, exportSerial = 0,
}

-- Dense logical indexing over fixed-capacity slots; append/eviction are O(1).
function Extras.ring(capacity)
    local ring = { capacity = capacity, count = 0, head = 1, slots = {} }
    function ring:get(index)
        if index < 1 or index > self.count then return nil end
        return self.slots[(self.head + index - 2) % self.capacity + 1]
    end
    function ring:shift()
        if self.count == 0 then return nil end
        local value = self.slots[self.head]
        self.slots[self.head] = nil
        self.head = self.head % self.capacity + 1
        self.count = self.count - 1
        return value
    end
    function ring:push(value)
        local removed = self.count == self.capacity and self:shift() or nil
        self.slots[(self.head + self.count - 1) % self.capacity + 1] = value
        self.count = self.count + 1
        return removed
    end
    function ring:clear()
        table.clear(self.slots)
        self.count, self.head = 0, 1
    end
    return ring
end

function Extras.strictHex(text)
    text = tostring(text or ""):match("^%s*(.-)%s*$")
    if text:lower() == "empty" or text:lower() == "<empty>" then return {} end
    if text == "" then return nil, "enter at least one byte, or type 'empty'" end
    if #text > 6 * 1024 * 1024 then return nil, "hex input exceeds the 1 MiB byte limit" end
    -- Normalize separators, never discard arbitrary non-hex characters.
    local result = {}
    for token in text:gmatch("[^%s,;:_%-]+") do
        local index = 1
        while index <= #token do
            local prefix = token:sub(index, index + 1):lower()
            if prefix == "0x" or prefix == "\\x" then index = index + 2 end
            local pair = token:sub(index, index + 1)
            if not pair:match("^%x%x$") then
                return nil, "invalid hex byte or unmatched nibble; use pairs such as 83 01 FF"
            end
            result[#result + 1] = tonumber(pair, 16)
            index = index + 2
        end
    end
    if #result == 0 then return nil, "enter at least one byte, or type 'empty'" end
    if #result > 1024 * 1024 then return nil, "hex input exceeds the 1 MiB byte limit" end
    return result
end

function Extras.tokenize(text)
    local tokens, current, quote = {}, {}, nil
    local function flush()
        if #current > 0 then tokens[#tokens + 1] = table.concat(current); table.clear(current) end
    end
    for index = 1, #text do
        local char = text:sub(index, index)
        if quote then
            if char == quote then quote = nil else current[#current + 1] = char end
        elseif char == '"' or char == "'" then quote = char
        elseif char == "|" then flush(); tokens[#tokens + 1] = "|"
        elseif char:match("%s") then flush()
        else current[#current + 1] = char end
    end
    if quote then return nil, "unclosed quote in display filter" end
    flush()
    return tokens
end

function Extras.compileFilter(text)
    local tokens, err = Extras.tokenize(text)
    if not tokens then return nil, err end
    local groups, group = {}, {}
    for _, raw in ipairs(tokens) do
        if raw == "|" or raw:upper() == "OR" then
            if #group == 0 then return nil, "OR requires a condition on each side" end
            groups[#groups + 1], group = group, {}
        else
            local negated = raw:sub(1, 1) == "!"
            local token = negated and raw:sub(2) or raw
            if token == "" then return nil, "negation requires a condition" end
            local entry = {
                token = token,
                normalized = string.lower(token),
                negated = negated,
            }
            local hex = token:lower():match("^hex[:=](.*)$")
            if hex then
                entry.bytes, err = Extras.strictHex(hex)
                if not entry.bytes or #entry.bytes == 0 then return nil, err or "hex search requires a byte" end
            end
            group[#group + 1] = entry
        end
    end
    if #groups > 0 and #group == 0 then return nil, "OR requires a condition on each side" end
    groups[#groups + 1] = group
    return groups
end

function Extras.unsigned(bytes, offset, width, endian)
    if offset < 0 or offset % 1 ~= 0 or offset + width > #bytes then return nil end
    local value = 0
    for index = 0, width - 1 do
        local at = endian == "BE" and offset + index + 1 or offset + width - index
        value = value * 256 + bytes[at]
    end
    return value
end

function Extras.decode(bytes, offset, endian)
    if not offset or offset < 0 or offset % 1 ~= 0 or offset >= #bytes then
        return "Offset must be a zero-based integer inside the payload."
    end
    local lines = { string.format("OFFSET 0x%08X (%d)  |  %s", offset, offset, endian) }
    for _, width in ipairs({ 1, 2, 4 }) do
        local value = Extras.unsigned(bytes, offset, width, endian)
        if value then
            local signed = value >= 2 ^ (width * 8 - 1) and value - 2 ^ (width * 8) or value
            lines[#lines + 1] = string.format("u%d: %s    i%d: %s", width * 8, tostring(value), width * 8, tostring(signed))
        else lines[#lines + 1] = string.format("u%d/i%d: need %d bytes", width * 8, width * 8, width) end
    end
    if type(buffer) == "table" then
        for _, width in ipairs({ 4, 8 }) do
            if offset + width <= #bytes then
                local data = buffer.create(width)
                for index = 0, width - 1 do
                    local at = endian == "BE" and offset + width - index or offset + index + 1
                    buffer.writeu8(data, index, bytes[at])
                end
                local reader = width == 4 and buffer.readf32 or buffer.readf64
                lines[#lines + 1] = string.format("f%d: %s", width * 8, tostring(reader(data, 0)))
            end
        end
    end
    return table.concat(lines, "\n")
end

function Extras.diff(left, right, limit)
    local lines, changes = {}, 0
    for index = 1, math.max(#left, #right) do
        if left[index] ~= right[index] then
            changes = changes + 1
            if #lines < (limit or 128) then
                lines[#lines + 1] = string.format("%08X  %s -> %s", index - 1,
                    left[index] and string.format("%02X", left[index]) or "--",
                    right[index] and string.format("%02X", right[index]) or "--")
            end
        end
    end
    table.insert(lines, 1, string.format("%d changed offsets | %d -> %d bytes", changes, #left, #right))
    if changes > (limit or 128) then lines[#lines + 1] = "Additional changes omitted from this preview." end
    return table.concat(lines, "\n"), changes
end

function Extras.csvCell(value)
    local text = tostring(value == nil and "" or value)
    -- Spreadsheet formula protection, including leading whitespace/control characters.
    if text:match("^%s*[=+@%-]") or text:match("^[\t\r\n]") then text = "'" .. text end
    return '"' .. text:gsub('"', '""') .. '"'
end
-- END INSPECTOR CORE

-- Dispose the previous instance before replacing its GUI or subscriptions.
Extras.environment = Compat.environment
Extras.compat = Compat
do
    local previous = Extras.environment.__RakNetSpyBetaSession
    if type(previous) == "table" and type(previous.shutdown) == "function" then
        local ok, err = pcall(previous.shutdown)
        if not ok then error("Previous inspector cleanup failed: " .. tostring(err), 0) end
    end
end

local function safeMember(target, key)
    if target == nil then
        return nil
    end

    local ok, value = pcall(function()
        return target[key]
    end)

    if ok then return value end
end

local function firstFunction(target, names)
    for _, name in ipairs(names) do
        local value = safeMember(target, name)
        if type(value) == "function" then
            return value, name
        end
    end

    return nil, nil
end

local RAKNET, adapterError = Compat.detect()
if not RAKNET then Compat.popup(adapterError); return end
Extras.adapter = RAKNET

local COLORS = {
    Background = Color3.fromRGB(7, 11, 16),
    Window = Color3.fromRGB(11, 16, 23),
    Panel = Color3.fromRGB(15, 22, 31),
    PanelAlt = Color3.fromRGB(18, 27, 38),
    Hover = Color3.fromRGB(24, 35, 48),
    Selected = Color3.fromRGB(21, 49, 66),
    Border = Color3.fromRGB(37, 51, 68),
    BorderSoft = Color3.fromRGB(27, 38, 51),
    Text = Color3.fromRGB(225, 234, 243),
    TextDim = Color3.fromRGB(135, 151, 168),
    TextFaint = Color3.fromRGB(84, 101, 117),
    Cyan = Color3.fromRGB(61, 201, 255),
    CyanDark = Color3.fromRGB(24, 94, 122),
    Green = Color3.fromRGB(69, 222, 151),
    GreenDark = Color3.fromRGB(23, 92, 65),
    Purple = Color3.fromRGB(177, 121, 255),
    PurpleDark = Color3.fromRGB(73, 45, 108),
    Amber = Color3.fromRGB(255, 190, 76),
    AmberDark = Color3.fromRGB(105, 72, 22),
    Red = Color3.fromRGB(255, 91, 111),
    RedDark = Color3.fromRGB(103, 33, 44),
    White = Color3.fromRGB(255, 255, 255),
}

local FONT = Enum.Font.Gotham
local FONT_MEDIUM = Enum.Font.GothamMedium
local FONT_BOLD = Enum.Font.GothamBold
local FONT_MONO = Enum.Font.RobotoMono

local ROW_HEIGHT = 28
local ROW_POOL_SIZE = 42
local MAX_INSPECT_BYTES = 16384

local alive = true
local bindings = {}
local screenGui
local sendSubscription
local receiveSubscription
local shutdown

local function bind(signal, callback)
    local connection = signal:Connect(callback)
    table.insert(bindings, connection)
    return connection
end

local function create(className, properties)
    local object = Instance.new(className)
    local parent = nil

    for key, value in pairs(properties or {}) do
        if key == "Parent" then
            parent = value
        else
            object[key] = value
        end
    end

    if parent then
        object.Parent = parent
    end

    return object
end

local function addCorner(object, radius)
    return create("UICorner", {
        CornerRadius = UDim.new(0, radius or 6),
        Parent = object,
    })
end

local function addStroke(object, color, thickness, transparency)
    return create("UIStroke", {
        Color = color or COLORS.Border,
        Thickness = thickness or 1,
        Transparency = transparency or 0,
        ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
        Parent = object,
    })
end

local function addPadding(object, left, right, top, bottom)
    return create("UIPadding", {
        PaddingLeft = UDim.new(0, left or 0),
        PaddingRight = UDim.new(0, right or 0),
        PaddingTop = UDim.new(0, top or 0),
        PaddingBottom = UDim.new(0, bottom or 0),
        Parent = object,
    })
end

local function makeLabel(parent, text, position, size, options)
    options = options or {}

    return create("TextLabel", {
        Name = options.Name or "Label",
        BackgroundTransparency = 1,
        Position = position or UDim2.fromOffset(0, 0),
        Size = size or UDim2.fromOffset(100, 20),
        Font = options.Font or FONT,
        Text = text or "",
        TextColor3 = options.Color or COLORS.Text,
        TextSize = options.TextSize or 13,
        TextXAlignment = options.XAlignment or Enum.TextXAlignment.Left,
        TextYAlignment = options.YAlignment or Enum.TextYAlignment.Center,
        TextTruncate = options.Truncate or Enum.TextTruncate.None,
        RichText = options.RichText or false,
        TextWrapped = options.Wrapped == true or options.TextWrapped == true,
        ZIndex = options.ZIndex or 1,
        Parent = parent,
    })
end

local function makeButton(parent, text, position, size, options)
    options = options or {}
    local baseColor = options.Background or COLORS.PanelAlt
    local hoverColor = options.Hover or COLORS.Hover

    local button = create("TextButton", {
        Name = options.Name or "Button",
        AutoButtonColor = false,
        BackgroundColor3 = baseColor,
        BackgroundTransparency = options.Transparency or 0,
        Position = position or UDim2.fromOffset(0, 0),
        Size = size or UDim2.fromOffset(90, 32),
        Font = options.Font or FONT_MEDIUM,
        Text = text or "",
        TextColor3 = options.Color or COLORS.Text,
        TextSize = options.TextSize or 12,
        ZIndex = options.ZIndex or 2,
        Parent = parent,
    })

    addCorner(button, options.Radius or 6)
    addStroke(button, options.Border or COLORS.BorderSoft, 1, options.BorderTransparency or 0)
    button:SetAttribute("BaseColor", baseColor)

    bind(button.MouseEnter, function()
        if alive and button.Active then
            button.BackgroundColor3 = hoverColor
        end
    end)

    bind(button.MouseLeave, function()
        if alive then
            button.BackgroundColor3 = button:GetAttribute("BaseColor") or baseColor
        end
    end)

    return button
end

local function setButtonBase(button, background, textColor)
    button:SetAttribute("BaseColor", background)
    button.BackgroundColor3 = background
    if textColor then
        button.TextColor3 = textColor
    end
end

local function makeInput(parent, placeholder, position, size, options)
    options = options or {}

    local input = create("TextBox", {
        Name = options.Name or "Input",
        BackgroundColor3 = options.Background or COLORS.Background,
        ClearTextOnFocus = options.ClearTextOnFocus or false,
        MultiLine = options.MultiLine or false,
        PlaceholderColor3 = COLORS.TextFaint,
        PlaceholderText = placeholder or "",
        Position = position or UDim2.fromOffset(0, 0),
        Size = size or UDim2.fromOffset(180, 32),
        Font = options.Font or FONT_MONO,
        Text = options.Text or "",
        TextColor3 = options.Color or COLORS.Text,
        TextSize = options.TextSize or 12,
        TextWrapped = options.TextWrapped or false,
        TextXAlignment = options.XAlignment or Enum.TextXAlignment.Left,
        TextYAlignment = options.YAlignment or Enum.TextYAlignment.Center,
        ZIndex = options.ZIndex or 2,
        Parent = parent,
    })

    addCorner(input, options.Radius or 6)
    addStroke(input, options.Border or COLORS.BorderSoft, 1, 0)
    addPadding(input, options.PaddingLeft or 9, options.PaddingRight or 9, options.PaddingTop or 0, options.PaddingBottom or 0)

    return input
end

local function cloneBytes(source)
    local output = table.create(#source)
    for index = 1, #source do
        output[index] = math.clamp(math.floor(tonumber(source[index]) or 0), 0, 255)
    end
    return output
end

local function readPacketField(packet, names, defaultValue, numeric)
    for _, name in ipairs(names) do
        local value = safeMember(packet, name)
        if value ~= nil then
            if numeric then
                return tonumber(value) or tonumber(safeMember(value, "Value")) or defaultValue
            end
            return value
        end
    end

    return defaultValue
end

local function valueToBytes(value)
    if type(value) == "table" then
        local count = #value
        local startsAtZero = safeMember(value, 0) ~= nil
        local output = {}

        if startsAtZero then
            local ok, zeroBased = pcall(function()
                local result = table.create(math.min(count + 1, 1024 * 1024))
                local index = 0
                while index < 1024 * 1024 do
                    local byte = value[index]
                    if byte == nil then
                        break
                    end
                    result[#result + 1] = math.clamp(math.floor(tonumber(byte) or 0), 0, 255)
                    index = index + 1
                end
                return result
            end)
            if not ok then
                return nil
            end
            output = zeroBased
        else
            output = table.create(count)
            for index = 1, count do
                output[index] = math.clamp(math.floor(tonumber(value[index]) or 0), 0, 255)
            end
        end

        return output
    end

    if type(value) == "string" then
        local output = table.create(#value)
        for index = 1, #value do
            output[index] = string.byte(value, index)
        end
        return output
    end

    if typeof(value) == "buffer" and type(buffer) == "table" then
        local ok, output = pcall(function()
            local length = buffer.len(value)
            local bytes = table.create(length)
            for offset = 0, length - 1 do
                bytes[offset + 1] = buffer.readu8(value, offset)
            end
            return bytes
        end)

        if ok then
            return output
        end
    end

    return nil
end

local function byteArrayFromPacket(packet)
    for _, name in ipairs({ "AsArray", "asArray", "AsBuffer", "asBuffer", "Data", "data", "AsString", "asString", "GetData", "GetBytes" }) do
        local value = safeMember(packet, name)
        if type(value) == "function" then
            local ok, result = Compat.call(value, packet, "method", Compat.config.packetCallStyle)
            value = ok and result or nil
        end
        local bytes = valueToBytes(value)
        if bytes ~= nil then return bytes end
    end
    return {}
end

function Compat.normalize(packet, metadata)
    local raw = type(packet) == "string" or typeof(packet) == "buffer"
    if type(packet) == "table" and (safeMember(packet, 0) ~= nil or safeMember(packet, 1) ~= nil) then raw = true end
    if raw then
        local wrapper = { Data = packet, _spyReadOnly = true }
        for _, key in ipairs({ "ID", "Priority", "Reliability", "OrderingChannel", "SystemIdentifier", "Broadcast" }) do
            wrapper[key] = safeMember(metadata, key)
        end
        Compat.readOnlyPackets = Compat.readOnlyPackets + 1
        return wrapper
    end
    if not firstFunction(packet, { "Block", "block", "Ignore", "ignore", "SetData", "setData", "set_data" }) then
        Compat.readOnlyPackets = Compat.readOnlyPackets + 1
    end
    return packet
end

local function callPacketMethod(packet, names, ...)
    local callback, methodName = firstFunction(packet, names)
    if not callback then return false, "packet has no " .. table.concat(names, "/") .. " method" end
    local ok, result = Compat.call(callback, packet, "method", Compat.config.packetCallStyle, ...)
    if result == false then ok = false end
    return ok, result, methodName
end

local function bytesToHex(bytes, spaced, limit)
    local count = #bytes
    if limit then
        count = math.min(count, limit)
    end

    local output = table.create(count)
    for index = 1, count do
        output[index] = string.format("%02X", bytes[index])
    end

    return table.concat(output, spaced and " " or "")
end

local function bytesToAscii(bytes, limit)
    local count = #bytes
    if limit then
        count = math.min(count, limit)
    end

    local output = table.create(count)
    for index = 1, count do
        local byte = bytes[index]
        if byte >= 32 and byte <= 126 then
            output[index] = string.char(byte)
        else
            output[index] = "."
        end
    end

    return table.concat(output)
end

local function makeHexDump(bytes, limit)
    local count = math.min(#bytes, limit or #bytes)
    local lines = {}

    for offset = 0, count - 1, 16 do
        local hexParts = {}
        local asciiParts = {}

        for column = 0, 15 do
            local index = offset + column + 1
            if index <= count then
                local byte = bytes[index]
                hexParts[#hexParts + 1] = string.format("%02X", byte)
                asciiParts[#asciiParts + 1] = byte >= 32 and byte <= 126 and string.char(byte) or "."
            else
                hexParts[#hexParts + 1] = "  "
                asciiParts[#asciiParts + 1] = " "
            end
        end

        lines[#lines + 1] = string.format("%08X  %s  |%s|", offset, table.concat(hexParts, " "), table.concat(asciiParts))
    end

    if #bytes > count then
        lines[#lines + 1] = string.format("\n... %d additional bytes omitted from the viewer", #bytes - count)
    elseif count == 0 then
        lines[1] = "00000000  <empty packet>"
    end

    return table.concat(lines, "\n")
end

local function parseHex(text)
    return Extras.strictHex(text)
end

local function parseNumber(text)
    if text == nil then
        return nil
    end

    text = tostring(text):gsub("^%s+", ""):gsub("%s+$", "")
    local hex = text:match("^0[xX](%x+)$")

    if hex then
        return tonumber(hex, 16)
    end

    local number = tonumber(text)
    if number and number == number and math.abs(number) < math.huge then return number end
    return nil
end

local function containsSequence(bytes, pattern)
    if pattern == nil or #pattern == 0 then
        return true
    end

    if #pattern > #bytes then
        return false
    end

    for startIndex = 1, #bytes - #pattern + 1 do
        local matches = true
        for patternIndex = 1, #pattern do
            if bytes[startIndex + patternIndex - 1] ~= pattern[patternIndex] then
                matches = false
                break
            end
        end

        if matches then
            return true
        end
    end

    return false
end

local PRIORITY_NAMES = {
    [0] = "IMMEDIATE",
    [1] = "HIGH",
    [2] = "MEDIUM",
    [3] = "LOW",
}

local RELIABILITY_NAMES = {
    [0] = "UNRELIABLE",
    [1] = "UNREL. SEQ",
    [2] = "RELIABLE",
    [3] = "REL. ORDERED",
    [4] = "REL. SEQ",
    [5] = "UNREL. ACK",
    [6] = "REL. ACK",
    [7] = "ORDERED ACK",
}

local function priorityName(value)
    return PRIORITY_NAMES[value] or tostring(value)
end

local function reliabilityName(value)
    return RELIABILITY_NAMES[value] or tostring(value)
end

-- Roblox packet identifiers collected from id.txt. Unknown values are still captured.
local PACKET_NAMES = {
    [0x00] = "ID_CONNECTED_PING",
    [0x03] = "ID_CONNECTED_PONG",
    [0x09] = "ID_CONNECTION_REQUEST",
    [0x10] = "ID_CONNECTION_ACCEPTED",
    [0x13] = "ID_NEW_INCOMING_CONNECTION",
    [0x15] = "ID_DISCONNECT",
    [0x1B] = "ID_TIMESTAMP",
    [0x51] = "ID_MTU_PING_1",
    [0x52] = "ID_MTU_PING_2",
    [0x53] = "ID_MTU_PING_3",
    [0x54] = "ID_MTU_PONG_1",
    [0x55] = "ID_MTU_PONG_2",
    [0x56] = "ID_MTU_PONG_3",
    [0x81] = "ID_SET_GLOBALS",
    [0x82] = "ID_TEACH_DESCRIPTOR_DICTIONARIES",
    [0x83] = "ID_DATA",
    [0x84] = "ID_MARKER",
    [0x85] = "ID_PHYSICS",
    [0x86] = "ID_TOUCHES",
    [0x87] = "ID_CHAT_ALL",
    [0x88] = "ID_CHAT_TEAM",
    [0x89] = "ID_REPORT_ABUSE",
    [0x8A] = "ID_SUBMIT_TICKET",
    [0x8B] = "ID_CHAT_GAME",
    [0x8C] = "ID_CHAT_PLAYER",
    [0x8D] = "ID_CLUSTER",
    [0x8E] = "ID_PROTOCOL_MISMATCH",
    [0x8F] = "ID_PREFERRED_SPAWN_NAME",
    [0x90] = "ID_PROTOCOL_SYNC",
    [0x91] = "ID_SCHEMA_SYNC",
    [0x92] = "ID_PLACEID_VERIFICATION",
    [0x93] = "ID_DICTIONARY_FORMAT",
    [0x94] = "ID_HASH_MISMATCH",
    [0x95] = "ID_SECURITYKEY_MISMATCH",
    [0x96] = "ID_REQUEST_STATS",
    [0x97] = "ID_NEW_SCHEMA",
    [0x98] = "ID_KICK_MESSAGE",
    [0x9B] = "ID_LUAU_CHALLENGE",
    [0xA1] = "ID_PHYSICS_CURRENT",
    [0xA2] = "ID_DATA_PING",
    [0xA3] = "ID_DATA_PING_BACK",
    [0xA4] = "ID_UNRELIABLE_DATA_PING",
    [0xA7] = "ID_EARLY_DATA_PING",
}

local PACKET_DESCRIPTIONS = {
    [0x00] = "Connected peer latency probe",
    [0x03] = "Connected peer latency response",
    [0x09] = "Connection handshake request",
    [0x10] = "Connection handshake accepted",
    [0x13] = "New incoming connection",
    [0x15] = "Disconnect notification",
    [0x1B] = "Timestamp wrapper around another packet",
    [0x51] = "First path MTU probe ping",
    [0x52] = "Second path MTU probe ping",
    [0x53] = "Third path MTU probe ping",
    [0x54] = "First path MTU probe pong",
    [0x55] = "Second path MTU probe pong",
    [0x56] = "Third path MTU probe pong",
    [0x81] = "Replication globals, peer ID, script keys, and service references",
    [0x82] = "Descriptor dictionary synchronization",
    [0x83] = "Property, instance, event, and stream replication container",
    [0x84] = "Replication marker and control packet",
    [0x85] = "Physics movement and assembly state replication",
    [0x86] = "Touch state replication",
    [0x87] = "Global chat packet",
    [0x88] = "Team chat packet",
    [0x89] = "Abuse report packet",
    [0x8A] = "Support ticket submission packet",
    [0x8B] = "Game or system chat packet",
    [0x8C] = "Direct player chat packet",
    [0x8D] = "Streaming cluster replication",
    [0x8E] = "Protocol version mismatch",
    [0x8F] = "Preferred spawn selection",
    [0x90] = "Protocol synchronization",
    [0x91] = "Schema synchronization",
    [0x92] = "Connected place ID verification",
    [0x93] = "Dictionary format negotiation",
    [0x94] = "Hash mismatch notification",
    [0x95] = "Security key mismatch notification",
    [0x96] = "Statistics request",
    [0x97] = "Compressed schema definition",
    [0x98] = "Server kick message",
    [0x9B] = "Luau challenge exchange",
    [0xA1] = "Current Roblox physics movement replication stream (identified by live movement differential)",
    [0xA2] = "Reliable replication data ping",
    [0xA3] = "Reliable replication data ping response",
    [0xA4] = "Unreliable replication data ping",
    [0xA7] = "Early replication data ping",
    ["data:01"] = "Deletes or dereferences a replicated instance",
    ["data:02"] = "Creates a replicated instance with class, property, and parent data",
    ["data:03"] = "Updates one replicated property, optionally with a version field",
    ["data:04"] = "Carries a replication sequencing marker",
    ["data:05"] = "Carries data-channel timing and send statistics",
    ["data:06"] = "Replies to a data-channel ping with timing and send statistics",
    ["data:07"] = "Fires a replicated event with typed arguments",
    ["data:08"] = "Requests character replication",
    ["data:09"] = "ROCKY replication subpacket",
    ["data:0A"] = "Acknowledges transform or CFrame replication data",
    ["data:0B"] = "Carries a compressed initial replication snapshot",
    ["data:0C"] = "Carries streaming quota and maximum region radius data",
    ["data:0D"] = "Carries streamed replication data",
    ["data:0E"] = "Signals streamed region removal",
    ["data:0F"] = "Removes streamed instances from replicated state",
    ["data:10"] = "Carries replication tags or metadata",
    ["data:11"] = "Carries statistics or telemetry",
    ["data:12"] = "Carries nonce, hash, and optional security-token data",
    ["data:13"] = "Carries a grouped atomic replication update",
    ["data:14"] = "Carries streamed replication metadata",
    ["data:16"] = "Carries compressed follow-up schema or game-state data",
}

local DATA_SUBPACKET_NAMES = {
    [0x01] = "DELETE_INST",
    [0x02] = "NEW_INST",
    [0x03] = "PROP",
    [0x04] = "MARKER",
    [0x05] = "PING",
    [0x06] = "PING_BACK",
    [0x07] = "EVENT",
    [0x08] = "REQ_CHAR",
    [0x09] = "ROCKY",
    [0x0A] = "CFRAME_ACK",
    [0x0B] = "JOIN_DATA",
    [0x0C] = "CLIENT_QUOTA",
    [0x0D] = "STREAM_DATA",
    [0x0E] = "REGION_REMOVAL",
    [0x0F] = "INST_REMOVAL",
    [0x10] = "TAG",
    [0x11] = "STATS",
    [0x12] = "HASH",
    [0x13] = "ATOMIC",
    [0x14] = "STREAM_DATA_INFO",
    [0x16] = "SCHEMA_DATA",
}

local TIMESTAMP_INNER_OFFSETS = { 6, 10, 14, 18 }

local function packetName(packetId)
    return PACKET_NAMES[packetId] or string.format("UNKNOWN_0x%02X", packetId)
end

local function timestampInnerPacket(bytes)
    for _, index in ipairs(TIMESTAMP_INNER_OFFSETS) do
        if bytes[index] == 0x85 or bytes[index] == 0xA1 then
            return bytes[index], index
        end
    end

    for _, index in ipairs(TIMESTAMP_INNER_OFFSETS) do
        local candidate = bytes[index]
        if candidate ~= nil and PACKET_NAMES[candidate] ~= nil then
            return candidate, index
        end
    end

    return nil, nil
end

local function classifyPacketBytes(packetId, bytes)
    local protocolId = packetId
    local innerId = nil
    local innerOffset = nil

    if packetId == 0x1B then
        innerId, innerOffset = timestampInnerPacket(bytes)
        protocolId = innerId or packetId
    end

    local subId = nil
    if protocolId == 0x83 then
        local subIndex = innerOffset and (innerOffset + 1) or 2
        subId = bytes[subIndex]
    end

    local name = packetName(packetId)
    if innerId then
        name = name .. " > " .. packetName(innerId)
    end

    local subName = subId and DATA_SUBPACKET_NAMES[subId] or nil
    if subName then
        name = name .. " / " .. subName
    end

    local description = PACKET_DESCRIPTIONS[protocolId] or PACKET_DESCRIPTIONS[packetId] or "Unmapped Roblox RakNet packet"
    if subId then
        local subDescription = PACKET_DESCRIPTIONS[string.format("data:%02X", subId)]
        if subDescription then
            description = description .. " · " .. subDescription
        end
    end

    return {
        name = name,
        description = description,
        innerId = innerId,
        innerOffset = innerOffset,
        subId = subId,
        subName = subName,
        physics = packetId == 0x85 or packetId == 0xA1 or innerId == 0x85 or innerId == 0xA1,
    }
end

local packets = Extras.ring(Extras.maxPackets)
local filteredPackets = Extras.ring(Extras.maxPackets)
local selectedPacket = nil
local selectedViewOriginal = false
local captureEnabled = true
local directionMode = "both"
local sequence = 0
local captureStarted = os.clock()
local filterDirty = true
local listDirty = true
local detailsDirty = true
local rulesDirty = true
local statsDirty = true
local lastRuntimeError = nil
local hooksLive = false
local repeater = {
    running = false,
    generation = 0,
    dirty = true,
    state = "idle",
    source = nil,
    snapshot = nil,
    attempted = 0,
    queued = 0,
    failed = 0,
    target = nil,
    delayMs = 250,
    startedAt = 0,
    lastAttemptAt = nil,
    nextAttemptAt = nil,
    gapTotalMs = 0,
    gapSamples = 0,
    lastGapMs = nil,
    lastError = nil,
    lastRefresh = 0,
}

local stats = {
    observed = 0,
    captured = 0,
    inbound = 0,
    outbound = 0,
    bytes = 0,
    blocked = 0,
    modified = 0,
    errors = 0,
    byId = {},
    rateBuckets = {},
    byteBuckets = {},
    lastBucket = nil,
}

local rules
if LIVE_STATE and type(LIVE_STATE.RakNetSpyBetaRules) == "table" then
    rules = LIVE_STATE.RakNetSpyBetaRules
elseif LIVE_STATE and type(LIVE_STATE.RakNetScopeRules) == "table" then
    rules = LIVE_STATE.RakNetScopeRules
    LIVE_STATE.RakNetSpyBetaRules = rules
    LIVE_STATE.RakNetScopeRules = nil
else
    rules = {}
    if LIVE_STATE then
        LIVE_STATE.RakNetSpyBetaRules = rules
    end
end

local nextRuleId = 0
for _, rule in ipairs(rules) do
    nextRuleId = math.max(nextRuleId, tonumber(rule.id) or 0)
    rule.hits = rule.hits or 0
    if rule.enabled == nil then
        rule.enabled = true
    end
end

-- Ring retention accounts for final and original payloads, not Lua heap overhead.
function Extras.evict()
    local old = packets:shift()
    if not old then return end
    Extras.retainedBytes = Extras.retainedBytes - (old.retainedCost or 0)
    Extras.evicted = Extras.evicted + 1
    if selectedPacket == old then selectedPacket = nil; detailsDirty = true end
    local oldest = packets:get(1)
    while filteredPackets.count > 0 and (not oldest or filteredPackets:get(1).number < oldest.number) do
        filteredPackets:shift()
    end
    Extras.dirty = true
end

function Extras.retain(record)
    record.retainedCost = #record.bytes + (record.originalBytes and #record.originalBytes or 0)
    if record.retainedCost > Extras.maxBytes then
        Extras.dropped = Extras.dropped + 1
        Extras.dirty = true
        return false
    end
    while packets.count >= Extras.maxPackets or Extras.retainedBytes + record.retainedCost > Extras.maxBytes do
        Extras.evict()
    end
    packets:push(record)
    Extras.retainedBytes = Extras.retainedBytes + record.retainedCost
    return true
end

local function ruleMatches(rule, direction, packetId, bytes)
    if not rule.enabled then
        return false
    end

    if rule.direction ~= "both" and rule.direction ~= direction then
        return false
    end

    if rule.packetId ~= nil and rule.packetId ~= packetId then
        return false
    end

    if rule.contains and not containsSequence(bytes, rule.contains) then
        return false
    end

    return true
end

local function applyRules(direction, packet, originalId, originalBytes)
    local result = {
        blocked = false,
        modified = false,
        ruleId = nil,
        bytes = originalBytes,
    }

    if safeMember(packet, "_spyReadOnly") or not firstFunction(packet, { "Block", "block", "Ignore", "ignore", "SetData", "setData", "set_data" }) then return result end
    for _, rule in ipairs(rules) do
        if ruleMatches(rule, direction, originalId, originalBytes) then
            rule.hits = (rule.hits or 0) + 1
            result.ruleId = rule.id
            rulesDirty = true

            if rule.action == "block" then
                local methodOk, methodError = callPacketMethod(packet, { "Block", "block", "Ignore", "ignore" })
                if not methodOk then
                    error("rule #" .. tostring(rule.id) .. " could not block packet: " .. tostring(methodError), 0)
                end
                result.blocked = true
                stats.blocked = stats.blocked + 1
            elseif rule.action == "replace" and rule.replacement then
                local methodOk, methodError = callPacketMethod(packet, { "SetData", "setData", "set_data" }, rule.replacement)
                if not methodOk then
                    error("rule #" .. tostring(rule.id) .. " could not replace packet: " .. tostring(methodError), 0)
                end
                result.modified = true
                result.bytes = byteArrayFromPacket(packet)
                if #result.bytes == 0 and #rule.replacement > 0 then
                    result.bytes = cloneBytes(rule.replacement)
                end
                stats.modified = stats.modified + 1
            end

            break
        end
    end

    return result
end

-- Delay never yields inside a native packet callback and never replays inbound data as outgoing.
local Delay = {
    enabled = false, milliseconds = 200, maxPending = 2048, maxBytes = 8 * 1024 * 1024,
    pending = Extras.ring(2048), pendingBytes = 0, lastDue = 0,
    released = 0, outReleased = 0, bypassed = 0, overflow = 0, errors = 0,
    tokens = {}, tokenCount = 0, samples = Extras.ring(128), dirty = true,
    generation = 0, lastError = nil,
    -- Only the Real table-packet send contract and asynchronous re-entry have been verified.
    canDeliver = RAKNET.deliveryReplay and RAKNET.routes.out ~= nil,
}
Extras.delay = Delay

function Delay.toString(bytes)
    local parts = table.create(#bytes)
    for i = 1, #bytes do parts[i] = string.char(bytes[i]) end
    return table.concat(parts)
end

function Delay.key(data, priority, reliability, channel)
    return tostring(priority) .. ":" .. tostring(reliability) .. ":" .. tostring(channel) .. ":" .. data
end

function Delay.addToken(record, data)
    local key = Delay.key(data, record.priority, record.reliability, record.orderingChannel)
    local token = { expires = os.clock() + 2, record = record }
    local bucket = Delay.tokens[key]
    if not bucket then bucket = {}; Delay.tokens[key] = bucket end
    if bucket.tail then bucket.tail.next = token else bucket.head = token end
    bucket.tail = token
    Delay.tokenCount = Delay.tokenCount + 1
    return key, token
end

function Delay.pruneTokens(now)
    for key, bucket in pairs(Delay.tokens) do
        while bucket.head and (bucket.head.expires <= now or bucket.head.cancelled) do
            bucket.head = bucket.head.next
            Delay.tokenCount = Delay.tokenCount - 1
        end
        if not bucket.head then Delay.tokens[key] = nil end
    end
end

function Delay.consumeReplay(packet)
    if Delay.tokenCount == 0 then return false end
    Delay.pruneTokens(os.clock())
    local data = readPacketField(packet, { "AsString", "asString" }, nil)
    if type(data) ~= "string" then data = Delay.toString(byteArrayFromPacket(packet)) end
    local key = Delay.key(data,
        readPacketField(packet, { "Priority", "priority" }, 0, true),
        readPacketField(packet, { "Reliability", "reliability" }, 0, true),
        readPacketField(packet, { "OrderingChannel", "orderingChannel" }, 0, true))
    local bucket = Delay.tokens[key]
    if not bucket or not bucket.head then return false end
    local token = bucket.head
    bucket.head = token.next
    if not bucket.head then Delay.tokens[key] = nil end
    Delay.tokenCount = Delay.tokenCount - 1
    Delay.bypassed = Delay.bypassed + 1
    local record = token.record
    record.reobservedAt = os.clock() - captureStarted
    -- Packet API has no origin tag. Byte-identical concurrent packets are indistinguishable;
    -- this ticket consumes one matching payload/priority/reliability/channel, never a wildcard.
    return true
end

function Delay.publish(record)
    if record.captureWanted and record.captureGeneration == Delay.generation then
        if Extras.retain(record) then stats.captured = stats.captured + 1 end
        filterDirty, listDirty = true, true
    end
end

function Delay.release(entry, reason)
    local record, now = entry.record, os.clock()
    record.displayedAt = now - captureStarted
    record.actualDelayMs = math.max(0, (now - entry.arrivedAt) * 1000)
    record.releaseReason = reason or "due"
    if entry.delivery then
        local _, token = Delay.addToken(record, entry.data)
        local ok, err = pcall(function()
            -- Do not use the adapter's dot/colon retry: an ambiguous send error must not duplicate a packet.
            RAKNET:sendPacket({ Data = entry.data, Priority = record.priority,
                Reliability = record.reliability, OrderingChannel = record.orderingChannel,
                SystemIdentifier = record.systemIdentifier, Broadcast = record.broadcast,
                ForceReceiptNumber = record.forceReceiptNumber })
        end)
        record.deliveryState = ok and "outgoing-requeued" or "send-error"
        if ok then Delay.outReleased = Delay.outReleased + 1
        else
            token.cancelled = true
            Delay.errors = Delay.errors + 1
            Delay.lastError = tostring(err)
            Delay.enabled = false
            -- No blind retry: the executor may already have queued an errored send.
        end
    end
    Delay.released = Delay.released + 1
    Delay.samples:push({ number = record.number, direction = record.direction,
        requestedMs = record.requestedDelayMs, actualMs = record.actualDelayMs,
        delivery = entry.delivery, state = record.deliveryState, reason = record.releaseReason })
    Delay.publish(record)
    Delay.dirty = true
end

function Delay.pump(now, force, reason)
    Delay.pruneTokens(now)
    local processed = 0
    while Delay.pending.count > 0 do
        local entry = Delay.pending:get(1)
        if not force and Delay.enabled and (entry.dueAt > now or processed >= 128) then break end
        Delay.pending:shift()
        Delay.pendingBytes = Delay.pendingBytes - entry.cost
        Delay.release(entry, reason or (Delay.enabled and "due" or "disabled"))
        processed = processed + 1
    end
    if Delay.pending.count == 0 then Delay.lastDue = 0 end
end

function Delay.configure(enabled, milliseconds)
    if not enabled then
        Delay.enabled = false
        Delay.pump(os.clock(), true, "disabled")
        Delay.dirty = true
        return true
    end
    local value = parseNumber(milliseconds)
    if not value or value < 0 or value > 5000 or value % 1 ~= 0 then
        return false, "delay must be a whole number from 0 to 5000 ms"
    end
    Delay.milliseconds, Delay.enabled = value, true
    Delay.dirty = true
    return true
end

function Delay.schedule(record, packet, now)
    record.captureWanted = captureEnabled
    record.captureGeneration = Delay.generation
    record.requestedDelayMs = Delay.enabled and Delay.milliseconds or 0
    record.deliveryState = record.blocked and "blocked-by-rule" or "unchanged"
    if not Delay.enabled or Delay.milliseconds == 0 then Delay.publish(record); return end
    local cost = #record.bytes + (record.originalBytes and #record.originalBytes or 0)
    if Delay.pending.count >= Delay.maxPending or Delay.pendingBytes + cost > Delay.maxBytes then
        Delay.overflow = Delay.overflow + 1
        Delay.lastError = "delay queue limit reached; disabled and drained without adding this packet"
        Delay.configure(false)
        record.deliveryState = "overflow-pass-through"
        Delay.publish(record)
        return
    end
    local delivery = Delay.canDeliver and record.direction == "out" and not record.blocked
        and not safeMember(packet, "_spyReadOnly") and firstFunction(packet, { "Block", "block", "Ignore", "ignore" }) ~= nil
    -- Prepare every fallible conversion before blocking a native packet.
    local data = delivery and Delay.toString(record.bytes) or nil
    if delivery then
        local ok, err = callPacketMethod(packet, { "Block", "block", "Ignore", "ignore" })
        if not ok then
            Delay.errors = Delay.errors + 1
            Delay.lastError = "packet block failed: " .. tostring(err)
            Delay.configure(false)
            record.deliveryState = "block-error-pass-through"
            Delay.publish(record)
            return
        end
        record.deliveryState = "outgoing-held"
    elseif not record.blocked then
        record.deliveryState = record.direction == "in" and "incoming-display-only" or "display-only"
    end
    local dueAt = math.max(now + Delay.milliseconds / 1000, Delay.lastDue)
    Delay.lastDue = dueAt
    record.scheduledAt = dueAt - captureStarted
    Delay.pending:push({ record = record, arrivedAt = now, dueAt = dueAt, cost = cost, delivery = delivery, data = data })
    Delay.pendingBytes = Delay.pendingBytes + cost
    Delay.dirty = true
end

function Delay.snapshot()
    local samples = {}
    for i = 1, Delay.samples.count do samples[i] = Delay.samples:get(i) end
    return { enabled = Delay.enabled, milliseconds = Delay.milliseconds, canDeliver = Delay.canDeliver,
        incomingDelivery = "unchanged; display-only", pending = Delay.pending.count,
        pendingBytes = Delay.pendingBytes, released = Delay.released, outReleased = Delay.outReleased,
        replayBypassed = Delay.bypassed, replayTickets = Delay.tokenCount, overflow = Delay.overflow,
        errors = Delay.errors, lastError = Delay.lastError, samples = samples,
        observed = stats.observed, captured = stats.captured, retained = packets.count }
end

-- Passive triage, not an exploit verifier. Never sends, blocks, changes, or decodes executable data.
local Scanner = {
    enabled = true, queue = Extras.ring(256), findings = Extras.ring(200), byKey = {},
    prefixLimit = 4096, observed = 0, scanned = 0, inbound = 0, outbound = 0,
    dropped = 0, truncated = 0, evicted = 0, errors = 0, revision = 0,
    serial = 0, selected = nil, lastRefresh = 0, renderedRevision = -1,
    scope = "Passive byte-pattern heuristics; no confirmed vulnerabilities. No findings does not establish security.",
}
Extras.scanner = Scanner
function Scanner.observe(direction, id, bytes, now, observation)
    if not Scanner.enabled then return end
    Scanner.observed = Scanner.observed + 1
    local prefix = table.create(math.min(#bytes, Scanner.prefixLimit))
    for i = 1, math.min(#bytes, Scanner.prefixLimit) do prefix[i] = string.char(bytes[i]) end
    if #bytes > Scanner.prefixLimit then Scanner.truncated = Scanner.truncated + 1 end
    if Scanner.queue:push({ direction = direction, id = id, size = #bytes, text = table.concat(prefix), at = now - captureStarted, observation = observation }) then
        Scanner.dropped = Scanner.dropped + 1
    end
end
function Scanner.add(item, rule, severity, confidence, title, evidence, explanation, recommendation)
    local key = item.direction .. ":" .. tostring(item.id) .. ":" .. rule
    local finding = Scanner.byKey[key]
    if finding then
        finding.count = finding.count + 1
        finding.lastSeen, finding.lastObservation = item.at, item.observation
    else
        Scanner.serial = Scanner.serial + 1
        finding = { key = key, number = Scanner.serial, rule = rule, severity = severity, confidence = confidence,
            title = title, evidence = evidence, explanation = explanation, recommendation = recommendation,
            direction = item.direction, packetId = item.id, count = 1, firstSeen = item.at, lastSeen = item.at,
            firstObservation = item.observation, lastObservation = item.observation,
            validation = "Unverified heuristic; application/server review required" }
        local evicted = Scanner.findings:push(finding)
        if evicted then Scanner.byKey[evicted.key] = nil; Scanner.evicted = Scanner.evicted + 1 end
        Scanner.byKey[key] = finding
    end
    Scanner.revision = Scanner.revision + 1
end
function Scanner.analyze(item)
    local text = item.text:lower()
    -- Evidence contains only constant markers and offsets. Never retain credential values or raw prefixes in findings.
    for _, key in ipairs({ "password", "passwd", "access_token", "refresh_token", "api_key", "secret" }) do
        local start = text:find("%f[%w_]" .. key .. "%f[^%w_][\"']?%s*[:=]%s*[\"']?[^%s\"',}%z]", 1)
        if start then
            Scanner.add(item, "credential-field", "REVIEW", "medium", "Potential credential field in payload",
                key .. "=<redacted>; byte offset " .. (start - 1),
                "A credential-like key has a nonempty value in the inspected payload prefix. This can be an intentional field or test data; observation here does not prove unencrypted wire transport.",
                "Check whether this field is necessary, avoid durable secrets in logs, and validate transport/session handling at the application and server.")
            break
        end
    end
    local bearer = text:find("authorization%s*:%s*bearer%s+[%w%._%-]+")
    local private = text:find("-----begin private key-----", 1, true) or text:find("-----begin rsa private key-----", 1, true)
    if bearer or private then
        Scanner.add(item, "sensitive-marker", "REVIEW", "high", "Sensitive-material marker observed",
            (bearer and "Authorization: Bearer <redacted>" or "Private-key header; content redacted") .. "; byte offset " .. ((bearer or private) - 1),
            "A recognizable sensitive-material marker exists. High confidence describes the marker match, not a confirmed vulnerability or usable credential.",
            "Verify whether this is sample data. If genuine, review collection/storage and session-secret handling; do not export raw credentials.")
    end
    local http = text:find("http://", 1, true)
    if http then
        Scanner.add(item, "http-reference", "INFO", "high", "HTTP URL string observed", "http://<redacted>; byte offset " .. (http - 1),
            "This is a URL string, not evidence that the connection uses HTTP or that the endpoint is contacted.",
            "Review how the application uses the URL and whether a transport upgrade is appropriate.")
    end
    for _, marker in ipairs({ "<script", "../", "..\\", "union select" }) do
        local offset = text:find(marker, 1, true)
        if offset then
            Scanner.add(item, "input-marker", "INFO", "low", "Input-validation review marker",
                "Marker " .. marker .. "; byte offset " .. (offset - 1) .. "; surrounding content omitted",
                "A text pattern resembles markup, path traversal, or query syntax. Ordinary strings can match; no parsing sink or injection vulnerability has been established.",
                "Trace the field to its server-side consumer and inspect context-appropriate validation. The scanner does not send test inputs.")
            break
        end
    end
    if item.size >= 65536 then
        Scanner.add(item, "large-payload", "INFO", "high", "Large payload: resource-limit review", "Payload size " .. item.size .. " bytes; only first 4096 inspected",
            "A payload is at least 64 KiB. Valid applications may require this; size alone is not a denial-of-service flaw.",
            "Review bounded allocation, message-size limits, and server-side handling for this packet type.")
    end
end
function Scanner.pump()
    local started = os.clock()
    for _ = 1, 12 do
        if Scanner.queue.count == 0 or os.clock() - started >= 0.002 then break end
        local item = Scanner.queue:shift()
        local ok = pcall(Scanner.analyze, item)
        if not ok then Scanner.errors = Scanner.errors + 1 end
        Scanner.scanned = Scanner.scanned + 1
        if item.direction == "in" then Scanner.inbound = Scanner.inbound + 1 else Scanner.outbound = Scanner.outbound + 1 end
        -- item.text is released after this iteration, never stored in reports.
    end
end
function Scanner.setEnabled(enabled)
    Scanner.enabled = enabled == true
    if not Scanner.enabled then Scanner.dropped = Scanner.dropped + Scanner.queue.count; Scanner.queue:clear() end
    Scanner.revision = Scanner.revision + 1
end
function Scanner.clear()
    Scanner.queue:clear(); Scanner.findings:clear(); table.clear(Scanner.byKey)
    Scanner.observed, Scanner.scanned, Scanner.inbound, Scanner.outbound = 0, 0, 0, 0
    Scanner.dropped, Scanner.truncated, Scanner.evicted, Scanner.errors, Scanner.selected = 0, 0, 0, 0, nil
    Scanner.revision = Scanner.revision + 1
end
function Scanner.snapshot()
    local findings = {}
    for i = 1, Scanner.findings.count do findings[i] = table.clone(Scanner.findings:get(i)) end
    return { version = Extras.version, scope = Scanner.scope, enabled = Scanner.enabled, scanned = Scanner.scanned,
        observed = Scanner.observed, inbound = Scanner.inbound, outbound = Scanner.outbound, queued = Scanner.queue.count,
        dropped = Scanner.dropped, truncated = Scanner.truncated, evicted = Scanner.evicted, errors = Scanner.errors,
        limits = { prefixBytes = Scanner.prefixLimit, queuedPackets = 256, findings = 200, perFrame = 12, budgetMs = 2 },
        api = { label = RAKNET.label, out = RAKNET.attached.out == true, incoming = RAKNET.attached["in"] == true,
            send = RAKNET.canSend, signature = RAKNET.sendSignature, readOnlyPackets = Compat.readOnlyPackets,
            diagnostics = table.clone(Compat.diagnostics) }, findings = findings }
end

local function capturePacket(direction, packet)
    if not alive then
        return
    end

    local ok, errorMessage = pcall(function()
        if direction == "out" and Delay.consumeReplay(packet) then return end
        local now = os.clock()
        local originalBytes = byteArrayFromPacket(packet)
        local originalId = readPacketField(packet, { "ID", "PacketId", "PacketID", "Id", "id" }, nil, true)
            or (originalBytes[1] or 0)
        if type(originalId) ~= "number" or originalId ~= originalId or originalId < 0 or originalId > 255 or originalId % 1 ~= 0 then originalId = originalBytes[1] or 0 end
        local originalSize = #originalBytes -- payload bytes actually available; do not trust arbitrary callback metadata

        stats.observed = stats.observed + 1
        stats.bytes = stats.bytes + originalSize
        stats[direction == "in" and "inbound" or "outbound"] = stats[direction == "in" and "inbound" or "outbound"] + 1

        local idStats = stats.byId[originalId]
        if not idStats then
            idStats = { total = 0, inbound = 0, outbound = 0, bytes = 0 }
            stats.byId[originalId] = idStats
        end
        idStats.total = idStats.total + 1
        idStats.bytes = idStats.bytes + originalSize
        idStats[direction == "in" and "inbound" or "outbound"] = idStats[direction == "in" and "inbound" or "outbound"] + 1

        local second = math.floor(now)
        stats.rateBuckets[second] = (stats.rateBuckets[second] or 0) + 1
        stats.byteBuckets[second] = (stats.byteBuckets[second] or 0) + originalSize
        if stats.lastBucket ~= second then
            stats.lastBucket = second
            for bucket in pairs(stats.rateBuckets) do
                if bucket < second - 60 then stats.rateBuckets[bucket] = nil; stats.byteBuckets[bucket] = nil end
            end
        end

        Scanner.observe(direction, originalId, originalBytes, now, stats.observed)
        local interception = applyRules(direction, packet, originalId, originalBytes)

        if captureEnabled or (Delay.enabled and direction == "out") then
            sequence = sequence + 1

            local finalId = interception.modified and (interception.bytes[1] or 0) or originalId
            local classification = classifyPacketBytes(finalId, interception.bytes)
            local originalClassification = classifyPacketBytes(originalId, originalBytes)

            local record = {
                number = sequence,
                timestamp = now - captureStarted,
                direction = direction,
                id = finalId,
                originalId = originalId,
                size = #interception.bytes,
                originalSize = originalSize,
                priority = readPacketField(packet, { "Priority", "priority" }, 0, true),
                reliability = readPacketField(packet, { "Reliability", "reliability" }, 0, true),
                orderingChannel = readPacketField(packet, { "OrderingChannel", "orderingChannel", "ordering_channel" }, 0, true),
                systemIdentifier = tostring(readPacketField(packet, { "SystemIdentifier", "systemIdentifier", "Peer", "peer" }, "")),
                broadcast = readPacketField(packet, { "Broadcast", "broadcast" }, false) == true,
                forceReceiptNumber = readPacketField(packet, { "ForceReceiptNumber", "forceReceiptNumber" }, 0, true),
                bytes = interception.bytes,
                originalBytes = interception.modified and originalBytes or nil,
                blocked = interception.blocked,
                modified = interception.modified,
                ruleId = interception.ruleId,
                name = classification.name,
                description = classification.description,
                innerId = classification.innerId,
                innerOffset = classification.innerOffset,
                subId = classification.subId,
                subName = classification.subName,
                physics = classification.physics or originalClassification.physics,
                originalName = originalClassification.name,
                api = RAKNET.globalName,
            }

            Delay.schedule(record, packet, now)

            filterDirty = true
            listDirty = true
        end

        statsDirty = true
    end)

    if not ok then
        stats.errors = stats.errors + 1
        lastRuntimeError = tostring(errorMessage)
        statsDirty = true
    end
end

local function onSend(packet, metadata)
    capturePacket("out", Compat.normalize(packet, metadata))
end

local function onReceive(packet, metadata)
    capturePacket("in", Compat.normalize(packet, metadata))
end

screenGui = create("ScreenGui", {
    Name = "RakNetSpyBeta", DisplayOrder = 2147483000, IgnoreGuiInset = true,
    ResetOnSpawn = false, ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
})
local uiParent = Compat.parentGui(screenGui)
if not uiParent then
    screenGui:Destroy()
    Compat.popup("Packet API detected, but no writable GUI parent was available.")
    return
end

local camera = workspace.CurrentCamera
local viewport = camera and camera.ViewportSize or Vector2.new(1280, 720)
local initialWidth = math.clamp(viewport.X - 80, 860, 1280)
local initialHeight = math.clamp(viewport.Y - 70, 700, 760)

local shell = create("Frame", {
    Name = "Shell",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(math.floor((viewport.X - initialWidth) / 2), math.floor((viewport.Y - initialHeight) / 2)),
    Size = UDim2.fromOffset(initialWidth, initialHeight),
    Parent = screenGui,
})

local shadow = create("Frame", {
    Name = "Shadow",
    BackgroundColor3 = Color3.new(0, 0, 0),
    BackgroundTransparency = 0.45,
    Position = UDim2.fromOffset(7, 9),
    Size = UDim2.fromScale(1, 1),
    ZIndex = 0,
    Parent = shell,
})
addCorner(shadow, 10)

local window = create("Frame", {
    Name = "Window",
    BackgroundColor3 = COLORS.Window,
    BorderSizePixel = 0,
    ClipsDescendants = true,
    Size = UDim2.fromScale(1, 1),
    ZIndex = 1,
    Parent = shell,
})
addCorner(window, 9)
addStroke(window, COLORS.Border, 1, 0)

local topBar = create("Frame", {
    Name = "TopBar",
    Active = true,
    BackgroundColor3 = COLORS.Panel,
    BorderSizePixel = 0,
    Size = UDim2.new(1, 0, 0, 46),
    ZIndex = 5,
    Parent = window,
})

create("Frame", {
    BackgroundColor3 = COLORS.BorderSoft,
    BorderSizePixel = 0,
    Position = UDim2.new(0, 0, 1, -1),
    Size = UDim2.new(1, 0, 0, 1),
    ZIndex = 6,
    Parent = topBar,
})

local logo = create("Frame", {
    BackgroundColor3 = COLORS.CyanDark,
    BorderSizePixel = 0,
    Position = UDim2.fromOffset(12, 11),
    Size = UDim2.fromOffset(24, 24),
    ZIndex = 7,
    Parent = topBar,
})
addCorner(logo, 6)
addStroke(logo, COLORS.Cyan, 1, 0.45)

for index, width in ipairs({ 12, 16, 9 }) do
    create("Frame", {
        BackgroundColor3 = COLORS.Cyan,
        BorderSizePixel = 0,
        Position = UDim2.fromOffset(4, 5 + (index - 1) * 5),
        Size = UDim2.fromOffset(width, 2),
        ZIndex = 8,
        Parent = logo,
    })
end

makeLabel(topBar, "RAKNET SPY 3.3", UDim2.fromOffset(46, 5), UDim2.fromOffset(175, 22), {
    Font = FONT_BOLD,
    TextSize = 14,
    Color = COLORS.Text,
    ZIndex = 7,
})

makeLabel(topBar, "packet inspector · " .. RAKNET.globalName, UDim2.fromOffset(46, 24), UDim2.fromOffset(190, 16), {
    TextSize = 10,
    Color = COLORS.TextDim,
    ZIndex = 7,
})

local hookStatusPill = create("Frame", {
    BackgroundColor3 = COLORS.GreenDark,
    BorderSizePixel = 0,
    Position = UDim2.fromOffset(230, 12),
    Size = UDim2.fromOffset(102, 22),
    ZIndex = 7,
    Parent = topBar,
})
addCorner(hookStatusPill, 11)

local hookStatusDot = create("Frame", {
    BackgroundColor3 = COLORS.Green,
    BorderSizePixel = 0,
    Position = UDim2.fromOffset(9, 8),
    Size = UDim2.fromOffset(6, 6),
    ZIndex = 8,
    Parent = hookStatusPill,
})
addCorner(hookStatusDot, 3)

local hookStatusText = makeLabel(hookStatusPill, "HOOKS LIVE", UDim2.fromOffset(21, 0), UDim2.new(1, -24, 1, 0), {
    Font = FONT_BOLD,
    TextSize = 9,
    Color = COLORS.Green,
    ZIndex = 8,
})

local minimizeButton = makeButton(topBar, "—", UDim2.new(1, -82, 0, 9), UDim2.fromOffset(32, 28), {
    Name = "MinimizeButton",
    Background = COLORS.Panel,
    Hover = COLORS.Hover,
    BorderTransparency = 1,
    TextSize = 15,
    ZIndex = 7,
})

local closeButton = makeButton(topBar, "×", UDim2.new(1, -43, 0, 9), UDim2.fromOffset(32, 28), {
    Name = "CloseButton",
    Background = COLORS.Panel,
    Hover = COLORS.RedDark,
    BorderTransparency = 1,
    Color = COLORS.TextDim,
    TextSize = 18,
    ZIndex = 7,
})

local toolbar = create("Frame", {
    Name = "Toolbar",
    BackgroundColor3 = COLORS.Window,
    BorderSizePixel = 0,
    Position = UDim2.fromOffset(0, 46),
    Size = UDim2.new(1, 0, 0, 50),
    ZIndex = 4,
    Parent = window,
})

create("Frame", {
    BackgroundColor3 = COLORS.BorderSoft,
    BorderSizePixel = 0,
    Position = UDim2.new(0, 0, 1, -1),
    Size = UDim2.new(1, 0, 0, 1),
    ZIndex = 5,
    Parent = toolbar,
})

local captureButton = makeButton(toolbar, "●  CAPTURING", UDim2.fromOffset(12, 8), UDim2.fromOffset(104, 34), {
    Name = "CaptureButton",
    Background = COLORS.GreenDark,
    Hover = Color3.fromRGB(29, 111, 79),
    Border = Color3.fromRGB(38, 126, 91),
    Color = COLORS.Green,
    TextSize = 10,
    ZIndex = 5,
})

local clearButton = makeButton(toolbar, "CLEAR", UDim2.fromOffset(124, 8), UDim2.fromOffset(70, 34), {
    Name = "ClearButton",
    TextSize = 10,
    ZIndex = 5,
})

local exportButton = makeButton(toolbar, "EXPORT", UDim2.fromOffset(202, 8), UDim2.fromOffset(76, 34), {
    Name = "ExportButton",
    TextSize = 10,
    ZIndex = 5,
})

local physicsFilterButton = makeButton(toolbar, "PHYSICS", UDim2.fromOffset(286, 8), UDim2.fromOffset(90, 34), {
    Name = "PhysicsFilterButton",
    Background = COLORS.PanelAlt,
    Hover = COLORS.Hover,
    Border = COLORS.BorderSoft,
    Color = COLORS.TextDim,
    TextSize = 9,
    ZIndex = 5,
})

local filterBox = makeInput(toolbar, "filter · physics · name:data · sub:prop · id:0x83 · size>64", UDim2.fromOffset(384, 8), UDim2.new(1, -524, 0, 34), {
    Name = "DisplayFilter",
    Font = FONT_MONO,
    TextSize = 11,
    ZIndex = 5,
})

local directionButton = makeButton(toolbar, "DIR: BOTH", UDim2.new(1, -132, 0, 8), UDim2.fromOffset(120, 34), {
    Name = "DirectionButton",
    Background = COLORS.CyanDark,
    Hover = Color3.fromRGB(30, 111, 143),
    Border = Color3.fromRGB(36, 119, 151),
    Color = COLORS.Cyan,
    TextSize = 10,
    ZIndex = 5,
})

local content = create("Frame", {
    Name = "Content",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(10, 152),
    Size = UDim2.new(1, -20, 1, -186),
    ZIndex = 2,
    Parent = window,
})

local leftPanel = create("Frame", {
    Name = "PacketTable",
    BackgroundColor3 = COLORS.Panel,
    BorderSizePixel = 0,
    Size = UDim2.new(0.61, -5, 1, 0),
    ZIndex = 2,
    Parent = content,
})
addCorner(leftPanel, 7)
addStroke(leftPanel, COLORS.BorderSoft, 1, 0)

local rightPanel = create("Frame", {
    Name = "Inspector",
    BackgroundColor3 = COLORS.Panel,
    BorderSizePixel = 0,
    Position = UDim2.new(0.61, 5, 0, 0),
    Size = UDim2.new(0.39, -5, 1, 0),
    ZIndex = 2,
    Parent = content,
})
addCorner(rightPanel, 7)
addStroke(rightPanel, COLORS.BorderSoft, 1, 0)

local packetHeader = create("Frame", {
    BackgroundColor3 = COLORS.PanelAlt,
    BorderSizePixel = 0,
    Size = UDim2.new(1, 0, 0, 30),
    ZIndex = 3,
    Parent = leftPanel,
})

local headerColumns = {
    { "NO.", 0, 52 },
    { "TIME", 52, 74 },
    { "DIR", 126, 54 },
    { "ID", 180, 62 },
    { "LEN", 242, 54 },
    { "REL", 296, 82 },
}

for _, column in ipairs(headerColumns) do
    makeLabel(packetHeader, column[1], UDim2.fromOffset(column[2] + 8, 0), UDim2.fromOffset(column[3] - 8, 30), {
        Font = FONT_BOLD,
        TextSize = 9,
        Color = COLORS.TextDim,
        ZIndex = 4,
    })
end

makeLabel(packetHeader, "TYPE / PAYLOAD PREVIEW", UDim2.fromOffset(386, 0), UDim2.new(1, -394, 0, 30), {
    Font = FONT_BOLD,
    TextSize = 9,
    Color = COLORS.TextDim,
    ZIndex = 4,
})

create("Frame", {
    BackgroundColor3 = COLORS.BorderSoft,
    BorderSizePixel = 0,
    Position = UDim2.new(0, 0, 1, -1),
    Size = UDim2.new(1, 0, 0, 1),
    ZIndex = 4,
    Parent = packetHeader,
})

local packetList = create("ScrollingFrame", {
    Name = "Packets",
    Active = true,
    BackgroundTransparency = 1,
    BorderSizePixel = 0,
    CanvasSize = UDim2.fromOffset(0, 0),
    Position = UDim2.fromOffset(0, 30),
    ScrollBarImageColor3 = COLORS.TextFaint,
    ScrollBarThickness = 4,
    ScrollingDirection = Enum.ScrollingDirection.Y,
    Size = UDim2.new(1, 0, 1, -30),
    ZIndex = 3,
    Parent = leftPanel,
})

local rowPool = {}

local function createPacketRow(slot)
    local row = create("TextButton", {
        Name = "PacketRow" .. tostring(slot),
        AutoButtonColor = false,
        BackgroundColor3 = COLORS.Panel,
        BackgroundTransparency = slot % 2 == 0 and 0 or 0.2,
        BorderSizePixel = 0,
        Size = UDim2.new(1, -4, 0, ROW_HEIGHT),
        Text = "",
        Visible = false,
        ZIndex = 3,
        Parent = packetList,
    })

    local selectionBar = create("Frame", {
        BackgroundColor3 = COLORS.Cyan,
        BorderSizePixel = 0,
        Size = UDim2.fromOffset(2, ROW_HEIGHT),
        Visible = false,
        ZIndex = 5,
        Parent = row,
    })

    local numberLabel = makeLabel(row, "", UDim2.fromOffset(8, 0), UDim2.fromOffset(44, ROW_HEIGHT), {
        Font = FONT_MONO,
        TextSize = 10,
        Color = COLORS.TextDim,
        ZIndex = 4,
    })

    local timeLabel = makeLabel(row, "", UDim2.fromOffset(52, 0), UDim2.fromOffset(74, ROW_HEIGHT), {
        Font = FONT_MONO,
        TextSize = 10,
        Color = COLORS.TextDim,
        ZIndex = 4,
    })

    local directionLabel = makeLabel(row, "", UDim2.fromOffset(134, 0), UDim2.fromOffset(42, ROW_HEIGHT), {
        Font = FONT_BOLD,
        TextSize = 9,
        ZIndex = 4,
    })

    local idLabel = makeLabel(row, "", UDim2.fromOffset(188, 0), UDim2.fromOffset(52, ROW_HEIGHT), {
        Font = FONT_MONO,
        TextSize = 10,
        Color = COLORS.Cyan,
        ZIndex = 4,
    })

    local sizeLabel = makeLabel(row, "", UDim2.fromOffset(250, 0), UDim2.fromOffset(44, ROW_HEIGHT), {
        Font = FONT_MONO,
        TextSize = 10,
        Color = COLORS.TextDim,
        ZIndex = 4,
    })

    local reliabilityLabel = makeLabel(row, "", UDim2.fromOffset(304, 0), UDim2.fromOffset(72, ROW_HEIGHT), {
        Font = FONT,
        TextSize = 9,
        Color = COLORS.TextDim,
        Truncate = Enum.TextTruncate.AtEnd,
        ZIndex = 4,
    })

    local previewLabel = makeLabel(row, "", UDim2.fromOffset(386, 0), UDim2.new(1, -394, 0, ROW_HEIGHT), {
        Font = FONT_MONO,
        TextSize = 10,
        Color = COLORS.TextDim,
        Truncate = Enum.TextTruncate.AtEnd,
        ZIndex = 4,
    })

    create("Frame", {
        BackgroundColor3 = COLORS.BorderSoft,
        BackgroundTransparency = 0.45,
        BorderSizePixel = 0,
        Position = UDim2.new(0, 0, 1, -1),
        Size = UDim2.new(1, 0, 0, 1),
        ZIndex = 4,
        Parent = row,
    })

    local entry = {
        row = row,
        selectionBar = selectionBar,
        number = numberLabel,
        time = timeLabel,
        direction = directionLabel,
        id = idLabel,
        size = sizeLabel,
        reliability = reliabilityLabel,
        preview = previewLabel,
        packet = nil,
        hovered = false,
    }

    bind(row.MouseEnter, function()
        entry.hovered = true
        if entry.packet and entry.packet ~= selectedPacket then
            row.BackgroundColor3 = COLORS.Hover
        end
    end)

    bind(row.MouseLeave, function()
        entry.hovered = false
        if entry.packet ~= selectedPacket then
            row.BackgroundColor3 = COLORS.Panel
        end
    end)

    bind(row.MouseButton1Click, function()
        if entry.packet then
            selectedPacket = entry.packet
            selectedViewOriginal = false
            detailsDirty = true
            Extras.dirty = true
            listDirty = true
            if not repeater.running and repeater.loadSelected then
                repeater:loadSelected(false, false)
            end
        end
    end)

    return entry
end

for slot = 1, ROW_POOL_SIZE do
    rowPool[slot] = createPacketRow(slot)
end

local tabBar = create("Frame", {
    BackgroundColor3 = COLORS.PanelAlt,
    BorderSizePixel = 0,
    Size = UDim2.new(1, 0, 0, 36),
    ZIndex = 3,
    Parent = rightPanel,
})

local detailsTabButton = makeButton(tabBar, "INSPECTOR", UDim2.new(0, 5, 0, 4), UDim2.new(1 / 4, -7, 0, 28), {
    Name = "InspectorTabButton",
    Background = COLORS.CyanDark,
    Hover = COLORS.CyanDark,
    BorderTransparency = 1,
    Color = COLORS.Cyan,
    TextSize = 9,
    ZIndex = 4,
})

local rulesTabButton = makeButton(tabBar, "INTERCEPT", UDim2.new(1 / 4, 2, 0, 4), UDim2.new(1 / 4, -7, 0, 28), {
    Name = "InterceptTabButton",
    Background = COLORS.PanelAlt,
    Hover = COLORS.Hover,
    BorderTransparency = 1,
    Color = COLORS.TextDim,
    TextSize = 9,
    ZIndex = 4,
})

repeater.tabButton = makeButton(tabBar, "REPEATER", UDim2.new(2 / 4, -1, 0, 4), UDim2.new(1 / 4, -7, 0, 28), {
    Name = "RepeaterTabButton",
    Background = COLORS.PanelAlt,
    Hover = COLORS.Hover,
    BorderTransparency = 1,
    Color = COLORS.TextDim,
    TextSize = 9,
    ZIndex = 4,
})

local statsTabButton = makeButton(tabBar, "STATISTICS", UDim2.new(3 / 4, -4, 0, 4), UDim2.new(1 / 4, -1, 0, 28), {
    Name = "StatisticsTabButton",
    Background = COLORS.PanelAlt,
    Hover = COLORS.Hover,
    BorderTransparency = 1,
    Color = COLORS.TextDim,
    TextSize = 9,
    ZIndex = 4,
})

local detailsBody = create("Frame", {
    Name = "Details",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(0, 36),
    Size = UDim2.new(1, 0, 1, -36),
    ZIndex = 3,
    Parent = rightPanel,
})

local rulesBody = create("Frame", {
    Name = "Rules",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(0, 36),
    Size = UDim2.new(1, 0, 1, -36),
    Visible = false,
    ZIndex = 3,
    Parent = rightPanel,
})

repeater.body = create("Frame", {
    Name = "Repeater",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(0, 36),
    Size = UDim2.new(1, 0, 1, -36),
    Visible = false,
    ZIndex = 3,
    Parent = rightPanel,
})

local statsBody = create("Frame", {
    Name = "Stats",
    BackgroundTransparency = 1,
    Position = UDim2.fromOffset(0, 36),
    Size = UDim2.new(1, 0, 1, -36),
    Visible = false,
    ZIndex = 3,
    Parent = rightPanel,
})

local metaCards = {}

local function makeMetaCard(index, title)
    local column = (index - 1) % 3
    local row = math.floor((index - 1) / 3)

    local card = create("Frame", {
        BackgroundColor3 = COLORS.PanelAlt,
        BorderSizePixel = 0,
        Position = UDim2.new(column / 3, 7 + column * 1, 0, 8 + row * 54),
        Size = UDim2.new(1 / 3, -9, 0, 46),
        ZIndex = 3,
        Parent = detailsBody,
    })
    addCorner(card, 5)
    addStroke(card, COLORS.BorderSoft, 1, 0.35)

    makeLabel(card, title, UDim2.fromOffset(7, 3), UDim2.new(1, -14, 0, 15), {
        Font = FONT_BOLD,
        TextSize = 8,
        Color = COLORS.TextFaint,
        ZIndex = 4,
    })

    local value = makeLabel(card, "—", UDim2.fromOffset(7, 17), UDim2.new(1, -14, 0, 25), {
        Font = FONT_MONO,
        TextSize = 11,
        Color = COLORS.Text,
        Truncate = Enum.TextTruncate.AtEnd,
        ZIndex = 4,
    })

    metaCards[index] = value
end

for index, title in ipairs({ "DIRECTION", "PACKET ID", "LENGTH", "PRIORITY", "RELIABILITY", "CHANNEL" }) do
    makeMetaCard(index, title)
end

local packetFlagsLabel = makeLabel(detailsBody, "SELECT A PACKET", UDim2.fromOffset(10, 117), UDim2.new(1, -130, 0, 24), {
    Name = "PacketFlags",
    Font = FONT_BOLD,
    TextSize = 9,
    Color = COLORS.TextFaint,
    ZIndex = 4,
})

local viewOriginalButton = makeButton(detailsBody, "VIEW: FINAL", UDim2.new(1, -110, 0, 116), UDim2.fromOffset(100, 25), {
    Name = "ViewOriginalButton",
    Background = COLORS.PanelAlt,
    Hover = COLORS.Hover,
    Border = COLORS.BorderSoft,
    Color = COLORS.TextDim,
    TextSize = 8,
    ZIndex = 4,
})
viewOriginalButton.Visible = false

local hexDumpBox = makeInput(detailsBody, "", UDim2.fromOffset(9, 146), UDim2.new(1, -18, 1, -286), {
    Name = "HexDump",
    Background = COLORS.Background,
    Font = FONT_MONO,
    MultiLine = true,
    TextSize = 10,
    XAlignment = Enum.TextXAlignment.Left,
    YAlignment = Enum.TextYAlignment.Top,
    TextWrapped = false,
    PaddingLeft = 8,
    PaddingRight = 8,
    PaddingTop = 7,
    PaddingBottom = 7,
    ZIndex = 4,
})
hexDumpBox.TextEditable = false
hexDumpBox.Text = "Select a packet from the capture table.\n\nThe viewer shows offsets, raw hexadecimal bytes, and printable ASCII."

makeLabel(detailsBody, "EDIT / SEND PAYLOAD", UDim2.new(0, 10, 1, -132), UDim2.new(1, -20, 0, 18), {
    Font = FONT_BOLD,
    TextSize = 8,
    Color = COLORS.TextFaint,
    ZIndex = 4,
})

local editHexBox = makeInput(detailsBody, "hex bytes · spaces, commas, 0xNN and \\xNN accepted", UDim2.new(0, 9, 1, -112), UDim2.new(1, -18, 0, 56), {
    Name = "EditPayload",
    Background = COLORS.Background,
    Font = FONT_MONO,
    MultiLine = true,
    TextSize = 10,
    XAlignment = Enum.TextXAlignment.Left,
    YAlignment = Enum.TextYAlignment.Top,
    TextWrapped = true,
    PaddingLeft = 8,
    PaddingRight = 8,
    PaddingTop = 6,
    PaddingBottom = 6,
    ZIndex = 4,
})

local copyButton = makeButton(detailsBody, "COPY HEX", UDim2.new(0, 9, 1, -46), UDim2.new(0.18, -6, 0, 35), {
    Name = "CopyHexButton",
    TextSize = 8,
    ZIndex = 4,
})

local replayButton = makeButton(detailsBody, "SEND", UDim2.new(0.18, 5, 1, -46), UDim2.new(0.16, -5, 0, 35), {
    Name = "ReplayButton",
    Background = COLORS.CyanDark,
    Hover = Color3.fromRGB(30, 111, 143),
    Border = Color3.fromRGB(36, 119, 151),
    Color = COLORS.Cyan,
    TextSize = 8,
    ZIndex = 4,
})

repeater.quickButton = makeButton(detailsBody, "REPEAT", UDim2.new(0.34, 5, 1, -46), UDim2.new(0.20, -5, 0, 35), {
    Name = "OpenRepeaterButton",
    Background = Color3.fromRGB(51, 39, 92),
    Hover = Color3.fromRGB(70, 52, 122),
    Border = Color3.fromRGB(92, 70, 151),
    Color = COLORS.Purple,
    TextSize = 8,
    ZIndex = 4,
})

local blockIdButton = makeButton(detailsBody, "BLOCK ID", UDim2.new(0.54, 5, 1, -46), UDim2.new(0.22, -5, 0, 35), {
    Name = "BlockIdButton",
    Background = COLORS.RedDark,
    Hover = Color3.fromRGB(128, 42, 54),
    Border = Color3.fromRGB(138, 48, 61),
    Color = COLORS.Red,
    TextSize = 8,
    ZIndex = 4,
})

local replaceIdButton = makeButton(detailsBody, "REPLACE ID", UDim2.new(0.76, 5, 1, -46), UDim2.new(0.24, -14, 0, 35), {
    Name = "ReplaceIdButton",
    Background = COLORS.AmberDark,
    Hover = Color3.fromRGB(126, 86, 28),
    Border = Color3.fromRGB(137, 94, 32),
    Color = COLORS.Amber,
    TextSize = 8,
    ZIndex = 4,
})

do
    local snapshotCard = create("Frame", {
        Name = "SnapshotCard",
        BackgroundColor3 = COLORS.PanelAlt,
        BorderSizePixel = 0,
        Position = UDim2.fromOffset(9, 10),
        Size = UDim2.new(1, -18, 0, 72),
        ZIndex = 3,
        Parent = repeater.body,
    })
    addCorner(snapshotCard, 6)
    addStroke(snapshotCard, COLORS.BorderSoft, 1, 0.25)

    makeLabel(snapshotCard, "PACKET SOURCE", UDim2.fromOffset(10, 5), UDim2.new(1, -142, 0, 16), {
        Font = FONT_BOLD,
        TextSize = 8,
        Color = COLORS.TextFaint,
        ZIndex = 4,
    })

    repeater.selectionLabel = makeLabel(snapshotCard, "NO PACKET LOADED", UDim2.fromOffset(10, 21), UDim2.new(1, -142, 0, 22), {
        Name = "SelectionSummary",
        Font = FONT_MONO,
        TextSize = 11,
        Color = COLORS.Text,
        Truncate = Enum.TextTruncate.AtEnd,
        ZIndex = 4,
    })

    repeater.selectionMetaLabel = makeLabel(snapshotCard, "Select a captured packet, then load it here.", UDim2.fromOffset(10, 43), UDim2.new(1, -20, 0, 22), {
        Name = "SelectionMetadata",
        Font = FONT_MONO,
        TextSize = 8,
        Color = COLORS.TextFaint,
        Truncate = Enum.TextTruncate.AtEnd,
        ZIndex = 4,
    })

    repeater.loadButton = makeButton(snapshotCard, "LOAD SELECTED", UDim2.new(1, -127, 0, 8), UDim2.fromOffset(117, 30), {
        Name = "LoadSelectedButton",
        Background = COLORS.CyanDark,
        Hover = Color3.fromRGB(30, 111, 143),
        Border = Color3.fromRGB(36, 119, 151),
        Color = COLORS.Cyan,
        TextSize = 8,
        ZIndex = 5,
    })

    makeLabel(repeater.body, "PAYLOAD SNAPSHOT (HEX)", UDim2.fromOffset(10, 91), UDim2.new(1, -20, 0, 17), {
        Font = FONT_BOLD,
        TextSize = 8,
        Color = COLORS.TextFaint,
        ZIndex = 4,
    })

    repeater.payloadBox = makeInput(repeater.body, "hex bytes to repeat", UDim2.fromOffset(9, 110), UDim2.new(1, -18, 0, 119), {
        Name = "RepeatPayload",
        Background = COLORS.Background,
        Font = FONT_MONO,
        MultiLine = true,
        TextSize = 10,
        XAlignment = Enum.TextXAlignment.Left,
        YAlignment = Enum.TextYAlignment.Top,
        TextWrapped = true,
        PaddingLeft = 8,
        PaddingRight = 8,
        PaddingTop = 7,
        PaddingBottom = 7,
        ZIndex = 4,
    })

    makeLabel(repeater.body, "DELAY BETWEEN ATTEMPTS (MS)", UDim2.fromOffset(10, 238), UDim2.new(0.5, -14, 0, 17), {
        Font = FONT_BOLD,
        TextSize = 8,
        Color = COLORS.TextFaint,
        ZIndex = 4,
    })

    makeLabel(repeater.body, "ATTEMPT COUNT", UDim2.new(0.5, 4, 0, 238), UDim2.new(0.5, -14, 0, 17), {
        Font = FONT_BOLD,
        TextSize = 8,
        Color = COLORS.TextFaint,
        ZIndex = 4,
    })

    repeater.delayInput = makeInput(repeater.body, "10-60000", UDim2.fromOffset(9, 257), UDim2.new(0.5, -13, 0, 34), {
        Name = "RepeatDelayMs",
        Text = "250",
        TextSize = 11,
        ZIndex = 4,
    })

    repeater.countInput = makeInput(repeater.body, "0 / INF = unlimited", UDim2.new(0.5, 4, 0, 257), UDim2.new(0.5, -13, 0, 34), {
        Name = "RepeatCount",
        Text = "5",
        TextSize = 11,
        ZIndex = 4,
    })

    repeater.timingLabel = makeLabel(repeater.body, "The first attempt is immediate; the delay is enforced between later attempts.", UDim2.fromOffset(10, 298), UDim2.new(1, -20, 0, 28), {
        Name = "TimingHelp",
        Font = FONT_MONO,
        TextSize = 8,
        Color = COLORS.TextFaint,
        TextWrapped = true,
        ZIndex = 4,
    })

    repeater.startButton = makeButton(repeater.body, "START REPEATER", UDim2.fromOffset(9, 331), UDim2.new(0.67, -13, 0, 40), {
        Name = "StartStopButton",
        Background = COLORS.GreenDark,
        Hover = Color3.fromRGB(29, 111, 79),
        Border = Color3.fromRGB(38, 126, 91),
        Color = COLORS.Green,
        TextSize = 10,
        ZIndex = 4,
    })

    repeater.resetButton = makeButton(repeater.body, "RESET COUNTERS", UDim2.new(0.67, 4, 0, 331), UDim2.new(0.33, -13, 0, 40), {
        Name = "ResetRepeaterButton",
        Background = COLORS.PanelAlt,
        Hover = COLORS.Hover,
        Border = COLORS.BorderSoft,
        Color = COLORS.TextDim,
        TextSize = 8,
        ZIndex = 4,
    })

    local progressTrack = create("Frame", {
        Name = "ProgressTrack",
        BackgroundColor3 = COLORS.Background,
        BorderSizePixel = 0,
        Position = UDim2.fromOffset(9, 381),
        Size = UDim2.new(1, -18, 0, 8),
        ZIndex = 3,
        Parent = repeater.body,
    })
    addCorner(progressTrack, 4)

    repeater.progressFill = create("Frame", {
        Name = "ProgressFill",
        BackgroundColor3 = COLORS.Cyan,
        BorderSizePixel = 0,
        Size = UDim2.new(0, 0, 1, 0),
        ZIndex = 4,
        Parent = progressTrack,
    })
    addCorner(repeater.progressFill, 4)

    repeater.statusLabel = makeLabel(repeater.body, "IDLE - load a packet to begin", UDim2.fromOffset(10, 398), UDim2.new(1, -20, 0, 22), {
        Name = "RepeaterStatus",
        Font = FONT_BOLD,
        TextSize = 9,
        Color = COLORS.TextFaint,
        Truncate = Enum.TextTruncate.AtEnd,
        ZIndex = 4,
    })

    repeater.metricsLabel = makeLabel(repeater.body, "ATTEMPTS 0  |  QUEUED 0  |  FAILED 0  |  AVG GAP -", UDim2.fromOffset(10, 420), UDim2.new(1, -20, 0, 20), {
        Name = "RepeaterMetrics",
        Font = FONT_MONO,
        TextSize = 8,
        Color = COLORS.TextDim,
        Truncate = Enum.TextTruncate.AtEnd,
        ZIndex = 4,
    })

    repeater.detailLabel = makeLabel(repeater.body, "Repeats use RakNet.send and pass through every active intercept rule.", UDim2.fromOffset(10, 442), UDim2.new(1, -20, 1, -448), {
        Name = "RepeaterDetail",
        Font = FONT_MONO,
        TextSize = 8,
        Color = COLORS.TextFaint,
        TextWrapped = true,
        YAlignment = Enum.TextYAlignment.Top,
        ZIndex = 4,
    })
end

local ruleDirection = "both"
local ruleAction = "block"

local ruleDirectionButton = makeButton(rulesBody, "DIRECTION: BOTH", UDim2.fromOffset(9, 10), UDim2.new(0.5, -13, 0, 32), {
    Name = "RuleDirectionButton",
    Background = COLORS.CyanDark,
    Hover = Color3.fromRGB(30, 111, 143),
    Border = Color3.fromRGB(36, 119, 151),
    Color = COLORS.Cyan,
    TextSize = 9,
    ZIndex = 4,
})

local ruleActionButton = makeButton(rulesBody, "ACTION: BLOCK", UDim2.new(0.5, 4, 0, 10), UDim2.new(0.5, -13, 0, 32), {
    Name = "RuleActionButton",
    Background = COLORS.RedDark,
    Hover = Color3.fromRGB(128, 42, 54),
    Border = Color3.fromRGB(138, 48, 61),
    Color = COLORS.Red,
    TextSize = 9,
    ZIndex = 4,
})

local ruleIdInput = makeInput(rulesBody, "packet id · 0x83 or *", UDim2.fromOffset(9, 49), UDim2.new(0.38, -12, 0, 32), {
    Name = "RuleId",
    TextSize = 10,
    ZIndex = 4,
})

local ruleContainsInput = makeInput(rulesBody, "contains hex · optional", UDim2.new(0.38, 3, 0, 49), UDim2.new(0.62, -12, 0, 32), {
    Name = "RuleContains",
    TextSize = 10,
    ZIndex = 4,
})

local ruleReplacementInput = makeInput(rulesBody, "replacement hex · required for replace", UDim2.fromOffset(9, 88), UDim2.new(1, -116, 0, 34), {
    Name = "RuleReplacement",
    TextSize = 10,
    ZIndex = 4,
})

local addRuleButton = makeButton(rulesBody, "ADD RULE", UDim2.new(1, -100, 0, 88), UDim2.fromOffset(91, 34), {
    Name = "AddRuleButton",
    Background = COLORS.GreenDark,
    Hover = Color3.fromRGB(29, 111, 79),
    Border = Color3.fromRGB(38, 126, 91),
    Color = COLORS.Green,
    TextSize = 9,
    ZIndex = 4,
})

local rulesSummaryLabel = makeLabel(rulesBody, "0 RULES · FIRST MATCH WINS", UDim2.fromOffset(10, 131), UDim2.new(1, -112, 0, 24), {
    Name = "RulesSummary",
    Font = FONT_BOLD,
    TextSize = 8,
    Color = COLORS.TextFaint,
    ZIndex = 4,
})

local clearRulesButton = makeButton(rulesBody, "CLEAR ALL", UDim2.new(1, -92, 0, 128), UDim2.fromOffset(83, 27), {
    Name = "ClearRulesButton",
    Background = COLORS.PanelAlt,
    Hover = COLORS.RedDark,
    Border = COLORS.BorderSoft,
    Color = COLORS.TextDim,
    TextSize = 8,
    ZIndex = 4,
})

local rulesList = create("ScrollingFrame", {
    Name = "RuleList",
    Active = true,
    AutomaticCanvasSize = Enum.AutomaticSize.Y,
    BackgroundColor3 = COLORS.Background,
    BorderSizePixel = 0,
    CanvasSize = UDim2.fromOffset(0, 0),
    Position = UDim2.fromOffset(9, 161),
    ScrollBarImageColor3 = COLORS.TextFaint,
    ScrollBarThickness = 4,
    Size = UDim2.new(1, -18, 1, -170),
    ZIndex = 3,
    Parent = rulesBody,
})
addCorner(rulesList, 6)
addStroke(rulesList, COLORS.BorderSoft, 1, 0)
addPadding(rulesList, 5, 5, 5, 5)

local rulesLayout = create("UIListLayout", {
    FillDirection = Enum.FillDirection.Vertical,
    Padding = UDim.new(0, 5),
    SortOrder = Enum.SortOrder.LayoutOrder,
    Parent = rulesList,
})

local ruleRowBindings = {}

local function makeStatCard(title, position)
    local card = create("Frame", {
        BackgroundColor3 = COLORS.PanelAlt,
        BorderSizePixel = 0,
        Position = position,
        Size = UDim2.new(1 / 3, -12, 0, 58),
        ZIndex = 3,
        Parent = statsBody,
    })
    addCorner(card, 6)
    addStroke(card, COLORS.BorderSoft, 1, 0.35)

    makeLabel(card, title, UDim2.fromOffset(8, 5), UDim2.new(1, -16, 0, 16), {
        Font = FONT_BOLD,
        TextSize = 8,
        Color = COLORS.TextFaint,
        ZIndex = 4,
    })

    return makeLabel(card, "0", UDim2.fromOffset(8, 21), UDim2.new(1, -16, 0, 30), {
        Font = FONT_MONO,
        TextSize = 16,
        Color = COLORS.Text,
        Truncate = Enum.TextTruncate.AtEnd,
        ZIndex = 4,
    })
end

local statObserved = makeStatCard("OBSERVED", UDim2.fromOffset(9, 9))
local statRate = makeStatCard("PACKETS / SEC", UDim2.new(1 / 3, 4, 0, 9))
local statBytes = makeStatCard("TOTAL BYTES", UDim2.new(2 / 3, -1, 0, 9))
local statInbound = makeStatCard("INBOUND", UDim2.fromOffset(9, 74))
local statOutbound = makeStatCard("OUTBOUND", UDim2.new(1 / 3, 4, 0, 74))
local statIntercepted = makeStatCard("INTERCEPTED", UDim2.new(2 / 3, -1, 0, 74))

makeLabel(statsBody, "TRAFFIC · LAST 48 SECONDS", UDim2.fromOffset(10, 143), UDim2.new(1, -20, 0, 20), {
    Font = FONT_BOLD,
    TextSize = 8,
    Color = COLORS.TextFaint,
    ZIndex = 4,
})

local chart = create("Frame", {
    BackgroundColor3 = COLORS.Background,
    BorderSizePixel = 0,
    Position = UDim2.fromOffset(9, 166),
    Size = UDim2.new(1, -18, 0, 108),
    ZIndex = 3,
    Parent = statsBody,
})
addCorner(chart, 6)
addStroke(chart, COLORS.BorderSoft, 1, 0)

local chartBars = {}
for index = 1, 48 do
    chartBars[index] = create("Frame", {
        AnchorPoint = Vector2.new(0, 1),
        BackgroundColor3 = COLORS.Cyan,
        BackgroundTransparency = 0.14,
        BorderSizePixel = 0,
        Position = UDim2.new((index - 1) / 48, 2, 1, -5),
        Size = UDim2.new(1 / 48, -3, 0, 2),
        ZIndex = 4,
        Parent = chart,
    })
    addCorner(chartBars[index], 2)
end

makeLabel(statsBody, "TOP PACKET IDS", UDim2.fromOffset(10, 284), UDim2.new(1, -20, 0, 20), {
    Font = FONT_BOLD,
    TextSize = 8,
    Color = COLORS.TextFaint,
    ZIndex = 4,
})

local topIdsLabel = makeLabel(statsBody, "No packets observed.", UDim2.fromOffset(10, 306), UDim2.new(1, -20, 1, -316), {
    Font = FONT_MONO,
    TextSize = 10,
    Color = COLORS.TextDim,
    YAlignment = Enum.TextYAlignment.Top,
    ZIndex = 4,
})

local statusBar = create("Frame", {
    Name = "StatusBar",
    BackgroundColor3 = COLORS.Panel,
    BorderSizePixel = 0,
    Position = UDim2.new(0, 0, 1, -26),
    Size = UDim2.new(1, 0, 0, 26),
    ZIndex = 5,
    Parent = window,
})

create("Frame", {
    BackgroundColor3 = COLORS.BorderSoft,
    BorderSizePixel = 0,
    Size = UDim2.new(1, 0, 0, 1),
    ZIndex = 6,
    Parent = statusBar,
})

local statusLeft = makeLabel(statusBar, RAKNET.globalName .. " · hooks starting", UDim2.fromOffset(12, 1), UDim2.new(0.42, -12, 1, -1), {
    Name = "StatusLeft",
    Font = FONT_MEDIUM,
    TextSize = 9,
    Color = COLORS.TextDim,
    ZIndex = 6,
})

local statusCenter = makeLabel(statusBar, "0 displayed · 0 captured", UDim2.new(0.42, 0, 0, 1), UDim2.new(0.35, 0, 1, -1), {
    Name = "StatusCenter",
    Font = FONT_MONO,
    TextSize = 9,
    Color = COLORS.TextDim,
    XAlignment = Enum.TextXAlignment.Center,
    ZIndex = 6,
})

makeLabel(statusBar, "RightShift toggle · Ctrl+F filter", UDim2.new(0.77, 0, 0, 1), UDim2.new(0.23, -12, 1, -1), {
    TextSize = 9,
    Color = COLORS.TextFaint,
    XAlignment = Enum.TextXAlignment.Right,
    ZIndex = 6,
})

local resizeHandle = create("TextButton", {
    Name = "Resize",
    AnchorPoint = Vector2.new(1, 1),
    AutoButtonColor = false,
    BackgroundTransparency = 1,
    Position = UDim2.fromScale(1, 1),
    Size = UDim2.fromOffset(20, 20),
    Text = "◢",
    Font = FONT,
    TextColor3 = COLORS.TextFaint,
    TextSize = 11,
    ZIndex = 12,
    Parent = window,
})

local toast = create("Frame", {
    AnchorPoint = Vector2.new(1, 1),
    BackgroundColor3 = COLORS.PanelAlt,
    BackgroundTransparency = 1,
    BorderSizePixel = 0,
    Position = UDim2.new(1, -12, 1, -34),
    Size = UDim2.fromOffset(310, 38),
    Visible = false,
    ZIndex = 20,
    Parent = window,
})
addCorner(toast, 6)
local toastStroke = addStroke(toast, COLORS.Cyan, 1, 1)

local toastLabel = makeLabel(toast, "", UDim2.fromOffset(11, 0), UDim2.new(1, -22, 1, 0), {
    Font = FONT_MEDIUM,
    TextSize = 10,
    Color = COLORS.Text,
    Truncate = Enum.TextTruncate.AtEnd,
    ZIndex = 21,
})
toastLabel.TextTransparency = 1

local toastVersion = 0

local function showToast(message, tone)
    toastVersion = toastVersion + 1
    local version = toastVersion
    local color = tone == "error" and COLORS.Red or tone == "warn" and COLORS.Amber or COLORS.Cyan

    toast.Visible = true
    toast.BackgroundTransparency = 0.08
    toastStroke.Transparency = 0.25
    toastStroke.Color = color
    toastLabel.Text = tostring(message)
    toastLabel.TextColor3 = tone == "error" and COLORS.Red or tone == "warn" and COLORS.Amber or COLORS.Text
    toastLabel.TextTransparency = 0

    task.delay(2.4, function()
        if not alive or version ~= toastVersion then
            return
        end

        local fade = TweenInfo.new(0.22, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
        TweenService:Create(toast, fade, { BackgroundTransparency = 1 }):Play()
        TweenService:Create(toastStroke, fade, { Transparency = 1 }):Play()
        local textTween = TweenService:Create(toastLabel, fade, { TextTransparency = 1 })
        textTween:Play()
        textTween.Completed:Wait()

        if version == toastVersion then
            toast.Visible = false
        end
    end)
end

function repeater:refresh()
    if not self.statusLabel then
        return
    end

    if self.source then
        self.selectionLabel.Text = string.format(
            "#%d  |  %s SOURCE  |  ID 0x%02X  |  %d BYTES",
            self.source.number or 0,
            string.upper(self.source.direction or "out"),
            self.source.id or 0,
            #(self.source.bytes or {})
        )
        self.selectionLabel.TextColor3 = (self.source.direction == "in") and COLORS.Purple or COLORS.Cyan
        self.selectionMetaLabel.Text = string.format(
            "%s  |  %s  |  CHANNEL %d",
            priorityName(self.source.priority),
            reliabilityName(self.source.reliability),
            self.source.orderingChannel or 0
        )
    else
        self.selectionLabel.Text = "NO PACKET LOADED"
        self.selectionLabel.TextColor3 = COLORS.Text
        self.selectionMetaLabel.Text = "Select a captured packet, then load it here."
    end

    local now = os.clock()
    local elapsed = self.startedAt > 0 and math.max(0, now - self.startedAt) or 0
    local averageGap = self.gapSamples > 0 and (self.gapTotalMs / self.gapSamples) or nil
    local targetText = self.target and tostring(self.target) or "INF"
    local stateColor = COLORS.TextFaint
    local statusText

    if self.running then
        local remainingMs = self.nextAttemptAt and math.max(0, math.floor((self.nextAttemptAt - now) * 1000 + 0.5)) or 0
        statusText = string.format("RUNNING - ATTEMPT %d/%s - NEXT IN %d MS", self.attempted, targetText, remainingMs)
        stateColor = COLORS.Purple
    elseif self.state == "completed" then
        statusText = string.format("COMPLETE - %d/%s ATTEMPTS FINISHED", self.attempted, targetText)
        stateColor = COLORS.Green
    elseif self.state == "error" then
        statusText = "STOPPED ON SEND ERROR - " .. tostring(self.lastError or "unknown error")
        stateColor = COLORS.Red
    elseif self.state == "stopped" then
        statusText = string.format("STOPPED - %d/%s ATTEMPTS FINISHED", self.attempted, targetText)
        stateColor = COLORS.Amber
    elseif self.source then
        statusText = "READY - FIRST ATTEMPT WILL SEND IMMEDIATELY"
        stateColor = COLORS.Cyan
    else
        statusText = "IDLE - LOAD A PACKET TO BEGIN"
    end

    self.statusLabel.Text = statusText
    self.statusLabel.TextColor3 = stateColor
    self.metricsLabel.Text = string.format(
        "ATTEMPTS %d  |  QUEUED %d  |  FAILED %d  |  AVG GAP %s  |  ELAPSED %.2fs",
        self.attempted,
        self.queued,
        self.failed,
        averageGap and string.format("%.1fms", averageGap) or "-",
        elapsed
    )

    if self.snapshot then
        self.detailLabel.Text = string.format(
            "LOCKED SNAPSHOT: ID 0x%02X, %d bytes, priority %s, reliability %s, channel %d. Repeated sends use RakNet.send and pass through every active intercept rule.",
            self.snapshot.id or 0,
            #(self.snapshot.bytes or {}),
            priorityName(self.snapshot.priority),
            reliabilityName(self.snapshot.reliability),
            self.snapshot.orderingChannel or 0
        )
    else
        self.detailLabel.Text = "Repeats use RakNet.send and pass through every active intercept rule. Payload and metadata are copied into an immutable run snapshot when START is pressed."
    end

    local progress = 0
    if self.target and self.target > 0 then
        progress = math.clamp(self.attempted / self.target, 0, 1)
    elseif self.running then
        progress = ((self.attempted % 20) + 1) / 20
    elseif self.state == "completed" then
        progress = 1
    end
    self.progressFill.Size = UDim2.new(progress, 0, 1, 0)
    self.progressFill.BackgroundColor3 = stateColor

    self.startButton.Text = self.running and "STOP REPEATER" or "START REPEATER"
    setButtonBase(
        self.startButton,
        self.running and COLORS.RedDark or COLORS.GreenDark,
        self.running and COLORS.Red or COLORS.Green
    )

    self.payloadBox.TextEditable = not self.running
    self.delayInput.TextEditable = not self.running
    self.countInput.TextEditable = not self.running
    self.loadButton.Active = not self.running
    if not RAKNET.canSend then
        self.startButton.Text = "SEND UNAVAILABLE"
        setButtonBase(self.startButton, COLORS.PanelAlt, COLORS.TextFaint)
    end
    self.resetButton.Active = not self.running
    self.dirty = false
    self.lastRefresh = now
end

function repeater:loadSelected(useInspectorEditor, announce)
    if self.running then
        if announce then
            showToast("stop the active repeater before loading another packet", "warn")
        end
        return false
    end

    if not selectedPacket then
        if announce then
            showToast("select a captured packet first", "warn")
        end
        return false
    end

    local bytes
    if useInspectorEditor then
        local errorMessage
        bytes, errorMessage = parseHex(editHexBox.Text)
        if not bytes then
            if announce then
                showToast("payload: " .. tostring(errorMessage), "error")
            end
            return false
        end
    else
        bytes = selectedViewOriginal and selectedPacket.originalBytes or selectedPacket.bytes
        bytes = bytes or selectedPacket.bytes or {}
    end

    bytes = cloneBytes(bytes)
    self.source = {
        number = selectedPacket.number,
        direction = selectedPacket.direction,
        id = bytes[1] or selectedPacket.id or 0,
        name = selectedPacket.name,
        bytes = cloneBytes(bytes),
        priority = selectedPacket.priority or 0,
        reliability = selectedPacket.reliability or 0,
        orderingChannel = selectedPacket.orderingChannel or 0,
    }
    self.snapshot = nil
    self.state = "ready"
    self.lastError = nil
    self.payloadBox.Text = #bytes > 0 and bytesToHex(bytes, true) or "empty"
    self.dirty = true
    self:refresh()

    if announce then
        showToast(string.format("loaded packet #%d into the repeater", selectedPacket.number))
    end
    return true
end

function repeater:resetCounters(announce)
    if self.running then
        if announce then
            showToast("stop the repeater before resetting its counters", "warn")
        end
        return false
    end

    self.generation = self.generation + 1
    self.snapshot = nil
    self.attempted = 0
    self.queued = 0
    self.failed = 0
    self.target = nil
    self.startedAt = 0
    self.lastAttemptAt = nil
    self.nextAttemptAt = nil
    self.gapTotalMs = 0
    self.gapSamples = 0
    self.lastGapMs = nil
    self.lastError = nil
    self.state = self.source and "ready" or "idle"
    self.dirty = true
    self:refresh()

    if announce then
        showToast("repeater counters reset")
    end
    return true
end

function repeater:stop(reason, announce)
    if not self.running then
        return false
    end

    self.running = false
    self.generation = self.generation + 1
    self.nextAttemptAt = nil
    self.state = reason == "error" and "error" or "stopped"
    self.dirty = true
    self:refresh()

    if announce then
        showToast(string.format("repeater stopped after %d attempts", self.attempted), reason == "error" and "error" or "warn")
    end
    return true
end

function repeater:start()
    if not RAKNET.canSend then showToast("Capture-only API: repeater sending unavailable", "warn"); return false end
    if self.running then
        self:stop("manual", true)
        return false
    end

    if not self.source and not self:loadSelected(false, false) then
        showToast("select and load a packet before starting the repeater", "warn")
        return false
    end

    local bytes, payloadError = parseHex(self.payloadBox.Text)
    if not bytes then
        showToast("payload: " .. tostring(payloadError), "error")
        return false
    end

    local delayText = (self.delayInput.Text or ""):gsub("%s", "")
    local delayMs = parseNumber(delayText)
    if not delayMs then
        showToast("delay must be a number of milliseconds", "error")
        return false
    end
    delayMs = math.floor(delayMs + 0.5)
    if delayMs < 10 or delayMs > 60000 then
        showToast("delay must be between 10 and 60000 milliseconds", "error")
        return false
    end

    local countText = string.lower((self.countInput.Text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
    local target = nil
    if countText ~= "" and countText ~= "0" and countText ~= "inf" and countText ~= "infinite" and countText ~= "unlimited" then
        local parsedCount = tonumber(countText)
        if not parsedCount or parsedCount ~= math.floor(parsedCount) or parsedCount < 1 or parsedCount > 100000 then
            showToast("count must be 1-100000, or 0/INF for unlimited", "error")
            return false
        end
        target = parsedCount
    end

    self.delayMs = delayMs
    self.delayInput.Text = tostring(delayMs)
    self.target = target
    self.snapshot = {
        sourceNumber = self.source.number,
        id = bytes[1] or 0,
        bytes = cloneBytes(bytes),
        priority = self.source.priority or 0,
        reliability = self.source.reliability or 0,
        orderingChannel = self.source.orderingChannel or 0,
    }
    self.attempted = 0
    self.queued = 0
    self.failed = 0
    self.startedAt = os.clock()
    self.lastAttemptAt = nil
    self.nextAttemptAt = self.startedAt
    self.gapTotalMs = 0
    self.gapSamples = 0
    self.lastGapMs = nil
    self.lastError = nil
    self.state = "running"
    self.running = true
    self.generation = self.generation + 1
    self.dirty = true
    local runGeneration = self.generation
    local snapshot = self.snapshot
    self:refresh()

    showToast(string.format(
        "repeater started: %s attempts at %d ms",
        target and tostring(target) or "unlimited",
        delayMs
    ))

    task.spawn(function()
        local consecutiveFailures = 0

        while alive and self.running and self.generation == runGeneration do
            local attemptAt = os.clock()
            if self.lastAttemptAt then
                local gapMs = (attemptAt - self.lastAttemptAt) * 1000
                self.lastGapMs = gapMs
                self.gapTotalMs = self.gapTotalMs + gapMs
                self.gapSamples = self.gapSamples + 1
            end
            self.lastAttemptAt = attemptAt
            self.attempted = self.attempted + 1

            local ok, sendError = pcall(function()
                RAKNET:send(cloneBytes(snapshot.bytes), snapshot.priority, snapshot.reliability, snapshot.orderingChannel)
            end)

            if ok then
                self.queued = self.queued + 1
                consecutiveFailures = 0
            else
                self.failed = self.failed + 1
                self.lastError = tostring(sendError)
                consecutiveFailures = consecutiveFailures + 1
            end

            self.dirty = true

            if consecutiveFailures >= 3 then
                self.running = false
                self.nextAttemptAt = nil
                self.state = "error"
                self.dirty = true
                self:refresh()
                showToast("repeater stopped after three consecutive send errors", "error")
                return
            end

            if target and self.attempted >= target then
                self.running = false
                self.nextAttemptAt = nil
                self.state = "completed"
                self.dirty = true
                self:refresh()
                showToast(string.format("repeater completed %d attempts", self.attempted))
                return
            end

            self.nextAttemptAt = os.clock() + delayMs / 1000
            self.dirty = true
            task.wait(delayMs / 1000)
        end
    end)

    return true
end

local activeTab = "details"

local function setTab(name)
    activeTab = name
    detailsBody.Visible = name == "details"
    rulesBody.Visible = name == "rules"
    repeater.body.Visible = name == "repeater"
    statsBody.Visible = name == "stats"
    if Extras.body then Extras.body.Visible = name == "analysis" end
    if Scanner.body then Scanner.body.Visible = name == "scanner" end

    local tabButtons = {
        details = detailsTabButton,
        rules = rulesTabButton,
        repeater = repeater.tabButton,
        stats = statsTabButton,
        analysis = Extras.tabButton,
        scanner = Scanner.tabButton,
    }

    for tabName, button in pairs(tabButtons) do
        local selected = tabName == name
        setButtonBase(button, selected and COLORS.CyanDark or COLORS.PanelAlt, selected and COLORS.Cyan or COLORS.TextDim)
    end

    if name == "analysis" then
        Extras.dirty = true
    elseif name == "details" then
        detailsDirty = true
    elseif name == "rules" then
        rulesDirty = true
    elseif name == "repeater" then
        if selectedPacket and not repeater.running and (not repeater.source or repeater.source.number ~= selectedPacket.number) then
            repeater:loadSelected(false, false)
        end
        repeater.dirty = true
        repeater:refresh()
    else
        statsDirty = true
    end
end

bind(detailsTabButton.MouseButton1Click, function()
    setTab("details")
end)

bind(rulesTabButton.MouseButton1Click, function()
    setTab("rules")
end)

bind(repeater.tabButton.MouseButton1Click, function()
    setTab("repeater")
end)

bind(statsTabButton.MouseButton1Click, function()
    setTab("stats")
end)

bind(repeater.loadButton.MouseButton1Click, function()
    repeater:loadSelected(false, true)
end)

bind(repeater.startButton.MouseButton1Click, function()
    repeater:start()
end)

bind(repeater.resetButton.MouseButton1Click, function()
    repeater:resetCounters(true)
end)

local function tokenizeFilter(text)
    return Extras.tokenize(text)
end

local function compareNumber(actual, operator, expected)
    if expected == nil then
        return false
    elseif operator == ">" then
        return actual > expected
    elseif operator == ">=" then
        return actual >= expected
    elseif operator == "<" then
        return actual < expected
    elseif operator == "<=" then
        return actual <= expected
    elseif operator == "!=" then
        return actual ~= expected
    else
        return actual == expected
    end
end

local function matchIdList(actual, value)
    for item in value:gmatch("[^,]+") do
        if parseNumber(item) == actual then
            return true
        end
    end
    return false
end

local FILTER_NUMERIC_FIELDS = {
    time = "timestamp",
    seq = "number",
    size = "size",
    origsize = "originalSize",
}

local function tokenMatches(packet, token)
    -- packetMatchesFilter passes the pre-normalized token from compileFilter.
    local lower = token
    if lower == "bookmarked" or lower == "starred" then return packet.bookmarked == true end
    local note = lower:match("^note[:=](.+)$")
    if note then return string.find(string.lower(packet.note or ""), note, 1, true) ~= nil end
    local peer = lower:match("^sys[:=](.+)$")
    if peer then return string.find(string.lower(packet.systemIdentifier), peer, 1, true) ~= nil end
    local field, operator, expected = lower:match("^(%a+)([<>!=]+)(.+)$")
    if field and FILTER_NUMERIC_FIELDS[field] then
        if operator ~= "=" and operator ~= "!=" and operator ~= ">" and operator ~= "<" and operator ~= ">=" and operator ~= "<=" then return false end
        return compareNumber(packet[FILTER_NUMERIC_FIELDS[field]], operator, parseNumber(expected))
    end

    if lower == "physics" or lower == "movement" or lower == "type:physics" or lower == "class:physics" then
        return packet.physics == true
    elseif lower == "in" or lower == "inbound" or lower == "dir:in" or lower == "dir:inbound" then
        return packet.direction == "in"
    elseif lower == "out" or lower == "outbound" or lower == "dir:out" or lower == "dir:outbound" then
        return packet.direction == "out"
    elseif lower == "blocked" or lower == "status:blocked" then
        return packet.blocked
    elseif lower == "modified" or lower == "status:modified" then
        return packet.modified
    elseif lower == "clean" or lower == "status:clean" then
        return not packet.blocked and not packet.modified
    end

    local idNotEqual = lower:match("^id!=(.+)$")
    if idNotEqual then
        return not matchIdList(packet.id, idNotEqual)
    end

    local idValue = lower:match("^id[:=](.+)$")
    if idValue then
        return matchIdList(packet.id, idValue)
    end

    local nameValue = lower:match("^name[:=](.+)$") or lower:match("^type[:=](.+)$")
    if nameValue then
        return string.find(string.lower(packet.name or ""), nameValue, 1, true) ~= nil
    end

    local subValue = lower:match("^sub[:=](.+)$")
    if subValue then
        local subNumber = parseNumber(subValue)
        if subNumber ~= nil then
            return packet.subId == subNumber
        end
        return string.find(string.lower(packet.subName or ""), subValue, 1, true) ~= nil
    end

    local sizeOperator, sizeValue = lower:match("^size([<>]=?)(.+)$")
    if sizeOperator then
        return compareNumber(packet.size, sizeOperator, parseNumber(sizeValue))
    end

    local exactSize = lower:match("^size[:=](.+)$")
    if exactSize then
        return compareNumber(packet.size, "=", parseNumber(exactSize))
    end

    local reliability = lower:match("^rel[:=](.+)$")
    if reliability then
        local number = parseNumber(reliability)
        if number ~= nil then
            return packet.reliability == number
        end
        return string.find(string.lower(reliabilityName(packet.reliability)), reliability, 1, true) ~= nil
    end

    local channel = lower:match("^chan[:=](.+)$") or lower:match("^channel[:=](.+)$")
    if channel then
        return packet.orderingChannel == parseNumber(channel)
    end

    local ruleId = lower:match("^rule[:=](.+)$")
    if ruleId then
        return packet.ruleId == parseNumber(ruleId)
    end

    local hexNeedle = lower:match("^hex[:=](.+)$")
    if hexNeedle then
        hexNeedle = hexNeedle:gsub("[^%x]", "")
        if hexNeedle == "" then
            return false
        end
        packet.hexCompact = packet.hexCompact or string.lower(bytesToHex(packet.bytes, false))
        return string.find(packet.hexCompact, hexNeedle, 1, true) ~= nil
    end

    local asciiNeedle = lower:match("^ascii[:=](.+)$")
    if asciiNeedle then
        packet.asciiLower = packet.asciiLower or string.lower(bytesToAscii(packet.bytes))
        return string.find(packet.asciiLower, asciiNeedle, 1, true) ~= nil
    end

    packet.searchText = packet.searchText or string.lower(table.concat({
        tostring(packet.number),
        string.format("0x%02X", packet.id),
        tostring(packet.id),
        packet.name or "",
        packet.description or "",
        packet.subName or "",
        packet.innerId and string.format("inner:0x%02x", packet.innerId) or "",
        packet.physics and "physics movement" or "",
        packet.direction,
        reliabilityName(packet.reliability),
        priorityName(packet.priority),
        tostring(packet.systemIdentifier),
        bytesToHex(packet.bytes, false, 64),
        bytesToAscii(packet.bytes, 128),
        packet.blocked and "blocked" or "",
        packet.modified and "modified" or "",
    }, " "))

    return string.find(packet.searchText, lower, 1, true) ~= nil
end

local function packetMatchesFilter(packet, groups)
    if directionMode ~= "both" and packet.direction ~= directionMode then return false end
    for _, group in ipairs(groups) do
        local all = true
        for _, entry in ipairs(group) do
            local matched
            if entry.bytes then matched = containsSequence(packet.bytes, entry.bytes)
            else matched = tokenMatches(packet, entry.normalized or string.lower(entry.token)) end
            if (not entry.negated and not matched) or (entry.negated and matched) then all = false; break end
        end
        if all then return true end
    end
    return false
end

local function rebuildFilter()
    local signature = filterBox.Text .. "\0" .. directionMode .. "\0" .. tostring(Extras.revision)
    local previousAnchor = filteredPackets:get(filteredPackets.count - math.floor(packetList.CanvasPosition.Y / ROW_HEIGHT))
    local full = Extras.filterSignature ~= signature
    if full then
        Extras.filterSignature = signature
        Extras.groups, Extras.filterError = Extras.compileFilter(filterBox.Text)
        Extras.lastFiltered = 0
        filteredPackets:clear()
        filterBox.TextColor3 = Extras.filterError and COLORS.Red or COLORS.Text
        Extras.dirty = true
    end
    if Extras.groups then
        local pending = {}
        for index = packets.count, 1, -1 do
            local packet = packets:get(index)
            if packet.number <= (Extras.lastFiltered or 0) then break end
            pending[#pending + 1] = packet
        end
        for index = #pending, 1, -1 do
            local packet = pending[index]
            if packetMatchesFilter(packet, Extras.groups) then filteredPackets:push(packet) end
        end
    end
    Extras.lastFiltered = sequence
    packetList.CanvasSize = UDim2.fromOffset(0, filteredPackets.count * ROW_HEIGHT)
    if Extras.follow then
        packetList.CanvasPosition = Vector2.new(0, 0)
    elseif previousAnchor and not full then
        -- Preserve the visible row when new packets arrive; use binary search by sequence.
        local low, high = 1, filteredPackets.count
        while low <= high do
            local mid = math.floor((low + high) / 2)
            local candidate = filteredPackets:get(mid)
            if candidate.number == previousAnchor.number then
                packetList.CanvasPosition = Vector2.new(0, (filteredPackets.count - mid) * ROW_HEIGHT)
                break
            elseif candidate.number < previousAnchor.number then low = mid + 1 else high = mid - 1 end
        end
    end
    filterDirty = false
    listDirty = true
end

local function previewFor(packet)
    local prefix = bytesToHex(packet.bytes, true, 9)
    local ascii = bytesToAscii(packet.bytes, 14)
    local flags = packet.actualDelayMs and string.format(" [DELAY %.0fms]", packet.actualDelayMs) or ""

    if packet.blocked then
        flags = flags .. " [BLOCKED]"
    elseif packet.modified then
        flags = flags .. " [MODIFIED]"
    end

    return (packet.name or packetName(packet.id)) .. " · " .. prefix .. "  " .. ascii .. flags
end

local function renderRows()
    local firstIndex = math.floor(packetList.CanvasPosition.Y / ROW_HEIGHT) + 1

    local needed = math.max(ROW_POOL_SIZE, math.ceil(packetList.AbsoluteSize.Y / ROW_HEIGHT) + 2)
    for slot = #rowPool + 1, needed do rowPool[slot] = createPacketRow(slot) end
    for slot, entry in ipairs(rowPool) do
        local filterIndex = firstIndex + slot - 1
        local packet = filteredPackets:get(filteredPackets.count - filterIndex + 1)

        if packet then
            entry.packet = packet
            entry.row.Visible = true
            entry.row.Position = UDim2.fromOffset(2, (filterIndex - 1) * ROW_HEIGHT)
            entry.number.Text = (packet.bookmarked and "*" or "") .. tostring(packet.number)
            entry.time.Text = string.format("%.3f", packet.timestamp)
            entry.direction.Text = packet.direction == "in" and "IN  ←" or "OUT →"
            entry.direction.TextColor3 = packet.direction == "in" and COLORS.Purple or COLORS.Cyan
            entry.id.Text = string.format("0x%02X", packet.id)
            entry.id.TextColor3 = packet.blocked and COLORS.Red or packet.modified and COLORS.Amber or COLORS.Cyan
            entry.size.Text = tostring(packet.size)
            entry.reliability.Text = reliabilityName(packet.reliability)
            entry.preview.Text = previewFor(packet)

            local selected = packet == selectedPacket
            entry.selectionBar.Visible = selected
            entry.row.BackgroundColor3 = selected and COLORS.Selected or entry.hovered and COLORS.Hover or COLORS.Panel
        else
            entry.packet = nil
            entry.row.Visible = false
        end
    end

    statusCenter.Text = string.format("%d shown · %d kept · %d evicted", filteredPackets.count, packets.count, Extras.evicted)
    listDirty = false
end

local function updateDetails()
    local packet = selectedPacket

    if not packet then
        for _, label in ipairs(metaCards) do
            label.Text = "—"
            label.TextColor3 = COLORS.Text
        end
        packetFlagsLabel.Text = "SELECT A PACKET"
        packetFlagsLabel.TextColor3 = COLORS.TextFaint
        hexDumpBox.Text = "Select a packet from the capture table.\n\nThe viewer shows offsets, raw hexadecimal bytes, and printable ASCII."
        editHexBox.Text = ""
        viewOriginalButton.Visible = false
        detailsDirty = false
        return
    end

    metaCards[1].Text = packet.direction == "in" and "INBOUND" or "OUTBOUND"
    metaCards[1].TextColor3 = packet.direction == "in" and COLORS.Purple or COLORS.Cyan
    metaCards[2].Text = string.format("0x%02X  (%d)", packet.id, packet.id)
    metaCards[3].Text = tostring(packet.size) .. " bytes"
    metaCards[4].Text = priorityName(packet.priority)
    metaCards[5].Text = reliabilityName(packet.reliability)
    metaCards[6].Text = tostring(packet.orderingChannel)

    local flags = {
        packet.name or packetName(packet.id),
        string.format("#%d", packet.number),
        string.format("T+%.3fs", packet.timestamp),
        "SYS " .. (packet.systemIdentifier ~= "" and packet.systemIdentifier or "—"),
    }

    if packet.innerId then
        flags[#flags + 1] = string.format("INNER 0x%02X", packet.innerId)
    end
    if packet.subId then
        flags[#flags + 1] = string.format("SUB 0x%02X", packet.subId)
    end

    if packet.broadcast then
        flags[#flags + 1] = "BROADCAST"
    end
    if packet.blocked then
        flags[#flags + 1] = "BLOCKED BY RULE " .. tostring(packet.ruleId or "?")
    end
    if packet.modified then
        flags[#flags + 1] = "MODIFIED BY RULE " .. tostring(packet.ruleId or "?")
    end

    if packet.actualDelayMs then
        flags[#flags + 1] = string.format("DELAY %.0f / %d ms · %s", packet.actualDelayMs, packet.requestedDelayMs, packet.deliveryState)
    end
    packetFlagsLabel.TextTruncate = Enum.TextTruncate.AtEnd
    packetFlagsLabel.Text = table.concat(flags, "  ·  ")
    packetFlagsLabel.TextColor3 = packet.blocked and COLORS.Red or packet.modified and COLORS.Amber or COLORS.TextDim

    local bytes = selectedViewOriginal and packet.originalBytes or packet.bytes
    if not bytes then
        bytes = packet.bytes
        selectedViewOriginal = false
    end

    hexDumpBox.Text = string.format(
        "%s\n%s\n\n%s",
        selectedViewOriginal and (packet.originalName or packet.name) or packet.name,
        packet.description,
        makeHexDump(bytes, MAX_INSPECT_BYTES)
    )
    if packet.actualDelayMs then
        hexDumpBox.Text = string.format("DELAY: requested %d ms | released after %.2f ms\nDELIVERY: %s\n\n%s",
            packet.requestedDelayMs, packet.actualDelayMs, packet.deliveryState, hexDumpBox.Text)
    end
    -- Display truncation must never become a silently truncated send/replacement.
    Extras.editorTruncated = #bytes > MAX_INSPECT_BYTES
    editHexBox.Text = Extras.editorTruncated and "" or (#bytes == 0 and "empty" or bytesToHex(bytes, true))
    editHexBox.PlaceholderText = Extras.editorTruncated
        and "Payload exceeds editor limit; paste a complete payload explicitly to edit/send"
        or "hex bytes · spaces, commas, 0xNN and \\xNN accepted"
    viewOriginalButton.Visible = packet.modified and packet.originalBytes ~= nil
    viewOriginalButton.Text = selectedViewOriginal and "VIEW: ORIGINAL" or "VIEW: FINAL"
    detailsDirty = false
end

local function disconnectRuleRows()
    for _, connection in ipairs(ruleRowBindings) do
        pcall(function()
            connection:Disconnect()
        end)
    end
    ruleRowBindings = {}
end

local function refreshRules()
    disconnectRuleRows()

    for _, child in ipairs(rulesList:GetChildren()) do
        if child:IsA("GuiObject") then
            child:Destroy()
        end
    end

    for index, rule in ipairs(rules) do
        local row = create("Frame", {
            Name = "RuleRow" .. tostring(rule.id),
            BackgroundColor3 = COLORS.PanelAlt,
            BorderSizePixel = 0,
            LayoutOrder = index,
            Size = UDim2.new(1, -10, 0, 54),
            ZIndex = 4,
            Parent = rulesList,
        })
        addCorner(row, 5)
        addStroke(row, COLORS.BorderSoft, 1, 0.35)

        local toggle = create("TextButton", {
            Name = "ToggleRule" .. tostring(rule.id),
            AutoButtonColor = false,
            BackgroundColor3 = rule.enabled and COLORS.GreenDark or COLORS.Background,
            BorderSizePixel = 0,
            Position = UDim2.fromOffset(7, 8),
            Size = UDim2.fromOffset(38, 38),
            Font = FONT_BOLD,
            Text = rule.enabled and "ON" or "OFF",
            TextColor3 = rule.enabled and COLORS.Green or COLORS.TextFaint,
            TextSize = 8,
            ZIndex = 5,
            Parent = row,
        })
        addCorner(toggle, 5)

        local directionText = rule.direction == "both" and "BOTH" or string.upper(rule.direction)
        local idText = rule.packetId and string.format("0x%02X", rule.packetId) or "*"
        local containsText = rule.contains and (" · HAS " .. bytesToHex(rule.contains, true, 8)) or ""
        local replacementText = rule.action == "replace" and (" → " .. bytesToHex(rule.replacement or {}, true, 8)) or ""

        makeLabel(row, string.format("#%d  %s · %s · ID %s", rule.id, string.upper(rule.action), directionText, idText), UDim2.fromOffset(54, 5), UDim2.new(1, -132, 0, 22), {
            Font = FONT_BOLD,
            TextSize = 9,
            Color = rule.action == "block" and COLORS.Red or COLORS.Amber,
            Truncate = Enum.TextTruncate.AtEnd,
            ZIndex = 5,
        })

        makeLabel(row, containsText .. replacementText, UDim2.fromOffset(54, 25), UDim2.new(1, -132, 0, 20), {
            Font = FONT_MONO,
            TextSize = 8,
            Color = COLORS.TextDim,
            Truncate = Enum.TextTruncate.AtEnd,
            ZIndex = 5,
        })

        makeLabel(row, tostring(rule.hits or 0) .. " hits", UDim2.new(1, -119, 0, 5), UDim2.fromOffset(66, 20), {
            Font = FONT_MONO,
            TextSize = 8,
            Color = COLORS.TextFaint,
            XAlignment = Enum.TextXAlignment.Right,
            ZIndex = 5,
        })

        local delete = create("TextButton", {
            Name = "DeleteRule" .. tostring(rule.id),
            AutoButtonColor = false,
            BackgroundColor3 = COLORS.RedDark,
            BorderSizePixel = 0,
            Position = UDim2.new(1, -44, 0, 8),
            Size = UDim2.fromOffset(36, 38),
            Font = FONT_BOLD,
            Text = "×",
            TextColor3 = COLORS.Red,
            TextSize = 15,
            ZIndex = 5,
            Parent = row,
        })
        addCorner(delete, 5)

        ruleRowBindings[#ruleRowBindings + 1] = toggle.MouseButton1Click:Connect(function()
            rule.enabled = not rule.enabled
            rulesDirty = true
            showToast(string.format("rule #%d %s", rule.id, rule.enabled and "enabled" or "disabled"))
        end)

        ruleRowBindings[#ruleRowBindings + 1] = delete.MouseButton1Click:Connect(function()
            for ruleIndex, candidate in ipairs(rules) do
                if candidate == rule then
                    table.remove(rules, ruleIndex)
                    break
                end
            end
            rulesDirty = true
            showToast("intercept rule deleted")
        end)
    end

    rulesSummaryLabel.Text = string.format("%d RULE%s · FIRST MATCH WINS", #rules, #rules == 1 and "" or "S")
    rulesDirty = false
end

local function formatByteCount(bytes)
    if bytes >= 1024 * 1024 then
        return string.format("%.2f MB", bytes / (1024 * 1024))
    elseif bytes >= 1024 then
        return string.format("%.1f KB", bytes / 1024)
    end
    return tostring(bytes) .. " B"
end

local function refreshStats()
    local nowSecond = math.floor(os.clock())
    local currentRate = stats.rateBuckets[nowSecond - 1] or 0
    Extras.bytesPerSecond = stats.byteBuckets[nowSecond - 1] or 0
    Extras.dirty = true

    statObserved.Text = tostring(stats.observed)
    statRate.Text = tostring(currentRate)
    statBytes.Text = formatByteCount(stats.bytes)
    statInbound.Text = tostring(stats.inbound)
    statOutbound.Text = tostring(stats.outbound)
    statIntercepted.Text = string.format("%d / %d", stats.blocked, stats.modified)
    statIntercepted.TextColor3 = (stats.blocked + stats.modified) > 0 and COLORS.Amber or COLORS.Text

    local peak = 1
    for offset = 47, 0, -1 do
        peak = math.max(peak, stats.rateBuckets[nowSecond - offset] or 0)
    end

    for index = 1, 48 do
        local offset = 48 - index
        local value = stats.rateBuckets[nowSecond - offset] or 0
        local height = math.max(2, math.floor((value / peak) * 94))
        chartBars[index].Size = UDim2.new(1 / 48, -3, 0, height)
        chartBars[index].BackgroundColor3 = index == 48 and COLORS.Green or COLORS.Cyan
    end

    local ids = {}
    for packetId, data in pairs(stats.byId) do
        ids[#ids + 1] = {
            id = packetId,
            total = data.total,
            inbound = data.inbound,
            outbound = data.outbound,
            bytes = data.bytes,
        }
    end

    table.sort(ids, function(left, right)
        return left.total > right.total
    end)

    local lines = {}
    for index = 1, math.min(#ids, 8) do
        local item = ids[index]
        lines[#lines + 1] = string.format(
            "%-29s  %7d packets   IN %-7d OUT %-7d  %s",
            string.format("0x%02X %s", item.id, packetName(item.id)),
            item.total,
            item.inbound,
            item.outbound,
            formatByteCount(item.bytes)
        )
    end

    topIdsLabel.Text = #lines > 0 and table.concat(lines, "\n") or "No packets observed."

    for second in pairs(stats.rateBuckets) do
        if second < nowSecond - 60 then
            stats.rateBuckets[second] = nil
            stats.byteBuckets[second] = nil
        end
    end

    statsDirty = false
end

local function addRule(config)
    nextRuleId = nextRuleId + 1

    local rule = {
        id = nextRuleId,
        enabled = true,
        direction = config.direction or "both",
        packetId = config.packetId,
        contains = config.contains,
        action = config.action or "block",
        replacement = config.replacement,
        hits = 0,
    }

    rules[#rules + 1] = rule
    rulesDirty = true
    return rule
end

local function addRuleFromEditor()
    local idText = ruleIdInput.Text:gsub("%s", "")
    local packetId = nil

    if idText ~= "" and idText ~= "*" then
        packetId = parseNumber(idText)
        if packetId == nil or packetId < 0 or packetId > 255 then
            showToast("packet id must be 0–255, hexadecimal, or *", "error")
            return
        end
    end

    local contains = nil
    if ruleContainsInput.Text:gsub("%s", "") ~= "" then
        local errorMessage
        contains, errorMessage = parseHex(ruleContainsInput.Text)
        if not contains then
            showToast("contains pattern: " .. errorMessage, "error")
            return
        end
    end

    local replacement = nil
    if ruleAction == "replace" then
        local errorMessage
        replacement, errorMessage = parseHex(ruleReplacementInput.Text)
        if not replacement then
            showToast("replacement: " .. errorMessage, "error")
            return
        end
    end

    local rule = addRule({
        direction = ruleDirection,
        packetId = packetId,
        contains = contains,
        action = ruleAction,
        replacement = replacement,
    })

    showToast(string.format("intercept rule #%d added", rule.id))
end

bind(ruleDirectionButton.MouseButton1Click, function()
    if ruleDirection == "both" then
        ruleDirection = "out"
    elseif ruleDirection == "out" then
        ruleDirection = "in"
    else
        ruleDirection = "both"
    end

    ruleDirectionButton.Text = "DIRECTION: " .. string.upper(ruleDirection)
    setButtonBase(
        ruleDirectionButton,
        ruleDirection == "in" and COLORS.PurpleDark or ruleDirection == "out" and COLORS.CyanDark or COLORS.GreenDark,
        ruleDirection == "in" and COLORS.Purple or ruleDirection == "out" and COLORS.Cyan or COLORS.Green
    )
end)

bind(ruleActionButton.MouseButton1Click, function()
    ruleAction = ruleAction == "block" and "replace" or "block"
    ruleActionButton.Text = "ACTION: " .. string.upper(ruleAction)
    setButtonBase(
        ruleActionButton,
        ruleAction == "block" and COLORS.RedDark or COLORS.AmberDark,
        ruleAction == "block" and COLORS.Red or COLORS.Amber
    )
    ruleReplacementInput.Visible = ruleAction == "replace"
end)

ruleReplacementInput.Visible = false

bind(addRuleButton.MouseButton1Click, addRuleFromEditor)

bind(clearRulesButton.MouseButton1Click, function()
    table.clear(rules)
    rulesDirty = true
    showToast("all intercept rules cleared")
end)

local function updateDirectionButton()
    directionButton.Text = "DIR: " .. string.upper(directionMode)
    setButtonBase(
        directionButton,
        directionMode == "in" and COLORS.PurpleDark or directionMode == "out" and COLORS.CyanDark or COLORS.GreenDark,
        directionMode == "in" and COLORS.Purple or directionMode == "out" and COLORS.Cyan or COLORS.Green
    )
end

local function updatePhysicsFilterButton()
    local normalized = string.lower(filterBox.Text:match("^%s*(.-)%s*$") or "")
    local active = normalized == "physics" and directionMode == "both"
    physicsFilterButton.Text = active and "PHYSICS ON" or "PHYSICS"
    setButtonBase(
        physicsFilterButton,
        active and COLORS.PurpleDark or COLORS.PanelAlt,
        active and COLORS.Purple or COLORS.TextDim
    )
end

bind(filterBox:GetPropertyChangedSignal("Text"), function()
    filterDirty = true
    updatePhysicsFilterButton()
end)

bind(physicsFilterButton.MouseButton1Click, function()
    local normalized = string.lower(filterBox.Text:match("^%s*(.-)%s*$") or "")
    if normalized == "physics" and directionMode == "both" then
        filterBox.Text = ""
    else
        directionMode = "both"
        filterBox.Text = "physics"
    end

    updateDirectionButton()
    updatePhysicsFilterButton()
    filterDirty = true
end)

bind(directionButton.MouseButton1Click, function()
    if directionMode == "both" then
        directionMode = "out"
    elseif directionMode == "out" then
        directionMode = "in"
    else
        directionMode = "both"
    end

    updateDirectionButton()
    updatePhysicsFilterButton()
    filterDirty = true
end)

updateDirectionButton()
updatePhysicsFilterButton()

local function updateCaptureButton()
    captureButton.Text = captureEnabled and "●  CAPTURING" or "Ⅱ  PAUSED"
    setButtonBase(captureButton, captureEnabled and COLORS.GreenDark or COLORS.RedDark, captureEnabled and COLORS.Green or COLORS.Red)
    if hooksLive then
        statusLeft.Text = captureEnabled
                and (RAKNET.globalName .. " · " .. (RAKNET.attached.out and "OUT " or "") .. (RAKNET.attached["in"] and "IN " or "") .. "· SCANNER automatic")
            or (RAKNET.globalName .. " · capture paused · rules still active")
    else
        statusLeft.Text = RAKNET.globalName .. " · hooks unavailable"
    end
end

bind(captureButton.MouseButton1Click, function()
    captureEnabled = not captureEnabled
    updateCaptureButton()
    showToast(captureEnabled and "packet capture resumed" or "capture paused; intercept rules remain active")
end)

bind(clearButton.MouseButton1Click, function()
    Delay.generation = Delay.generation + 1 -- Clear hides pending records without discarding held delivery.
    packets:clear()
    filteredPackets:clear()
    Extras.retainedBytes = 0
    Extras.revision = Extras.revision + 1
    Extras.reference = nil
    Extras.dirty = true
    for _, entry in ipairs(rowPool) do entry.packet = nil end
    selectedPacket = nil
    packetList.CanvasPosition = Vector2.new(0, 0)
    filterDirty = true
    detailsDirty = true
    showToast("capture buffer cleared")
end)

function Extras.exportJson()
    rebuildFilter()
    if Extras.filterError then showToast(Extras.filterError, "error"); return end
    local exportPackets = {}

    for index = 1, filteredPackets.count do
        local packet = filteredPackets:get(index)
        exportPackets[#exportPackets + 1] = {
            number = packet.number,
            timestamp = packet.timestamp,
            direction = packet.direction,
            id = packet.id,
            originalId = packet.originalId,
            name = packet.name,
            description = packet.description,
            originalName = packet.originalName,
            innerId = packet.innerId,
            subId = packet.subId,
            subName = packet.subName,
            physics = packet.physics,
            size = packet.size,
            originalSize = packet.originalSize,
            priority = packet.priority,
            reliability = packet.reliability,
            orderingChannel = packet.orderingChannel,
            systemIdentifier = packet.systemIdentifier,
            broadcast = packet.broadcast,
            forceReceiptNumber = packet.forceReceiptNumber,
            blocked = packet.blocked,
            modified = packet.modified,
            ruleId = packet.ruleId,
            bookmarked = packet.bookmarked == true,
            note = packet.note or "",
            requestedDelayMs = packet.requestedDelayMs,
            actualDelayMs = packet.actualDelayMs,
            displayedAt = packet.displayedAt,
            scheduledAt = packet.scheduledAt,
            deliveryState = packet.deliveryState,
            releaseReason = packet.releaseReason,
            reobservedAt = packet.reobservedAt,
            hex = bytesToHex(packet.bytes, true),
            originalHex = packet.originalBytes and bytesToHex(packet.originalBytes, true) or nil,
            ascii = bytesToAscii(packet.bytes),
        }
    end

    local document = {
        format = "RakNet Spy Beta Capture",
        version = 3,
        inspectorVersion = Extras.version,
        delay = { enabled = Delay.enabled, milliseconds = Delay.milliseconds, pending = Delay.pending.count, incomingDelivery = "unchanged" },
        limits = { maxPackets = Extras.maxPackets, maxPayloadBytes = Extras.maxBytes },
        retention = { retained = packets.count, payloadBytes = Extras.retainedBytes, evicted = Extras.evicted, oversizedDropped = Extras.dropped },
        exportedAtUnixMs = DateTime.now().UnixTimestampMillis,
        placeId = game.PlaceId,
        jobId = game.JobId,
        player = LocalPlayer and LocalPlayer.Name or "",
        executor = RAKNET.executorName,
        raknetGlobal = RAKNET.globalName,
        hookApi = RAKNET.hookSummary,
        displayFilter = filterBox.Text,
        directionFilter = directionMode,
        packetCount = #exportPackets,
        packets = exportPackets,
    }

    local ok, result = pcall(function()
        if type(writefile) ~= "function" then
            error("this executor does not expose writefile", 0)
        end

        if type(makefolder) == "function" then
            if type(isfolder) ~= "function" or not isfolder("RakNetSpyBeta") then
                pcall(makefolder, "RakNetSpyBeta")
            end
        end

        Extras.exportSerial = Extras.exportSerial + 1
        local path = "RakNetSpyBeta/capture_" .. tostring(DateTime.now().UnixTimestampMillis) .. "_" .. Extras.exportSerial .. ".json"
        writefile(path, HttpService:JSONEncode(document))
        return path
    end)

    if ok then
        showToast(string.format("exported %d packets to %s", #exportPackets, result))
    else
        showToast("export failed: " .. tostring(result), "error")
    end
end
bind(exportButton.MouseButton1Click, Extras.exportJson)

bind(packetList:GetPropertyChangedSignal("CanvasPosition"), function()
    if packetList.CanvasPosition.Y > ROW_HEIGHT then Extras.follow = false; Extras.dirty = true end
    listDirty = true
end)

bind(viewOriginalButton.MouseButton1Click, function()
    if selectedPacket and selectedPacket.originalBytes then
        selectedViewOriginal = not selectedViewOriginal
        detailsDirty = true
    end
end)

bind(copyButton.MouseButton1Click, function()
    if not selectedPacket then
        showToast("select a packet first", "warn")
        return
    end

    local bytes = selectedViewOriginal and selectedPacket.originalBytes or selectedPacket.bytes
    if type(setclipboard) ~= "function" then
        showToast("this executor does not expose setclipboard", "error")
        return
    end

    setclipboard(bytesToHex(bytes or {}, true))
    showToast(string.format("copied %d bytes as hex", #(bytes or {})))
end)

bind(replayButton.MouseButton1Click, function()
    if not RAKNET.canSend then showToast("Capture-only API: packet sending unavailable", "warn"); return end
    if not selectedPacket then
        showToast("select a packet first", "warn")
        return
    end

    local bytes, errorMessage = parseHex(editHexBox.Text)
    if not bytes then
        showToast(errorMessage, "error")
        return
    end

    local ok, sendError = pcall(function()
        RAKNET:send(bytes, selectedPacket.priority, selectedPacket.reliability, selectedPacket.orderingChannel)
    end)

    if ok then
        showToast(string.format("queued %d-byte packet on channel %d", #bytes, selectedPacket.orderingChannel))
    else
        showToast("send failed: " .. tostring(sendError), "error")
    end
end)

bind(repeater.quickButton.MouseButton1Click, function()
    if repeater.running then
        setTab("repeater")
        return
    end

    if repeater:loadSelected(true, true) then
        setTab("repeater")
    end
end)

bind(blockIdButton.MouseButton1Click, function()
    if not selectedPacket then
        showToast("select a packet first", "warn")
        return
    end

    local rule = addRule({
        direction = selectedPacket.direction,
        packetId = selectedPacket.originalId,
        action = "block",
    })

    showToast(string.format("rule #%d blocks %s ID 0x%02X", rule.id, string.upper(selectedPacket.direction), selectedPacket.originalId))
    setTab("rules")
end)

bind(replaceIdButton.MouseButton1Click, function()
    if not selectedPacket then
        showToast("select a packet first", "warn")
        return
    end

    local bytes, errorMessage = parseHex(editHexBox.Text)
    if not bytes then
        showToast(errorMessage, "error")
        return
    end

    local rule = addRule({
        direction = selectedPacket.direction,
        packetId = selectedPacket.originalId,
        action = "replace",
        replacement = bytes,
    })

    showToast(string.format("rule #%d replaces %s ID 0x%02X", rule.id, string.upper(selectedPacket.direction), selectedPacket.originalId))
    setTab("rules")
end)

-- Extend the established UI rather than importing another GUI library.
do
    local buttons = { detailsTabButton, rulesTabButton, repeater.tabButton, statsTabButton }
    for index, button in ipairs(buttons) do
        button.Position = UDim2.new((index - 1) / 5, 3, 0, 4)
        button.Size = UDim2.new(1 / 5, -6, 0, 28)
        button.TextSize = 8
    end
    Extras.tabButton = makeButton(tabBar, "ANALYSIS", UDim2.new(4 / 5, 3, 0, 4), UDim2.new(1 / 5, -6, 0, 28), {
        Name = "AnalysisTabButton", TextSize = 8, Background = COLORS.PanelAlt, Color = COLORS.TextDim, ZIndex = 4,
    })
    Extras.body = create("Frame", {
        Name = "Analysis", BackgroundTransparency = 1, Position = UDim2.fromOffset(0, 36),
        Size = UDim2.new(1, 0, 1, -36), Visible = false, ZIndex = 3, Parent = rightPanel,
    })
    local body = Extras.body
    local function button(name, text, x, y, width)
        return makeButton(body, text, UDim2.new(x, 8, 0, y), UDim2.new(width, -16, 0, 28), {
            Name = name, TextSize = 9, Background = COLORS.PanelAlt, Color = COLORS.Cyan, ZIndex = 4,
        })
    end
    local function input(name, placeholder, x, y, width, text)
        local result = makeInput(body, placeholder, UDim2.new(x, 8, 0, y), UDim2.new(width, -16, 0, 28), {
            Name = name, TextSize = 10, ZIndex = 4,
        })
        result.Text = text or ""
        return result
    end
    Extras.summary = makeLabel(body, "", UDim2.fromOffset(9, 6), UDim2.new(1, -18, 0, 40), {
        Name = "RetentionSummary", Font = FONT_MONO, TextSize = 10, Wrapped = true, ZIndex = 4,
    })
    Extras.limitInput = input("PacketLimitInput", "packet limit", 0, 51, 0.34, tostring(Extras.maxPackets))
    Extras.byteLimitInput = input("ByteLimitInput", "payload MiB", 0.34, 51, 0.33, "8")
    local apply = button("ApplyLimitsButton", "APPLY LIMITS", 0.67, 51, 0.33)
    Extras.followButton = button("FollowButton", "FOLLOW: ON", 0, 86, 0.34)
    Extras.bookmarkButton = button("BookmarkButton", "BOOKMARK", 0.34, 86, 0.33)
    local csv = button("CsvExportButton", "EXPORT CSV", 0.67, 86, 0.33)
    Extras.noteInput = input("PacketNoteInput", "packet note (up to 512 characters)", 0, 122, 0.75)
    local saveNote = button("SaveNoteButton", "SAVE NOTE", 0.75, 122, 0.25)
    Extras.offsetInput = input("DecodeOffsetInput", "offset: 0 or 0x10", 0, 158, 0.34, "0")
    Extras.endianButton = button("EndianButton", "ENDIAN: LE", 0.34, 158, 0.33)
    Extras.pinButton = button("PinCompareButton", "PIN COMPARE", 0.67, 158, 0.33)
    Extras.outputScroll = create("ScrollingFrame", {
        Name = "AnalysisScroll", Position = UDim2.fromOffset(9, 195), Size = UDim2.new(1, -18, 1, -276),
        BackgroundColor3 = COLORS.Background, BorderSizePixel = 0, ScrollBarThickness = 5,
        ScrollingDirection = Enum.ScrollingDirection.XY, CanvasSize = UDim2.fromOffset(0, 0),
        ClipsDescendants = true, ZIndex = 4, Parent = body,
    })
    Extras.output = makeInput(Extras.outputScroll, "", UDim2.fromOffset(0, 0), UDim2.fromOffset(500, 200), {
        Name = "AnalysisOutput", Font = FONT_MONO, TextSize = 10, MultiLine = true, ZIndex = 4,
    })
    Extras.output.TextEditable = false
    Extras.output.TextXAlignment = Enum.TextXAlignment.Left
    Extras.output.TextYAlignment = Enum.TextYAlignment.Top
    Extras.output.TextWrapped = false
    makeLabel(body,
        'FILTERS: bookmarked · note:"spawn" · time>=5 · seq>20\nhex:"83 01" | id:0x85 · !blocked · sys:peer\nSpaces = AND; | / OR = OR. Hex matches whole bytes.\nLimits evict oldest, including bookmarks. Pause leaves rules active.',
        UDim2.new(0, 9, 1, -75), UDim2.new(1, -18, 0, 69), {
            Font = FONT_MONO, TextSize = 9, Color = COLORS.TextDim, ZIndex = 4,
        })

    function Extras.refreshAnalysis()
        Extras.summary.Text = string.format(
            "%d/%d packets | %.2f/%.2f MiB payload\n%d evicted | %d oversized | %s/s | %d errors",
            packets.count, Extras.maxPackets, Extras.retainedBytes / 1048576, Extras.maxBytes / 1048576,
            Extras.evicted, Extras.dropped, formatByteCount(Extras.bytesPerSecond or 0), stats.errors)
        Extras.followButton.Text = Extras.follow and "FOLLOW: ON" or "FOLLOW: OFF"
        Extras.endianButton.Text = "ENDIAN: " .. Extras.endian
        Extras.pinButton.Text = Extras.reference and ("UNPIN #" .. Extras.reference.number) or "PIN COMPARE"
        Extras.bookmarkButton.Text = selectedPacket and selectedPacket.bookmarked and "UNBOOKMARK" or "BOOKMARK"
        if Extras.notePacket ~= selectedPacket then
            Extras.notePacket = selectedPacket
            Extras.noteInput.Text = selectedPacket and selectedPacket.note or ""
        end
        local lines = { "Protocol names/timestamp offsets are heuristic labels." }
        if Extras.filterError then lines[#lines + 1] = "FILTER ERROR: " .. Extras.filterError end
        if lastRuntimeError then lines[#lines + 1] = "LAST CALLBACK ERROR: " .. lastRuntimeError end
        if selectedPacket then
            local bytes = selectedViewOriginal and selectedPacket.originalBytes or selectedPacket.bytes
            bytes = bytes or selectedPacket.bytes
            lines[#lines + 1] = string.format("\nPACKET #%d | %s payload", selectedPacket.number, selectedViewOriginal and "original" or "final")
            lines[#lines + 1] = Extras.decode(bytes, parseNumber(Extras.offsetInput.Text), Extras.endian)
            if Extras.reference then
                lines[#lines + 1] = "\nCOMPARE: pinned -> selected (byte offsets, not fields)"
                lines[#lines + 1] = Extras.diff(Extras.reference.bytes, bytes, 128)
            elseif selectedPacket.originalBytes then
                lines[#lines + 1] = "\nINTERCEPTION DIFF: original -> final"
                lines[#lines + 1] = Extras.diff(selectedPacket.originalBytes, selectedPacket.bytes, 128)
            else lines[#lines + 1] = "\nPin this packet, then select another to compare." end
        else lines[#lines + 1] = "\nSelect a captured packet to decode, annotate or compare." end
        Extras.output.Text = table.concat(lines, "\n")
        local lineCount, longest = 0, 0
        for line in (Extras.output.Text .. "\n"):gmatch("(.-)\n") do
            lineCount, longest = lineCount + 1, math.max(longest, #line)
        end
        local width, height = math.max(400, longest * 7 + 24), math.max(180, lineCount * 15 + 20)
        Extras.output.Size = UDim2.fromOffset(width, height)
        Extras.outputScroll.CanvasSize = UDim2.fromOffset(width, height)
        Extras.dirty = false
    end

    bind(Extras.tabButton.MouseButton1Click, function() setTab("analysis") end)
    bind(apply.MouseButton1Click, function()
        local count, mib = parseNumber(Extras.limitInput.Text), parseNumber(Extras.byteLimitInput.Text)
        if not count or count % 1 ~= 0 or count < 100 or count > 100000 or not mib or mib < 1 or mib > 64 then
            showToast("limits: 100–100000 packets; 1–64 MiB payload (not total Lua heap)", "error"); return
        end
        Extras.maxPackets, Extras.maxBytes = count, math.floor(mib * 1048576)
        while packets.count > count or Extras.retainedBytes > Extras.maxBytes do Extras.evict() end
        local resized = Extras.ring(count)
        for index = 1, packets.count do resized:push(packets:get(index)) end
        packets, filteredPackets = resized, Extras.ring(count)
        Extras.revision = Extras.revision + 1
        filterDirty, Extras.dirty = true, true
        showToast("capture limits applied; oldest records evicted when needed")
    end)
    bind(Extras.followButton.MouseButton1Click, function()
        Extras.follow = not Extras.follow
        if Extras.follow then packetList.CanvasPosition = Vector2.new(0, 0) end
        Extras.dirty, listDirty = true, true
    end)
    bind(Extras.bookmarkButton.MouseButton1Click, function()
        if not selectedPacket then showToast("select a packet first", "warn"); return end
        selectedPacket.bookmarked = not selectedPacket.bookmarked
        Extras.revision = Extras.revision + 1
        Extras.dirty, filterDirty, listDirty = true, true, true
    end)
    bind(saveNote.MouseButton1Click, function()
        if not selectedPacket then showToast("select a packet first", "warn"); return end
        local note = Extras.noteInput.Text
        if #note > 512 then
            local ok, boundary = pcall(utf8.offset, note, 0, 513)
            note = note:sub(1, ok and boundary and boundary - 1 or 512)
        end
        selectedPacket.note = note
        Extras.noteInput.Text = selectedPacket.note
        Extras.revision = Extras.revision + 1
        Extras.dirty, filterDirty = true, true
        showToast("packet note saved; included in JSON/CSV exports")
    end)
    bind(Extras.offsetInput:GetPropertyChangedSignal("Text"), function() Extras.dirty = true end)
    bind(Extras.endianButton.MouseButton1Click, function()
        Extras.endian = Extras.endian == "LE" and "BE" or "LE"
        Extras.dirty = true
    end)
    bind(Extras.pinButton.MouseButton1Click, function()
        if Extras.reference then Extras.reference = nil
        elseif selectedPacket then
            local bytes = selectedViewOriginal and selectedPacket.originalBytes or selectedPacket.bytes
            Extras.reference = { number = selectedPacket.number, bytes = cloneBytes(bytes or selectedPacket.bytes) }
        else showToast("select a packet first", "warn"); return end
        Extras.dirty = true
    end)
    bind(csv.MouseButton1Click, function()
        rebuildFilter()
        if Extras.filterError then showToast(Extras.filterError, "error"); return end
        local lines = { "number,time,direction,id,name,size,priority,reliability,channel,system,blocked,modified,bookmarked,note,hex,requested_delay_ms,actual_delay_ms,delivery_state" }
        for index = 1, filteredPackets.count do
            local packet = filteredPackets:get(index)
            local row = { packet.number, packet.timestamp, packet.direction, string.format("0x%02X", packet.id),
                packet.name, packet.size, packet.priority, packet.reliability, packet.orderingChannel,
                packet.systemIdentifier, packet.blocked, packet.modified, packet.bookmarked == true,
                packet.note or "", bytesToHex(packet.bytes, true), packet.requestedDelayMs or 0, packet.actualDelayMs or 0, packet.deliveryState or "unchanged" }
            for column, value in ipairs(row) do row[column] = Extras.csvCell(value) end
            lines[#lines + 1] = table.concat(row, ",")
        end
        local ok, result = pcall(function()
            if type(writefile) ~= "function" then error("writefile is not exposed", 0) end
            if type(makefolder) == "function" then pcall(makefolder, "RakNetSpyBeta") end
            Extras.exportSerial = Extras.exportSerial + 1
            local path = "RakNetSpyBeta/capture_" .. tostring(DateTime.now().UnixTimestampMillis) .. "_" .. Extras.exportSerial .. ".csv"
            writefile(path, table.concat(lines, "\r\n") .. "\r\n")
            return path
        end)
        showToast(ok and ("CSV exported to " .. result) or ("CSV export failed: " .. tostring(result)), ok and nil or "error")
    end)
end

do
    Delay.bar = create("Frame", { Name = "GlobalDelayBar", BackgroundColor3 = COLORS.PanelAlt,
        BorderSizePixel = 0, Position = UDim2.fromOffset(0, 96), Size = UDim2.new(1, 0, 0, 48),
        Parent = window, ZIndex = 4 })
    Delay.button = makeButton(Delay.bar, "DELAY: OFF", UDim2.fromOffset(12, 7), UDim2.fromOffset(120, 32), {
        Name = "GlobalDelayToggle", TextSize = 11, Background = COLORS.Panel, Color = COLORS.TextDim, ZIndex = 5 })
    Delay.input = makeInput(Delay.bar, "0–5000", UDim2.fromOffset(140, 7), UDim2.fromOffset(72, 32), {
        Name = "GlobalDelayMs", Text = "200", TextSize = 12, ZIndex = 5 })
    makeLabel(Delay.bar, "ms", UDim2.fromOffset(218, 7), UDim2.fromOffset(24, 32), { TextSize = 11, ZIndex = 5 })
    Delay.applyButton = makeButton(Delay.bar, "APPLY", UDim2.fromOffset(246, 7), UDim2.fromOffset(64, 32), {
        Name = "ApplyGlobalDelay", TextSize = 10, ZIndex = 5 })
    Delay.modeLabel = makeLabel(Delay.bar, Delay.canDeliver and "OUT + DISPLAY" or "DISPLAY ONLY",
        UDim2.fromOffset(322, 4), UDim2.fromOffset(145, 21), { TextSize = 11, Font = FONT_BOLD, Color = COLORS.Amber, ZIndex = 5 })
    makeLabel(Delay.bar, "Incoming: display only", UDim2.fromOffset(322, 24), UDim2.fromOffset(158, 17),
        { Name = "IncomingDelayLimitation", TextSize = 9, Color = COLORS.TextDim, ZIndex = 5 })
    Delay.statusLabel = makeLabel(Delay.bar, "", UDim2.fromOffset(487, 5), UDim2.new(1, -499, 0, 37),
        { Name = "GlobalDelayStatus", TextSize = 10, Font = FONT_MONO, ZIndex = 5 })
    Delay.statusLabel.TextWrapped = true
    Delay.statusLabel.TextTruncate = Enum.TextTruncate.AtEnd
    function Delay.refresh()
        Delay.button.Text = Delay.enabled and "DELAY: ON" or "DELAY: OFF"
        setButtonBase(Delay.button, Delay.enabled and COLORS.AmberDark or COLORS.Panel, Delay.enabled and COLORS.Amber or COLORS.TextDim)
        Delay.statusLabel.Text = string.format("%d ms | %d pending | %d released | %d errors\n%s",
            Delay.milliseconds, Delay.pending.count, Delay.released, Delay.errors,
            Delay.lastError or "Off drains pending packets. Applies globally, not just the filter.")
        Delay.statusLabel.TextColor3 = Delay.lastError and COLORS.Red or COLORS.TextDim
        Delay.dirty = false
    end
    bind(Delay.button.MouseButton1Click, function()
        local ok, err = Delay.configure(not Delay.enabled, Delay.input.Text)
        if not ok then showToast(err, "error")
        else showToast(Delay.enabled and ("global delay enabled: " .. Delay.milliseconds .. " ms; inbound display only") or "delay off; pending queue drained") end
        Delay.refresh()
    end)
    bind(Delay.applyButton.MouseButton1Click, function()
        local value = parseNumber(Delay.input.Text)
        if not value or value % 1 ~= 0 or value < 0 or value > 5000 then showToast("delay: enter 0–5000 whole milliseconds", "error"); return end
        Delay.milliseconds = value
        Delay.input.Text = tostring(value)
        Delay.refresh()
        showToast("delay set to " .. value .. " ms; queued packets keep their deadlines")
    end)
    Delay.refresh()
end

do
    local buttons = { detailsTabButton, rulesTabButton, repeater.tabButton, statsTabButton, Extras.tabButton }
    for i, button in ipairs(buttons) do
        button.Position, button.Size = UDim2.new((i - 1) / 6, 2, 0, 4), UDim2.new(1 / 6, -4, 0, 28)
        button.TextSize = 8
    end
    Scanner.tabButton = makeButton(tabBar, "SCANNER", UDim2.new(5 / 6, 2, 0, 4), UDim2.new(1 / 6, -4, 0, 28), {
        Name = "ScannerTabButton", TextSize = 8, Background = COLORS.PanelAlt, Color = COLORS.TextDim, ZIndex = 4,
    })
    Scanner.body = create("Frame", { Name = "Scanner", BackgroundTransparency = 1,
        Position = UDim2.fromOffset(0, 36), Size = UDim2.new(1, 0, 1, -36), Visible = false, ZIndex = 3, Parent = rightPanel })
    local body = Scanner.body
    Scanner.summary = makeLabel(body, "", UDim2.fromOffset(10, 6), UDim2.new(1, -20, 0, 58), {
        Name = "ScannerSummary", TextSize = 10, Font = FONT_MONO, Wrapped = true, ZIndex = 4,
    })
    local function action(name, text, x)
        return makeButton(body, text, UDim2.new(x, 8, 0, 68), UDim2.new(1 / 3, -16, 0, 28), {
            Name = name, TextSize = 9, Background = COLORS.PanelAlt, Color = COLORS.Cyan, ZIndex = 4 })
    end
    Scanner.toggle = action("ScannerToggle", "SCAN: ON", 0)
    local clear = action("ScannerClear", "CLEAR", 1 / 3)
    local export = action("ScannerExport", "EXPORT JSON", 2 / 3)
    Scanner.filter = makeInput(body, "Filter title / rule / IN / OUT / REVIEW / INFO", UDim2.fromOffset(8, 103), UDim2.new(1, -16, 0, 27), {
        Name = "ScannerFilter", TextSize = 10, ZIndex = 4 })
    Scanner.list = create("ScrollingFrame", { Name = "ScannerFindings", BackgroundColor3 = COLORS.Background,
        BorderSizePixel = 0, Position = UDim2.fromOffset(8, 138), Size = UDim2.new(1, -16, 0, 120),
        CanvasSize = UDim2.fromOffset(0, 0), ScrollBarThickness = 5, ClipsDescendants = true, ZIndex = 4, Parent = body })
    Scanner.empty = makeLabel(Scanner.list, "No findings yet. Passive scanning is automatic.", UDim2.fromOffset(8, 8), UDim2.new(1, -16, 0, 50), {
        Name = "ScannerEmpty", TextSize = 11, Wrapped = true, Color = COLORS.TextDim, ZIndex = 5 })
    Scanner.outputScroll = create("ScrollingFrame", { Name = "ScannerDetailScroll", BackgroundColor3 = COLORS.Background,
        BorderSizePixel = 0, Position = UDim2.fromOffset(8, 267), Size = UDim2.new(1, -16, 1, -307),
        CanvasSize = UDim2.fromOffset(0, 0), ScrollBarThickness = 5, ClipsDescendants = true, ZIndex = 4, Parent = body })
    Scanner.output = makeInput(Scanner.outputScroll, "", UDim2.fromOffset(5, 5), UDim2.new(1, -17, 0, 360), {
        Name = "ScannerDetail", TextSize = 11, Font = FONT_MONO, MultiLine = true, ZIndex = 5 })
    Scanner.output.TextEditable, Scanner.output.TextWrapped, Scanner.output.RichText = false, true, false
    Scanner.output.TextXAlignment, Scanner.output.TextYAlignment = Enum.TextXAlignment.Left, Enum.TextYAlignment.Top
    makeLabel(body, "PASSIVE HEURISTICS ONLY · No findings does not mean secure.\nREVIEW = investigate; confidence rates the pattern, not a flaw.", UDim2.new(0, 9, 1, -35), UDim2.new(1, -18, 0, 32), {
        Name = "ScannerDisclaimer", TextSize = 9, Wrapped = true, Color = COLORS.TextDim, ZIndex = 4 })
    Scanner.rows = {}
    -- A fixed pool covers the 120px viewport; scrolling remaps rows, not connections.
    for i = 1, 6 do
        local row = makeButton(Scanner.list, "", UDim2.fromOffset(0, 0), UDim2.new(1, -7, 0, 27), {
            Name = "ScannerRow" .. i, TextSize = 10, Background = COLORS.PanelAlt, Color = COLORS.TextDim, ZIndex = 5 })
        row.TextXAlignment, row.RichText, row.TextTruncate = Enum.TextXAlignment.Left, false, Enum.TextTruncate.AtEnd
        local entry = { button = row }
        Scanner.rows[i] = entry
        bind(row.MouseButton1Click, function() Scanner.selected = entry.finding; Scanner.revision = Scanner.revision + 1 end)
    end
    function Scanner.refresh()
        Scanner.toggle.Text = Scanner.enabled and "SCAN: ON" or "SCAN: PAUSED"
        setButtonBase(Scanner.toggle, Scanner.enabled and COLORS.GreenDark or COLORS.PanelAlt, Scanner.enabled and COLORS.Green or COLORS.TextDim)
        Scanner.summary.Text = string.format("%d scanned (IN %d / OUT %d) · %d findings · %d queued\n%d skipped · %d truncated · %d evicted · %d errors\n%s · %s · %s; read-only samples %d",
            Scanner.scanned, Scanner.inbound, Scanner.outbound, Scanner.findings.count, Scanner.queue.count,
            Scanner.dropped, Scanner.truncated, Scanner.evicted, Scanner.errors,
            RAKNET.globalName, RAKNET.attached.out and "OUT" or "no OUT", RAKNET.attached["in"] and "IN" or "no IN", Compat.readOnlyPackets)
        local filtered, needle = {}, Scanner.filter.Text:lower():sub(1, 128)
        for i = Scanner.findings.count, 1, -1 do
            local finding = Scanner.findings:get(i)
            local haystack = (finding.title .. " " .. finding.rule .. " " .. finding.direction .. " " .. finding.severity):lower()
            if haystack:find(needle, 1, true) then table.insert(filtered, finding) end
        end
        Scanner.empty.Visible = #filtered == 0
        Scanner.empty.Text = Scanner.findings.count > 0 and "No findings match this filter." or "No findings yet. Traffic is still reviewed automatically."
        Scanner.list.CanvasSize = UDim2.fromOffset(0, #filtered * 29)
        local first = math.max(0, math.min(math.floor(Scanner.list.CanvasPosition.Y / 29), math.max(0, #filtered - 1)))
        for i, entry in ipairs(Scanner.rows) do
            local index, finding = first + i, filtered[first + i]
            entry.finding, entry.button.Visible = finding, finding ~= nil
            if finding then
                entry.button.Position = UDim2.fromOffset(0, (index - 1) * 29)
                entry.button.Text = string.format(" %s · %s 0x%02X · %s ×%d", finding.severity, finding.direction:upper(), finding.packetId, finding.title, finding.count)
                setButtonBase(entry.button, Scanner.selected == finding and COLORS.Selected or COLORS.PanelAlt, finding.severity == "REVIEW" and COLORS.Amber or COLORS.TextDim)
            end
        end
        local f = Scanner.selected
        if f and Scanner.byKey[f.key] ~= f then f = nil; Scanner.selected = nil end
        local lines = { "AUTOMATIC PASSIVE SCANNER", "", Scanner.scope,
            "", "Scans both available directions before intercept rules; independent of display filters, capture pause, and display delay.",
            "", "Detection: " .. RAKNET.label .. " / " .. RAKNET.hookSummary,
            "Send capability: " .. tostring(RAKNET.canSend) .. " (" .. RAKNET.sendSignature .. ")",
            "Raw buffer/string/array callbacks are capture-only. Incoming delivery delay remains display-only.",
            "", "Select a finding above for evidence and review guidance. Values are redacted in scanner reports; ordinary capture exports still contain raw packets." }
        if f then
            lines = { f.title, f.severity .. " | confidence: " .. f.confidence, f.validation,
                string.format("%s / ID 0x%02X / %d occurrences / %.3fs to %.3fs", f.direction:upper(), f.packetId, f.count, f.firstSeen, f.lastSeen),
                "", "EVIDENCE (values omitted)", f.evidence, "", "INTERPRETATION", f.explanation, "", "REVIEW", f.recommendation,
                "", "Observation IDs " .. f.firstObservation .. "–" .. f.lastObservation .. " (not capture-row numbers)." }
        end
        if #Compat.diagnostics > 0 then table.insert(lines, "\nAPI NOTES\n" .. table.concat(Compat.diagnostics, "\n")) end
        Scanner.output.Text = table.concat(lines, "\n")
        local width = math.max(120, Scanner.outputScroll.AbsoluteSize.X - 26)
        local chars, count = math.max(16, math.floor(width / 7)), 0
        for line in (Scanner.output.Text .. "\n"):gmatch("(.-)\n") do count = count + math.max(1, math.ceil(#line / chars)) end
        local height = math.max(200, count * 16 + 24)
        Scanner.output.Size, Scanner.outputScroll.CanvasSize = UDim2.new(1, -17, 0, height), UDim2.fromOffset(0, height + 10)
    end
    bind(Scanner.tabButton.MouseButton1Click, function() setTab("scanner"); Scanner.refresh() end)
    bind(Scanner.toggle.MouseButton1Click, function() Scanner.setEnabled(not Scanner.enabled); Scanner.refresh() end)
    bind(clear.MouseButton1Click, function() Scanner.clear(); Scanner.list.CanvasPosition = Vector2.new(0, 0); Scanner.refresh() end)
    bind(Scanner.filter:GetPropertyChangedSignal("Text"), function() Scanner.list.CanvasPosition = Vector2.new(0, 0); Scanner.refresh() end)
    bind(Scanner.list:GetPropertyChangedSignal("CanvasPosition"), Scanner.refresh)
    bind(export.MouseButton1Click, function()
        local ok, err = pcall(function()
            local document = HttpService:JSONEncode(Scanner.snapshot())
            Extras.exportSerial = Extras.exportSerial + 1
            if type(writefile) == "function" then
                if type(makefolder) == "function" then pcall(makefolder, "RakNetSpyBeta") end
                writefile("RakNetSpyBeta/scanner_" .. tostring(DateTime.now().UnixTimestampMillis) .. "_" .. Extras.exportSerial .. ".json", document)
                showToast("redacted scanner report exported")
            elseif type(setclipboard) == "function" then setclipboard(document); showToast("redacted scanner report copied")
            else error("File and clipboard export APIs are unavailable", 0) end
        end)
        if not ok then showToast("scanner export failed: " .. tostring(err), "error") end
    end)
end

local dragging = false
local dragOrigin
local shellOrigin
local resizing = false
local resizeOrigin
local sizeOrigin
local expandedHeight = initialHeight
local minimized = false

local function clampShellPosition(position)
    local currentViewport = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or viewport
    local width = shell.Size.X.Offset
    local height = shell.Size.Y.Offset
    local x = math.clamp(position.X.Offset, -width + 120, currentViewport.X - 120)
    local y = math.clamp(position.Y.Offset, 0, currentViewport.Y - 42)
    return UDim2.fromOffset(x, y)
end

bind(topBar.InputBegan, function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging = true
        dragOrigin = input.Position
        shellOrigin = shell.Position
    end
end)

bind(resizeHandle.InputBegan, function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 and not minimized then
        resizing = true
        resizeOrigin = input.Position
        sizeOrigin = Vector2.new(shell.Size.X.Offset, shell.Size.Y.Offset)
    end
end)

bind(UserInputService.InputChanged, function(input)
    if input.UserInputType ~= Enum.UserInputType.MouseMovement then
        return
    end

    if dragging then
        local delta = input.Position - dragOrigin
        shell.Position = clampShellPosition(UDim2.fromOffset(shellOrigin.X.Offset + delta.X, shellOrigin.Y.Offset + delta.Y))
    elseif resizing then
        local currentViewport = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or viewport
        local delta = input.Position - resizeOrigin
        local width = math.clamp(sizeOrigin.X + delta.X, 860, math.max(860, currentViewport.X - shell.Position.X.Offset - 12))
        local height = math.clamp(sizeOrigin.Y + delta.Y, 700, math.max(700, currentViewport.Y - shell.Position.Y.Offset - 12))
        shell.Size = UDim2.fromOffset(width, height)
        expandedHeight = height
        listDirty = true
    end
end)

bind(UserInputService.InputEnded, function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging = false
        resizing = false
    end
end)

bind(minimizeButton.MouseButton1Click, function()
    minimized = not minimized
    toolbar.Visible = not minimized
    Delay.bar.Visible = not minimized
    content.Visible = not minimized
    statusBar.Visible = not minimized
    resizeHandle.Visible = not minimized
    shell.Size = UDim2.fromOffset(shell.Size.X.Offset, minimized and 46 or expandedHeight)
    minimizeButton.Text = minimized and "□" or "—"
end)

bind(closeButton.MouseButton1Click, function()
    shutdown()
end)

bind(UserInputService.InputBegan, function(input, processed)
    if UserInputService:GetFocusedTextBox() then return end
    if input.KeyCode == Enum.KeyCode.RightShift then
        screenGui.Enabled = not screenGui.Enabled
        return
    end

    if processed then
        return
    end

    if input.KeyCode == Enum.KeyCode.F and (UserInputService:IsKeyDown(Enum.KeyCode.LeftControl) or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)) then
        screenGui.Enabled = true
        filterBox:CaptureFocus()
    end
end)

local lastStatsRefresh = 0
local lastRuleRefresh = 0
local lastListRefresh = 0
local LIST_REFRESH_INTERVAL = 0.05

bind(RunService.Heartbeat, function()
    if not alive then
        return
    end

    local now = os.clock()
    Delay.pump(now)
    Scanner.pump()
    if activeTab == "scanner" and screenGui.Enabled and not minimized and now - Scanner.lastRefresh >= 0.25 then
        Scanner.lastRefresh = now; Scanner.refresh()
    end
    if Delay.dirty then Delay.refresh() end

    if filterDirty and now - Extras.lastFilterRefresh >= 0.1 then
        Extras.lastFilterRefresh = now
        rebuildFilter()
    end

    if listDirty and screenGui.Enabled and not minimized
        and now - lastListRefresh >= LIST_REFRESH_INTERVAL then
        lastListRefresh = now
        renderRows()
    end
    if Extras.dirty and activeTab == "analysis" then Extras.refreshAnalysis() end

    if detailsDirty and activeTab == "details" then
        updateDetails()
    end

    if activeTab == "repeater" and (repeater.dirty or repeater.running) and now - repeater.lastRefresh >= 0.05 then
        repeater:refresh()
    end

    if rulesDirty and activeTab == "rules" and now - lastRuleRefresh >= 0.12 then
        lastRuleRefresh = now
        refreshRules()
    end

    if (statsDirty or activeTab == "stats") and now - lastStatsRefresh >= 0.25 then
        lastStatsRefresh = now
        refreshStats()
    end

    if Extras.filterError then statusLeft.Text = "filter: " .. Extras.filterError
    elseif Extras.filterMessageShown then updateCaptureButton() end
    Extras.filterMessageShown = Extras.filterError ~= nil
    if lastRuntimeError then
        hookStatusPill.BackgroundColor3 = COLORS.RedDark
        hookStatusDot.BackgroundColor3 = COLORS.Red
        hookStatusText.TextColor3 = COLORS.Red
        hookStatusText.Text = "HOOK ERROR"
        statusLeft.Text = "callback error · " .. lastRuntimeError
    end
end)

shutdown = function()
    if not alive then
        return
    end

    Delay.configure(false) -- Drain real outgoing holds before unregistering their hook.
    alive = false
    Scanner.setEnabled(false)
    Scanner.clear()
    hooksLive = false
    repeater:stop("shutdown", false)

    if sendSubscription then
        pcall(function()
            RAKNET:disconnectSend(sendSubscription)
        end)
        sendSubscription = nil
    end

    if receiveSubscription then
        pcall(function()
            RAKNET:disconnectReceive(receiveSubscription)
        end)
        receiveSubscription = nil
    end

    disconnectRuleRows()

    for _, connection in ipairs(bindings) do
        pcall(function()
            connection:Disconnect()
        end)
    end
    table.clear(bindings)

    packets:clear()
    filteredPackets:clear()
    selectedPacket = nil
    Extras.reference = nil
    repeater.source, repeater.snapshot = nil, nil
    for _, entry in ipairs(rowPool) do entry.packet = nil end
    if Extras.environment.__RakNetSpyBetaSession == Extras.session then
        Extras.environment.__RakNetSpyBetaSession = nil
    end
    if screenGui then
        screenGui:Destroy()
        screenGui = nil
    end
end

Extras.session = { shutdown = shutdown, version = Extras.version, setDelay = Delay.configure, delayStatus = Delay.snapshot, scannerStatus = Scanner.snapshot, setScanner = Scanner.setEnabled }
Extras.environment.__RakNetSpyBetaSession = Extras.session
bind(screenGui.Destroying, shutdown)

if LIVE_STATE and LIVE_STATE.onCleanup then
    LIVE_STATE.onCleanup(shutdown)
end

local hookSetup = {}
hookSetup.sendOk, hookSetup.sendError = pcall(function() sendSubscription = RAKNET:connectSend(onSend) end)
hookSetup.receiveOk, hookSetup.receiveError = pcall(function() receiveSubscription = RAKNET:connectReceive(onReceive) end)
if not hookSetup.sendOk then table.insert(Compat.diagnostics, tostring(hookSetup.sendError)) end
if not hookSetup.receiveOk then table.insert(Compat.diagnostics, tostring(hookSetup.receiveError)) end
if hookSetup.sendOk or hookSetup.receiveOk then
    hooksLive = true
    hookStatusPill.BackgroundColor3 = COLORS.GreenDark
    hookStatusDot.BackgroundColor3 = COLORS.Green
    hookStatusText.TextColor3 = COLORS.Green
    hookStatusText.Text = hookSetup.sendOk and (hookSetup.receiveOk and "HOOKS LIVE" or "OUT ONLY") or "IN ONLY"
    Delay.canDeliver = Delay.canDeliver and hookSetup.sendOk
    showToast("capture attached via " .. RAKNET.hookSummary .. "; passive scanner ON")
else
    shutdown()
    Compat.popup("Capture hook setup failed. " .. table.concat(Compat.diagnostics, "; "))
    return
end
if not RAKNET.canSend then
    replayButton.Text, repeater.startButton.Text = "SEND UNAVAILABLE", "SEND UNAVAILABLE"
    setButtonBase(replayButton, COLORS.PanelAlt, COLORS.TextFaint)
    setButtonBase(repeater.startButton, COLORS.PanelAlt, COLORS.TextFaint)
end
Scanner.refresh()

updateCaptureButton()
rebuildFilter()
renderRows()
updateDetails()
repeater:refresh()
refreshStats()

print(
    "[RAKNET SPY 3.3] loaded via "
        .. RAKNET.label
        .. " · "
        .. RAKNET.hookSummary
        .. " · RightShift toggles the interface · Ctrl+F focuses the display filter"
)
