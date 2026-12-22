--------------------------------------------------------------------------------
-- RaidReady
-- Copyright (c) 2026 nugs. All Rights Reserved.
-- Unauthorized copying, distribution, or modification is prohibited. See LICENSE.
--------------------------------------------------------------------------------
-- RaidReady  -  Comm.lua
-- Addon-to-addon messaging. No filesystem, no server: the leader broadcasts the
-- REQUIRED addon names over the RAID channel, and every client that runs this
-- addon replies (via whisper to the leader) with its version for only those
-- addons. Keeping the payload to just the required list keeps every message
-- comfortably under Blizzard's ~255-byte addon-message limit.
local ADDON_NAME, RAA = ...

-- Retail moved this into C_ChatInfo; the bare global still answers but is flagged
-- as deprecated and is what disappears in a later patch. Same shape as the C_AddOns
-- aliases at the top of Core.lua.
local SendChatMessage = (C_ChatInfo and C_ChatInfo.SendChatMessage) or _G.SendChatMessage

local PREFIX      = "RR1"        -- registered comm prefix (max 16 chars)
local MSG_REQUEST = "CHK"         -- leader -> raid: "CHK|Name1;Name2;..."
local MSG_REPORT  = "RPT"         -- member -> leader: "RPT|Name1=ver;Name2=;..."
local MSG_SCORE   = "SCR"         -- member -> group: readiness score on a ready check
local MSG_RREQ    = "RRQ"         -- leader -> group: readiness-check request
local MSG_RSCORE  = "RSC"         -- member -> leader: readiness score reply
local FIELD_SEP   = "\029"        -- ASCII GS, unlikely to appear in a version string
local LIST_SEP    = ";"
local KV_SEP      = "="
local RESPONSE_WINDOW = 6         -- seconds the leader waits for replies

--------------------------------------------------------------------------------
-- Serialization helpers
--------------------------------------------------------------------------------

-- "DBM-Core=11.2.3;WeakAuras=" -> { ["DBM-Core"] = "11.2.3", ["WeakAuras"] = "" }.
-- encodeChunks above is the other direction.
local function decodeReport(str)
    local map = {}
    for pair in tostring(str):gmatch("[^" .. LIST_SEP .. "]+") do
        local name, ver = pair:match("^(.-)" .. KV_SEP .. "(.*)$")
        if name then map[name] = ver end
    end
    return map
end

--------------------------------------------------------------------------------
-- Sending
--------------------------------------------------------------------------------

-- A group the game made for you (LFR, dungeon finder, battleground) has a channel of
-- its own; RAID and PARTY reach nobody there.
function RAA.GroupChannel()
    if LE_PARTY_CATEGORY_INSTANCE and IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then return "INSTANCE_CHAT" end
    if IsInRaid() then return "RAID" end
    if IsInGroup() then return "PARTY" end
    return nil
end
local channel = RAA.GroupChannel

-- The game shuts addon messages off during boss fights and active keystones.
function RAA.MessagesBlocked()
    return (C_ChatInfo.InChatMessagingLockdown and C_ChatInfo.InChatMessagingLockdown()) and true or false
end

-- True when the client took the message. Older clients answer with true or nothing.
function RAA.SendAddon(payload, chan, target)
    if RAA.MessagesBlocked() then return false end
    local result = C_ChatInfo.SendAddonMessage(PREFIX, payload, chan, target)
    return result == nil or result == true or result == 0
end

local BLOCKED = "|cff33ff99RaidReady|r: the game blocks addon messages right now "
             .. "(a boss fight or an active keystone), so nobody can answer. Try again after it."
function RAA.RefuseIfBlocked()
    if channel() and RAA.MessagesBlocked() then print(BLOCKED) return true end
    return false
end

