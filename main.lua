local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")

local ok_json, json = pcall(require, "json")
local ok_socket, socket = pcall(require, "socket")
local ok_http, http = pcall(require, "socket.http")
local ok_https, https = pcall(require, "ssl.https")
local ok_ltn12, ltn12 = pcall(require, "ltn12")
local ok_qr, QRWidget = pcall(require, "ui/widget/qrwidget")

local DEFAULT_BASE_URL = "https://generativelanguage.googleapis.com/v1beta"
local DEFAULT_MODEL = "gemini-2.5-flash"

local StoryGraph = WidgetContainer:extend{
    name = "storygraph",
}

local function configPath()
    return DataStorage:getSettingsDir() .. "/storygraph_config.lua"
end

local function keyFilePath()
    return DataStorage:getSettingsDir() .. "/storygraph_key.txt"
end

local function readPlaintextKey()
    local f = io.open(keyFilePath(), "r")
    if not f then return "" end
    local k = (f:read("*a") or ""):gsub("%s+", "")
    f:close()
    return k
end

local function loadConfig()
    local s = LuaSettings:open(configPath())
    local cfg = s:readSetting("ai") or {}
    local file_key = readPlaintextKey()
    return {
        base_url = (cfg.base_url and cfg.base_url ~= "") and cfg.base_url or DEFAULT_BASE_URL,
        model = (cfg.model and cfg.model ~= "") and cfg.model or DEFAULT_MODEL,
        api_key = (cfg.api_key and cfg.api_key ~= "") and cfg.api_key or file_key,
    }
end

local function saveConfig(cfg)
    local s = LuaSettings:open(configPath())
    s:saveSetting("ai", cfg)
    s:flush()
end

local function fileExists(path)
    if not path or path == "" then return false end
    return lfs.attributes(path, "mode") == "file"
end

local function getSidecarCandidates(doc_file)
    if not doc_file then return {} end
    local dir, fname = doc_file:match("^(.*[/\\])([^/\\]+)$")
    if not dir then
        dir = ""
        fname = doc_file
    end
    local base = fname:gsub("%.[^%.]+$", "")
    return {
        dir .. base .. ".storygraph.lua",
        dir .. base .. ".sdr/" .. base .. ".storygraph.lua",
    }
end

local function findSidecarPath(doc_file)
    for _i, p in ipairs(getSidecarCandidates(doc_file)) do
        if fileExists(p) then return p end
    end
    return nil
end

local function luaStr(s)
    s = tostring(s or ""):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "")
    return '"' .. s .. '"'
end

local function writeLuaGraph(out_path, meta, nodes, edges)
    local f = io.open(out_path, "w")
    if not f then return false end
    f:write("return {\n  meta = {\n")
    f:write("    title = " .. luaStr(meta.title) .. ",\n")
    f:write("    mode = " .. luaStr(meta.mode or "llm") .. ",\n")
    f:write("    total_vpages = " .. tostring(meta.total_vpages or 1) .. ",\n")
    f:write("  },\n  nodes = {\n")
    for _i, n in ipairs(nodes) do
        local al = {}
        for _j, a in ipairs(n.aliases or {}) do
            al[#al + 1] = luaStr(a)
        end
        f:write(string.format(
            "    { id = %s, name = %s, aliases = { %s }, first_seen_page = %d, first_seen_pct = %.4f },\n",
            luaStr(n.id), luaStr(n.name), table.concat(al, ", "), n.first_seen_page or 1, n.first_seen_pct or 0
        ))
    end
    f:write("  },\n  edges = {\n")
    for _i, e in ipairs(edges) do
        f:write(string.format(
            "    { source = %s, target = %s, event = %s, page = %d, pct = %.4f },\n",
            luaStr(e.source), luaStr(e.target), luaStr(e.event), e.page or 1, e.pct or 0
        ))
    end
    f:write("  },\n}\n")
    f:close()
    return true
end

function StoryGraph:init()
    self.building = false
    self.build_cb = nil
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    if self.ui and self.ui.highlight then
        self.ui.highlight:addToHighlightDialog("11_storygraph", function(this)
            return {
                text = _("StoryGraph (Past Events)"),
                enabled = this.selected_text ~= nil and this.selected_text.text ~= nil,
                callback = function()
                    local q = this.selected_text and this.selected_text.text or ""
                    this:onClose()
                    self:lookupEntity(q)
                end,
            }
        end)
    end
end

function StoryGraph:onDispatcherRegisterActions()
    Dispatcher:registerAction("storygraph_page_entities", {
        category = "none",
        event = "StoryGraphPageEntities",
        title = _("Who's on This Page? (Spoiler-Safe)"),
        general = true,
    })
end

function StoryGraph:addToMainMenu(menu_items)
    menu_items.story_graph = {
        text = _("StoryGraph"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Who's on This Page? (Spoiler-Safe)"),
                callback = function() self:onStoryGraphPageEntities() end,
            },
            {
                text = _("AI Settings & Build"),
                callback = function() self:showAiMenu() end,
            },
        },
    }
