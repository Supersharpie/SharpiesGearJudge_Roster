# Sharpie's Gear Judge - Roster API

Ask Roster **how much an item would upgrade one of your saved characters**: the same numbers as Roster's alt lines on
item tooltips. They include set bonuses gained or broken, hit and expertise caps, and better items the character already
has in its bags, bank or mail.

> Roster 1.3.0 and later, API version 1. Needs Sharpie's Gear Judge (core). For the logged-in character alone, the core
> API (`SharpiesGearJudgeAPI`, see SGJ_API_Info.md in the core folder) is all you need.

---

## 1. Setup

```
## OptionalDeps: SharpiesGearJudge, SharpiesGearJudge_Roster
```

```lua
local Roster = _G.SharpiesGearJudgeRosterAPI   -- nil without Roster 1.3.0+
if Roster and Roster.IsReady() then ... end
```

`IsReady()` is true shortly after login, once the core can score and Roster's saved characters are loaded. Everything
else in Roster and the core is internal and can change in any release. Nothing in this API throws: failures return
`nil` plus a reason.

---

## 2. Your characters

```lua
for _, c in ipairs(Roster.GetCharacters({ sameRealm = true })) do
    print(c.name, c.level, c.class, c.specName, c.needsLogin and "(needs login)" or "")
end
```

Options (all optional):

| Option | Default | Meaning |
|---|---|---|
| `sameFaction` | `true` | Only characters of the logged-in character's faction. |
| `sameRealm` | `false` | Only characters on this realm, matched by the realm ID in each GUID, so characters saved while the game gave no realm name still match. |
| `includePlayer` | `false` | Also list the logged-in character. |

Each entry:

| Field | Meaning |
|---|---|
| `key` | The character's GUID: pass it to `ScoreItemFor`. |
| `name`, `realm`, `faction`, `class`, `level` | As saved at its last login (`class` is the file name, e.g. `"WARRIOR"`). |
| `spec`, `specName` | The active spec it is judged by, e.g. `"Leveling_11_20"`, `"Retribution: Solo Leveling"`. |
| `specs` | Every saved spec, active first: `{ spec, specName }` (Dual Specialization adds a second). |
| `updated` | When it was saved (`time()`). |
| `isPlayer` | The logged-in character. |
| `needsLogin` | Saved with another Gear Judge version: its weights may be out of date until it logs in once. |
| `canJudge` | It has saved weights and worn gear. Without them, `ScoreItemFor` returns `NO_COMPARISON`. |

Snapshots are taken when a character logs in, levels, changes talents or gear, and visits its bank or mailbox. The
numbers are as fresh as that.

---

## 3. Score an item for a character

```lua
local r, why = Roster.ScoreItemFor(c.key, itemLink)
if r then
    print(string.format("%s: %+.1f%%", c.name, r.upgradePct or 0))
end
```

Options (all optional), as a third argument:

| Option | Default | Meaning |
|---|---|---|
| `spec` | the active spec | Any `spec` from the character's `specs`. |
| `against` | `"owned"` | `"owned"`: worn gear, plus bag, bank and mail items the character can wear by the time it can wear this one, as the tooltip lines. `"equipped"`: worn gear only. |

What you get back (the same field names as the core's `ScoreItem` where they mean the same):

| Field | Meaning |
|---|---|
| `upgradePct` | How much better the whole character gets, in % of its gear score. **Negative = downgrade.** `nil` when the character's score is 0. |
| `upgrade` | The same in points. |
| `upgradePctEquipped`, `upgradeEquipped` | Against worn gear only, whatever `against` says. |
| `itemScore` | The item's own score in that slot, weapon bonus included. |
| `characterScore` | The character's gear score. |
| `slot`, `equippedLink` | The slot compared and the item worn there (nil when empty). |
| `equipped` | This exact item is worn: upgrade 0. |
| `setGain`, `setBreak` | The set size it completes or breaks (e.g. `3`), or nil. |
| `stashedBy` | `{ link, where }` (`where` = `"bags"`, `"bank"` or `"mail"`): it beats the worn item, but the character already owns something better. |
| `atLevel` | The item's required level when it is above the character's level. |
| `spec`, `specName`, `characterKey`, `itemLink`, `itemID` | What was judged. |
| `needsLogin` | As in `GetCharacters`. |

For the logged-in character's own key the core's live `ScoreItem` answers. It uses the gear worn now, so the options are
not used, and `upgradeEquipped` equals `upgrade`.

**If it can't score**, you get `nil` plus a reason:

| Reason | What to do |
|---|---|
| `NOT_READY` | Ask again after login. |
| `BAD_LINK` | Pass an item link or item string. |
| `NOT_CACHED` | The client is loading the item: ask again on `GET_ITEM_INFO_RECEIVED` or a moment later. |
| `NOT_EQUIPPABLE` | Not gear. |
| `NOT_USABLE` | This character can't use it (armour type, weapon skill, class, or no slot for it in its setup, such as a two-hander for a shield tank). |
| `UNKNOWN_CHARACTER` | No saved character with that key. |
| `NO_COMPARISON` | The character has no saved weights or worn gear for that spec. |
| `NOT_SUPPORTED` | Another class's relic on a Gear Judge too old to score it. |
| `ERROR` | A bug: please report it. |

Results are cached until a snapshot or Gear Judge's scoring changes, so asking for the same item again is cheap.

---

## 4. Knowing when to ask again

```lua
Roster.RegisterCallback("ROSTER_CHANGED", function() --[[ drop your cached results ]] end)
SGJ.RegisterCallback("SCORES_CHANGED", function() --[[ the same ]] end)   -- the core API
```

`ROSTER_CHANGED` fires at most once a frame when a snapshot is saved or Roster's data changes otherwise (an item mailed
to a character, a realm name fixed). Gear Judge's own `SCORES_CHANGED` matters too: settings and scoring changes move
every character's numbers. `UnregisterCallback(event, fn)` removes a callback.

---

## 5. Limits

Shared with Roster's own tooltip lines:
- A character is judged as it was at its last snapshot.
- A few rules come from the logged-in character: one ranged weapon damage rule for Warriors and Rogues follows the
  logged-in class, and some relic effects for a character of your own class use your live stats.
