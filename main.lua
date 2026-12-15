local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local LuaSettings = require("luasettings")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local MAX_RING = 5
local IDLE_THRESHOLD_SEC = 240
local MAX_RECAP_BYTES = 220

local SleepAnchor = WidgetContainer:extend{
    name = "sleepanchor",
}

local function settingsPath()
    return DataStorage:getSettingsDir() .. "/sleep_anchors.lua"
end

local function loadStore()
    return LuaSettings:open(settingsPath())
end

local function utf8SnapEnd(s, idx)
    local len = #s
    if idx >= len then return len end
    if idx < 1 then return 0 end
    local nxt = s:byte(idx + 1)
    if nxt and nxt >= 0x80 and nxt < 0xC0 then
        while idx >= 1 do
            local b = s:byte(idx)
            idx = idx - 1
            if b < 0x80 or b >= 0xC0 then break end
        end
    end
    return idx
end

local function flattenText(raw)
    if type(raw) == "string" then return raw end
    if type(raw) == "table" then
        local parts = {}
        for _i, item in ipairs(raw) do
            if type(item) == "string" then
                parts[#parts + 1] = item
            elseif type(item) == "table" and type(item.word) == "string" then
                parts[#parts + 1] = item.word
            elseif type(item) == "table" and type(item.text) == "string" then
                parts[#parts + 1] = item.text
            end
        end
        return table.concat(parts, " ")
    end
    return ""
end

local function pickSentences(text, max_sentences)
    local clean = text:gsub("[%c]+", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if clean == "" then return "" end
    local out = {}
    for sent in clean:gmatch("([^.!?]+[.!?])") do
        local s = sent:gsub("^%s+", ""):gsub("%s+$", "")
        if #s >= 15 then
            out[#out + 1] = s
            if #out >= max_sentences then break end
        end
    end
    local joined = (#out > 0) and table.concat(out, " ") or clean
    if #joined > MAX_RECAP_BYTES then
        local cut = utf8SnapEnd(joined, MAX_RECAP_BYTES - 3)
        joined = joined:sub(1, cut):gsub("%s+$", "") .. "..."
    end
    return joined
end

function SleepAnchor:init()
    self.ring = {}
    self.suspend_ts = nil
    self.recap_shown_for = nil
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function SleepAnchor:onDispatcherRegisterActions()
    Dispatcher:registerAction("sleep_anchor_jump", {
        category = "none",
        event = "SleepAnchorJump",
        title = _("Jump to Last Awake Page"),
        general = true,
    })
end

function SleepAnchor:addToMainMenu(menu_items)
    menu_items.sleep_anchor = {
        text = _("Jump to Last Awake Page"),
        sorting_hint = "tools",
        callback = function()
            self:onSleepAnchorJump()
        end,
    }
end

function SleepAnchor:getDocPath()
    return self.ui and self.ui.document and self.ui.document.file or nil
end

function SleepAnchor:getCurrentPage()
    return (self.view and self.view.state and self.view.state.page) or 1
end

function SleepAnchor:pushRing(page, now)
    local n = #self.ring
    if n > 0 and self.ring[n].page == page then
        self.ring[n].ts = now
        return
    end
    self.ring[n + 1] = { page = page, ts = now }
    if #self.ring > MAX_RING then
        table.remove(self.ring, 1)
    end
end

function SleepAnchor:saveAnchor(page, ts)
    local path = self:getDocPath()
    if not path or not page or page < 1 then return end
    local store = loadStore()
    local anchors = store:readSetting("anchors") or {}
    anchors[path] = { page = page, ts = ts or os.time() }
    store:saveSetting("anchors", anchors)
    store:flush()
end

function SleepAnchor:getAnchor()
    local path = self:getDocPath()
    if not path then return nil end
    local store = loadStore()
    local anchors = store:readSetting("anchors") or {}
    return anchors[path]
end

function SleepAnchor:recordActivity(pageno)
    if not pageno or pageno < 1 then return end
    local now = os.time()
    local n = #self.ring
    if n > 0 then
        local last = self.ring[n]
        if pageno ~= last.page and (now - last.ts) > IDLE_THRESHOLD_SEC then
            self:saveAnchor(last.page, last.ts)
        end
    end
    self:pushRing(pageno, now)
end

function SleepAnchor:onPageUpdate(pageno)
    self:recordActivity(pageno or self:getCurrentPage())
end

function SleepAnchor:onPosUpdate(_pos)
    self:recordActivity(self:getCurrentPage())
end

function SleepAnchor:onSuspend()
    local now = os.time()
    self.suspend_ts = now
    local existing = self:getAnchor()
    if existing and existing.ts and (now - existing.ts) < 600 then
        return
    end
    local n = #self.ring
    local anchor_page = (n > 0) and self.ring[n].page or self:getCurrentPage()
    self:saveAnchor(anchor_page, now)
end

function SleepAnchor:extractRecap(anchor_page)
    local doc = self.ui and self.ui.document
    if not doc then return "" end

    local start_p = math.max(1, anchor_page - 1)
    local buf = {}
    if doc.getPageText then
        for p = start_p, anchor_page do
            local ok, raw = pcall(function() return doc:getPageText(p) end)
            if ok and raw then
                local txt = flattenText(raw)
                raw = nil
                if txt ~= "" then
                    buf[#buf + 1] = txt
                end
            end
        end
    end

    if #buf > 0 then
        local recap = pickSentences(table.concat(buf, " "), 3)
        buf = nil
        return recap
    end

    -- Fallback: recent highlights near anchor page
    local ann = self.ui.annotation and self.ui.annotation.annotations
    if type(ann) == "table" then
        local hl = {}
        for _i, item in ipairs(ann) do
            if type(item) == "table" and item.text and item.text ~= "" then
                local pg = tonumber(item.pageno) or tonumber(item.page)
                if not pg or (pg >= start_p and pg <= anchor_page) then
                    hl[#hl + 1] = item.text
                end
            end
        end
        if #hl > 0 then
            return pickSentences(table.concat(hl, " "), 2)
        end
    end
    return ""
end

function SleepAnchor:showWakeRecap(anchor_page)
    local snippet = self:extractRecap(anchor_page)
    local msg
    if snippet ~= "" then
        msg = string.format(_("Paused on Page %d — %s"), anchor_page, snippet)
    else
        msg = string.format(_("Paused on Page %d."), anchor_page)
    end

    UIManager:show(ConfirmBox:new{
        text = msg,
        ok_text = string.format(_("Jump Back to Page %d"), anchor_page),
        cancel_text = _("Stay Here"),
        ok_callback = function()
            self.ui:handleEvent(Event:new("GotoPage", anchor_page))
        end,
    })
end

function SleepAnchor:onResume()
    local anchor = self:getAnchor()
    if not anchor or not anchor.page then return end
    local cur = self:getCurrentPage()
    if self.suspend_ts or anchor.page ~= cur then
        self.suspend_ts = nil
        self:showWakeRecap(anchor.page)
    end
end

function SleepAnchor:onReaderReady()
    local path = self:getDocPath()
    local cur = self:getCurrentPage()
    self:pushRing(cur, os.time())

    local anchor = self:getAnchor()
    if anchor and anchor.page and anchor.page ~= cur and self.recap_shown_for ~= path then
        self.recap_shown_for = path
        self:showWakeRecap(anchor.page)
    end
end

function SleepAnchor:onSleepAnchorJump()
    local anchor = self:getAnchor()
    if not anchor or not anchor.page then
        UIManager:show(InfoMessage:new{
            text = _("No awake anchor saved for this book yet."),
            timeout = 2,
        })
        return
    end
    self.ui:handleEvent(Event:new("GotoPage", anchor.page))
end

return SleepAnchor
