-- =========================================================================
-- Sharpie's Gear Judge - Roster (Alt Upgrades)
-- Shows which of your other characters an item would upgrade, and a grid of
-- every character's gear scores.
--
-- Each character saves a snapshot when it logs in, levels, changes talents
-- or changes gear: the finished Gear Judge weights for its active spec (and
-- its off-specs and other Dual Specialization spec), plus the score of every
-- item in each spec's set. Other characters score new items against those
-- saved weights. Nothing is rebuilt for an alt, so its talents, level curves
-- and caps are already baked in.
--
-- Items are always scored by their full link, so random suffixes ("of the
-- Bear" vs "of the Tiger") stay correct.
-- =========================================================================
local ADDON_NAME = ...
local MSC = _G.MSC
local L = (MSC and MSC.L) or setmetatable({}, { __index = function(t, k) return k end })

local pairs, ipairs, type, select, next = pairs, ipairs, type, select, next
local math_max, math_floor = math.max, math.floor
local string_format, string_find, string_match = string.format, string.find, string.match
local table_insert, table_sort = table.insert, table.sort
local GetItemInfo = GetItemInfo or (C_Item and C_Item.GetItemInfo)
local GetItemInfoInstant = GetItemInfoInstant or (C_Item and C_Item.GetItemInfoInstant)
local IsEquippableItem = IsEquippableItem or (C_Item and C_Item.IsEquippableItem)

local DB  -- SGJ_RosterDB
local DEFAULTS = {
    ShowTooltip = true,   -- alt upgrade lines on item tooltips
    BoEOnly     = true,   -- only for items that can still be traded to an alt
    SameRealm   = true,   -- only characters on this realm and faction
    ShowFuture  = true,   -- include alts below the item's required level
    MaxLines    = 3,      -- alts listed per tooltip (biggest upgrades first)
    MarkUntrained = false, -- grey out alts that haven't trained the weapon's skill, with "(train X)"
}
local MAX_LINE_CHOICES = { 1, 2, 3, 5, 10 }

-- Upgrade size, as a percent of the alt's total gear score.
local BIG_PCT, MID_PCT = 6, 2
local STALE_DAYS = 7

local GEAR_SLOTS = { 1, 2, 3, 15, 5, 9, 10, 6, 7, 8, 11, 12, 13, 14, 16, 17, 18 }
local SLOT_LABELS = {
    [1] = HEADSLOT, [2] = NECKSLOT, [3] = SHOULDERSLOT, [15] = BACKSLOT, [5] = CHESTSLOT,
    [9] = WRISTSLOT, [10] = HANDSSLOT, [6] = WAISTSLOT, [7] = LEGSSLOT, [8] = FEETSLOT,
    [11] = FINGER0SLOT_UNIQUE or ((FINGER0SLOT or "Finger") .. " 1"),
    [12] = FINGER1SLOT_UNIQUE or ((FINGER1SLOT or "Finger") .. " 2"),
    [13] = TRINKET0SLOT_UNIQUE or ((TRINKET0SLOT or "Trinket") .. " 1"),
    [14] = TRINKET1SLOT_UNIQUE or ((TRINKET1SLOT or "Trinket") .. " 2"),
    [16] = MAINHANDSLOT, [17] = SECONDARYHANDSLOT, [18] = RANGEDSLOT,
}
local TWO_HAND = { INVTYPE_2HWEAPON = true, INVTYPE_STAFF = true, INVTYPE_POLEARM = true }
-- Relic subclasses (armour class 4) and the class that uses them.
local RELIC_CLASS = { [7] = "PALADIN", [8] = "DRUID", [9] = "SHAMAN" }
-- Weapon subclass -> its weapon skill spell. Forever has no skill lines (GetSkillLineInfo
-- is gone); a trained weapon skill is a known spell (IsPlayerSpell), the same in every language.
local WEAPON_SKILL_SPELL = {
    [0] = 196, [1] = 197, [2] = 264, [3] = 266, [4] = 198, [5] = 199, [6] = 200, [7] = 201,
    [8] = 202, [10] = 227, [13] = 15590, [15] = 1180, [16] = 2567, [18] = 5011, [19] = 5009,
}
-- Account-wide scoring options saved with each snapshot, so an alt's new
-- items are scored the same way as its saved gear.
local SCORING_KEYS = { "EnchantMode", "GemMode", "GemQuality", "AssumeCampingBuffs" }

local Roster = { rev = 0, cache = {}, cacheSize = 0 }
local scanTip  -- hidden tooltip for text the item API doesn't give (sections 3 and 4)

-- =========================================================================
-- 1. SMALL HELPERS
-- =========================================================================
-- A character's Roster key is its GUID: WoW Forever names have two parts and
-- The realm, steady through the session (the core keeps it when the game hands back an empty one).
local function MyRealm()
    if MSC and MSC.GetRealm then return MSC.GetRealm() end
    return GetRealmName() or "Local"
end

-- UnitName returns only the first, so names can repeat across characters.
local function PlayerKey()
    local guid = UnitGUID and UnitGUID("player")
    if guid then return guid end
    if MSC and MSC.GetPlayerKey then return MSC:GetPlayerKey() end
    return (UnitName("player") or "Unknown") .. "-" .. (GetRealmName() or "Local")
end

-- Same realm, by the realm ID in the character's GUID ("Player-6929-..."), not its name (2026-11-29): a character
-- whose every login came while GetRealmName() was empty is saved as realm "Local", and the realm and faction filter
-- left out all its alts. Names are the fallback for keys without a GUID.
local function RealmID(key)
    return type(key) == "string" and string_match(key, "^Player%-(%d+)%-") or nil
end
local function SameRealm(keyA, altA, keyB, altB)
    local a, b = RealmID(keyA), RealmID(keyB)
    if a and b then return a == b end
    return (altA and altA.realm) == (altB and altB.realm)
end
-- A "Local" (or empty) saved realm takes the name a character on the same realm ID was saved with.
local function FixLocalRealms()
    if not (DB and DB.chars) then return end
    local names = {}
    for k, alt in pairs(DB.chars) do
        local id = RealmID(k)
        if id and alt.realm and alt.realm ~= "" and alt.realm ~= "Local" then names[id] = alt.realm end
    end
    for k, alt in pairs(DB.chars) do
        local id = RealmID(k)
        if id and names[id] and (alt.realm == nil or alt.realm == "" or alt.realm == "Local") then alt.realm = names[id] end
    end
end

local function BumpRevision()
    Roster.rev = Roster.rev + 1
    wipe(Roster.cache)
    Roster.cacheSize = 0
    if Roster.OnRevision then Roster.OnRevision() end -- the public API's ROSTER_CHANGED (section 9)
end

local function CopyScalars(t)
    local out = {}
    for k, v in pairs(t) do
        local tv = type(v)
        if tv == "number" or tv == "boolean" or tv == "string" then out[k] = v end
    end
    return out
end

-- "Fury: Raid (Dual Wield)" -> "Fury"
local function ShortSpec(pretty)
    if not pretty then return "?" end
    return string_match(pretty, "^([^:]+):") or pretty
end

-- A saved spec's short label: "Protection", or with Dual Specialization
-- "Secondary: Protection" (groupName is set only for two-spec characters).
local function SpecLabel(sd)
    local short = ShortSpec(sd and sd.pretty)
    if sd and sd.groupName then return sd.groupName .. ": " .. short end
    return short
end

local function ClassColor(class)
    local c = (CUSTOM_CLASS_COLORS and CUSTOM_CLASS_COLORS[class]) or (RAID_CLASS_COLORS and RAID_CLASS_COLORS[class])
    if c then return c.colorStr or string_format("ff%02x%02x%02x", math_floor(c.r * 255), math_floor(c.g * 255), math_floor(c.b * 255)) end
    return "ffffffff"
end

local function ColoredName(alt)
    return "|c" .. ClassColor(alt.class) .. (alt.name or "?") .. "|r"
end

-- The weapon skills this character knows: { [subClassID] = true }, or nil when the
-- client can't say (every class knows at least one, so an empty answer is no answer).
local function KnownWeapons()
    if not IsPlayerSpell then return nil end
    local t = {}
    for sub, id in pairs(WEAPON_SKILL_SPELL) do
        if IsPlayerSpell(id) then t[sub] = true end
    end
    return next(t) and t or nil
end

-- The skill name ("One-Handed Swords") when the "grey out untrained weapons" option is on
-- and this character hasn't trained the weapon's skill; nil otherwise. Alts use what
-- they knew at their last snapshot; the current character is checked live.
local function UntrainedSkill(alt, info, isMe)
    if not (DB and DB.settings.MarkUntrained) or info.classID ~= 2 then return nil end
    local id = WEAPON_SKILL_SPELL[info.subClassID]
    if not id then return nil end
    local known = isMe and KnownWeapons() or alt.trainedWeapons
    if type(known) ~= "table" or known[info.subClassID] then return nil end
    return (C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(id))
        or (GetSpellInfo and GetSpellInfo(id)) or "?"
end

-- Text with its colour codes taken out, shown grey.
local function Grey(s)
    s = string.gsub(s, "|c%x%x%x%x%x%x%x%x", "")
    s = string.gsub(s, "|r", "")
    return "|cff808080" .. s .. "|r"
end

local function DaysOld(alt)
    if not alt.updated then return 0 end
    return math_floor((time() - alt.updated) / 86400)
end

-- The core version a snapshot was taken with. An update can change the weights,
-- and a character keeps its old ones until you next log into it.
local GetMeta = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
local function CoreVersion()
    return GetMeta and GetMeta("SharpiesGearJudge", "Version") or nil
end
local function OldWeights(alt)
    local v = CoreVersion()
    return v ~= nil and alt.key ~= PlayerKey() and alt.core ~= v
end
-- " needs login" (old weights) or " Nd old" after a character's name, or "".
local function StaleNote(alt)
    if OldWeights(alt) then return " |cffff8800" .. L["needs login"] .. "|r" end
    local days = DaysOld(alt)
    if days >= STALE_DAYS then return " |cff666666" .. string_format(L["%dd old"], days) .. "|r" end
    return ""
end

local function IsShieldTank(class, spec)
    if class ~= "WARRIOR" and class ~= "PALADIN" and class ~= "SHAMAN" then return false end
    local up = string.upper(spec or "")
    return string_find(up, "TANK", 1, true) or string_find(up, "PROT", 1, true)
end

-- =========================================================================
-- 2. SCORING
-- One item in one slot against one set of weights. "Current Only" enchant
-- mode reads the enchant off whoever is logged in, which is meaningless for
-- an alt, so Roster scores it as raw stats (on both sides of the compare).
-- =========================================================================
-- Weapon types a class can wear but not attack with (Forever Hunters and
-- thrown weapons) score on stats only. The core applies the logged-in
-- class's list, so for an alt Roster applies the alt's list instead.
local DPS_KEYS = { "MSC_WEAPON_DPS", "ITEM_MOD_DAMAGE_PER_SECOND_SHORT", "MSC_WEAPON_SPEED" }
local function StatsOnlyFor(alt, link, stats)
    if not alt then return stats end
    local _, _, _, _, _, classID, subID = GetItemInfoInstant(link)
    if classID ~= 2 or not subID then return stats end
    local mine = MSC.CurrentClass and MSC.CurrentClass.StatsOnlyWeapons
    local altOnly = (alt.statsOnly and alt.statsOnly[subID]) and true or false
    local myOnly = (mine and mine[subID]) and true or false
    if altOnly == myOnly then return stats end
    local out = {}
    for k, v in pairs(stats) do out[k] = v end
    if altOnly then
        for _, k in ipairs(DPS_KEYS) do out[k] = nil end
    elseif MSC.GetRawItemStats then
        -- the core stripped the DPS for the logged-in class: put it back
        local raw = MSC.GetRawItemStats(link) or {}
        for _, k in ipairs(DPS_KEYS) do out[k] = raw[k] end
        if MSC.IsForever and out.MSC_WEAPON_DPS and not out.ITEM_MOD_DAMAGE_PER_SECOND_SHORT then
            out.ITEM_MOD_DAMAGE_PER_SECOND_SHORT = out.MSC_WEAPON_DPS
        end
    end
    return out
end

-- A Libram, Idol or Totem judged for an alt of another class than the
-- logged-in one: returns its item ID (nil for anything else).
local function CrossClassRelic(alt, link)
    if not alt or not alt.class then return nil end
    local id, _, _, _, _, classID, subID = GetItemInfoInstant(link)
    if classID ~= 4 or not RELIC_CLASS[subID] then return nil end
    if alt.class == select(2, UnitClass("player")) then return nil end
    return id
end

-- Cross-class relics need the core's per-class relic table (3.2.1+); on
-- older cores they're skipped rather than scored as ~0.
local function RelicBlocked(alt, link)
    return (CrossClassRelic(alt, link) and not MSC.GetClassRelicBonus) and true or false
end

-- The core adds relic stats for the logged-in class only: swap them for the alt's class.
local function RelicFor(alt, link, stats, spec)
    local relicID = CrossClassRelic(alt, link)
    if not relicID or not MSC.GetClassRelicBonus then return stats end
    local out = {}
    for k, v in pairs(stats) do out[k] = v end
    local cc = MSC.CurrentClass
    if cc and cc.GetRelicBonus then
        local ok, mine = pcall(cc.GetRelicBonus, cc, relicID, spec or "")
        if ok and type(mine) == "table" then
            for k, v in pairs(mine) do
                if type(v) == "number" and v > 0 and type(out[k]) == "number" then
                    out[k] = out[k] - v
                    if out[k] <= 0 then out[k] = nil end
                end
            end
        end
    end
    local ok, theirs = pcall(MSC.GetClassRelicBonus, alt.class, relicID, spec or "")
    if ok and type(theirs) == "table" then
        for k, v in pairs(theirs) do
            if type(v) == "number" and v > 0 then out[k] = (out[k] or 0) + v end
        end
    end
    return out
end

local function RawScore(link, slotId, weights, spec, alt)
    local stats = StatsOnlyFor(alt, link, MSC.SafeGetItemStats(link, slotId, weights, spec))
    stats = RelicFor(alt, link, stats, spec)
    return MSC.GetItemScore(stats, weights, spec, slotId) or 0
end

-- The scoring options a character's snapshot was taken with (live ones for
-- old snapshots). "Current Only" enchants read as raw stats (see above).
local function ScoringOptions()
    local s = SGJ_Settings
    if not s then return nil end
    local out = {}
    for _, k in ipairs(SCORING_KEYS) do out[k] = s[k] end
    out.AssumeCampingBuffs = s.AssumeCampingBuffs and true or false
    return out
end

local function ScoringSig(alt)
    local src = (alt and alt.scoring) or SGJ_Settings or {}
    local live = SGJ_Settings or {}
    local function V(k) local v = src[k]; if v == nil then v = live[k] end; return tostring(v) end
    return V("EnchantMode") .. "|" .. V("GemMode") .. "|" .. V("GemQuality") .. "|" .. V("AssumeCampingBuffs")
end

-- alt: the saved character the item is scored for (nil = the logged-in one).
-- Runs fn(...) protected with the alt's saved scoring options ("Current Only"
-- enchants read as none, see above), always restoring the live ones.
local function WithScoring(alt, fn, ...)
    local s = SGJ_Settings
    local e, g, q, c
    if s then
        e, g, q, c = s.EnchantMode, s.GemMode, s.GemQuality, s.AssumeCampingBuffs
        local want = alt and alt.scoring
        if want then
            for _, k in ipairs(SCORING_KEYS) do
                if want[k] ~= nil then s[k] = want[k] end
            end
        end
        if s.EnchantMode == 2 then s.EnchantMode = 1 end
    end
    local ok, res = pcall(fn, ...)
    if s then s.EnchantMode, s.GemMode, s.GemQuality, s.AssumeCampingBuffs = e, g, q, c end
    return ok, res
end

local function ScoreItem(link, slotId, weights, spec, alt)
    local ok, score = WithScoring(alt, RawScore, link, slotId, weights, spec, alt)
    if ok then return score end
    if MSC.Debug then print("|cff00ccffSGJ Roster|r score error:", score) end
    return nil
end

-- Class and racial weapon bonuses (Weaponmaster, Hack and Slash, Sword
-- Specialization...), main and off hand only, like the core. For an alt the
-- core runs the alt's class code with the alt's saved race, level, attack
-- power and talent ranks (MSC.BonusContext). Cores without that support
-- (before 3.2.1) skip weapon bonuses on both sides of the compare.
local function HasBonusContext() return MSC.ClassWeaponBonus and MSC.CtxRace and true or false end

local function WeaponBonus(link, slotId, weights, spec, alt, sd, otherLink)
    if (slotId ~= 16 and slotId ~= 17) or not link or not HasBonusContext() then return 0 end
    if not alt then
        local ok, b = pcall(MSC.GetWeaponSpecBonus, MSC, link, MSC.CurrentClass, spec, weights, slotId, otherLink)
        return (ok and tonumber(b)) or 0
    end
    local fn = MSC.ClassWeaponBonus[alt.class or ""]
    if not fn then return 0 end
    local prev = MSC.BonusContext
    MSC.BonusContext = { race = alt.raceToken, level = alt.level, ap = alt.ap, talentRanks = (sd and sd.talentRanks) or {} }
    local ok, b = pcall(fn, nil, link, weights, slotId, spec, otherLink)
    MSC.BonusContext = prev
    return (ok and tonumber(b)) or 0