end

function StoryGraph:getProgress()
    local doc = self.ui and self.ui.document
    local cur_page = (self.view and self.view.state and self.view.state.page) or 1
    local total = 1
    if doc and doc.getPageCount then
        local ok, cnt = pcall(function() return doc:getPageCount() end)
        if ok and type(cnt) == "number" and cnt > 0 then total = cnt end
    end
    local pct = math.min(1.0, math.max(0.0, cur_page / total))
    return cur_page, total, pct
end

function StoryGraph:loadGraphLazy()
    local doc = self.ui and self.ui.document
    local doc_file = doc and doc.file
    if not doc_file then return nil end
    local spath = findSidecarPath(doc_file)
    if not spath then return nil end
    local ok, graph = pcall(dofile, spath)
    if not ok or type(graph) ~= "table" then return nil end
    return graph
end

function StoryGraph:findMatchingNode(graph, query, cur_pct)
    if not graph or type(graph.nodes) ~= "table" then return nil end
    local q = query:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""):lower()
    if q == "" then return nil end

    local partial = nil
    for _i, node in ipairs(graph.nodes) do
        if (node.first_seen_pct or 0) <= cur_pct then
            local nm = (node.name or ""):lower()
            if nm == q then return node end
            for _j, al in ipairs(node.aliases or {}) do
                if al:lower() == q then return node end
            end
            if not partial and (nm:find(q, 1, true) or q:find(nm, 1, true)) then
                partial = node
            end
        end
    end
    return partial
end