-- Everyone in the group a sender's name could be. Realms are left out of the match, so
-- it can be more than one.
local function GroupUnits(sender)
    local key, out = RAA.NameKey(sender), {}
    if not key then return out end
    local units = { "player" }
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do units[#units + 1] = "raid" .. i end
    elseif IsInGroup() then
        for i = 1, GetNumGroupMembers() - 1 do units[#units + 1] = "party" .. i end
    end
    for _, unit in ipairs(units) do
        if RAA.NameKey(RAA.Plain(GetUnitName(unit, true))) == key then out[#out + 1] = unit end
    end
    return out
end

-- Answers count from people in the group and nobody else.
function RAA.IsGroupMember(sender) return #GroupUnits(sender) > 0 end

-- Requests open a window on the raider's screen, so they are only taken from someone
-- who could run a check, over a channel only the group can write to.
local GROUP_CHANNELS = { RAID = true, PARTY = true, INSTANCE_CHAT = true }
function RAA.IsGroupRequest(chan, sender)
    if not GROUP_CHANNELS[chan] then return false end
    for _, unit in ipairs(GroupUnits(sender)) do
        if UnitIsGroupLeader(unit) or UnitIsGroupAssistant(unit) then return true end
    end
    return false
end

-- A message is at most 255 characters. A list that does not fit goes out as several
-- messages, each complete in itself, so a raider on an older version answers each one.
local MAX_BODY = 240
local function encodeChunks(map)
    local chunks, cur = {}, nil
    for name, ver in pairs(map) do
        local pair = name .. KV_SEP .. (ver or "")
        if cur and #cur + 1 + #pair <= MAX_BODY then
            cur = cur .. LIST_SEP .. pair
        else
            if cur then chunks[#chunks + 1] = cur end
            cur = pair
        end
    end
    chunks[#chunks + 1] = cur or ""
    return chunks
end

-- Build this client's own report for the given required names.
function RAA:BuildOwnReport(requiredNames)
    self:BuildInstalledMap()
    local report = {}
    for _, folder in ipairs(requiredNames) do
        local ver = self:InstalledVersionOf(folder)
        -- nil  -> not installed: we simply omit it, so the leader marks "missing"
        -- ""   -> installed, no version metadata: send name= (empty)
        if ver ~= nil then
            report[folder] = ver
        end
    end
    return report
end

-- LEADER: broadcast a check request to the group. We send the required addon
-- names AND their minimum versions, so each raider can evaluate and show itself.
function RAA:SendRequest(requiredNames)
    local chan = channel()
    local req = self:GetRequirements()
    local reqMap = {}
    for _, name in ipairs(requiredNames) do reqMap[name] = req[name] or "" end
    local sent = true
    if chan then
        for _, chunk in ipairs(encodeChunks(reqMap)) do
            sent = RAA.SendAddon(MSG_REQUEST .. FIELD_SEP .. chunk, chan) and sent
        end
    end
    -- Always evaluate ourselves locally (we may be the only one, or solo testing).
    local ownReport = self:BuildOwnReport(requiredNames)
    self:OnReport(GetUnitName("player", true) or UnitName("player"), ownReport)
    return sent
end

-- MEMBER: reply to the leader with our report, staggered by a small random
-- delay so 20-30 simultaneous replies don't trip the throttle.
function RAA:SendReport(leaderFullName, requiredNames)
    local report = self:BuildOwnReport(requiredNames)
    local delay = math.random() * 2.0
    C_Timer.After(delay, function()
        -- Whisper directly to the requester to avoid spamming the whole raid.
        for _, chunk in ipairs(encodeChunks(report)) do
            RAA.SendAddon(MSG_REPORT .. FIELD_SEP .. chunk, "WHISPER", leaderFullName)
        end
    end)
end

--------------------------------------------------------------------------------
-- Receiving
--------------------------------------------------------------------------------
--------------------------------------------------------------------------------
-- Ready check integration
-- On a ready check each client scores itself: it warns the player if they're
-- below their threshold, and reports the score so the leader can whisper anyone
-- who isn't ready.
--------------------------------------------------------------------------------
function RAA:OnReadyCheck()
    self._rcWhispered = {}                     -- fresh per ready check

    local info = self:GetCharacterInfo()
    local score = info.readiness
    if not score then return end
    local threshold = (RAA.db and RAA.db.rcThreshold) or 700

    if RAA.db and RAA.db.rcPopup and score < threshold and self.ShowReadyCheckWarning then
        self:ShowReadyCheckWarning(score, threshold, info.readinessParts)
    end

    local chan = channel()
    if chan then
        RAA.SendAddon(MSG_SCORE .. FIELD_SEP .. score, chan)
    end
end

-- Leader side: whisper anyone who reported below the threshold.
function RAA:OnScoreReport(sender, score)
    if not score then return end
    if not (RAA.db and RAA.db.rcWhisper) then return end
    if not self:CanLeadCheck() then return end
    local threshold = RAA.db.rcThreshold or 700
    if score >= threshold then return end

    local key = RAA.NameKey(sender)
    local me = RAA.NameKey(GetUnitName("player", true) or UnitName("player"))
    if not key or key == me then return end

    self._rcWhispered = self._rcWhispered or {}
    if self._rcWhispered[key] then return end   -- once per ready check
    self._rcWhispered[key] = true

    local target = Ambiguate(sender, "none")
    local msg = "RaidReady: your score is " .. score .. " (below " .. threshold
                .. "). Type /nrr to see what's missing."
    C_Timer.After(math.random() * 1.5, function()
        SendChatMessage(msg, "WHISPER", nil, target)
    end)
end

--------------------------------------------------------------------------------
-- Leader-initiated readiness check: broadcast a request, collect each member's
-- readiness score (just the number), and show a roster.
--------------------------------------------------------------------------------
function RAA:StartReadinessCheck()
    if not self:CanLeadCheck() then
        print("|cff33ff99RaidReady|r: only the raid leader or an assistant can run a check.")
        return
    end
    if RAA.RefuseIfBlocked() then return end
    local session = { results = {} }
    for _, m in ipairs(self:GetRosterMembers()) do
        session.results[m.key] = { display = m.display, class = m.class, online = m.online }
    end
    self.readinessSession = session
    if self.ShowReadinessRoster then self:ShowReadinessRoster() end

    local chan = channel()
    local sent = not chan or RAA.SendAddon(MSG_RREQ .. FIELD_SEP .. "1", chan)
    local info = self:GetCharacterInfo()
    self:OnReadinessReply(GetUnitName("player", true) or UnitName("player"), info.readiness)

    self._rdyToken = (self._rdyToken or 0) + 1
    local token = self._rdyToken
    if not sent then RAA.SayUnsent() return end
    C_Timer.After(RESPONSE_WINDOW, function()
        if self._rdyToken ~= token then return end
        for _, r in pairs(session.results) do
            if r.score == nil then r.status = r.online and "noaddon" or "offline" end
        end
        if self.RefreshReadinessRoster then self:RefreshReadinessRoster() end
    end)
end

-- Silence after a request that never left says nothing about anybody, so nobody is
-- marked as missing the addon and nobody is whispered.
function RAA.SayUnsent()
    print("|cff33ff99RaidReady|r: the request could not be sent, so nobody was asked. Wait a few seconds and run it again.")
end

function RAA:OnReadinessReply(sender, score)
    local session = self.readinessSession
    if not session then return end
    local key = RAA.NameKey(sender)
    if not key then return end
    local entry = session.results[key]
    if not entry then
        entry = { display = Ambiguate(sender, "none") }
        session.results[key] = entry
    end
    entry.score = score
    if self.RefreshReadinessRoster then self:RefreshReadinessRoster() end
end

function RAA:InitComm()
    if self._commReady then return end
    self._commReady = true
    C_ChatInfo.RegisterAddonMessagePrefix(PREFIX)

    local rc = CreateFrame("Frame")
    rc:RegisterEvent("READY_CHECK")
    rc:SetScript("OnEvent", function() RAA:OnReadyCheck() end)

    local f = CreateFrame("Frame")
    f:RegisterEvent("CHAT_MSG_ADDON")
    local lastScoreAsk = 0
    f:SetScript("OnEvent", function(_, _, prefix, text, chan, sender)
        if prefix ~= PREFIX then return end
        local kind, body = text:match("^(%u+)" .. FIELD_SEP .. "(.*)$")
        if not kind then return end

        if kind == MSG_REQUEST or kind == MSG_RREQ then
            if not RAA.IsGroupRequest(chan, sender) then return end
        elseif not RAA.IsGroupMember(sender) then
            return
        end

        if kind == MSG_REQUEST then
            -- A raid leader asked for our addon versions. Body is name=minVer pairs.
            local reqMap = decodeReport(body)
            local names = {}
            for name in pairs(reqMap) do names[#names + 1] = name end
            RAA:SendReport(sender, names)

            -- Show the raider their own status locally (skip our own echo).
            local me = RAA.NameKey(GetUnitName("player", true) or UnitName("player"))
            if RAA.NameKey(sender) ~= me then
                -- A long list arrives in pieces, one straight after another.
                local now = GetTime()
                if RAA.lastRequester == sender and now - (RAA.lastReqAt or 0) < 2 then
                    for name, ver in pairs(RAA.lastReqMap or {}) do
                        if reqMap[name] == nil then reqMap[name] = ver end
                    end
                end
                -- Remember it so the raider can reopen their box with /nrr.
                RAA.lastReqMap, RAA.lastReqAt = reqMap, now
                RAA.lastRequester = sender
                if RAA.ShowRaiderView then RAA:ShowRaiderView(reqMap, sender) end
            end

        elseif kind == MSG_REPORT then
            -- A member answered our check.
            RAA:OnReport(sender, decodeReport(body))

        elseif kind == MSG_SCORE then
            RAA:OnScoreReport(sender, tonumber(body))

        elseif kind == MSG_RREQ then
            -- Leader asked for our readiness score; reply privately. Working it out
            -- reads every piece of gear, so not more than once every couple of seconds.
            if GetTime() - lastScoreAsk < 2 then return end
            lastScoreAsk = GetTime()
            local info = RAA:GetCharacterInfo()
            if info.readiness then
                C_Timer.After(math.random() * 1.5, function()
                    RAA.SendAddon(MSG_RSCORE .. FIELD_SEP .. info.readiness, "WHISPER", sender)
                end)
            end

        elseif kind == MSG_RSCORE then
            RAA:OnReadinessReply(sender, tonumber(body))
        end
    end)
end

--------------------------------------------------------------------------------
-- Leader-side check session
--------------------------------------------------------------------------------

-- Kick off a raid-wide check. Populates RAA.session and refreshes the UI as
-- replies arrive, then finalizes non-responders after RESPONSE_WINDOW seconds.
function RAA:StartCheck()
    if not self:CanLeadCheck() then
        print("|cff33ff99RaidReady|r: only the raid leader or an assistant can run a check.")
        return
    end

    local required = self:RequiredNames()
    if #required == 0 then
        print("|cff33ff99RaidReady|r: no required addons set. Open |cffffff00/nrr|r and add some first.")
        if self.ShowUI then self:ShowUI() end
        return
    end

    if RAA.RefuseIfBlocked() then return end

    local roster = self:GetRosterMembers()
    local session = {
        required   = required,
        results    = {},   -- [namekey] = { display, responded, worst, details }
    }
    for _, m in ipairs(roster) do
        session.results[m.key] = {
            display   = m.display,
            online    = m.online,
            class     = m.class,
            responded = false,
            worst     = "pending",
            details   = {},
        }
    end
    self.session = session

    if self.ShowUI then self:ShowUI() end
    if self.RefreshResults then self:RefreshResults() end

    local sent = self:SendRequest(required)

    -- Close the window: anyone who hasn't answered is a non-responder.
    self._checkToken = (self._checkToken or 0) + 1
    local token = self._checkToken
    if not sent then RAA.SayUnsent() return end
    C_Timer.After(RESPONSE_WINDOW, function()
        if self._checkToken ~= token then return end   -- superseded by a newer check
        for _, r in pairs(session.results) do
            if not r.responded then
                -- Online but silent => they almost certainly don't have the addon.
                r.worst = r.online and "noaddon" or "offline"
            end
        end
        if self.RefreshResults then self:RefreshResults() end
        if RAA.db and RAA.db.autoWhisper then
            self:WhisperOffenders(session)
        end
    end)
end

-- Whisper each responded, non-compliant player a specific fix list. Staggered so
-- a raid full of offenders doesn't trip the whisper spam filter. Non-responders
-- are skipped (we don't know what they're missing), and we never whisper ourself.
function RAA:WhisperOffenders(session)
    local myKey = RAA.NameKey(GetUnitName("player", true) or UnitName("player"))
    local outdatedMsg = "You have out of date addons, type /nrr to view"
    local installMsg  = "Please install the RaidReady addon so the raid leader can check your required addons."
    local i = 0
    for key, entry in pairs(session.results) do
        if key ~= myKey then
            local msg
            if entry.worst == "outdated" or entry.worst == "missing" then
                msg = outdatedMsg
            elseif entry.worst == "noaddon" then
                msg = installMsg   -- online, never replied => missing the addon itself
            end
            -- "offline" players are intentionally skipped (avoids whisper errors).
            if msg then
                local target, m = entry.display, msg
                i = i + 1
                C_Timer.After(i * 0.6, function()
                    SendChatMessage(m, "WHISPER", nil, target)
                end)
            end
        end
    end
    if i > 0 then
        print("|cff33ff99RaidReady|r: whispered " .. i .. " player(s).")
    end
end

-- Record a report from `sender` and re-evaluate their compliance.
function RAA:OnReport(sender, reportMap)
    local session = self.session
    if not session then return end
    local key = RAA.NameKey(sender)
    if not key then return end

    local entry = session.results[key]
    if not entry then
        -- Someone reported who isn't in our roster snapshot (e.g. just joined).
        entry = { display = Ambiguate(sender, "none"), details = {} }
        session.results[key] = entry
    end

    -- Added to what they already said: a long answer comes in more than one message.
    entry.report = entry.report or {}
    for name, ver in pairs(reportMap) do entry.report[name] = ver end

    local worst, details = self:EvaluateReport(entry.report)
    entry.responded = true
    entry.worst     = worst
    entry.details   = details

    if self.RefreshResults then self:RefreshResults() end
end