end

-- Item score plus weapon bonus. otherLink: the weapon in the other hand.
local function FullScore(link, slotId, weights, spec, alt, sd, otherLink)
    local score = ScoreItem(link, slotId, weights, spec, alt)
    if not score then return nil end
    return score + WeaponBonus(link, slotId, weights, spec, alt, sd, otherLink)
end

-- ---------------------------------------------------------------- set bonuses
-- Scored with the character's own weights, the same way the core scores them.
local function SetIDOf(link)
    local id = link and GetItemInfoInstant(link)
    return id and MSC.ItemSetMap and MSC.ItemSetMap[id]
end

local equivScratch = {}
local function BonusDataScore(data, weights, spec)
    local score = 0
    if data.stats then score = score + (MSC.GetItemScore(data.stats, weights, spec) or 0) end
    if data.equiv then
        local best = 0
        for stat, val in pairs(data.equiv) do
            equivScratch[stat] = val
            local v = MSC.GetItemScore(equivScratch, weights, spec) or 0
            equivScratch[stat] = nil
            if v > best then best = v end
        end
        score = score + best
    end
    if not data.stats and not data.equiv and data.score then score = score + data.score end
    return score
end

-- Value of a set's bonuses at `count` pieces; also the highest tier reached.
local function SetValue(setID, count, weights, spec)
    local tiers = MSC.SetBonusScores and MSC.SetBonusScores[setID]
    if not tiers or count <= 0 then return 0, 0 end
    local total, top = 0, 0
    for req, data in pairs(tiers) do
        local r = tonumber(req)
        if r and count >= r and type(data) == "table" then
            total = total + BonusDataScore(data, weights, spec)
            if r > top then top = r end
        end
    end
    return total, top
end

-- Hit Rating from a set's bonuses at `count` pieces (WoW Forever hit curve, CapFix).
local function SetHit(setID, count)
    local tiers = MSC.SetBonusScores and MSC.SetBonusScores[setID]
    if not (tiers and MSC.HitRatingOf) then return 0 end
    local hit = 0
    for req, data in pairs(tiers) do
        local r = tonumber(req)
        if r and count >= r and type(data) == "table" and data.stats then hit = hit + MSC.HitRatingOf(data.stats) end
    end
    return hit
end

-- Set bonus change from putting newLink in place of the items in `replaced`
-- slots. Returns score delta, tier gained (or nil), tier broken (or nil).
local function SetDelta(sd, spec, newLink, replaced)
    if not MSC.ItemSetMap then return 0 end
    local slots = sd.slots
    local counts = {}
    for _, e in pairs(slots) do
        local id = SetIDOf(e.link)
        if id then counts[id] = (counts[id] or 0) + 1 end
    end
    local newSet = SetIDOf(newLink)
    local after = {}
    if newSet then after[newSet] = (counts[newSet] or 0) + 1 end
    for _, slotId in ipairs(replaced) do
        local id = slots[slotId] and SetIDOf(slots[slotId].link)
        if id then after[id] = (after[id] or counts[id] or 0) - 1 end
    end
    local delta, gained, broken, hit = 0, nil, nil, 0
    for id, n in pairs(after) do
        local before = counts[id] or 0
        if n ~= before then
            local vb, tb = SetValue(id, before, sd.weights, spec)
            local va, ta = SetValue(id, n, sd.weights, spec)
            delta = delta + (va - vb)
            if ta > tb then gained = math_max(gained or 0, ta) end
            if ta < tb then broken = math_max(broken or 0, tb) end
            hit = hit + SetHit(id, n) - SetHit(id, before)
        end
    end
    -- hit: the Hit Rating the set bonuses gain or lose (for the hit curve, CapFix)
    return delta, gained, broken, hit
end

-- =========================================================================
-- 3. SNAPSHOT (this character -> SGJ_RosterDB)
-- =========================================================================
local function PrettyName(spec)
    local pn = MSC.CurrentClass and MSC.CurrentClass.PrettyNames
    return (pn and pn[spec]) or spec
end

local function CanDualWieldNow()
    if CanDualWield then
        local ok, r = pcall(CanDualWield)
        if ok and r ~= nil then return r and true or false end
    end
    local _, cls = UnitClass("player")
    local lvl = UnitLevel("player") or 0
    if cls == "ROGUE" or cls == "WARRIOR" then return lvl >= 10 end
    if cls == "HUNTER" then return lvl >= 20 end
    if cls == "SHAMAN" and MSC.GetTalentRank then return (MSC:GetTalentRank("DUAL_WIELD") or 0) > 0 end
    return false
end

-- Slots an item could go in, for scoring stashed (bag/bank/mail) items.
-- One-handers only count for the off hand on characters that can dual wield.
local function CandidateSlots(equipLoc, canDW)
    if equipLoc == "INVTYPE_FINGER" then return { 11 } end
    if equipLoc == "INVTYPE_TRINKET" then return { 13 } end
    if equipLoc == "INVTYPE_WEAPON" then return canDW and { 16, 17 } or { 16 } end
    local s = MSC.SlotMap and MSC.SlotMap[equipLoc]
    if s and s ~= 4 then return { s } end
    return nil
end

-- What a two-hander has to beat: both hands' items plus their combined
-- weapon bonus (a racial counts once).
local function BothHandsScore(slots, pairBonus)
    local mh, oh = slots[16], slots[17]
    local mh2H = mh and mh.twoHand
    return (mh and (mh.raw or mh.score) or 0) + ((not mh2H and oh) and (oh.raw or oh.score) or 0) + (pairBonus or 0)
end

-- The lowest equipped score an item in this slot would have to beat (a ring
-- or trinket only has to beat the weaker of the pair).
local function EquippedFloor(slots, slotId)
    local function S(x) local e = slots[x]; return e and e.score or 0 end
    if slotId == 11 or slotId == 13 then return math.min(S(slotId), S(slotId + 1)) end
    return S(slotId)
end

-- Bag and bank items this character is keeping for later: only the ones that
-- score above what's equipped in their slot (so they'd be worn eventually).
local function OtherHandLink(slots, slotId)
    local other = (slotId == 16 and slots[17]) or (slotId == 17 and slots[16]) or nil
    return other and other.link
end

-- Forever hit cap: a swap's hit is valued on the character's hit curve,
-- saved with its snapshot (sd.hitCap, from MSC.ForeverHitCapSnapshot), the
-- way the core's tooltip values it: hit past a cap discounted, hit lost
-- below one charged in full. Cores without it (before 3.2.8) skip this.
-- An item's Hit Rating as the scorer sees it for `alt` (its scoring options, its stats).
local function ReadHit(link, slotId, weights, spec, alt)
    return MSC.HitRatingOf(StatsOnlyFor(alt, link, MSC.SafeGetItemStats(link, slotId, weights, spec)))
end
local function HitOf(link, slotId, weights, spec, alt)
    if not (link and MSC.HitRatingOf) then return 0 end
    local ok, hit = WithScoring(alt, ReadHit, link, slotId, weights, spec, alt)
    return (ok and tonumber(hit)) or 0
end

-- The worn slots an item takes over: both hands for a two-hander, the
-- weaker of a ring or trinket pair, otherwise its own slot.
local function ReplacedSlots(slots, slotId, twoHand)
    if twoHand then return { 16, 17 } end
    if slotId == 11 or slotId == 13 then
        local a, b = slots[slotId], slots[slotId + 1]
        if (b and b.score or 0) < (a and a.score or 0) then return { slotId + 1 } end
    end
    return { slotId }
end

-- Score change from the hit curve when an item with newHit Hit Rating takes
-- over the `replaced` worn slots; setHit: the Hit Rating the swap's set
-- bonuses gain (or lose, negative).
local function CapFix(snap, slots, newHit, replaced, setHit)
    if not (snap and snap.rating and MSC.ForeverHitCapCorrectionFor) then return 0 end
    local out = 0
    for _, s in ipairs(replaced) do local e = slots[s]; out = out + (e and e.hit or 0) end
    local change = newHit - out + (setHit or 0)
    if change == 0 then return 0 end
    local ok, c = pcall(MSC.ForeverHitCapCorrectionFor, snap, snap.rating, snap.rating + change)
    return (ok and tonumber(c)) or 0
end

-- Forever expertise (2026-11-17, core 3.4.5+): the same curve against its dodge / parry caps, saved as sd.expCap
-- (MSC.ForeverExpertiseSnapshot) with each worn slot's Expertise Rating (slots[].exp). Set bonuses are left out.
local function ReadExp(link, slotId, weights, spec, alt)
    return MSC.ExpertiseRatingOf(StatsOnlyFor(alt, link, MSC.SafeGetItemStats(link, slotId, weights, spec)))
end
local function ExpOf(link, slotId, weights, spec, alt)
    if not (link and MSC.ExpertiseRatingOf) then return 0 end
    local ok, v = WithScoring(alt, ReadExp, link, slotId, weights, spec, alt)
    return (ok and tonumber(v)) or 0
end
local function ExpFix(snap, slots, newExp, replaced)
    if not (snap and snap.rating and MSC.ForeverHitCapCorrectionFor) then return 0 end
    local out = 0
    for _, s in ipairs(replaced) do local e = slots[s]; out = out + (e and e.exp or 0) end
    local change = newExp - out
    if change == 0 then return 0 end
    local ok, c = pcall(MSC.ForeverHitCapCorrectionFor, snap, snap.rating, snap.rating + change)
    return (ok and tonumber(c)) or 0
end