function StoryGraph:getSafeHistory(graph, node_id, cur_pct)
    local events = {}
    local connected = {}
    local seen_conn = {}
    local safe_nodes = {}

    for _i, n in ipairs(graph.nodes or {}) do
        if (n.first_seen_pct or 0) <= cur_pct then
            safe_nodes[n.id] = n
        end
    end

    for _i, e in ipairs(graph.edges or {}) do
        if (e.pct or 0) <= cur_pct then
            if e.source == node_id or e.target == node_id then
                events[#events + 1] = e
                local other_id = (e.source == node_id) and e.target or e.source
                if safe_nodes[other_id] and not seen_conn[other_id] then
                    seen_conn[other_id] = true
                    connected[#connected + 1] = { id = other_id, name = safe_nodes[other_id].name, page = e.page or 1 }
                end
            end
        end
    end
    return events, connected, safe_nodes
end

function StoryGraph:lookupEntity(raw_query)
    local cur_page, _total, cur_pct = self:getProgress()
    local graph = self:loadGraphLazy()
    if not graph then
        UIManager:show(InfoMessage:new{
            text = _("No .storygraph.lua found for this book.\nRun build_storygraph.py or use Tools -> StoryGraph -> AI Settings & Build."),
            timeout = 3,
        })
        return
    end

    local node = self:findMatchingNode(graph, raw_query, cur_pct)
    if not node then
        graph = nil
        collectgarbage("step", 20)
        UIManager:show(InfoMessage:new{
            text = string.format(_("No prior StoryGraph entry for \"%s\" up to page %d."), raw_query, cur_page),
            timeout = 2.5,
        })
        return
    end

    self:showNodeModal(graph, node, cur_page, cur_pct, {})
end

function StoryGraph:showNodeModal(graph, node, cur_page, cur_pct, history_stack)
    local events, connected, safe_nodes = self:getSafeHistory(graph, node.id, cur_pct)

    local lines = {}
    if node.aliases and #node.aliases > 0 then
        lines[#lines + 1] = _("Aliases: ") .. table.concat(node.aliases, ", ")
    end
    lines[#lines + 1] = string.format(_("First seen: p. %d (Spoiler-safe up to p. %d)"), node.first_seen_page or 1, cur_page)
    lines[#lines + 1] = ""
    if #events == 0 then
        lines[#lines + 1] = _("No recorded interactions prior to this page.")
    else
        local limit = math.min(#events, 14)
        for i = 1, limit do
            local ev = events[i]
            lines[#lines + 1] = string.format("• p. %d: %s", ev.page or 1, ev.event or "")
        end
        if #events > limit then
            lines[#lines + 1] = string.format(_("...and %d earlier events."), #events - limit)
        end
    end

    local sw = (Device.screen and Device.screen:getWidth()) or 600
    local sh = (Device.screen and Device.screen:getHeight()) or 800
    local card_w = math.floor(sw * 0.90)
    local inner_w = card_w - (Size.padding.large * 2) - (Size.border.window * 2)

    local modal = InputContainer:new{ dimen = Geom:new{ w = sw, h = sh } }

    local function closeModal(keep_graph)
        UIManager:close(modal)
        modal = nil
        if not keep_graph then
            graph = nil
            safe_nodes = nil
            collectgarbage("collect")
        end
    end

    local header = TextWidget:new{
        text = node.name,
        face = Font:getFace("smallinfofont", 20),
        fgcolor = Blitbuffer.COLOR_BLACK,
        bold = true,
    }
    local body = TextBoxWidget:new{
        text = table.concat(lines, "\n"),
        face = Font:getFace("cfont", 16),
        width = inner_w,
        height = math.floor(sh * 0.48),
        fgcolor = Blitbuffer.COLOR_BLACK,
    }

    local vgroup = VerticalGroup:new{
        align = "left",
        header,
        VerticalSpan:new{ width = Size.span.vertical_default },
        body,
    }

    -- Connected entity traversal buttons (max 4 shown for clean E-Ink fit)
    if #connected > 0 then
        vgroup[#vgroup + 1] = VerticalSpan:new{ width = Size.span.vertical_default }
        local row1 = HorizontalGroup:new{}
        local max_conn = math.min(#connected, 3)
        local cbtn_w = math.floor((inner_w - (Size.span.horizontal_default * (max_conn - 1))) / max_conn)
        for idx = 1, max_conn do
            local conn = connected[idx]
            if idx > 1 then
                row1[#row1 + 1] = HorizontalSpan:new{ width = Size.span.horizontal_default }
            end
            row1[#row1 + 1] = Button:new{
                text = string.format("%s (p.%d)", conn.name, conn.page),
                width = cbtn_w,
                callback = function()
                    local next_node = safe_nodes[conn.id]
                    if next_node then
                        history_stack[#history_stack + 1] = node
                        closeModal(true)
                        self:showNodeModal(graph, next_node, cur_page, cur_pct, history_stack)
                    end
                end,
            }
        end
        vgroup[#vgroup + 1] = row1
    end

    -- Footer: Back + Close
    vgroup[#vgroup + 1] = VerticalSpan:new{ width = Size.span.vertical_default }
    local has_back = #history_stack > 0
    local fbtn_w = has_back and math.floor((inner_w - Size.span.horizontal_default) / 2) or inner_w
    local footer = HorizontalGroup:new{}
    if has_back then
        footer[#footer + 1] = Button:new{
            text = _("Back"),
            width = fbtn_w,
            callback = function()
                local prev = table.remove(history_stack)
                closeModal(true)
                self:showNodeModal(graph, prev, cur_page, cur_pct, history_stack)
            end,
        }
        footer[#footer + 1] = HorizontalSpan:new{ width = Size.span.horizontal_default }
    end
    footer[#footer + 1] = Button:new{
        text = _("Close"),
        width = fbtn_w,
        callback = function() closeModal(false) end,
    }
    vgroup[#vgroup + 1] = footer

    local card = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        color = Blitbuffer.COLOR_BLACK,
        bordersize = Size.border.window,
        radius = Size.radius.window,
        padding = Size.padding.large,
        vgroup,
    }
    local card_sz = card:getSize()
    local card_h = card_sz and card_sz.h or math.floor(sh * 0.65)
    local card_x = math.floor((sw - card_w) / 2)
    local card_y = math.floor((sh - card_h) / 2)
    card.dimen = Geom:new{ x = card_x, y = card_y, w = card_w, h = card_h }

    modal[1] = WidgetContainer:new{
        dimen = Geom:new{ w = sw, h = sh },
        paintTo = function(_wc, bb) card:paintTo(bb, card_x, card_y) end,
    }
    modal.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = Geom:new{ x = 0, y = 0, w = sw, h = sh } } },
    }
    function modal:onTap(_arg, ges)
        if ges and ges.pos and card and card.dimen then
            local p, d = ges.pos, card.dimen
            if p.x < d.x or p.x > (d.x + d.w) or p.y < d.y or p.y > (d.y + d.h) then
                closeModal(false)
                return true
            end
        end
        return false
    end

    UIManager:show(modal)
end

function StoryGraph:onStoryGraphPageEntities()
    local cur_page, _total, cur_pct = self:getProgress()
    local graph = self:loadGraphLazy()
    if not graph then
        UIManager:show(InfoMessage:new{
            text = _("No .storygraph.lua found for this book."),
            timeout = 2.5,
        })
        return
    end

    local safe_list = {}
    for _i, n in ipairs(graph.nodes or {}) do
        if (n.first_seen_pct or 0) <= cur_pct then
            safe_list[#safe_list + 1] = n
        end
    end

    if #safe_list == 0 then
        graph = nil
        collectgarbage("step", 20)
        UIManager:show(InfoMessage:new{
            text = string.format(_("No entities recorded up to page %d."), cur_page),
            timeout = 2,
        })
        return
    end

    local menu
    local items = {}
    for _i, node in ipairs(safe_list) do
        local target_node = node
        items[#items + 1] = {
            text = string.format("%s (First seen: p.%d)", target_node.name, target_node.first_seen_page or 1),
            callback = function()
                if menu then UIManager:close(menu) end
                self:showNodeModal(graph, target_node, cur_page, cur_pct, {})
            end,
        }
    end

    menu = Menu:new{
        title = string.format(_("Known Entities up to Page %d"), cur_page),
        item_table = items,
        onCloseWidget = function()
            graph = nil
            collectgarbage("step", 20)
        end,
    }
    UIManager:show(menu)
end

function StoryGraph:showAiMenu()
    local cfg = loadConfig()
    local dlg
    dlg = ButtonDialog:new{
        title = _("StoryGraph AI Settings & Build"),
        buttons = {
            { { text = _("Set Base URL (" .. cfg.base_url .. ")"), callback = function() UIManager:close(dlg); self:promptSetting("base_url", _("API Base URL"), cfg.base_url) end } },
            { { text = _("Set Model (" .. cfg.model .. ")"), callback = function() UIManager:close(dlg); self:promptSetting("model", _("Model Name"), cfg.model) end } },
            { { text = _("Set API Key (or use storygraph_key.txt)"), callback = function() UIManager:close(dlg); self:promptSetting("api_key", _("API Key"), cfg.api_key) end } },
            { { text = _("Receive Key from Phone (Wi-Fi)"), callback = function() UIManager:close(dlg); self:startKeyReceiver() end } },
            { { text = _("Build Graph Up to Current Page"), callback = function() UIManager:close(dlg); self:buildOnDevice(false) end } },
            { { text = _("Build Full Book Graph"), callback = function() UIManager:close(dlg); self:buildOnDevice(true) end } },
        },
    }
    UIManager:show(dlg)
end

function StoryGraph:promptSetting(field, title, current)
    local dlg
    dlg = InputDialog:new{
        title = title,
        input = current or "",
        buttons = {
            {
                { text = _("Cancel"), callback = function() UIManager:close(dlg) end },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local val = dlg:getInputText()
                        UIManager:close(dlg)
                        local cfg = loadConfig()
                        cfg[field] = val
                        saveConfig(cfg)
                        UIManager:show(InfoMessage:new{ text = _("Saved StoryGraph AI setting."), timeout = 1.5 })
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function StoryGraph:callAiEndpoint(cfg, prompt)
    if not ok_json or not ok_ltn12 then
        return nil, _("JSON / ltn12 libraries unavailable.")
    end
    local is_gemini = cfg.base_url:find("generativelanguage.googleapis.com", 1, true) ~= nil
    local url, payload, headers
    if is_gemini then
        url = cfg.base_url:gsub("/$", "") .. "/models/" .. cfg.model .. ":generateContent?key=" .. cfg.api_key
        payload = json.encode({
            contents = { { parts = { { text = prompt } } } },
            generationConfig = { responseMimeType = "application/json", temperature = 0.1 },
        })
        headers = { ["Content-Type"] = "application/json", ["Content-Length"] = tostring(#payload) }
    else
        url = cfg.base_url:gsub("/$", "") .. "/chat/completions"
        payload = json.encode({
            model = cfg.model,
            temperature = 0.1,
            messages = { { role = "user", content = prompt } },
        })
        headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#payload),
            ["Authorization"] = "Bearer " .. (cfg.api_key or ""),
        }
    end

    local client = url:match("^https://") and https or http
    if not client then return nil, _("HTTP/HTTPS client unavailable.") end

    local resp_chunks = {}
    local _ok, code = client.request{
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(payload),
        sink = ltn12.sink.table(resp_chunks),
    }
    local raw = table.concat(resp_chunks)
    if not code or tonumber(code) < 200 or tonumber(code) >= 300 then
        return nil, "HTTP " .. tostring(code)
    end
    local decoded = json.decode(raw)
    local txt = is_gemini
        and (decoded and decoded.candidates and decoded.candidates[1] and decoded.candidates[1].content.parts[1].text)
        or (decoded and decoded.choices and decoded.choices[1] and decoded.choices[1].message.content)
    if not txt then return nil, _("Empty AI response") end
    txt = txt:gsub("^```json%s*", ""):gsub("%s*```$", "")
    return json.decode(txt), nil
end

function StoryGraph:cancelBuild()
    self.building = false
    if self.build_cb then
        UIManager:unschedule(self.build_cb)
        self.build_cb = nil
    end
    self:stopKeyReceiver()
end

local function urlDecode(s)
    return tostring(s or ""):gsub("+", " "):gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end)
end

local function getLocalLanIp()
    if not ok_socket or not socket then return "127.0.0.1" end
    local ok, ip = pcall(function()
        local udp = socket.udp()
        udp:setpeername("8.8.8.8", 80)
        local addr = udp:getsockname()
        udp:close()
        return addr
    end)
    return (ok and type(ip) == "string" and ip ~= "0.0.0.0") and ip or "192.168.1.X"
end

function StoryGraph:stopKeyReceiver()
    if self.rx_cb then
        UIManager:unschedule(self.rx_cb)
        self.rx_cb = nil
    end
    if self.rx_server then
        pcall(function() self.rx_server:close() end)
        pcall(os.execute, "iptables -D INPUT -p tcp --dport 8787 -j ACCEPT 2>/dev/null")
        self.rx_server = nil
    end
    if self.rx_modal then
        UIManager:close(self.rx_modal)
        self.rx_modal = nil
    end
end

function StoryGraph:startKeyReceiver()
    if not ok_socket or not socket then
        UIManager:show(InfoMessage:new{ text = _("LuaSocket unavailable."), timeout = 2 })
        return
    end
    self:stopKeyReceiver()

    pcall(os.execute, "iptables -I INPUT -p tcp --dport 8787 -j ACCEPT 2>/dev/null")
    local srv, err = socket.bind("0.0.0.0", 8787)
    if not srv then
        UIManager:show(InfoMessage:new{ text = _("Could not open port 8787: ") .. tostring(err), timeout = 3 })
        return
    end
    srv:settimeout(0)
    self.rx_server = srv

    local lan_ip = getLocalLanIp()
    local url = "http://" .. lan_ip .. ":8787/"
    local cfg = loadConfig()

    local html_form = [[<!DOCTYPE html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"><title>StoryGraph Key</title>
<style>body{font-family:system-ui,sans-serif;max-width:420px;margin:32px auto;padding:16px;background:#0f172a;color:#f8fafc}
input,button{width:100%;padding:10px;margin:6px 0 14px;border-radius:8px;border:1px solid #334155;background:#1e293b;color:#fff;box-sizing:border-box}
button{background:#0284c7;border:none;font-weight:700;cursor:pointer}</style></head><body>
<h2>StoryGraph Kindle Setup</h2>
<form method="POST" action="/save">
<label>API Base URL</label><input name="base_url" value="]] .. cfg.base_url .. [[">
<label>Model</label><input name="model" value="]] .. cfg.model .. [[">
<label>API Key</label><input name="api_key" type="password" placeholder="Paste API Key here" required>
<button type="submit">Save to Kindle</button></form></body></html>]]

    local sw = (Device.screen and Device.screen:getWidth()) or 600
    local qr_sz = math.floor(sw * 0.48)
    local msg = string.format(_("Scan QR or open on your phone:\n%s\n\n(Closes automatically after saving)"), url)
    local vgroup = VerticalGroup:new{
        align = "center",
        TextBoxWidget:new{ text = msg, face = Font:getFace("smallinfofont", 16), width = math.floor(sw * 0.78), fgcolor = Blitbuffer.COLOR_BLACK },
    }
    if ok_qr and QRWidget then
        vgroup[#vgroup + 1] = VerticalSpan:new{ width = Size.span.vertical_default }
        vgroup[#vgroup + 1] = QRWidget:new{ text = url, width = qr_sz, height = qr_sz }
    end
    vgroup[#vgroup + 1] = VerticalSpan:new{ width = Size.span.vertical_default }
    vgroup[#vgroup + 1] = Button:new{
        text = _("Cancel"),
        width = math.floor(sw * 0.5),
        callback = function() self:stopKeyReceiver() end,
    }

    local card = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        color = Blitbuffer.COLOR_BLACK,
        bordersize = Size.border.window,
        padding = Size.padding.large,
        vgroup,
    }
    local sh = (Device.screen and Device.screen:getHeight()) or 800
    local modal = InputContainer:new{ dimen = Geom:new{ w = sw, h = sh } }
    local csz = card:getSize()
    local cx = math.floor((sw - (csz and csz.w or qr_sz)) / 2)
    local cy = math.floor((sh - (csz and csz.h or qr_sz)) / 2)
    modal[1] = WidgetContainer:new{
        dimen = Geom:new{ w = sw, h = sh },
        paintTo = function(_wc, bb) card:paintTo(bb, cx, cy) end,
    }
    self.rx_modal = modal
    UIManager:show(modal)

    local ticks = 0
    local function poll()
        self.rx_cb = nil
        if not self.rx_server then return end
        ticks = ticks + 1
        if ticks > 800 then -- ~120s timeout
            self:stopKeyReceiver()
            return
        end
        local cli = self.rx_server:accept()
        if cli then
            cli:settimeout(1)
            local req_line = cli:receive("*l") or ""
            local clen = 0
            while true do
                local hdr = cli:receive("*l")
                if not hdr or hdr == "" then break end
                local n = hdr:lower():match("^content%-length:%s*(%d+)")
                if n then clen = tonumber(n) end
            end
            if req_line:match("^POST /save") and clen > 0 and clen < 8192 then
                local body = cli:receive(clen) or ""
                local params = {}
                for k, v in body:gmatch("([^&=]+)=([^&=]*)") do
                    params[urlDecode(k)] = urlDecode(v)
                end
                local new_cfg = loadConfig()
                if params.base_url and params.base_url ~= "" then new_cfg.base_url = params.base_url end
                if params.model and params.model ~= "" then new_cfg.model = params.model end
                if params.api_key and params.api_key ~= "" then
                    new_cfg.api_key = params.api_key
                    local kf = io.open(keyFilePath(), "w")
                    if kf then kf:write(params.api_key); kf:close() end
                end
                saveConfig(new_cfg)
                local ok_html = "<html><body><h2>Saved to Kindle! You can close this tab.</h2></body></html>"
                cli:send("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: " .. #ok_html .. "\r\nConnection: close\r\n\r\n" .. ok_html)
                cli:close()
                self:stopKeyReceiver()
                UIManager:show(InfoMessage:new{ text = _("API key & settings received from phone!"), timeout = 2.5 })
                return
            else
                cli:send("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: " .. #html_form .. "\r\nConnection: close\r\n\r\n" .. html_form)
                cli:close()
            end
        end
        self.rx_cb = poll
        UIManager:scheduleIn(0.15, poll)
    end
    self.rx_cb = poll
    UIManager:scheduleIn(0.15, poll)
end

function StoryGraph:onSuspend()
    self:cancelBuild()
end

function StoryGraph:onCloseDocument()
    self:cancelBuild()
    collectgarbage("step", 20)
end

function StoryGraph:buildOnDevice(full_book)
    if self.building then
        self:cancelBuild()
        UIManager:show(InfoMessage:new{ text = _("StoryGraph build cancelled."), timeout = 2 })
        return
    end
    local cfg = loadConfig()
    if cfg.api_key == "" and cfg.base_url:find("generativelanguage.googleapis.com", 1, true) then
        UIManager:show(InfoMessage:new{
            text = _("Set API Key or place it in settings/storygraph_key.txt first."),
            timeout = 3,
        })
        return
    end
    local doc = self.ui and self.ui.document
    if not doc or not doc.file or not doc.getPageText then
        UIManager:show(InfoMessage:new{
            text = _("On-device builder requires page text access (use build_storygraph.py on PC for EPUBs)."),
            timeout = 3,
        })
        return
    end

    local cur_page, total_pages = self:getProgress()
    local max_p = full_book and total_pages or cur_page
    local out_path = getSidecarCandidates(doc.file)[1]
    local title = (self.ui.doc_props and self.ui.doc_props.display_title) or doc.file
    local nodes_map, edges = {}, {}
    local node_count = 0
    local MAX_NODES, MAX_EDGES = 150, 1200

    self.building = true
    local p = 1
    local chunk_idx = 0

    local function stepChunk()
        self.build_cb = nil
        if not self.building or p > max_p or #edges >= MAX_EDGES then
            self.building = false
            local nodes_list = {}
            for _k, n in pairs(nodes_map) do nodes_list[#nodes_list + 1] = n end
            local ok_w = writeLuaGraph(out_path, { title = title, mode = "llm", total_vpages = total_pages }, nodes_list, edges)
            nodes_map, nodes_list, edges = nil, nil, nil
            collectgarbage("collect")
            UIManager:show(InfoMessage:new{
                text = ok_w
                    and string.format(_("Saved StoryGraph (%d events up to p. %d)."), chunk_idx, math.min(p - 1, max_p))
                    or _("Failed to write .storygraph.lua sidecar."),
                timeout = 3,
            })
            return
        end

        local chunk_buf = {}
        local words = 0
        local sp = p
        while p <= max_p and words < 3000 do
            local ok, raw = pcall(function() return doc:getPageText(p) end)
            if ok and type(raw) == "string" and raw ~= "" then
                chunk_buf[#chunk_buf + 1] = raw
                for _w in raw:gmatch("%S+") do words = words + 1 end
            end
            p = p + 1
        end
        local ep = p - 1
        chunk_idx = chunk_idx + 1

        if #chunk_buf > 0 then
            local spct = sp / math.max(1, total_pages)
            local prompt = string.format(
                "Extract ONLY entities and edges from pages %d-%d (pct %.4f). Return JSON {\"entities\":[{\"name\":\"...\",\"aliases\":[]}],\"edges\":[{\"source\":\"...\",\"target\":\"...\",\"event\":\"...\",\"page\":%d,\"pct\":%.4f}]}.\n\n%s",
                sp, ep, spct, sp, spct, table.concat(chunk_buf, "\n")
            )
            chunk_buf = nil
            local res, _err = self:callAiEndpoint(cfg, prompt)
            if type(res) == "table" then
                for _i, ent in ipairs(res.entities or {}) do
                    if ent.name and not nodes_map[ent.name] and node_count < MAX_NODES then
                        node_count = node_count + 1
                        nodes_map[ent.name] = {
                            id = ent.name, name = ent.name, aliases = ent.aliases or {},
                            first_seen_page = sp, first_seen_pct = spct,
                        }
                    end
                end
                for _i, ed in ipairs(res.edges or {}) do
                    if #edges >= MAX_EDGES then break end
                    if ed.source and ed.target and ed.event then
                        edges[#edges + 1] = {
                            source = ed.source, target = ed.target, event = ed.event,
                            page = tonumber(ed.page) or sp, pct = tonumber(ed.pct) or spct,
                        }
                    end
                end
            end
        end

        -- Checkpoint save every 5 chunks so 5000-page builds never lose progress
        if chunk_idx % 5 == 0 then
            local nl = {}
            for _k, n in pairs(nodes_map) do nl[#nl + 1] = n end
            writeLuaGraph(out_path, { title = title, mode = "llm", total_vpages = total_pages }, nl, edges)
        end
        collectgarbage("step", 20)
        self.build_cb = stepChunk
        UIManager:scheduleIn(0.05, stepChunk)
    end

    UIManager:show(InfoMessage:new{
        text = string.format(_("Building StoryGraph (1..%d)..."), max_p),
        timeout = 2,
    })
    self.build_cb = stepChunk
    UIManager:scheduleIn(0.05, stepChunk)
end

return StoryGraph