local function SnapshotStash(weights, spec, slots, stashItems, state, canDW, pairBonus, hitCap, expCap)
    local out = {}
    for _, it in ipairs(stashItems) do
        local cands = CandidateSlots(it.loc, canDW)
        if cands then
            local scores, keep = {}, false
            for _, slotId in ipairs(cands) do
                local other = (not TWO_HAND[it.loc]) and OtherHandLink(slots, slotId) or nil
                local sc = FullScore(it.link, slotId, weights, spec, nil, nil, other)
                if not sc then state.missing = true; sc = 0 end
                if hitCap then
                    sc = sc + CapFix(hitCap, slots, HitOf(it.link, slotId, weights, spec), ReplacedSlots(slots, slotId, TWO_HAND[it.loc]))
                end
                if expCap then
                    sc = sc + ExpFix(expCap, slots, ExpOf(it.link, slotId, weights, spec), ReplacedSlots(slots, slotId, TWO_HAND[it.loc]))
                end
                scores[slotId] = sc
                -- a two-hander replaces both hands, so it has to beat both
                local floor = TWO_HAND[it.loc] and BothHandsScore(slots, pairBonus) or EquippedFloor(slots, slotId)
                if sc > floor + 0.05 then keep = true end
            end
            if keep then
                out[#out + 1] = { link = it.link, req = it.req, where = it.where, twoHand = TWO_HAND[it.loc] or nil, scores = scores }
            end
        end
    end
    return out
end

-- This character's talent ranks by key, for weapon bonuses scored later on another character.
local function TalentRanks()
    local out = {}
    local talents = MSC.CurrentClass and MSC.CurrentClass.Talents
    if talents and MSC.GetTalentRank then
        for key in pairs(talents) do
            local ok, r = pcall(MSC.GetTalentRank, MSC, key)
            if ok and type(r) == "number" and r > 0 then out[key] = r end
        end
    end
    return out
end

local function SnapshotSpec(weights, spec, gear, state, stashItems, canDW)
    local slots, total = {}, 0
    local cap = MSC.ForeverHitCapSnapshot and MSC.ForeverHitCapSnapshot(weights)
    local ecap = MSC.ForeverExpertiseSnapshot and MSC.ForeverExpertiseSnapshot(weights)
    for _, slotId in ipairs(GEAR_SLOTS) do
        local link = gear[slotId]
        if link then
            if not GetItemInfo(link) then state.missing = true end
            local raw = ScoreItem(link, slotId, weights, spec)
            if not raw then state.missing = true; raw = 0 end
            local loc = select(4, GetItemInfoInstant(link))
            slots[slotId] = { link = link, raw = raw, score = raw, twoHand = TWO_HAND[loc] or nil,
                              hit = cap and HitOf(link, slotId, weights, spec) or nil,
                              exp = ecap and ExpOf(link, slotId, weights, spec) or nil }
        end
    end
    -- Weapon bonuses: each hand's bonus next to the other hand (what a swap in
    -- that hand changes), and both hands together (what a two-hander replaces).
    local mh, oh = slots[16], slots[17]
    if mh then mh.score = mh.raw + WeaponBonus(mh.link, 16, weights, spec, nil, nil, oh and oh.link) end
    if oh then oh.score = oh.raw + WeaponBonus(oh.link, 17, weights, spec, nil, nil, mh and mh.link) end
    local pairBonus = (mh and WeaponBonus(mh.link, 16, weights, spec) or 0)
        + (oh and WeaponBonus(oh.link, 17, weights, spec, nil, nil, mh and mh.link) or 0)
    for _, e in pairs(slots) do total = total + e.score end
    -- Active set bonuses count toward the total, like the core's character score.
    if MSC.ItemSetMap then
        local counts = {}
        for _, e in pairs(slots) do
            local id = SetIDOf(e.link)
            if id then counts[id] = (counts[id] or 0) + 1 end
        end
        for id, n in pairs(counts) do total = total + SetValue(id, n, weights, spec) end
    end
    -- The saved hit curve, with the Hit Rating this gear carries (items plus
    -- active set bonuses, like the core's character total).
    local hitCap
    if cap then
        local knees = {}
        for i, k in ipairs(cap.knees) do knees[i] = { cap = k.cap, mult = k.mult } end
        -- Where the character stands: the worn gear's real Hit Rating (enchants and
        -- set bonuses in, as the core's hit curve reads it) when this is the worn
        -- gear, else the items' hit plus their set bonuses.
        local worn = true
        for _, slotId in ipairs(GEAR_SLOTS) do
            if gear[slotId] ~= GetInventoryItemLink("player", slotId) then worn = false; break end
        end
        local rating = worn and MSC.GetGearHitRating and MSC.GetGearHitRating("MELEE")
        if not rating then
            rating = 0
            local counts = {}
            for _, e in pairs(slots) do
                rating = rating + (e.hit or 0)
                local id = MSC.ItemSetMap and SetIDOf(e.link)
                if id then counts[id] = (counts[id] or 0) + 1 end
            end
            for id, n in pairs(counts) do rating = rating + SetHit(id, n) end
        end
        hitCap = { w = cap.w, full = cap.full, base = cap.base, knees = knees, rating = rating }
    end
    -- The saved expertise curve (2026-11-17), with this gear's Expertise Rating (the worn gear's real total,
    -- set bonuses in, when this is the worn gear; else the items' own)
    local expCap
    if ecap then
        local knees = {}
        for i, k in ipairs(ecap.knees) do knees[i] = { cap = k.cap, mult = k.mult } end
        local worn = true
        for _, slotId in ipairs(GEAR_SLOTS) do
            if gear[slotId] ~= GetInventoryItemLink("player", slotId) then worn = false; break end
        end
        local rating = worn and MSC.GetGearExpertiseRating and MSC.GetGearExpertiseRating()
        if not rating then
            rating = 0
            for _, e in pairs(slots) do rating = rating + (e.exp or 0) end
        end
        expCap = { w = ecap.w, full = ecap.full, base = ecap.base, knees = knees, rating = rating }
    end
    local stash = SnapshotStash(weights, spec, slots, stashItems or {}, state, canDW, pairBonus, hitCap, expCap)
    return { pretty = PrettyName(spec), weights = CopyScalars(weights), slots = slots, total = total, stash = stash,
             pairBonus = pairBonus, talentRanks = TalentRanks(), hitCap = hitCap, expCap = expCap }
end

local AltCanUse, ItemInfo  -- defined in sections 4 and 5

local GetNumSlots = (C_Container and C_Container.GetContainerNumSlots) or GetContainerNumSlots
local GetSlotLink = (C_Container and C_Container.GetContainerItemLink) or GetContainerItemLink

-- Bank containers. Clients with character bank tabs (Forever, like Retail)
-- use Enum.BagIndex.CharacterBankTab_N; Classic uses the bank container plus
-- the bank bags after the backpack bags (never the reagent bag).
-- (Like Syndicator: Classic bank bags are NUM_BAG_SLOTS + 1..n; the enum's
-- bank bag values are wrong there. skip: a container ID to leave out.)
local function ClassicBankIds(skip)
    local ids = { BANK_CONTAINER or -1 }
    local first = (NUM_BAG_SLOTS or 4) + 1
    for b = first, first + (NUM_BANKBAGSLOTS or 6) - 1 do
        if b ~= skip then ids[#ids + 1] = b end
    end
    return ids
end

local function BankBagIds()
    local E = Enum and Enum.BagIndex
    if E and E.CharacterBankTab_1 and GetNumSlots then
        local ids, slots = {}, 0
        for i = 1, 12 do
            local id = E["CharacterBankTab_" .. i]
            if not id then break end
            ids[#ids + 1] = id
            local ok, n = pcall(GetNumSlots, id)
            slots = slots + ((ok and tonumber(n)) or 0)
        end
        -- Tabs defined but empty (not bought, or this client still uses the
        -- old bank): read the Classic layout instead.
        if slots > 0 then return ids end
        -- this client has a reagent bag right after the backpack bags
        return ClassicBankIds(E.ReagentBag)
    end
    return ClassicBankIds()
end

-- Whether the item in a bag slot is already bound to this character.
local GetSlotInfo = (C_Container and C_Container.GetContainerItemInfo) or GetContainerItemInfo
local function SlotIsBound(bag, slot)
    if GetSlotInfo then
        local ok, a, _, _, _, _, _, _, _, _, _, bound = pcall(GetSlotInfo, bag, slot)
        if ok then
            if type(a) == "table" then return a.isBound and true or false end
            if bound ~= nil then return bound and true or false end
        end
    end
    -- Old clients: read the slot's tooltip.
    scanTip = scanTip or CreateFrame("GameTooltip", "SGJ_RosterScanTip", nil, "GameTooltipTemplate")
    scanTip:SetOwner(WorldFrame, "ANCHOR_NONE")
    scanTip:ClearLines()
    if not pcall(scanTip.SetBagItem, scanTip, bag, slot) then return true end
    for i = 2, math.min(scanTip:NumLines() or 0, 8) do
        local fs = _G["SGJ_RosterScanTipTextLeft" .. i]
        local text = fs and fs:GetText()
        if type(text) == "string" and not (MSC_IsSecret and MSC_IsSecret(text))
            and (text == ITEM_SOULBOUND or text == ITEM_BIND_ON_PICKUP or text == ITEM_BIND_QUEST) then
            return true
        end
    end
    return false
end

-- Can this item still be handed to another character? (Bind on Pickup and
-- quest items never; anything else as long as it isn't bound yet.)
local function Tradeable(link, bound)
    if bound then return false end
    local bindType = select(14, GetItemInfo(link))
    return bindType ~= 1 and bindType ~= 4
end

-- Equippable item links in these containers. trade (optional): filled with
-- the ones that can still be traded.
local function BagLinks(ids, state, trade)
    local links = {}
    if not (GetNumSlots and GetSlotLink) then return links end
    for _, bag in ipairs(ids) do
        local ok, n = pcall(GetNumSlots, bag)
        for slot = 1, ((ok and tonumber(n)) or 0) do
            local link = GetSlotLink(bag, slot)
            if link and IsEquippableItem(link) then
                if not GetItemInfo(link) then state.missing = true end
                links[#links + 1] = link
                if trade and Tradeable(link, SlotIsBound(bag, slot)) then trade[#trade + 1] = link end
            end
        end
    end
    return links
end

-- Equippable attachments in this character's mailbox (only readable while
-- it's open). Second result: true when every mail was read (the inbox has
-- loaded and none are held back by the 50-mail display limit).
local function InboxLinks(state)
    local links = {}
    if not (GetInboxNumItems and GetInboxItemLink) then return links, false end
    local shown, total = GetInboxNumItems()
    shown = shown or 0
    local complete = Roster.inboxLoaded and (total == nil or shown >= total) or false
    for i = 1, shown do
        for a = 1, (ATTACHMENTS_MAX_RECEIVE or 16) do
            local link = GetInboxItemLink(i, a)
            if link and IsEquippableItem(link) then
                if not GetItemInfo(link) then state.missing = true end
                links[#links + 1] = link
            end
        end
    end
    return links, complete
end

-- Equippable bag, bank and mailbox items this character can use, now or at a
-- later level. Bank and mailbox lists are kept from the last visit.
-- trade: filled with the tradeable ones (bags, bank, mail) for the BoE Finder.
local function CollectStash(self, prev, state, trade)
    local bagIds = {}
    for b = 0, (NUM_BAG_SLOTS or 4) do bagIds[#bagIds + 1] = b end
    local prevTrade = prev and prev.trade or {}
    local bank
    if Roster.bankOpen then
        trade.bank = {}
        bank = BagLinks(BankBagIds(), state, trade.bank)
    else
        bank = (prev and prev.bankLinks) or {}
        trade.bank = prevTrade.bank or {}
    end
    -- The inbox only counts once it has loaded (MAIL_INBOX_UPDATE).
    local inbox, inboxComplete
    if Roster.mailOpen and Roster.inboxLoaded then
        inbox, inboxComplete = InboxLinks(state)
    else
        inbox = (prev and prev.inboxLinks) or {}
    end
    -- Mail can't carry soulbound items, so every attachment can still be traded
    -- unless it binds when picked up.
    trade.mail = {}
    for _, link in ipairs(inbox) do
        if Tradeable(link, false) then trade.mail[#trade.mail + 1] = link end
    end
    trade.bags = {}
    local bagLinks = BagLinks(bagIds, state, trade.bags)
    local items = {}
    local function Add(link, where)
        local info = ItemInfo(link)
        if info and AltCanUse(self, link, info) then
            items[#items + 1] = { link = link, loc = info.equipLoc, req = info.reqLevel, where = where }
        end
    end
    for _, link in ipairs(bagLinks) do Add(link, "bags") end
    for _, link in ipairs(bank) do Add(link, "bank") end
    for _, link in ipairs(inbox) do Add(link, "mail") end
    -- Links read live just now (for clearing mail that has arrived).
    local seen = {}
    for _, link in ipairs(bagLinks) do seen[link] = true end
    if Roster.bankOpen then for _, link in ipairs(bank) do seen[link] = true end end
    if Roster.mailOpen and Roster.inboxLoaded then for _, link in ipairs(inbox) do seen[link] = true end end
    return items, bank, inbox, seen, inboxComplete
end

-- Mail sent to this character from another of yours: drop entries that have
-- arrived (seen in the inbox, bags, bank or worn). When the whole inbox was
-- read, also drop ones past the delivery delay that aren't there any more
-- (taken and sold, returned or deleted).
local MAIL_DELAY = 3600
-- Links carry the level of whoever made them, so match on item ID, enchant, gems,
-- random suffix and bonus IDs only. Forever keeps the suffix ("of the Bear") in the
-- bonus IDs: field 13 is how many there are, the IDs follow (1.5.1).
local function ItemKey(link)
    local str = type(link) == "string" and string_match(link, "item:([%-%d:]+)")
    if not str then return link end
    local parts, n = {}, 0
    for f in string.gmatch(str .. ":", "([^:]*):") do
        n = n + 1
        parts[n] = (f == "" and "0") or f
    end
    local key = table.concat(parts, ":", 1, math.min(n, 7))
    local bonuses = math.min(tonumber(parts[13]) or 0, n - 13)
    if bonuses > 0 then key = key .. "|" .. table.concat(parts, ":", 14, 13 + bonuses) end
    return key
end

local function ClearArrivedMail(key, seen, gear, inboxComplete)
    local list = DB.mailed[key]
    if not list then return end
    local have = {}
    for link in pairs(seen) do have[ItemKey(link)] = true end
    for _, link in pairs(gear) do have[ItemKey(link)] = true end
    local now = time()
    for i = #list, 1, -1 do
        local m = list[i]
        if have[ItemKey(m.link)] or (inboxComplete and now - (m.sent or 0) >= MAIL_DELAY) then table.remove(list, i) end
    end
    if #list == 0 then DB.mailed[key] = nil end
end

-- A deleted and remade character gets a new GUID; its old entry (same name and
-- realm, other key) would list as a separate alt. Drop it at login.
local function DropOldCopies()
    local key = PlayerKey()
    local name = (MSC and MSC.GetCharacterName and MSC.GetCharacterName()) or UnitName("player")
    local realm = MyRealm()
    if not (DB and name and realm) then return end
    local dropped = false
    for k, alt in pairs(DB.chars) do
        if k ~= key and alt.name == name and SameRealm(k, alt, key, { realm = realm }) then
            DB.chars[k], DB.mailed[k], DB.tooltipOff[k] = nil, nil, nil
            dropped = true
        end
    end
    if dropped then BumpRevision() end
end

local function TakeSnapshot()
    if DB then DropOldCopies() end
    if not (DB and MSC and MSC.GetCurrentWeights and MSC.CurrentClass) then return false end
    local weights, spec = MSC.GetCurrentWeights()
    if type(weights) ~= "table" or not next(weights) or not spec then return false end

    local key = PlayerKey()
    local state = {}
    local gear = {}
    for _, s in ipairs(GEAR_SLOTS) do gear[s] = GetInventoryItemLink("player", s) end

    local _, cls = UnitClass("player")
    local valid = {}
    if MSC.CurrentClass.ValidWeapons then
        for k, v in pairs(MSC.CurrentClass.ValidWeapons) do if v then valid[k] = true end end
    end
    local statsOnly = {}
    if MSC.CurrentClass.StatsOnlyWeapons then
        for k, v in pairs(MSC.CurrentClass.StatsOnlyWeapons) do if v then statsOnly[k] = true end end
    end
    local prev = DB.chars[key]
    local self = { class = cls, level = UnitLevel("player"), validWeapons = valid }
    local canDW = CanDualWieldNow()
    local trade = {}
    local stashItems, bankLinks, inboxLinks, seen, inboxComplete = CollectStash(self, prev, state, trade)
    ClearArrivedMail(key, seen, gear, inboxComplete)

    local specs = {}
    specs[spec] = SnapshotSpec(weights, spec, gear, state, stashItems, canDW)

    -- Off-specs (the core's per-character ticks, leveling ones at this level),
    -- with the talents last played in each, against the best gear owned for it
    -- (the core's MSC.GetBestOwnedGear: worn, bags, bank), as the core's tooltip.
    if MSC.GetTrackedSpecs and MSC.GetWeightsByName then
        for pick in pairs(MSC.GetTrackedSpecs()) do
            local tSpec = MSC.ResolveTrackedProfile(pick)
            if tSpec ~= spec and not specs[tSpec] then
                local origTalents = MSC.TalentCache
                local saved = MSC.GetSavedTalents(pick, tSpec)
                if saved then MSC.TalentCache = saved end
                -- Any error still puts your own talents back, or the core would keep scoring with these.
                pcall(function()
                    local ok, tWeights = pcall(MSC.GetWeightsByName, tSpec)
                    if ok and type(tWeights) == "table" and next(tWeights) then
                        local okG, tGear = pcall(MSC.GetBestOwnedGear, tWeights, tSpec)
                        specs[tSpec] = SnapshotSpec(tWeights, tSpec, (okG and tGear) or gear, state, stashItems, canDW)
                    end
                end)
                MSC.TalentCache = origTalents
            end
        end
    end

    -- Dual Specialization: the spec you're not in, scored with its own talents,
    -- profile, Talents build and Gear for PvP, against the best gear owned for it.
    -- Its key gets "@<group>" (both specs can use the same profile); sd.spec is
    -- the real profile key used for scoring.
    if MSC.HasDualSpec and MSC.HasDualSpec() and MSC.WithSpecGroup and MSC.GetWeightsForGroup then
        local active = MSC.GetActiveSpecGroup()
        local other = (active == 1) and 2 or 1
        specs[spec].group, specs[spec].groupName = active, MSC.SpecGroupName(active)
        MSC.WithSpecGroup(other, function()
            local oWeights, oSpec = MSC:GetWeightsForGroup(other)
            if type(oWeights) ~= "table" or not next(oWeights) or not oSpec then return end
            local oGear = MSC.GetBestOwnedGear and MSC.GetBestOwnedGear(oWeights, oSpec)
                or (MSC.GetSpecGear and MSC.GetSpecGear(other))
            local entry = SnapshotSpec(oWeights, oSpec, oGear or gear, state, stashItems, canDW)
            entry.spec, entry.group, entry.groupName = oSpec, other, MSC.SpecGroupName(other)
            specs[oSpec .. "@" .. other] = entry
        end)
    end

    DB.chars[key] = {
        key = key,
        name = (MSC.GetCharacterName and MSC.GetCharacterName()) or UnitName("player"),
        realm = MyRealm(),   -- "Local" while the game gives no realm name: FixLocalRealms names it from a same-realm alt
        faction = UnitFactionGroup("player"),
        class = cls,
        race = UnitRace("player"),
        raceToken = select(2, UnitRace("player")),
        ap = (MSC.CtxAttackPower and MSC.CtxAttackPower()) or nil,
        statsOnly = statsOnly,
        level = UnitLevel("player"),
        money = GetMoney and GetMoney() or nil,   -- copper; also kept current by PLAYER_MONEY
        updated = time(),
        core = CoreVersion(),   -- weights version (OldWeights)
        canDW = canDW,
        scoring = ScoringOptions(),
        validWeapons = valid,
        trainedWeapons = KnownWeapons(),   -- weapon skills known (for "grey out untrained weapons")
        active = spec,
        specs = specs,
        bankLinks = bankLinks,
        inboxLinks = inboxLinks,
        trade = trade,   -- tradeable gear by place (bags, bank, mail), for the BoE Finder
        shown = prev and prev.shown and specs[prev.shown] and prev.shown or nil,
    }
    FixLocalRealms()
    BumpRevision()
    return not state.missing
end

local snapPending, snapRetries, snapDue = false, 0, 0
-- One snapshot at a time; a later request with a longer wait (a spec swap waits for the core
-- to save that spec's gear) pushes the pending one back instead of being dropped.
local function RequestSnapshot(delay)
    local due = GetTime() + (delay or 2)
    if snapPending then
        if due > snapDue then snapDue = due end
        return
    end
    snapPending, snapDue = true, due
    local function Fire()
        local wait = snapDue - GetTime()
        if wait > 0.05 then C_Timer.After(wait, Fire); return end
        snapPending = false
        if InCombatLockdown() then RequestSnapshot(5); return end
        local ok, complete = pcall(TakeSnapshot)
        if not ok then
            if MSC and MSC.Debug then print("|cff00ccffSGJ Roster|r snapshot error:", complete) end
            return
        end
        -- Some equipped items weren't cached yet: their scores read 0, so retry.
        if complete == false and snapRetries < 5 then
            snapRetries = snapRetries + 1
            RequestSnapshot(4)
        else
            snapRetries = 0
        end
        if Roster.RefreshPage then Roster.RefreshPage() end
    end
    C_Timer.After(delay or 2, Fire)
end
-- Gear for PvP changes this character's weights: snapshot again. (Other
-- characters keep the weights from their last login until they log in.)
if MSC and MSC.PvPToggleListeners then
    table.insert(MSC.PvPToggleListeners, function() RequestSnapshot(1) end)
end
-- Off-spec ticks changed: snapshot again so alts see the new list.
if MSC and MSC.OffSpecListeners then
    table.insert(MSC.OffSpecListeners, function() RequestSnapshot(1) end)
end

-- =========================================================================
-- 4. CAN THE ALT USE IT?
-- =========================================================================
local scanCache = {}  -- itemID -> { classes = "Classes: ..." or false, unique = bool }

-- What the item's tooltip says that the item API doesn't: its "Classes: ..."
-- line and whether it's unique(-equipped). nil when it can't be read yet.
local function ScanItem(link)
    local id = GetItemInfoInstant(link)
    if not id then return nil end
    if scanCache[id] then return scanCache[id] end
    scanTip = scanTip or CreateFrame("GameTooltip", "SGJ_RosterScanTip", nil, "GameTooltipTemplate")
    scanTip:SetOwner(WorldFrame, "ANCHOR_NONE")
    scanTip:ClearLines()
    if not pcall(scanTip.SetHyperlink, scanTip, link) then return nil end
    local n = scanTip:NumLines() or 0
    -- An empty scan (item data not loaded) proves nothing: don't remember it.
    if n <= 1 then Roster.missing = true; return nil end
    local prefix = ITEM_CLASSES_ALLOWED and ITEM_CLASSES_ALLOWED:gsub("%%s", "")
    local res = { classes = false, unique = false }
    for i = 2, n do
        local fs = _G["SGJ_RosterScanTipTextLeft" .. i]
        local text = fs and fs:GetText()
        -- Forever can hand back protected ("secret") text that errors when compared.
        if type(text) == "string" and not (MSC_IsSecret and MSC_IsSecret(text)) then
            if prefix and not res.classes and string_find(text, prefix, 1, true) then res.classes = text end
            if (ITEM_UNIQUE and text == ITEM_UNIQUE) or (ITEM_UNIQUE_EQUIPPABLE and text == ITEM_UNIQUE_EQUIPPABLE) then
                res.unique = true
            end
        end
    end
    scanCache[id] = res
    return res
end

-- The "Classes: ..." line of an item, or false when it has none.
local function ClassRestriction(link)
    local r = ScanItem(link)
    return (r and r.classes) or false
end

local function IsUniqueItem(link)
    local r = ScanItem(link)
    return (r and r.unique) or false
end

-- Same armour rules as the core's MSC.IsItemUsable, at the level the alt
-- will be when it can wear the item.
local function MaxArmor(class, level)
    if class == "WARRIOR" or class == "PALADIN" then return (level >= 40) and 4 or 3 end
    if class == "SHAMAN" or class == "HUNTER" then return (level >= 40) and 3 or 2 end
    if class == "ROGUE" or class == "DRUID" then return 2 end
    return 1
end

function AltCanUse(alt, link, info)
    if info.classID == 2 then
        if alt.validWeapons and next(alt.validWeapons) and not alt.validWeapons[info.subClassID] then return false end
    elseif info.classID == 4 then
        local sub = info.subClassID
        if sub == 6 then
            if alt.class ~= "WARRIOR" and alt.class ~= "PALADIN" and alt.class ~= "SHAMAN" then return false end
        elseif RELIC_CLASS[sub] then
            if alt.class ~= RELIC_CLASS[sub] then return false end
        elseif sub and sub > 0 and sub <= 4 then
            if sub > MaxArmor(alt.class, math_max(alt.level or 1, info.reqLevel or 1)) then return false end
        end
    end
    local allowed = ClassRestriction(link)
    if allowed then
        local m = LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[alt.class]
        local f = LOCALIZED_CLASS_NAMES_FEMALE and LOCALIZED_CLASS_NAMES_FEMALE[alt.class]
        if not ((m and string_find(allowed, m, 1, true)) or (f and string_find(allowed, f, 1, true))) then return false end
    end
    return true
end

-- =========================================================================
-- 5. JUDGE AN ITEM FOR ONE ALT
-- Compares against what the alt already owns: equipped items, plus bag and
-- bank items it will be able to wear by the time it can wear this one (its
-- level or the item's required level, whichever is higher). Rings and
-- trinkets replace the weaker of the pair; one-handers try the off hand too
-- when the alt can dual wield; a two-hander replaces both hands.
-- Returns delta, slotId, delta vs equipped only, and the stashed item that
-- set the bar (nil when the item doesn't fit this alt's setup).
-- =========================================================================
-- Items sent to an alt from another of your characters, not yet seen in its
-- mailbox. Scored here with the alt's saved weights (cached on the entry).
local MAIL_DAYS = 30
local function MailedFor(alt, spec, sd)
    local list = alt.key and DB.mailed[alt.key]
    if not list then return nil end
    local out
    local now = time()
    for i = #list, 1, -1 do
        local m = list[i]
        if now - (m.sent or 0) > MAIL_DAYS * 86400 then
            table.remove(list, i)  -- returned or deleted by now
        else
            local info = ItemInfo(m.link)
            if not info then Roster.missing = true end
            local cands = info and not RelicBlocked(alt, m.link) and CandidateSlots(info.equipLoc, alt.canDW)
            if cands and AltCanUse(alt, m.link, info) then
                -- Rescore when the alt's snapshot (weights, scoring options) changed.
                local scoredFor = tostring(alt.updated) .. "|" .. ScoringSig(alt)
                if m.scoredFor ~= scoredFor then m.scores, m.scoredFor = {}, scoredFor end
                local sc = m.scores[spec]
                if not sc then
                    sc = {}
                    local twoHand = TWO_HAND[info.equipLoc]
                    for _, slotId in ipairs(cands) do
                        local other = (not twoHand) and OtherHandLink(sd.slots, slotId) or nil
                        local v = FullScore(m.link, slotId, sd.weights, sd.spec or spec, alt, sd, other)
                        if not v then Roster.missing = true end
                        if v and sd.hitCap then
                            v = v + CapFix(sd.hitCap, sd.slots, HitOf(m.link, slotId, sd.weights, sd.spec or spec, alt),
                                ReplacedSlots(sd.slots, slotId, twoHand))
                        end
                        if v and sd.expCap then
                            v = v + ExpFix(sd.expCap, sd.slots, ExpOf(m.link, slotId, sd.weights, sd.spec or spec, alt),
                                ReplacedSlots(sd.slots, slotId, twoHand))
                        end
                        sc[slotId] = v or 0
                    end
                    m.scores[spec] = sc
                end
                out = out or {}
                out[#out + 1] = { link = m.link, req = info.reqLevel, where = "mail", twoHand = TWO_HAND[info.equipLoc] or nil, scores = sc }
            end
        end
    end
    if #list == 0 then DB.mailed[alt.key] = nil end
    return out
end

-- Everything an alt owns besides what's equipped: bags, bank, mailbox and mail on the way.
local function OwnedFor(alt, spec, sd)
    local mailed = MailedFor(alt, spec, sd)
    if not mailed then return sd.stash or {} end
    local out = {}
    for _, it in ipairs(sd.stash or {}) do out[#out + 1] = it end
    for _, it in ipairs(mailed) do out[#out + 1] = it end
    return out
end

-- Where a stashed item is (literal keys so the locale audit finds them).
local function WhereText(where)
    if where == "bank" then return L["bank"] elseif where == "mail" then return L["mail"] end
    return L["bags"]
end
local function HasBetterText(where)
    if where == "bank" then return L["has better (bank)"] elseif where == "mail" then return L["has better (mail)"] end
    return L["has better (bags)"]
end

local function SpecDelta(alt, spec, sd, link, equipLoc, reqLevel)
    local w, slots, stash = sd.weights, sd.slots, OwnedFor(alt, spec, sd)
    spec = sd.spec or spec -- the other spec's entry key carries "@<group>"
    local cutoff = math_max(alt.level or 0, reqLevel or 0)
    local function Eq(s) local e = slots[s]; return e and e.score or 0 end
    local mh2H = slots[16] and slots[16].twoHand

    -- Best stashed score for a slot (twoHand: true = only 2H, false = no 2H, nil = any).
    local function Stash(slotId, twoHand)
        local best, bestIt = 0, nil
        for _, it in ipairs(stash) do
            local sc = it.scores and it.scores[slotId]
            if sc and (it.req or 0) <= cutoff and sc > best
                and (twoHand == nil or (it.twoHand and true or false) == twoHand) then
                best, bestIt = sc, it
            end
        end
        return best, bestIt
    end

    local best, bestSlot, eqBest, bar, setGain, setBreak, bestRaw
    local newHit -- the item's Hit Rating, read once when the alt has a hit curve
    -- replaced: the equipped slots the new item takes over (for set bonuses and the hit curve)
    local function Try(slotId, newScore, owned, equipped, stashIt, replaced)
        if not newScore then return end
        local raw = newScore
        local sDelta, gained, broken, setHit = SetDelta(sd, spec, link, replaced or { slotId })
        newScore = newScore + sDelta
        if sd.hitCap then
            newHit = newHit or HitOf(link, slotId, w, spec, alt)
            newScore = newScore + CapFix(sd.hitCap, slots, newHit, replaced or { slotId }, setHit)
        end
        if sd.expCap then
            newScore = newScore + ExpFix(sd.expCap, slots, ExpOf(link, slotId, w, spec, alt), replaced or { slotId })
        end
        local d = newScore - owned
        if not best or d > best then
            best, bestSlot, bar = d, slotId, (owned > equipped) and stashIt or nil
            setGain, setBreak, bestRaw = gained, broken, raw
        end
        local de = newScore - equipped
        if not eqBest or de > eqBest then eqBest = de end
    end
    local function Other(slotId) return OtherHandLink(slots, slotId) end
    local function Score(slotId, other) return FullScore(link, slotId, w, spec, alt, sd, other) end
    -- A one-hand swap is only measured against stashed one-handers (a
    -- stashed two-hander replaces both hands, see the two-hand case).
    local function Single(slotId, n)
        local twoHand = nil
        if slotId == 16 or slotId == 17 then twoHand = false end
        local st, it = Stash(slotId, twoHand)
        Try(slotId, n, math_max(Eq(slotId), st), Eq(slotId), it)
    end

    if equipLoc == "INVTYPE_FINGER" or equipLoc == "INVTYPE_TRINKET" then
        local a = (equipLoc == "INVTYPE_FINGER") and 11 or 13
        local n = Score(a)
        -- Unique and already worn: it can only take the place of that copy.
        local wornAt
        local id = GetItemInfoInstant(link)
        if id and IsUniqueItem(link) then
            for s = a, a + 1 do
                if slots[s] and GetItemInfoInstant(slots[s].link) == id then wornAt = s; break end
            end
        end
        if wornAt then
            Try(wornAt, n, Eq(wornAt), Eq(wornAt))
        else
            -- The new item replaces the weaker of the best two owned.
            local owned = { { Eq(a) }, { Eq(a + 1) } }
            for _, it in ipairs(stash) do
                local sc = it.scores and it.scores[a]
                if sc and (it.req or 0) <= cutoff then owned[#owned + 1] = { sc, it } end
            end
            table_sort(owned, function(x, y) return x[1] > y[1] end)
            local weakSlot = (Eq(a) <= Eq(a + 1)) and a or a + 1
            Try(weakSlot, n, owned[2][1], math.min(Eq(a), Eq(a + 1)), owned[2][2])
        end
    elseif TWO_HAND[equipLoc] then
        if IsShieldTank(alt.class, spec) and not (mh2H and SGJ_Settings and SGJ_Settings.ShieldTankNo2H == false) then
            return nil
        end
        -- both hands with their combined weapon bonus (a racial counts once)
        local equipped = BothHandsScore(slots, sd.pairBonus)
        local st2H, it2H = Stash(16, true)
        -- Best owned main hand + off hand pair; one item can't fill both hands.
        local mhOpts = { { mh2H and 0 or Eq(16) } }
        local ohOpts = { { Eq(17) } }
        for _, it in ipairs(stash) do
            if (it.req or 0) <= cutoff and not it.twoHand and it.scores then
                if it.scores[16] then mhOpts[#mhOpts + 1] = { it.scores[16], it } end
                if it.scores[17] then ohOpts[#ohOpts + 1] = { it.scores[17], it } end
            end
        end
        local pair, pairIt = 0, nil
        for _, x in ipairs(mhOpts) do
            for _, y in ipairs(ohOpts) do
                if not (x[2] and x[2] == y[2]) and x[1] + y[1] > pair then
                    pair, pairIt = x[1] + y[1], x[2] or y[2]
                end
            end
        end
        local owned = math_max(equipped, st2H, pair)
        local it = (it2H and owned == st2H) and it2H or pairIt
        Try(16, Score(16), owned, equipped, it, { 16, 17 })
    elseif equipLoc == "INVTYPE_WEAPON" then
        Single(16, Score(16, Other(16)))
        if alt.canDW and not mh2H then Single(17, Score(17, Other(17))) end
    elseif equipLoc == "INVTYPE_WEAPONOFFHAND" or equipLoc == "INVTYPE_SHIELD" or equipLoc == "INVTYPE_HOLDABLE" then
        if mh2H then return nil end
        if equipLoc == "INVTYPE_WEAPONOFFHAND" and not alt.canDW then return nil end
        Single(17, Score(17, Other(17)))
    else
        local slotId = MSC.SlotMap and MSC.SlotMap[equipLoc]
        if not slotId or slotId == 4 then return nil end
        -- main-hand-only weapons: the other hand matters (a racial counts once)
        local other = (slotId == 16 or slotId == 17) and Other(slotId) or nil
        Single(slotId, Score(slotId, other))
    end
    -- bestRaw (the item's own score in bestSlot, before set and cap fixes) is read by the public API only (section 9)
    return best, bestSlot, eqBest, bar, setGain, setBreak, bestRaw
end

function ItemInfo(link)
    local name, _, _, _, reqLevel, _, _, _, equipLoc, _, _, classID, subClassID, bindType = GetItemInfo(link)
    if not name then return nil end
    return { reqLevel = reqLevel or 0, equipLoc = equipLoc, classID = classID, subClassID = subClassID, bindType = bindType }
end

-- One alt, one or all of its specs. Result: { state = "cant" | "none" |
-- "stashed" (would be an upgrade, but a bag/bank item is better) | "up",
-- delta, pct, slot, spec, atLevel, stash }. vsEquipped: against worn gear only, as
-- the core's own Upgrade line does (the current character, who may hold the item).
local function JudgeForAlt(alt, link, info, onlySpec, vsEquipped)
    if not AltCanUse(alt, link, info) then return { state = "cant" } end
    local res = { state = "none" }
    -- Another class's relic on a core that can't score it for them: say nothing.
    if RelicBlocked(alt, link) then return res end
    local stashedBy
    for spec, sd in pairs(alt.specs or {}) do
        if not onlySpec or spec == onlySpec then
            local d, slotId, eqD, bar, gained, broken = SpecDelta(alt, spec, sd, link, info.equipLoc, info.reqLevel)
            if vsEquipped then d, bar = eqD, nil end
            if slotId then res.slot = res.slot or slotId end
            -- the core tooltip's own upgrade threshold (MSC.VERDICT_EPS, 0.01): was 0.05, so small alt upgrades had no mark
            local eps = MSC.VERDICT_EPS or 0.01
            if eqD and eqD > eps and (not d or d <= eps) and bar then stashedBy = stashedBy or bar end
            if d and d > eps and (not res.delta or d > res.delta) then
                res.state, res.delta, res.slot, res.spec = "up", d, slotId, spec
                res.setGain, res.setBreak = gained, broken
                res.pct = (sd.total or 0) > 0 and (d / sd.total * 100) or nil
            end
        end
    end
    if res.state == "none" and stashedBy then res.state, res.stash = "stashed", stashedBy end
    if (info.reqLevel or 0) > (alt.level or 0) then res.atLevel = info.reqLevel end
    return res
end

local function TierText(res)
    if not res.pct then return "|cff00ff00" .. L["New"] .. "|r" end
    local color, label
    if res.pct >= BIG_PCT then color, label = "|cff00ff00", L["BIG"]
    elseif res.pct >= MID_PCT then color, label = "|cffffd100", L["mid"]
    else color, label = "|cffaaaaaa", L["small"] end
    return string_format("%s+%.0f%% %s|r", color, res.pct, label)
end

-- "(completes 3-pc set)" / "(breaks 2-pc set)" after an upgrade.
local function SetNote(res)
    if res.setGain then return " |cff00ff00" .. string_format(L["(completes %d-pc set)"], res.setGain) .. "|r" end
    if res.setBreak then return " |cffff5555" .. string_format(L["(breaks %d-pc set)"], res.setBreak) .. "|r" end
    return ""
end

local function WhenText(res)
    if res.atLevel then return "|cffff8800" .. string_format(L["at %d"], res.atLevel) .. "|r" end
    return "|cff00ff00" .. L["now"] .. "|r"
end

local function SortKey(res) return res.pct or 1e9 end

-- The Gear Judge's Bank Alt Mode (Settings, per character): that character's own upgrades don't matter, so it isn't
-- listed on tooltips or as a receiver in the BoE Finder. Its items still are, for your other characters.
local function IsBankAlt(key)
    local all = SGJ_Settings and SGJ_Settings.BankAlts
    return (all and all[key]) and true or false
end
local function OffTooltips(key) return DB.tooltipOff[key] or IsBankAlt(key) end

local function InScope(alt)
    if not DB.settings.SameRealm then return true end
    return SameRealm(alt.key, alt, PlayerKey(), { realm = MyRealm() }) and alt.faction == UnitFactionGroup("player")
end

-- All alts (not the current character) that this item upgrades, biggest first.
local function UpgradesFor(link)
    local mscRev = MSC.ScoringRevision or 0
    local hit = Roster.cache[link]
    if hit and hit.mscRev == mscRev then return hit.list end

    local info = ItemInfo(link)
    if not info then return nil end
    local me = PlayerKey()
    local list = {}
    -- Set when some alt-side item data wasn't loaded yet: don't cache then.
    Roster.missing = false
    for key, alt in pairs(DB.chars) do
        if key ~= me and InScope(alt) and not OffTooltips(key) and (DB.settings.ShowFuture or (info.reqLevel or 0) <= (alt.level or 0)) then
            local res = JudgeForAlt(alt, link, info)
            if res.state == "up" then
                res.alt = alt
                list[#list + 1] = res
            end
        end
    end
    -- You, from your own snapshot (taken at login and on every gear, level or talent
    -- change), against what you wear: one ranked list of who gains most. Only when
    -- another character is listed; alone it would repeat the core's Upgrade line.
    local mine = DB.chars[me]
    if #list > 0 and mine and not OffTooltips(me) and (DB.settings.ShowFuture or (info.reqLevel or 0) <= (mine.level or 0)) then
        local res = JudgeForAlt(mine, link, info, nil, true)
        if res.state == "up" then res.alt, res.me = mine, true; list[#list + 1] = res end
    end
    table_sort(list, function(a, b) return SortKey(a) > SortKey(b) end)
    if Roster.missing then return list end

    if Roster.cacheSize > 400 then wipe(Roster.cache); Roster.cacheSize = 0 end
    Roster.cache[link] = { mscRev = mscRev, list = list }
    Roster.cacheSize = Roster.cacheSize + 1
    return list
end

-- 1.2.1: for the core's enchanter features (Enchanting.lua, Gear Judge 3.9.0).
-- MSC.RosterUpgradesFor(link): the alts (not you) this item upgrades, as the tooltip lists them.
-- MSC.RosterEnchantGains(enchantID[, slots]): { label, gain } per alt whose best spec gains from that enchant (1.2.2: slots =
-- only those, the recipe's own: one enchant can come from a different recipe per slot)
-- on the item it wears in the enchant's slot (against the enchant on it now), biggest first.
if MSC then
    MSC.RosterUpgradesFor = function(link)
        local out = {}
        for _, r in ipairs(UpgradesFor(link) or {}) do if not r.me then out[#out + 1] = r end end
        return out
    end
    MSC.RosterEnchantGains = function(enchantID, onlySlots)
        local E = MSC.Enchanting
        if not E or not DB or not DB.chars then return {} end
        local me, out = PlayerKey(), {}
        for key, alt in pairs(DB.chars) do
            if key ~= me and InScope(alt) and not OffTooltips(key) then
                local best, bestSlot
                for spec, sd in pairs(alt.specs or {}) do
                    if sd.weights and sd.slots then
                        for _, slot in ipairs(onlySlots or E.SlotsOf(enchantID)) do
                            local e = sd.slots[slot]
                            local g = e and E.Gain(enchantID, sd.weights, slot, e.link)
                            if g and g > 0.05 and (not best or g > best) then best, bestSlot = g, slot end
                        end
                    end
                end
                if best then out[#out + 1] = { label = ColoredName(alt) .. " |cff888888(" .. E.SlotName(bestSlot) .. ")|r", gain = best } end
            end
        end
        table_sort(out, function(a, b) return a.gain > b.gain end)
        return out
    end
end

-- BoE Finder: every tradeable item your characters hold (bags, plus bank and
-- mail from their last visit) that upgrades another of your characters on the
-- same realm and faction (who can be mailed it), biggest upgrade first. The
-- holder itself isn't listed: its own upgrades show as "Better items waiting".
local FINDER_PLACES = { "bags", "bank", "mail" }
local finderCache = {}
local function FinderEntries()
    local me = PlayerKey()
    local sig = table.concat({ Roster.rev, MSC.ScoringRevision or 0, tostring(DB.settings.ShowFuture),
        tostring(DB.settings.SameRealm), me }, "|")
    if finderCache.sig == sig then return finderCache.list end
    Roster.missing = false
    local byKey, out = {}, {}
    for hKey, holder in pairs(DB.chars) do
        if holder.trade and (hKey == me or InScope(holder)) then
            for _, where in ipairs(FINDER_PLACES) do
                for _, link in ipairs(holder.trade[where] or {}) do
                    local id = hKey .. "|" .. where .. "|" .. ItemKey(link)
                    local entry = byKey[id]
                    if entry then
                        entry.count = entry.count + 1
                    else
                        local info = ItemInfo(link)
                        if not info then
                            Roster.missing = true
                        else
                            local list = {}
                            for aKey, alt in pairs(DB.chars) do
                                if aKey ~= hKey and not IsBankAlt(aKey) and SameRealm(aKey, alt, hKey, holder) and alt.faction == holder.faction
                                    and (DB.settings.ShowFuture or (info.reqLevel or 0) <= (alt.level or 0)) then
                                    local res = JudgeForAlt(alt, link, info)
                                    if res.state == "up" then res.alt = alt; list[#list + 1] = res end
                                end
                            end
                            if #list > 0 then
                                table_sort(list, function(a, b) return SortKey(a) > SortKey(b) end)
                                entry = { link = link, holder = holder, me = (hKey == me), where = where, list = list, count = 1 }
                                byKey[id] = entry
                                out[#out + 1] = entry
                            end
                        end
                    end
                end
            end
        end
    end
    table_sort(out, function(a, b)
        local x, y = SortKey(a.list[1]), SortKey(b.list[1])
        if x ~= y then return x > y end
        return a.link < b.link
    end)
    -- Some item wasn't loaded yet: don't keep a short list.
    if not Roster.missing then finderCache.sig, finderCache.list = sig, out end
    return out
end

-- =========================================================================
-- 6. TOOLTIP
-- =========================================================================
local function TooltipItemLink(tooltip)
    if MSC_GetTooltipItem then return select(2, MSC_GetTooltipItem(tooltip)) end
    if tooltip.GetItem then return select(2, tooltip:GetItem()) end
end

-- Soulbound, or binds when picked up: it can't be handed to an alt.
local function IsBound(tooltip, info)
    if info.bindType == 1 or info.bindType == 4 then return true end
    local name = tooltip:GetName()
    if not name then return false end
    for i = 2, math.min(tooltip:NumLines(), 8) do
        local fs = _G[name .. "TextLeft" .. i]
        local text = fs and fs:GetText()
        -- Forever can hand back protected ("secret") text that errors when compared.
        if type(text) == "string" and not (MSC_IsSecret and MSC_IsSecret(text))
            and (text == ITEM_SOULBOUND or text == ITEM_BIND_ON_PICKUP or text == ITEM_BIND_QUEST) then
            return true
        end
    end
    return false
end

-- Drawn right away (not deferred): some tooltips (crafting results, bag items) are
-- re-set every frame or so, which wipes lines added a frame late. Ordering under the
-- Judge's Score comes from registering after the core (see the hooks below).
local function DrawTooltip(tooltip)
    if Roster.suppressTooltip then
        -- The grid's own hover tooltips: mark them done so a deferred call skips them too.
        tooltip.sgjRosterLink = TooltipItemLink(tooltip)
        return
    end
    if not DB or not DB.settings.ShowTooltip then return end
    if not MSC or not MSC.SafeGetItemStats then return end
    local link = TooltipItemLink(tooltip)
    if not link or tooltip.sgjRosterLink == link then return end
    if not IsEquippableItem(link) then return end
    local info = ItemInfo(link)
    if not info then return end  -- the core re-sets the tooltip once the item loads
    -- Tooltips still being built: the core waits a frame too, and its timer was queued first.
    -- An owned GameTooltip is drawn now even while hidden (hooks run before the client shows
    -- it; the auction house hides and rebuilds it 5 times a second, so waiting made it blink).
    if not tooltip:IsVisible() and not (tooltip == GameTooltip and tooltip:GetOwner() ~= nil) then
        C_Timer.After(0, function() if tooltip:IsVisible() then DrawTooltip(tooltip) end end)
        return
    end
    tooltip.sgjRosterLink = link
    -- Gear you're wearing: list better items already waiting for that slot instead.
    if Roster.DrawOwnWaiting and Roster.DrawOwnWaiting(tooltip, link) then return end
    if DB.settings.BoEOnly and IsBound(tooltip, info) then return end

    local list = UpgradesFor(link)
    if not list or #list == 0 then return end

    -- Daylight UI's Rich card (core TooltipManager.lua MSC.Rich): a section, each alt as two short rows (name and gain,
    -- then spec and level with when), so the card doesn't cut the name; elsewhere the one line as before
    local rich = MSC.Rich and MSC.Rich.On and MSC.Rich.On(tooltip)
    if rich then
        MSC.Rich.Gap(tooltip)
        MSC.Rich.Section(tooltip, MSC.Rich.Label(L["Roster upgrades:"]))
    else
        tooltip:AddLine(" ")
        tooltip:AddLine("|cff00ccff" .. L["Roster upgrades:"] .. "|r")
    end
    local max = DB.settings.MaxLines or DEFAULTS.MaxLines
    for i, res in ipairs(list) do
        if i > max then
            if rich then MSC.Rich.Hint(tooltip, string_format(L["...and %d more"], #list - max))
            else tooltip:AddLine("|cff888888" .. string_format(L["...and %d more"], #list - max) .. "|r") end
            break
        end
        local alt = res.alt
        -- Option on and this character hasn't trained the weapon's skill: the row in grey, with "(train X)".
        local skill = UntrainedSkill(alt, info, res.me)
        local trainNote = skill and (" |cffff6060" .. string_format(L["(train %s)"], skill) .. "|r") or ""
        if rich then
            local name = ColoredName(alt) .. (res.me and (" |cff888888" .. L["(you)"] .. "|r") or StaleNote(alt)) .. SetNote(res)
            local sub, tier, when = "  |cff888888" .. SpecLabel(alt.specs[res.spec]) .. " " .. (alt.level or "?") .. "|r", TierText(res), WhenText(res)
            if skill then name, sub, tier, when = Grey(name), Grey(sub), Grey(tier), Grey(when) end
            MSC.Rich.Row(tooltip, name .. trainNote, tier)
            MSC.Rich.Row(tooltip, sub, when)
        else
            local left = "  " .. ColoredName(alt) .. " |cff888888(" .. SpecLabel(alt.specs[res.spec]) .. " " .. (alt.level or "?") .. ")|r"
            left = left .. (res.me and (" |cff888888" .. L["(you)"] .. "|r") or StaleNote(alt)) .. SetNote(res)
            local right = TierText(res) .. " |cff888888-|r " .. WhenText(res)
            if skill then left, right = Grey(left), Grey(right) end
            tooltip:AddDoubleLine(left .. trainNote, right, 1, 1, 1, 1, 1, 1)
        end
    end
    -- Inside the Gear Judge's pass its own final Show lays the tooltip out once (a second Show
    -- makes Daylight UI's Rich card rebuild, which flashes).
    if not Roster.inJudgePass and tooltip:IsVisible() then tooltip:Show() end
end

-- The Gear Judge calls this inside its tooltip pass, before its final Show (Judge.lua). Roster's own
-- hooks below stay as the fallback when the Judge doesn't draw (hidden tooltips setting, items still
-- loading); the link check in DrawTooltip keeps the lines from being added twice.
function MSC.RosterTooltipLines(tooltip)
    Roster.inJudgePass = true
    local ok, err = pcall(DrawTooltip, tooltip)
    Roster.inJudgePass = false
    if not ok and MSC.Debug then print("|cff00ccffSGJ Roster|r tooltip error:", err) end
end

local function HookTooltip(tt)
    if not tt or tt.sgjRosterHooked then return end
    tt.sgjRosterHooked = true
    if tt:HasScript("OnTooltipSetItem") then tt:HookScript("OnTooltipSetItem", DrawTooltip) end
    if tt:HasScript("OnTooltipCleared") then tt:HookScript("OnTooltipCleared", function(self) self.sgjRosterLink = nil end) end
end

-- Hooked at PLAYER_LOGIN, like the core's TooltipDataProcessor callback: callbacks run
-- in registration order, and this frame's PLAYER_LOGIN comes after the core's (Roster
-- loads after it), so Roster's lines always come after the Judge's Score.
do
    local hookFrame = CreateFrame("Frame")
    hookFrame:RegisterEvent("PLAYER_LOGIN")
    hookFrame:SetScript("OnEvent", function(self)
        self:UnregisterEvent("PLAYER_LOGIN")
        HookTooltip(GameTooltip)
        HookTooltip(ItemRefTooltip)
        if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall then
            TooltipDataProcessor.AddTooltipPostCall(TooltipDataProcessor.AllTypes, function(tooltip)
                if tooltip == GameTooltip or tooltip == ItemRefTooltip then DrawTooltip(tooltip) end
            end)
        end
    end)
end

-- =========================================================================
-- 7. GRID PAGE (tab in the Gear Judge window)
-- =========================================================================
local LABEL_W, COL_W, ROW_H, HEAD_H, GRID_TOP = 100, 140, 22, 40, -116
local page, cols, rowFrames, firstCol, checkLink = nil, {}, {}, 1, nil
local extraRows = { "TOTAL", "CHECK", "UPDATED", "MONEY" }

-- Copper as the game shows it (gold/silver/copper icons).
local function MoneyText(copper)
    copper = math_floor(copper or 0)
    if GetCoinTextureString then return GetCoinTextureString(copper, 12) end
    return string_format("%dg %ds %dc", math_floor(copper / 10000), math_floor(copper / 100) % 100, copper % 100)
end

-- Core theme (flat panels, one accent); nil on older cores, which keep the old colours.
local function Theme() return MSC and MSC.Theme end
local function Heading(fs, color, width) if MSC and MSC.StyleHeading and MSC.Theme then MSC.StyleHeading(fs, color, width) end end
local function TextColor(fs, key, r, g, b)
    local T = Theme()
    if T and T[key] then fs:SetTextColor(T[key][1], T[key][2], T[key][3]) else fs:SetTextColor(r, g, b) end
end
local function ThemeHex(key, fallback)
    local c = Theme() and Theme()[key]
    if not c then return fallback end
    return string_format("|cff%02x%02x%02x", math_floor(c[1] * 255), math_floor(c[2] * 255), math_floor(c[3] * 255))
end

local function SortedAlts()
    local me = PlayerKey()
    local list = {}
    for key, alt in pairs(DB.chars) do
        if key == me or InScope(alt) then list[#list + 1] = { key = key, alt = alt, me = (key == me) } end
    end
    table_sort(list, function(a, b)
        if a.me ~= b.me then return a.me end
        if (a.alt.level or 0) ~= (b.alt.level or 0) then return (a.alt.level or 0) > (b.alt.level or 0) end
        return (a.alt.name or "") < (b.alt.name or "")
    end)
    return list
end

local function ShownSpec(alt)
    if alt.shown and alt.specs and alt.specs[alt.shown] then return alt.shown end
    return alt.active
end

local function SpecKeys(alt)
    local keys = {}
    for k in pairs(alt.specs or {}) do keys[#keys + 1] = k end
    table_sort(keys)
    return keys
end

StaticPopupDialogs["SGJ_ROSTER_DELETE"] = {
    text = L["Remove %s from the Roster?"],
    button1 = YES, button2 = NO,
    OnAccept = function(self, data)
        if DB and data then
            DB.chars[data], DB.mailed[data], DB.tooltipOff[data] = nil, nil, nil
            BumpRevision()
            if Roster.RefreshPage then Roster.RefreshPage() end
        end
    end,
    timeout = 0, whileDead = 1, hideOnEscape = 1, preferredIndex = 3,
}

local function SetCheckLink(link)
    checkLink = link
    if Roster.RefreshPage then Roster.RefreshPage() end
end

-- An item tooltip inside the grid: no Roster lines. The core's Judge's Score stays
-- (handy: how would this alt's item do on the character you're on?).
local function ShowGridItemTooltip(link)
    Roster.suppressTooltip = true
    pcall(GameTooltip.SetHyperlink, GameTooltip, link)
    Roster.suppressTooltip = false
end

-- True when the core added its Judge's Score block to the tooltip.
local function HasJudgeScore(tooltip)
    local label = MSC.L and MSC.L["Judge's Score:"]
    local name = tooltip:GetName()
    if not (label and name) then return false end
    for i = 2, tooltip:NumLines() do
        local fs = _G[name .. "TextLeft" .. i]
        local text = fs and fs:GetText()
        if type(text) == "string" and not (MSC_IsSecret and MSC_IsSecret(text)) and string_find(text, label, 1, true) then
            return true
        end
    end
    return false
end

local function CellOnEnter(self)
    if not self.link and not self.stashList then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if self.link then
        ShowGridItemTooltip(self.link)
        if self.scoreText then
            GameTooltip:AddLine(" ")
            GameTooltip:AddDoubleLine("|cff00ccff" .. string_format(L["Roster score (%s):"], self.specText or "?") .. "|r", self.scoreText, 1, 1, 1, 1, 1, 1)
        end
        if HasJudgeScore(GameTooltip) then
            local me = (MSC.GetCharacterName and MSC.GetCharacterName()) or UnitName("player")
            GameTooltip:AddLine("|cff888888" .. string_format(L["Judge's Score above is for %s."], me) .. "|r", 1, 1, 1, true)
        end
    else
        GameTooltip:AddLine(L["Empty slot"], 1, 0.82, 0)
    end
    if self.stashList then
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("|cff00ccff" .. L["Better items waiting:"] .. "|r")
        for _, x in ipairs(self.stashList) do
            local where = WhereText(x.it.where)
            local lvl = (x.it.req or 0) > (self.altLevel or 0) and (" |cffff8800" .. string_format(L["at %d"], x.it.req) .. "|r") or ""
            GameTooltip:AddDoubleLine("  " .. x.it.link .. " |cff888888(" .. where .. ")|r", string_format("%.1f", x.score) .. lvl, 1, 1, 1, 1, 1, 1)
        end
    end
    GameTooltip:Show()
end

-- Stashed items that beat what's in this slot, best first.
local function StashFor(owned, slotId, equippedScore)
    local key = (slotId == 12 and 11) or (slotId == 14 and 13) or slotId
    local list
    for _, it in ipairs(owned) do
        local sc = it.scores and it.scores[key]
        if sc and sc > equippedScore + 0.05 then
            list = list or {}
            list[#list + 1] = { it = it, score = sc }
        end
    end
    if list then table_sort(list, function(a, b) return a.score > b.score end) end
    return list
end

-- Hovering gear the logged-in character is wearing: better items already waiting
-- for that slot (mail on the way or in the inbox, bags, bank), best first, with
-- how much each adds. Returns true for worn items (they never get alt lines).
function Roster.DrawOwnWaiting(tooltip, link)
    local slotId
    for _, s in ipairs(GEAR_SLOTS) do
        if GetInventoryItemLink("player", s) == link then slotId = s; break end
    end
    if not slotId then return false end
    -- A bag copy of the same item (identical link) isn't the worn one: alt lines.
    if MSC.IsHoveredBagCopy and MSC.IsHoveredBagCopy(tooltip, link) then return false end
    if IsBankAlt(PlayerKey()) then return true end
    local me = DB.chars[PlayerKey()]
    local sd = me and me.specs and me.specs[me.active]
    local e = sd and sd.slots and sd.slots[slotId]
    if not e then return true end
    local list = StashFor(OwnedFor(me, me.active, sd), slotId, e.score)
    if not list then return true end
    tooltip:AddLine(" ")
    tooltip:AddLine("|cff00ccff" .. L["Better items waiting:"] .. "|r")
    for i, x in ipairs(list) do
        if i > 3 then break end
        local lvl = (x.it.req or 0) > (me.level or 0) and (" |cffff8800" .. string_format(L["at %d"], x.it.req) .. "|r") or ""
        tooltip:AddDoubleLine("  " .. x.it.link .. " |cff888888(" .. WhereText(x.it.where) .. ")|r",
            "|cff00ff00+" .. string_format("%.1f", x.score - e.score) .. "|r" .. lvl, 1, 1, 1, 1, 1, 1)
    end
    if not Roster.inJudgePass and tooltip:IsVisible() then tooltip:Show() end
    return true
end

local function CreateColumn(parent, index)
    local col = {}
    local x = LABEL_W + (index - 1) * COL_W

    local head = CreateFrame("Button", nil, parent)
    head:SetSize(COL_W - 4, HEAD_H)
    head:SetPoint("TOPLEFT", x, GRID_TOP)
    local T = Theme()
    head.bg = head:CreateTexture(nil, "BACKGROUND"); head.bg:SetAllPoints()
    if T then head.bg:SetColorTexture(unpack(T.Panel)) else head.bg:SetColorTexture(1, 1, 1, 0.05) end
    if T then  -- thin accent line along the bottom
        local line = head:CreateTexture(nil, "ARTWORK"); line:SetHeight(1)
        line:SetPoint("BOTTOMLEFT"); line:SetPoint("BOTTOMRIGHT"); line:SetColorTexture(T.Accent[1], T.Accent[2], T.Accent[3], 0.5)
    end
    head.hl = head:CreateTexture(nil, "HIGHLIGHT"); head.hl:SetAllPoints(); head.hl:SetColorTexture(1, 1, 1, T and 0.04 or 0)
    if T then  -- 1.4.0: a 2px top edge in the character's class colour (set in FillColumn)
        head.edge = head:CreateTexture(nil, "ARTWORK", nil, 1); head.edge:SetHeight(2)
        head.edge:SetPoint("TOPLEFT"); head.edge:SetPoint("TOPRIGHT")
    end
    head.name = head:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    head.name:SetPoint("TOPLEFT", 6, -6); head.name:SetPoint("TOPRIGHT", -4, -6); head.name:SetJustifyH("LEFT"); head.name:SetWordWrap(false)
    head.sub = head:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    head.sub:SetPoint("TOPLEFT", head.name, "BOTTOMLEFT", 0, -3); head.sub:SetPoint("RIGHT", -4, 0); head.sub:SetJustifyH("LEFT"); head.sub:SetWordWrap(false)
    TextColor(head.sub, "Muted", 0.7, 0.7, 0.7)
    head:SetScript("OnClick", function(self)
        local alt = self.alt
        if not alt then return end
        local keys = SpecKeys(alt)
        if #keys < 2 then return end
        local cur = ShownSpec(alt)
        for i, k in ipairs(keys) do
            if k == cur then alt.shown = keys[(i % #keys) + 1]; break end
        end
        Roster.RefreshPage()
    end)
    head:SetScript("OnEnter", function(self)
        local alt = self.alt
        if not alt then return end
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:AddLine(ColoredName(alt) .. " |cff888888- " .. (alt.realm or "") .. "|r")
        GameTooltip:AddLine(string_format(L["Level %d"], alt.level or 0), 1, 1, 1)
        local cur = ShownSpec(alt)
        for _, k in ipairs(SpecKeys(alt)) do
            local sd = alt.specs[k]
            local mark = (k == cur) and "|cff00ff00> |r" or "   "
            local tag = (k == alt.active) and (" |cff888888" .. L["(active)"] .. "|r") or ""
            GameTooltip:AddLine(mark .. (sd.groupName and (sd.groupName .. ": ") or "") .. (sd.pretty or k) .. tag, 0.8, 0.8, 0.8)
        end
        if #SpecKeys(alt) > 1 then GameTooltip:AddLine(L["Click to switch spec."], 0.5, 0.5, 0.5) end
        GameTooltip:AddLine(string_format(L["Updated %s"], date("%Y-%m-%d %H:%M", alt.updated or 0)), 0.5, 0.5, 0.5)
        GameTooltip:Show()
    end)
    head:SetScript("OnLeave", function() GameTooltip:Hide() end)

    local del = CreateFrame("Button", nil, head)
    del:SetSize(12, 12); del:SetPoint("TOPRIGHT", -2, -3)
    del.text = del:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall"); del.text:SetPoint("CENTER"); del.text:SetText("x")
    TextColor(del.text, "Muted", 0.6, 0.6, 0.6)
    del:SetScript("OnEnter", function(self)
        self.text:SetTextColor(1, 0.3, 0.3)
        GameTooltip:SetOwner(self, "ANCHOR_TOP"); GameTooltip:SetText(L["Remove from the Roster"]); GameTooltip:Show()
    end)
    del:SetScript("OnLeave", function(self) TextColor(self.text, "Muted", 0.6, 0.6, 0.6); GameTooltip:Hide() end)
    del:SetScript("OnClick", function()
        local alt = head.alt
        if alt then
            StaticPopup_Show("SGJ_ROSTER_DELETE", alt.name or "?", nil, head.key)
        end
    end)
    head.del = del

    -- Show this alt on item tooltips?
    local tip = CreateFrame("CheckButton", nil, head, "UICheckButtonTemplate")
    tip:SetSize(18, 18); tip:SetPoint("RIGHT", del, "LEFT", -1, 0)
    tip:SetScript("OnClick", function(self)
        if not head.key then return end
        DB.tooltipOff[head.key] = (not self:GetChecked()) or nil
        BumpRevision()
    end)
    tip:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(L["Show on item tooltips"])
        GameTooltip:AddLine(L["Untick to leave this character out of the Roster lines on tooltips. It stays in the grid."], 1, 1, 1, true)
        GameTooltip:Show()
    end)
    tip:SetScript("OnLeave", function() GameTooltip:Hide() end)
    head.tip = tip
    -- 1.4.0: the tooltip tick and the remove x only show while the mouse is on the header (the tick also while it
    -- is off, so a left-out character is easy to spot), so the name gets the whole width the rest of the time.
    function head:SyncControls()
        local over = self:IsMouseOver()
        local off = self.key and DB.tooltipOff[self.key] and true or false
        local showDel = over and not self.me
        local showTip = (over or off) and not self.me
        self.del:SetShown(showDel); self.tip:SetShown(showTip)
        self.name:SetPoint("TOPRIGHT", (showDel or showTip) and -32 or -4, -6)
        self.lastOver = over
    end
    head:SetScript("OnUpdate", function(self)
        if self:IsMouseOver() ~= self.lastOver then self:SyncControls() end
    end)
    tip:HookScript("OnClick", function() head:SyncControls() end)
    col.head = head

    col.cells = {}
    local nRows = #GEAR_SLOTS + #extraRows
    for r = 1, nRows do
        local cell = CreateFrame("Button", nil, parent)
        cell:SetSize(COL_W - 4, ROW_H - 2)
        cell:SetPoint("TOPLEFT", x, GRID_TOP - HEAD_H - 4 - (r - 1) * ROW_H)
        cell.bg = cell:CreateTexture(nil, "BACKGROUND"); cell.bg:SetAllPoints(); cell.bg:SetColorTexture(0, 0, 0, 0)
        -- 2px accent bar on the left marks the slot the checked item goes in
        cell.mark = cell:CreateTexture(nil, "BORDER"); cell.mark:SetWidth(2); cell.mark:SetPoint("TOPLEFT"); cell.mark:SetPoint("BOTTOMLEFT"); cell.mark:Hide()
        if T then cell.mark:SetColorTexture(unpack(T.Accent)) end
        cell.icon = cell:CreateTexture(nil, "ARTWORK"); cell.icon:SetSize(16, 16); cell.icon:SetPoint("LEFT", 3, 0)
        cell.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
        cell.text = cell:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        cell.text:SetPoint("LEFT", 23, 0); cell.text:SetPoint("RIGHT", -3, 0); cell.text:SetJustifyH("LEFT"); cell.text:SetWordWrap(false)
        cell:SetScript("OnEnter", CellOnEnter)
        cell:SetScript("OnLeave", function() GameTooltip:Hide() end)
        col.cells[r] = cell
    end
    return col
end

local function FillColumn(col, entry, judge)
    local head = col.head
    local alt = entry.alt
    head.alt, head.key = alt, entry.key
    head.name:SetText(ColoredName(alt) .. (entry.me and (" |cff888888" .. L["(you)"] .. "|r") or ""))
    local spec = ShownSpec(alt)
    local sd = alt.specs and alt.specs[spec]
    local nSpecs = #SpecKeys(alt)
    head.sub:SetText(string_format(L["Lv %d"], alt.level or 0) .. "  " .. SpecLabel(sd) .. (nSpecs > 1 and " |cff00ccff*|r" or ""))
    head.me = entry.me
    head.tip:SetChecked(not DB.tooltipOff[entry.key])
    head:SyncControls()
    if head.edge then
        local cr, cg, cb = 1, 0.82, 0
        local cc = alt.class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[alt.class]
        if cc then cr, cg, cb = cc.r, cc.g, cc.b end
        head.edge:SetColorTexture(cr, cg, cb, entry.me and 1 or 0.7)
    end
    head:Show()

    local slots = sd and sd.slots or {}
    local owned = sd and OwnedFor(alt, spec, sd) or {}
    local filled, sum = 0, 0
    for _, e in pairs(slots) do filled = filled + 1; sum = sum + (e.score or 0) end
    local avg = filled > 0 and sum / filled or 0
    local valueHex, themed = ThemeHex("Value", "|cffffffff"), Theme() and true or false

    for r, slotId in ipairs(GEAR_SLOTS) do
        local cell = col.cells[r]
        local e = slots[slotId]
        cell.link, cell.scoreText = nil, nil
        cell.stashList = StashFor(owned, slotId, e and e.score or 0)
        cell.altLevel = alt.level
        local mark = cell.stashList and " |cff00ccff+|r" or ""
        cell.bg:SetColorTexture(0, 0, 0, 0); cell.mark:Hide()
        if e then
            cell.link = e.link
            cell.icon:SetTexture(select(5, GetItemInfoInstant(e.link)))
            cell.icon:Show()
            local weak = avg > 0 and e.score < avg * 0.5
            cell.text:SetText((weak and "|cffff9933" or valueHex) .. string_format("%.1f", e.score) .. "|r" .. mark)
            cell.scoreText = string_format("%.1f", e.score)
            cell.specText = SpecLabel(sd)
        elseif slotId == 17 and slots[16] and slots[16].twoHand then
            cell.icon:Hide()
            cell.text:SetText("|cff666666" .. L["(two-hander)"] .. "|r")
        else
            cell.icon:Hide()
            -- 1.4.0: a soft red word, no red fill (a column of empty slots made whole rows red)
            cell.text:SetText("|cffb06060" .. L["empty"] .. "|r" .. mark)
        end
        if judge and judge.slot == slotId then
            if themed then cell.bg:SetColorTexture(1, 1, 1, 0.06); cell.mark:Show() else cell.bg:SetColorTexture(1, 0.82, 0, 0.18) end
        end
        cell:Show()
    end

    local base = #GEAR_SLOTS
    local total, check, upd, money = col.cells[base + 1], col.cells[base + 2], col.cells[base + 3], col.cells[base + 4]
    for _, c in ipairs({ total, check, upd, money }) do c.icon:Hide(); c.link = nil; c.scoreText = nil; c.stashList = nil; c.bg:SetColorTexture(0, 0, 0, 0); c.mark:Hide(); c:Show() end
    total.text:SetText(ThemeHex("Accent", "|cffffd100") .. string_format("%.1f", sd and sd.total or 0) .. "|r")
    -- Saved before money was recorded: unknown until that character logs in.
    money.text:SetText(alt.money and ("|cffffffff" .. MoneyText(alt.money) .. "|r") or ("|cff888888" .. L["needs login"] .. "|r"))

    if not checkLink then
        check:Hide()
    elseif not judge then
        check.text:SetText("|cff888888" .. L["loading..."] .. "|r")
    elseif judge.state == "cant" then
        check.text:SetText("|cff888888" .. L["can't use"] .. "|r")
    elseif judge.state == "none" then
        check.text:SetText("|cffaaaaaa" .. L["no upgrade"] .. "|r")
    elseif judge.state == "stashed" then
        local where = HasBetterText(judge.stash and judge.stash.where)
        check.text:SetText("|cff00ccff" .. where .. "|r")
        check.link = judge.stash and judge.stash.link
    else
        local when = judge.atLevel and (" |cffff8800" .. string_format(L["at %d"], judge.atLevel) .. "|r") or ""
        check.text:SetText(TierText(judge) .. when)
        check.bg:SetColorTexture(0, 1, 0, 0.08)
    end

    local days = DaysOld(alt)
    local dayText = (days == 0) and L["today"] or string_format(L["%dd ago"], days)
    if OldWeights(alt) then
        upd.text:SetText("|cffff8800" .. L["needs login"] .. "|r")
    else
        upd.text:SetText((days >= STALE_DAYS and "|cffff5555" or "|cff888888") .. dayText .. "|r")
    end
end

-- -------------------------------------------------------------------------
-- BoE Finder view (the Roster tab's second view)
-- -------------------------------------------------------------------------
local FINDER_TOP, FINDER_ROW = GRID_TOP - 30, 22
local FINDER_HOLDER_X, FINDER_BEST_X = 330, 500
local finderRows, finderOffset = {}, 0

local function UpgradeLine(res)
    local alt = res.alt
    local left = "  " .. ColoredName(alt) .. " |cff888888(" .. SpecLabel(alt.specs[res.spec]) .. " " .. (alt.level or "?") .. ")|r"
    return left .. SetNote(res), TierText(res) .. " |cff888888-|r " .. WhenText(res)
end

local function FinderRowOnEnter(self)
    local e = self.entry
    if not e then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    ShowGridItemTooltip(e.link)
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("|cff00ccff" .. L["Roster upgrades:"] .. "|r")
    for _, res in ipairs(e.list) do
        local left, right = UpgradeLine(res)
        GameTooltip:AddDoubleLine(left, right, 1, 1, 1, 1, 1, 1)
    end
    GameTooltip:Show()
end

local function CreateFinderRow(parent, i)
    local r = CreateFrame("Button", nil, parent)
    r:SetPoint("TOPLEFT", 8, FINDER_TOP - (i - 1) * FINDER_ROW)
    r:SetPoint("RIGHT", parent, "RIGHT", -8, 0)
    r:SetHeight(FINDER_ROW - 2)
    local themed = Theme() and true or false
    local shade = r:CreateTexture(nil, "BACKGROUND", nil, -1)
    if themed then  -- faint 1px separator under the row
        shade:SetHeight(1); shade:SetPoint("BOTTOMLEFT"); shade:SetPoint("BOTTOMRIGHT"); shade:SetColorTexture(1, 1, 1, 0.05)
    else shade:SetAllPoints(); shade:SetColorTexture(1, 1, 1, (i % 2 == 0) and 0.03 or 0) end
    local hl = r:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints()
    if themed then hl:SetColorTexture(1, 1, 1, 0.04) else hl:SetColorTexture(1, 0.82, 0, 0.08) end
    r.icon = r:CreateTexture(nil, "ARTWORK"); r.icon:SetSize(18, 18); r.icon:SetPoint("LEFT", 8, 0)
    local function Text(x, w)
        local fs = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        fs:SetPoint("LEFT", x, 0); fs:SetWidth(w); fs:SetJustifyH("LEFT"); fs:SetWordWrap(false)
        return fs
    end
    r.item = Text(32, FINDER_HOLDER_X - 48)
    r.holder = Text(FINDER_HOLDER_X - 8, FINDER_BEST_X - FINDER_HOLDER_X - 10)
    r.best = Text(FINDER_BEST_X - 8, 240)
    r.more = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    r.more:SetPoint("RIGHT", -8, 0)
    if themed then TextColor(r.more, "Muted") end
    r:RegisterForClicks("LeftButtonUp")
    r:SetScript("OnEnter", FinderRowOnEnter)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)
    -- Shift-click: link the item in chat.
    r:SetScript("OnClick", function(self)
        if self.entry and IsModifiedClick("CHATLINK") and ChatEdit_InsertLink then ChatEdit_InsertLink(self.entry.link) end
    end)
    return r
end

local function RefreshFinder()
    local list = FinderEntries()
    local visible = math_max(1, math_floor((page:GetHeight() + FINDER_TOP - 40) / FINDER_ROW))
    if finderOffset > math_max(0, #list - visible) then finderOffset = math_max(0, #list - visible) end
    local bestW = math_max(160, page:GetWidth() - FINDER_BEST_X - 70)
    for i = 1, math_max(visible, #finderRows) do
        local e = list[finderOffset + i]
        if i <= visible and e then
            finderRows[i] = finderRows[i] or CreateFinderRow(page.finder, i)
            local r = finderRows[i]
            r.entry = e
            r.icon:SetTexture(select(5, GetItemInfoInstant(e.link)))
            r.item:SetText(e.link .. ((e.count > 1) and (" |cff888888x" .. e.count .. "|r") or ""))
            local h = ColoredName(e.holder) .. (e.me and (" |cff888888" .. L["(you)"] .. "|r") or "")
                .. " |cff888888(" .. WhereText(e.where) .. ")|r"
            if not e.me then h = h .. StaleNote(e.holder) end
            r.holder:SetText(h)
            local res = e.list[1]
            r.best:SetWidth(bestW)
            r.best:SetText(ColoredName(res.alt) .. StaleNote(res.alt) .. " |cff888888(" .. SpecLabel(res.alt.specs[res.spec]) .. ")|r "
                .. TierText(res) .. " " .. WhenText(res))
            r.more:SetText((#e.list > 1) and string_format(L["+%d more"], #e.list - 1) or "")
            r:Show()
        elseif finderRows[i] then
            finderRows[i].entry = nil
            finderRows[i]:Hide()
        end
    end
    page.finderPrev:SetEnabled(finderOffset > 0)
    page.finderNext:SetEnabled(finderOffset + visible < #list)
    page.finderPageText:SetText((#list > visible) and string_format(L["%d-%d of %d"], finderOffset + 1, math.min(#list, finderOffset + visible), #list) or "")
    page.finderEmpty:SetShown(#list == 0)
    return visible
end

-- Show the grid or the BoE Finder.
local function ApplyMode()
    local finder = DB.settings.FinderMode and true or false
    page.grid:SetShown(not finder)
    page.check:SetShown(not finder)
    page.checkName:SetShown(not finder)
    page.prev:SetShown(not finder)
    page.next:SetShown(not finder)
    page.pageText:SetShown(not finder)
    if finder then page.empty:Hide() end
    page.finder:SetShown(finder)
    page.sub:SetText(finder and L["Tradeable gear your characters hold, and who to send it to. Bags update when you log in on a character; bank and mail when you open them."]
        or L["Every character's gear, scored for its own spec. Log in on each alt once to add it."])
    page.modeBtn:SetText(finder and L["Gear grid"] or L["BoE Finder"])
    return finder
end

local function RefreshPage()
    if not page or not page:IsVisible() or not DB then return end
    local finder = ApplyMode()
    local list = SortedAlts()
    local copper, missing = 0, 0
    for _, entry in ipairs(list) do
        if entry.alt.money then copper = copper + entry.alt.money else missing = missing + 1 end
    end
    page.money.missing = missing
    page.money.text:SetText(ThemeHex("Accent", "|cffffd100") .. L["Gold on all characters"] .. ":|r  " .. MoneyText(copper))
    page.money:SetShown(#list > 0)
    if finder then RefreshFinder(); return end
    local visible = math_max(1, math_floor((page:GetWidth() - LABEL_W - 8) / COL_W))
    if firstCol > math_max(1, #list - visible + 1) then firstCol = math_max(1, #list - visible + 1) end

    local info = checkLink and ItemInfo(checkLink)
    page.checkIcon:SetTexture(checkLink and select(5, GetItemInfoInstant(checkLink)) or "Interface\\PaperDoll\\UI-Backpack-EmptySlot")
    page.checkName:SetText(checkLink and (select(1, GetItemInfo(checkLink)) and checkLink or L["loading..."]) or ("|cff888888" .. L["Drop or shift-click an item here"] .. "|r"))

    for i = 1, math_max(visible, #cols) do
        local entry = list[firstCol + i - 1]
        if i <= visible and entry then
            cols[i] = cols[i] or CreateColumn(page.grid, i)
            local judge = info and JudgeForAlt(entry.alt, checkLink, info, ShownSpec(entry.alt)) or nil
            FillColumn(cols[i], entry, judge)
        elseif cols[i] then
            cols[i].head:Hide()
            for _, c in ipairs(cols[i].cells) do c:Hide() end
        end
    end

    rowFrames.CHECK:SetShown(checkLink ~= nil)
    page.prev:SetEnabled(firstCol > 1)
    page.next:SetEnabled(firstCol + visible - 1 < #list)
    page.pageText:SetText(#list > visible and string_format(L["%d-%d of %d"], firstCol, math.min(#list, firstCol + visible - 1), #list) or "")
    page.empty:SetShown(#list == 0)
end
Roster.RefreshPage = RefreshPage

local function Checkbox(parent, label, key, anchor, x)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetSize(22, 22)
    cb:SetPoint("LEFT", anchor, x and "LEFT" or "RIGHT", x or 8, 0)
    cb.label = cb:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    cb.label:SetPoint("LEFT", cb, "RIGHT", 2, 1)
    cb.label:SetText(label)
    if Theme() then TextColor(cb.label, "Text") end
    cb:SetScript("OnShow", function(self) self:SetChecked(DB and DB.settings[key]) end)
    cb:SetScript("OnClick", function(self)
        DB.settings[key] = self:GetChecked() and true or false
        BumpRevision(); RefreshPage()
    end)
    return cb, cb.label
end

local function BuildPage(parent)
    page = CreateFrame("Frame", nil, parent)
    page:SetAllPoints()
    page:Hide()

    local title = page:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, Theme() and -9 or -14)
    title:SetText(L["Roster"])
    title:SetTextColor(1, 0.82, 0)
    Heading(title, "Gold", 470)

    local sub = page:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, Theme() and -9 or -4)
    sub:SetWidth(470); sub:SetJustifyH("LEFT"); TextColor(sub, "Muted", 0.7, 0.7, 0.7)
    sub:SetText(L["Every character's gear, scored for its own spec. Log in on each alt once to add it."])
    page.sub = sub

    -- Item check slot (top right)
    local check = CreateFrame("Button", nil, page)
    page.check = check
    check:SetSize(34, 34)
    check:SetPoint("TOPRIGHT", -16, -14)
    page.checkIcon = check:CreateTexture(nil, "ARTWORK"); page.checkIcon:SetAllPoints()
    local border = check:CreateTexture(nil, "OVERLAY"); border:SetAllPoints(); border:SetColorTexture(1, 0.82, 0, 0.15)
    local T = Theme()
    if T then  -- flat 1px accent frame instead of the gold tint
        border:SetColorTexture(0, 0, 0, 0)
        local a = T.Accent
        for _, p in ipairs({ { "TOPLEFT", "TOPRIGHT", true }, { "BOTTOMLEFT", "BOTTOMRIGHT", true }, { "TOPLEFT", "BOTTOMLEFT" }, { "TOPRIGHT", "BOTTOMRIGHT" } }) do
            local e = check:CreateTexture(nil, "OVERLAY"); e:SetColorTexture(a[1], a[2], a[3], 0.6)
            e:SetPoint(p[1]); e:SetPoint(p[2])
            if p[3] then e:SetHeight(1) else e:SetWidth(1) end
        end
    end
    check:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    local function TakeCursor()
        local kind, _, link = GetCursorInfo()
        if kind == "item" and link then ClearCursor(); SetCheckLink(link); return true end
    end
    check:SetScript("OnReceiveDrag", TakeCursor)
    check:SetScript("OnClick", function(_, button)
        if button == "RightButton" then SetCheckLink(nil) else TakeCursor() end
    end)
    check:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        if checkLink then
            ShowGridItemTooltip(checkLink)
            GameTooltip:AddLine(L["Right-click to clear."], 0.5, 0.5, 0.5)
        else
            GameTooltip:SetText(L["Check an item"])
            GameTooltip:AddLine(L["Drag an item here, or shift-click one in your bags, to see how much it upgrades each character."], 1, 1, 1, true)
        end
        GameTooltip:Show()
    end)
    check:SetScript("OnLeave", function() GameTooltip:Hide() end)

    page.checkName = page:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    page.checkName:SetPoint("RIGHT", check, "LEFT", -8, 0)
    page.checkName:SetJustifyH("RIGHT"); page.checkName:SetWidth(240); page.checkName:SetWordWrap(false)

    -- Options, on two rows so translated labels fit: tooltip options, then scope
    local row1 = page:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row1:SetPoint("TOPLEFT", 16, -74)
    row1:SetText("")
    local row2 = page:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row2:SetPoint("TOPLEFT", 16, -96)
    row2:SetText("")
    local _, l1 = Checkbox(page, L["Tooltip lines"], "ShowTooltip", row1, -4)
    local _, l2 = Checkbox(page, L["Tradeable (BoE) items only"], "BoEOnly", l1)
    local _, l3 = Checkbox(page, L["This realm and faction only"], "SameRealm", row2, -4)
    local _, l4 = Checkbox(page, L["Include higher-level items"], "ShowFuture", l3)
    Checkbox(page, L["Grey out untrained weapons"], "MarkUntrained", l4)

    local topN = CreateFrame("Button", nil, page, "UIPanelButtonTemplate")
    topN:SetSize(130, 20)
    topN:SetPoint("LEFT", l2, "RIGHT", 16, 0)
    local function TopNText() topN:SetText(string_format(L["Tooltip: top %d"], DB.settings.MaxLines or DEFAULTS.MaxLines)) end
    topN:SetScript("OnShow", TopNText)
    topN:SetScript("OnClick", function()
        local cur, nextVal = DB.settings.MaxLines or DEFAULTS.MaxLines, MAX_LINE_CHOICES[1]
        for i, v in ipairs(MAX_LINE_CHOICES) do
            if v == cur then nextVal = MAX_LINE_CHOICES[i % #MAX_LINE_CHOICES + 1]; break end
        end
        DB.settings.MaxLines = nextVal
        TopNText()
    end)
    topN:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText(L["Alts per tooltip"])
        GameTooltip:AddLine(L["How many characters to list on an item's tooltip, biggest upgrades first. Click to change."], 1, 1, 1, true)
        GameTooltip:Show()
    end)
    topN:SetScript("OnLeave", function() GameTooltip:Hide() end)

    -- Grid
    page.grid = CreateFrame("Frame", nil, page)
    page.grid:SetAllPoints()

    local function RowLabel(r, text)
        local f = CreateFrame("Frame", nil, page.grid)
        f:SetPoint("TOPLEFT", 8, GRID_TOP - HEAD_H - 4 - (r - 1) * ROW_H)
        f:SetPoint("RIGHT", page, "RIGHT", -8, 0)
        f:SetHeight(ROW_H - 2)
        local shade = f:CreateTexture(nil, "BACKGROUND", nil, -1)
        if T then  -- faint 1px separator under the row
            shade:SetHeight(1); shade:SetPoint("BOTTOMLEFT", 0, -1); shade:SetPoint("BOTTOMRIGHT", 0, -1); shade:SetColorTexture(1, 1, 1, 0.05)
        else shade:SetAllPoints(); shade:SetColorTexture(1, 1, 1, (r % 2 == 0) and 0.03 or 0) end
        local fs = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        fs:SetPoint("LEFT", 4, 0); fs:SetWidth(LABEL_W - 12); fs:SetJustifyH("LEFT"); fs:SetWordWrap(false)
        fs:SetText(text)
        if T then TextColor(fs, "Text") end
        return f
    end
    for r, slotId in ipairs(GEAR_SLOTS) do RowLabel(r, SLOT_LABELS[slotId] or tostring(slotId)) end
    local base = #GEAR_SLOTS
    rowFrames.TOTAL = RowLabel(base + 1, L["Total"])
    rowFrames.CHECK = RowLabel(base + 2, L["This item"])
    rowFrames.UPDATED = RowLabel(base + 3, L["Updated"])
    rowFrames.MONEY = RowLabel(base + 4, L["Gold"])

    -- Gold of every character in the grid, added up (top right, under the check slot)
    page.money = CreateFrame("Frame", nil, page)
    page.money:SetSize(300, 16)
    page.money:SetPoint("TOPRIGHT", -16, -60)
    page.money:EnableMouse(true)
    page.money.text = page.money:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    page.money.text:SetPoint("RIGHT"); page.money.text:SetJustifyH("RIGHT")
    page.money:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:SetText(L["Gold on all characters"])
        GameTooltip:AddLine(L["The gold each character in the grid had when you last played it, added up."], 1, 1, 1, true)
        if (self.missing or 0) > 0 then
            GameTooltip:AddLine(string_format(L["Not counted yet: %d (log in on them once)."], self.missing), 1, 0.53, 0, true)
        end
        GameTooltip:Show()
    end)
    page.money:SetScript("OnLeave", function() GameTooltip:Hide() end)

    -- Paging
    page.prev = CreateFrame("Button", nil, page, "UIPanelButtonTemplate")
    page.prev:SetSize(24, 20); page.prev:SetText("<")
    page.prev:SetPoint("TOPLEFT", 16, GRID_TOP - 10)
    page.prev:SetScript("OnClick", function() firstCol = math_max(1, firstCol - 1); RefreshPage() end)
    page.next = CreateFrame("Button", nil, page, "UIPanelButtonTemplate")
    page.next:SetSize(24, 20); page.next:SetText(">")
    page.next:SetPoint("LEFT", page.prev, "RIGHT", 4, 0)
    page.next:SetScript("OnClick", function() firstCol = firstCol + 1; RefreshPage() end)
    page.pageText = page:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    page.pageText:SetPoint("TOPLEFT", page.prev, "BOTTOMLEFT", 0, -2)

    page.empty = page:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    page.empty:SetPoint("CENTER")
    page.empty:SetText(L["No characters saved yet."])
    if T then TextColor(page.pageText, "Muted"); TextColor(page.empty, "Muted") end

    -- BoE Finder view and the button that switches to it
    page.modeBtn = CreateFrame("Button", nil, page, "UIPanelButtonTemplate")
    page.modeBtn:SetSize(130, 22)
    page.modeBtn:SetPoint("TOPRIGHT", -16, -90)
    page.modeBtn:SetScript("OnClick", function()
        DB.settings.FinderMode = not DB.settings.FinderMode
        finderOffset = 0
        GameTooltip:Hide()
        RefreshPage()
    end)
    page.modeBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        if DB.settings.FinderMode then
            GameTooltip:SetText(L["Gear grid"])
            GameTooltip:AddLine(L["Back to every character's gear scores."], 1, 1, 1, true)
        else
            GameTooltip:SetText(L["BoE Finder"])
            GameTooltip:AddLine(L["Tradeable items your characters hold that would upgrade another of your characters on the same realm and faction, biggest upgrade first."], 1, 1, 1, true)
        end
        GameTooltip:Show()
    end)
    page.modeBtn:SetScript("OnLeave", function() GameTooltip:Hide() end)

    page.finder = CreateFrame("Frame", nil, page)
    page.finder:SetAllPoints()
    page.finder:Hide()
    local function Header(x, text)
        local fs = page.finder:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        fs:SetPoint("TOPLEFT", x, GRID_TOP - 10)
        fs:SetText(text)
        Heading(fs, "Gold")
    end
    Header(40, L["Item"])
    Header(FINDER_HOLDER_X, L["Held by"])
    Header(FINDER_BEST_X, L["Best for"])
    if T then  -- one accent line under the column titles
        local line = page.finder:CreateTexture(nil, "ARTWORK"); line:SetHeight(1)
        line:SetPoint("TOPLEFT", 8, FINDER_TOP + 4); line:SetPoint("RIGHT", page.finder, "RIGHT", -8, 0)
        line:SetColorTexture(T.Accent[1], T.Accent[2], T.Accent[3], 0.5)
    end
    page.finderPrev = CreateFrame("Button", nil, page.finder, "UIPanelButtonTemplate")
    page.finderPrev:SetSize(24, 20); page.finderPrev:SetText("<")
    page.finderPrev:SetPoint("BOTTOMLEFT", 16, 12)
    page.finderNext = CreateFrame("Button", nil, page.finder, "UIPanelButtonTemplate")
    page.finderNext:SetSize(24, 20); page.finderNext:SetText(">")
    page.finderNext:SetPoint("LEFT", page.finderPrev, "RIGHT", 4, 0)
    page.finderPageText = page.finder:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    page.finderPageText:SetPoint("LEFT", page.finderNext, "RIGHT", 8, 0)
    local function FinderPage(dir)
        local per = math_max(1, math_floor((page:GetHeight() + FINDER_TOP - 40) / FINDER_ROW))
        finderOffset = math_max(0, finderOffset + dir * per)
        RefreshPage()
    end
    page.finderPrev:SetScript("OnClick", function() FinderPage(-1) end)
    page.finderNext:SetScript("OnClick", function() FinderPage(1) end)
    page.finderEmpty = page.finder:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    page.finderEmpty:SetPoint("CENTER")
    page.finderEmpty:SetWidth(460)
    page.finderEmpty:SetText(L["None of the tradeable gear your characters hold upgrades another of your characters."])
    if T then TextColor(page.finderPageText, "Muted"); TextColor(page.finderEmpty, "Muted") end

    page:EnableMouseWheel(true)
    page:SetScript("OnMouseWheel", function(_, delta)
        if DB.settings.FinderMode then
            finderOffset = math_max(0, finderOffset - delta * 3)
        else
            firstCol = math_max(1, firstCol - delta)
        end
        RefreshPage()
    end)
    page:SetScript("OnShow", function()
        -- Refresh this character first, so manual spec changes show up.
        pcall(TakeSnapshot)
        RefreshPage()
    end)

    MSC.ViewRoster = page
    MSC.UpdateRosterView = RefreshPage
end

local tabId
if MSC and MSC.RegisterPluginTab then
    tabId = MSC.RegisterPluginTab(L["Roster"], "Interface\\Icons\\Spell_Holy_PrayerOfFortitude", BuildPage, "ViewRoster", "UpdateRosterView")
end

-- Shift-click an item anywhere while the page is open: check it.
if HandleModifiedItemClick then
    hooksecurefunc("HandleModifiedItemClick", function(link)
        if page and page:IsVisible() and IsShiftKeyDown() and type(link) == "string" and string_find(link, "item:", 1, true) then
            if IsEquippableItem(link) then SetCheckLink(link) end
        end
    end)
end

-- =========================================================================
-- 8. MAIL SENT TO YOUR OWN CHARACTERS
-- Attachments are read when SendMail is called and committed once the send
-- succeeds (MAIL_FAILED drops them). Only recipients already in the Roster
-- are tracked; the entry lasts until that character opens its mailbox.
-- =========================================================================
local pendingMail

local function RecipientKey(name)
    if type(name) ~= "string" or name == "" then return nil end
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    local n, r = string_match(name, "^([^%-]+)%-(.+)$")
    n = string.lower(n or name)
    r = r and string.lower(r:gsub("%s", "")) or nil
    -- No realm typed: same realm as me, by realm ID (a "Local" saved realm still matches, 2026-12-13).
    local me = PlayerKey()
    local mine = { realm = MyRealm() }
    for key, alt in pairs(DB.chars) do
        if string.lower(alt.name or "") == n then
            if r then
                if string.lower((alt.realm or ""):gsub("%s", "")) == r then return key end
            elseif SameRealm(key, alt, me, mine) then
                return key
            end
        end
    end
    return nil
end

if SendMail and GetSendMailItemLink then
    hooksecurefunc("SendMail", function(recipient)
        pendingMail = nil
        if not DB then return end
        local key = RecipientKey(recipient)
        if not key or key == PlayerKey() then return end
        local links = {}
        for i = 1, (ATTACHMENTS_MAX_SEND or 12) do
            local link = GetSendMailItemLink(i)
            if link and IsEquippableItem(link) then links[#links + 1] = link end
        end
        if #links > 0 then pendingMail = { key = key, links = links } end
    end)
end

local function CommitMail()
    if not (pendingMail and DB) then return end
    local list = DB.mailed[pendingMail.key] or {}
    for _, link in ipairs(pendingMail.links) do list[#list + 1] = { link = link, sent = time() } end
    DB.mailed[pendingMail.key] = list
    pendingMail = nil
    BumpRevision()
    if Roster.RefreshPage then Roster.RefreshPage() end
end

-- =========================================================================
-- 9. PUBLIC API (v1, Roster 1.3.0)
-- Other addons judge items for your saved characters with Roster's own
-- numbers: the same method and data as the alt lines on item tooltips (set
-- bonuses, hit and expertise caps, better items in bags, bank and mail).
-- Documentation: SGJ_Roster_API_Info.md in this folder. Like the core API
-- (SharpiesGearJudgeAPI), nothing here throws: failures return nil and a
-- reason string.
-- =========================================================================
local RAPI = { version = 1 }
_G.SharpiesGearJudgeRosterAPI = RAPI
if MSC then MSC.RosterAPI = RAPI end

local apiCallbacks = { ROSTER_CHANGED = {} }
local apiFirePending = false
Roster.OnRevision = function()
    if apiFirePending or not next(apiCallbacks.ROSTER_CHANGED) then return end
    apiFirePending = true
    C_Timer.After(0, function()
        apiFirePending = false
        for fn in pairs(apiCallbacks.ROSTER_CHANGED) do pcall(fn) end
    end)
end

-- ScoreItemFor results: key|spec|against|link -> result or { reason }. Valid while the
-- snapshots (Roster.rev) and the core's scoring (MSC.ScoringRevision) are unchanged.
local apiCache, apiCacheSize, apiCacheRev, apiCacheMsc = {}, 0, -1, -1
local API_CACHE_MAX = 2000
local API_TWIN = { [11] = 12, [12] = 11, [13] = 14, [14] = 13, [16] = 17, [17] = 16 }

local function ApiCopy(t)
    local out = {}
    for k, v in pairs(t) do
        if type(v) == "table" then local c = {}; for k2, v2 in pairs(v) do c[k2] = v2 end; out[k] = c else out[k] = v end
    end
    return out
end

function RAPI.GetVersion()
    return RAPI.version, (GetMeta and GetMeta(ADDON_NAME, "Version")) or "?"
end

-- True once the core API is ready and the saved characters are loaded.
function RAPI.IsReady()
    local core = MSC and MSC.API
    return DB ~= nil and DB.chars ~= nil and core ~= nil and core.IsReady() == true
end

local function ApiSpecName(alt, spec)
    local sd = alt.specs and alt.specs[spec]
    return sd and (sd.pretty or PrettyName(sd.spec or spec)) or nil
end

local function ApiSpecList(alt)
    local out = {}
    for spec in pairs(alt.specs or {}) do out[#out + 1] = { spec = spec, specName = ApiSpecName(alt, spec) } end
    table_sort(out, function(a, b)
        if (a.spec == alt.active) ~= (b.spec == alt.active) then return a.spec == alt.active end
        return a.spec < b.spec
    end)
    return out
end

local function CanJudge(alt, spec)
    local sd = alt and alt.specs and alt.specs[spec or alt.active or ""]
    return sd ~= nil and type(sd.weights) == "table" and next(sd.weights) ~= nil
        and type(sd.slots) == "table" and next(sd.slots) ~= nil
end

-- opts: { sameFaction = true, sameRealm = false, includePlayer = false }
function RAPI.GetCharacters(opts)
    if not (DB and DB.chars) then return {} end
    opts = opts or {}
    local me = PlayerKey()
    local myFaction = UnitFactionGroup("player")
    local out = {}
    for key, alt in pairs(DB.chars) do
        local keep = type(alt) == "table" and (opts.includePlayer or key ~= me)
        if keep and opts.sameFaction ~= false and alt.faction ~= myFaction then keep = false end
        if keep and opts.sameRealm and not SameRealm(key, alt, me, { realm = MyRealm() }) then keep = false end
        if keep then
            out[#out + 1] = {
                key = key, name = alt.name, realm = alt.realm, faction = alt.faction, class = alt.class,
                level = alt.level, spec = alt.active, specName = alt.active and ApiSpecName(alt, alt.active) or nil,
                specs = ApiSpecList(alt), updated = alt.updated, isPlayer = key == me,
                needsLogin = (key ~= me and OldWeights(alt)) and true or false, canJudge = CanJudge(alt),
            }
        end
    end
    table_sort(out, function(a, b) return (a.name or "") < (b.name or "") end)
    return out
end

local function ApiScore(key, link, spec, against)
    local alt = DB.chars[key]
    if type(alt) ~= "table" then return nil, "UNKNOWN_CHARACTER" end
    spec = spec or alt.active
    if not spec or not CanJudge(alt, spec) then return nil, "NO_COMPARISON" end
    local sd = alt.specs[spec]
    local info = ItemInfo(link)
    if not info then
        local id = GetItemInfoInstant(link)
        if id and C_Item and C_Item.RequestLoadItemDataByID then pcall(C_Item.RequestLoadItemDataByID, id) end
        return nil, "NOT_CACHED"
    end
    local loc = info.equipLoc
    if not loc or loc == "" or loc == "INVTYPE_NON_EQUIP" or loc == "INVTYPE_BAG" then return nil, "NOT_EQUIPPABLE" end
    if not AltCanUse(alt, link, info) then return nil, "NOT_USABLE" end
    if RelicBlocked(alt, link) then return nil, "NOT_SUPPORTED" end
    local d, slotId, eqD, bar, gained, broken, raw = SpecDelta(alt, spec, sd, link, loc, info.reqLevel)
    if not slotId then
        -- no slot for it in this setup (a shield tank's two-hander, an off hand beside a two-hander), or none at all
        local mapped = MSC.SlotMap and MSC.SlotMap[loc]
        return nil, (mapped and mapped ~= 4) and "NOT_USABLE" or "NOT_EQUIPPABLE"
    end
    if against == "equipped" then d, bar = eqD, nil end
    local slots = sd.slots
    local worn = slots[slotId] and slots[slotId].link or nil
    local twin = API_TWIN[slotId]
    local equipped = worn == link or (twin ~= nil and slots[twin] ~= nil and slots[twin].link == link)
    local total = sd.total or 0
    local eps = MSC.VERDICT_EPS or 0.01
    local r = {
        itemLink = link, itemID = (GetItemInfoInstant(link)), characterKey = key,
        spec = spec, specName = ApiSpecName(alt, spec),
        slot = slotId, equippedLink = worn, equipped = equipped and true or false,
        itemScore = raw, characterScore = total,
        upgrade = d, upgradeEquipped = eqD,
        setGain = gained, setBreak = broken,
        stashedBy = (bar and (d or 0) <= eps and (eqD or 0) > eps) and { link = bar.link, where = bar.where or "bags" } or nil,
        atLevel = ((info.reqLevel or 0) > (alt.level or 0)) and info.reqLevel or nil,
        needsLogin = OldWeights(alt) and true or false,
    }
    if r.equipped then r.upgrade, r.upgradeEquipped, r.stashedBy = 0, 0, nil end
    if total > 0 then
        r.upgradePct = r.upgrade and (r.upgrade / total * 100) or nil
        r.upgradePctEquipped = r.upgradeEquipped and (r.upgradeEquipped / total * 100) or nil
    end
    return r
end

-- key: a GUID from GetCharacters. opts: { spec = a key from that character's specs (default: its active spec),
-- against = "owned" (default: worn gear plus bags, bank and mail, as the tooltip lines) or "equipped" }.
-- The logged-in character is judged live by the core's ScoreItem (worn gear; opts are not used).
function RAPI.ScoreItemFor(key, link, opts)
    if not RAPI.IsReady() then return nil, "NOT_READY" end
    if type(key) ~= "string" then return nil, "UNKNOWN_CHARACTER" end
    if type(link) ~= "string" or not string_match(link, "item:%-?%d+") then return nil, "BAD_LINK" end
    if key == PlayerKey() then
        local r, why = MSC.API.ScoreItem(link)
        if not r then return nil, why end
        r.characterKey, r.upgradeEquipped, r.upgradePctEquipped, r.needsLogin = key, r.upgrade, r.upgradePct, false
        return r
    end
    opts = type(opts) == "table" and opts or {}
    local against = (opts.against == "equipped") and "equipped" or "owned"
    local mscRev = MSC.ScoringRevision or 0
    if apiCacheRev ~= Roster.rev or apiCacheMsc ~= mscRev then
        wipe(apiCache); apiCacheSize, apiCacheRev, apiCacheMsc = 0, Roster.rev, mscRev
    end
    local ck = key .. "|" .. tostring(opts.spec or "") .. "|" .. against .. "|" .. link
    local hit = apiCache[ck]
    if hit then
        if hit.reason then return nil, hit.reason end
        return ApiCopy(hit)
    end
    Roster.missing = false
    local ok, r, why = pcall(ApiScore, key, link, opts.spec, against)
    if not ok then
        if MSC.Debug then print("|cff00ccffSGJ Roster|r API error:", r) end
        return nil, "ERROR"
    end
    -- item data still loading somewhere in the compare (a mailed item, the tooltip) is not cached: asked again later
    local final = not Roster.missing and (r ~= nil or why == "UNKNOWN_CHARACTER" or why == "NO_COMPARISON"
        or why == "NOT_EQUIPPABLE" or why == "NOT_USABLE" or why == "NOT_SUPPORTED")
    if final then
        if apiCacheSize >= API_CACHE_MAX then wipe(apiCache); apiCacheSize = 0 end
        apiCache[ck] = r and ApiCopy(r) or { reason = why }
        apiCacheSize = apiCacheSize + 1
    end
    if r then return r end
    return nil, why
end

-- RegisterCallback("ROSTER_CHANGED", fn): fn() once a frame at most when a character's snapshot is saved or
-- Roster's data changes otherwise (mail sent to an alt, a realm name fixed). Listen to the core's SCORES_CHANGED too.
function RAPI.RegisterCallback(event, fn)
    if apiCallbacks[event] and type(fn) == "function" then apiCallbacks[event][fn] = true return true end
    return false
end
function RAPI.UnregisterCallback(event, fn)
    if apiCallbacks[event] then apiCallbacks[event][fn] = nil end
end

-- =========================================================================
-- 10. SLASH COMMAND & EVENTS
-- =========================================================================
SLASH_SGJROSTER1 = "/roster"
SLASH_SGJROSTER2 = "/sgjroster"
SlashCmdList["SGJROSTER"] = function()
    if MSC and MSC.OpenMainWindow and tabId then MSC.OpenMainWindow(tabId) end
end

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_ENTERING_WORLD")
ev:RegisterEvent("PLAYER_EQUIPMENT_CHANGED")
ev:RegisterEvent("PLAYER_LEVEL_UP")
ev:RegisterEvent("GET_ITEM_INFO_RECEIVED")
ev:RegisterEvent("BAG_UPDATE_DELAYED")
ev:RegisterEvent("BANKFRAME_OPENED")
ev:RegisterEvent("MAIL_SHOW")
ev:RegisterEvent("MAIL_CLOSED")
ev:RegisterEvent("MAIL_INBOX_UPDATE")
ev:RegisterEvent("MAIL_SEND_SUCCESS")
ev:RegisterEvent("MAIL_FAILED")
ev:RegisterEvent("BANKFRAME_CLOSED")
ev:RegisterEvent("PLAYERBANKSLOTS_CHANGED")
ev:RegisterEvent("PLAYER_MONEY")
for _, e in ipairs({ "PLAYER_TALENT_UPDATE", "CHARACTER_POINTS_CHANGED", "ACTIVE_TALENT_GROUP_CHANGED", "TRAIT_CONFIG_UPDATED" }) do
    pcall(ev.RegisterEvent, ev, e)
end

ev:SetScript("OnEvent", function(self, event, arg1)
    if event == "ADDON_LOADED" then
        if arg1 ~= ADDON_NAME then return end
        if type(SGJ_RosterDB) ~= "table" then SGJ_RosterDB = {} end
        DB = SGJ_RosterDB
        if type(DB.chars) ~= "table" then DB.chars = {} end
        -- Entries from before GUID keys ("Name-Realm") are dropped: on WoW Forever several
        -- characters shared one first-name key. Each character is re-added at its next login.
        for _, t in ipairs({ DB.chars, type(DB.mailed) == "table" and DB.mailed or {}, type(DB.tooltipOff) == "table" and DB.tooltipOff or {} }) do
            for k in pairs(t) do
                if type(k) ~= "string" or not k:find("^Player%-") then t[k] = nil end
            end
        end
        if type(DB.settings) ~= "table" then DB.settings = {} end
        if type(DB.tooltipOff) ~= "table" then DB.tooltipOff = {} end
        if type(DB.mailed) ~= "table" then DB.mailed = {} end
        for k, v in pairs(DEFAULTS) do
            if DB.settings[k] == nil then DB.settings[k] = v end
        end
        self:UnregisterEvent("ADDON_LOADED")
    elseif not DB then
        return
    elseif event == "GET_ITEM_INFO_RECEIVED" then
        -- The checked item (or an alt's gear icon) just loaded.
        if page and page:IsVisible() and not Roster.refreshQueued then
            Roster.refreshQueued = true
            C_Timer.After(0.3, function() Roster.refreshQueued = false; RefreshPage() end)
        end
    elseif event == "PLAYER_MONEY" then
        -- Only the amount changes: no full snapshot (the next one saves it too).
        local me = DB.chars[PlayerKey()]
        if me then
            me.money = GetMoney()
            if page and page:IsVisible() and not Roster.refreshQueued then
                Roster.refreshQueued = true
                C_Timer.After(0.3, function() Roster.refreshQueued = false; RefreshPage() end)
            end
        end
    elseif event == "PLAYER_ENTERING_WORLD" then
        RequestSnapshot(6)     -- talents and the core's weights settle after login
    elseif event == "PLAYER_EQUIPMENT_CHANGED" then
        RequestSnapshot(2)
    elseif event == "MAIL_SEND_SUCCESS" then
        CommitMail()
    elseif event == "MAIL_FAILED" then
        pendingMail = nil
    elseif event == "MAIL_SHOW" then
        Roster.mailOpen, Roster.inboxLoaded = true, false
    elseif event == "MAIL_INBOX_UPDATE" then
        if Roster.mailOpen then
            Roster.inboxLoaded = true
            RequestSnapshot(1)
        end
    elseif event == "MAIL_CLOSED" then
        -- Same as the bank: one last read while the inbox is still loaded.
        if Roster.mailOpen and not InCombatLockdown() then pcall(TakeSnapshot) end
        Roster.mailOpen, Roster.inboxLoaded = false, false
    elseif event == "BANKFRAME_OPENED" then
        Roster.bankOpen = true
        RequestSnapshot(1)
    elseif event == "BANKFRAME_CLOSED" then
        -- Save once more while the bank is still readable (catches deposits made
        -- just before closing); later snapshots keep this bank list.
        if Roster.bankOpen and not InCombatLockdown() then pcall(TakeSnapshot) end
        Roster.bankOpen = false
    elseif event == "BAG_UPDATE_DELAYED" or event == "PLAYERBANKSLOTS_CHANGED" then
        RequestSnapshot(3)
    elseif event == "ACTIVE_TALENT_GROUP_CHANGED" then
        -- After a gear-set swap and the core saving the new spec's gear (about 5 s).
        RequestSnapshot(7)
    else
        RequestSnapshot(3)
    end
end)
