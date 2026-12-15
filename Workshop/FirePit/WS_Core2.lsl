#define SCRIPT_NAME    "WS_Core2"
#define SCRIPT_VERSION "v0.3.3"
#include "nexus_header"

// WS_Core (firepit) — firepit coordinator. COPY of Classic/WS_Core modified for a heat station.
// Keeps the whole socle: reservation lock + HUD provisioning + bind + heartbeat (so Common/WS_Stock
// works UNCHANGED for the fuel basket). Strips the product path (forge/collect/held, WS_Take/WS_Output).
// Adds the fire model: an ENERGY RESERVE topped up by stoking, draining over real time at the current
// combustibility, and exposed to a neighbouring cauldron as a fab.thermal band over NX_LINK (pull).
//
// Fire model (design: claude/feu-energie-et-canal-objets.md, option A, allégé):
//   state:reserve   abstract energy on hand (as of state:stoke_ts)
//   state:comb      current combustibility (0..10); drain rate AND heat band source
//   state:stoke_ts  unix time of the last stoke (reserve rebase point)
//   reserveNow() = reserve - comb * minutes_since_stoke   (computed, nothing ticks)
//   stoke: reserve += Σ org.energy of the basket ; comb = energy-weighted blend ; consume basket (no OUT)
//   heat exposed = reserveNow()>0 ? map(comb) : cold     (map hardcoded, tune to compiled zones)
//
// Wire (worn HUD, NX_HUD):  provisioning/bind as Classic, plus
//   wornHUD -> fire : NX|STOKE|<session>|<snapshotEsc>   (fuel basket snapshot; same shape as a TAKE)
//   wornHUD -> fire : NX|DAMP|<session>|OFF|LOW|MED|OPEN  (draft: caps the effective combustibility)
//   wornHUD -> fire : NX|KILL|<session>                 (extinguish: reserve + comb -> 0)
//   wornHUD -> fire : NX|FIRE?|<nonce>                  (poll: is the fire lit, and at what heat band?)
//   fire -> wornHUD : NX|FIRE|<nonce>|<lit 0/1>|<thermalBand>   (reply; drives the HUD fire animation PLAY/REST)
// Wire (cauldron, NX_LINK, proximity):
//   cauldron -> fire : NX|HEAT?|<nonce>
//   fire -> cauldron : NX|HEAT|<nonce>|<thermalBand>

integer NX_HUD  = -918282;             // bench <-> worn HUD
integer NX_LINK = -918284;             // object <-> object (cauldron asks the fire for heat)
integer WS_OPR  = 970110;              // link_message from WS_Boot: "OPR|<ver>"
integer STOCK_RELEASE_REQ = 918250;    // -> WS_Stock: release (return) the reserved basket
integer STOCK_COMMIT_REQ  = 918251;    // -> WS_Stock: commit (consume) the basket, no OUT (fuel burnt)
integer WS_SEAT           = 918253;    // <- WS_Pose (AVsitter): "sit"/"stand"/"genre"
float   HEARTBEAT = 5.0;               // seconds between holder-HUD pings while locked
integer MISS_MAX  = 3;                 // consecutive unanswered pings before the fire frees the lock
float   COOL_TICK = 30.0;              // cosmetic redraw cadence while free and still burning
integer NOTOK = -999999;

// --- fire tunables (loaded from ws:cfg:<genre>:*, with defaults) ---
integer gBurnScale = 60;               // seconds of burn per 1 energy drained at combustibility 1
integer gTm0 = 8;                      // combToThermal: smolder band -> fab.thermal intensity
integer gTm1 = 13;                     // steady band
integer gTm2 = 20;                     // fierce band

// --- draft / damper: caps the EFFECTIVE combustibility (heat AND burn-rate together). 4 settings. ---
integer DAMP_OFF = 0; integer DAMP_LOW = 2; integer DAMP_MED = 5; integer DAMP_OPEN = 10;
integer DAMP_DEFAULT = 2;              // Low — gentle ignition (the fire opens at low)

// LSD (shared linkset): state:lock, state:lockname, state:session (bind/stoke ticket), state:phase.
//   Fire state: state:reserve, state:comb, state:stoke_ts  (persist; NOT touched by freeLock — the fire
//   keeps burning whether or not anyone is bound).
// Bench config (WS_Boot): ws:genre (= "fire"), ws:cfg:<genre>:SingleIngredient / AllowKeep.

integer gReady;
string  gHudInv; string gModel; string gVersion;
integer gBound; integer gMisses; integer gPingAck; integer gGiven;

integer gDlgChan;
key     gDlgAv = NULL_KEY;
string  gDlgKind;                      // "force" | "locker"

integer ready(){ return gReady || llLinksetDataRead("ws:worldver") != ""; }
integer inRegion(key k){ return llListFindList(llGetAgentList(AGENT_LIST_REGION, []), [k]) != -1; }

string phase(){ return llLinksetDataRead("state:phase"); }
setPhase(string p){ llLinksetDataWrite("state:phase", p); }
string derivePhase(){ if(llLinksetDataRead("state:lock") == "") return "FREE"; return "RESERVED"; }

integer nameToId(string nm){
    string s = llLinksetDataRead("tok:" + nm);
    if(s == "") return NOTOK;
    return (integer)s;
}

// Load the fire tunables for the active genre from config (defaults kept if a key is absent).
loadFireCfg(){
    string g = llLinksetDataRead("ws:genre");
    string bs = llLinksetDataRead("ws:cfg:" + g + ":BurnScale");
    if(bs != "" && (integer)bs > 0) gBurnScale = (integer)bs;
    string tm = llLinksetDataRead("ws:cfg:" + g + ":ThermalMap");
    if(tm != ""){
        list t = llParseString2List(tm, [",", " "], []);
        if(llGetListLength(t) >= 3){
            gTm0 = (integer)llList2String(t, 0);
            gTm1 = (integer)llList2String(t, 1);
            gTm2 = (integer)llList2String(t, 2);
        }
    }
}

// Current draft cap (unset -> Low, the ignition default). Map a HUD level name to its cap.
integer damper(){
    string ds = llLinksetDataRead("state:damper");
    if(ds == "") return DAMP_DEFAULT;
    return (integer)ds;
}
integer dampCap(string lvl){
    if(lvl == "OFF")  return DAMP_OFF;
    if(lvl == "MED")  return DAMP_MED;
    if(lvl == "OPEN") return DAMP_OPEN;
    return DAMP_LOW;                        // "LOW" / anything else
}
string draftWord(){
    integer d = damper();
    if(d <= DAMP_OFF) return "shut";
    if(d <= DAMP_LOW) return "low";
    if(d <= DAMP_MED) return "med";
    return "open";
}
// Effective combustibility = min(stored comb, draft cap). Drives BOTH the drain rate and the heat band.
integer effComb(){
    integer c = (integer)llLinksetDataRead("state:comb");
    integer d = damper();
    if(c > d) return d;
    return c;
}

// Energy left right now, derived from the stored reserve and the time since the last stoke. Pure read;
// only stoke/setDamper rebase (write reserve + stoke_ts). Drain = effComb * elapsed / gBurnScale.
integer reserveNow(){
    integer r = (integer)llLinksetDataRead("state:reserve");
    if(r <= 0) return 0;
    integer c = effComb();
    integer ts = (integer)llLinksetDataRead("state:stoke_ts");
    if(c <= 0 || ts <= 0) return r;
    integer elapsed = llGetUnixTime() - ts;
    if(elapsed <= 0) return r;
    integer cur = r - (c * elapsed) / gBurnScale;
    if(cur < 0) cur = 0;
    return cur;
}

// Combustibility band -> fab.thermal INTENSITY (0..30). PROVISIONAL hardcoded map; tune to the compiled
// zones (warm/simmer/boiling) once verified in-world.
integer combToThermal(integer c){
    if(c >= 7) return gTm2;   // fierce  -> boiling
    if(c >= 3) return gTm1;   // steady  -> simmer
    if(c >= 1) return gTm0;   // smolder -> warm
    return 0;                 // out
}

// Freeze the reserve at the current effective combustibility and reset the clock. MUST be called before any
// change that alters effComb (stoke, draft change), else the new rate would apply retroactively since stoke_ts.
rebaseReserve(){
    llLinksetDataWrite("state:reserve", (string)reserveNow());
    llLinksetDataWrite("state:stoke_ts", (string)llGetUnixTime());
}

armTimer(){
    if(llLinksetDataRead("state:lock") != "") llSetTimerEvent(HEARTBEAT);
    else if(reserveNow() > 0) llSetTimerEvent(COOL_TICK);
    else llSetTimerEvent(0.0);
}

status(){
    if(!ready()) return;                                   // WS_Boot owns the text until OPR
    integer r = reserveNow();
    string st;
    if(r <= 0) st = "cold (unlit)";
    else {
        integer c = effComb();
        string flame = "embers";
        if(c >= 7) flame = "roaring"; else if(c >= 3) flame = "steady";
        st = flame + " - fuel " + (string)r + " | draft " + draftWord();
    }
    string h = llLinksetDataRead("state:lock");
    if(h != "") llSetText("Nexus fire - " + st + "\n(stoking: " + llLinksetDataRead("state:lockname") + ")", <1.0,0.6,0.2>, 1.0);
    else llSetText("Nexus fire - " + st, <1.0,0.6,0.2>, 1.0);
}

// Set the draft (owner regulates the fire). Rebase at the OLD cap first, then apply the new one. No fuel,
// no session rotation. Draft 0 (shut) = banked: no heat, no drain, the reserve is preserved.
setDamper(string lvl){
    rebaseReserve();
    llLinksetDataWrite("state:damper", (string)dampCap(lvl));
    status();
    armTimer();
}

parseHud(){
    gHudInv = ""; gModel = ""; gVersion = "";
    integer n = llGetInventoryNumber(INVENTORY_OBJECT);
    integer i;
    for(i = 0; i < n; ++i){
        string nm = llGetInventoryName(INVENTORY_OBJECT, i);
        integer p = llSubStringIndex(nm, " v");
        if(p > 0){
            string tail = llGetSubString(nm, p + 1, -1);
            if(llGetSubString(tail, 0, 0) == "v"){
                gHudInv = nm;
                gModel = llStringTrim(llGetSubString(nm, 0, p - 1), STRING_TRIM);
                gVersion = tail;
                return;
            }
        }
    }
}

giveHud(key av){
    if(gHudInv == ""){ llOwnerSay("[Nexus-fire] no reference HUD in inventory (name it '<model> v<X.Y.Z>')."); return; }
    llGiveInventory(av, gHudInv);
    llRegionSayTo(av, 0, "[Nexus] HUD delivered: " + gModel + " " + gVersion + ". Wear it.");
}

offerHud(key av){
    string g = llLinksetDataRead("ws:genre");
    string single = (string)((integer)llLinksetDataRead("ws:cfg:" + g + ":SingleIngredient"));
    string keep   = (string)((integer)llLinksetDataRead("ws:cfg:" + g + ":AllowKeep"));
    llRegionSayTo(av, NX_HUD, "NX|OFFER|" + (string)llGetKey() + "|"
        + llLinksetDataRead("state:session") + "|" + gModel + "|" + single + "|" + keep + "|" + g);
}

pingHolder(){
    string holder = llLinksetDataRead("state:lock");
    if(holder == "") return;
    gPingAck = FALSE;
    llRegionSayTo((key)holder, NX_HUD, "NX|HUDQ|" + (string)llGetKey() + "|" + gModel + "|" + gVersion);
}

startMonitor(){
    gBound = FALSE; gMisses = 0; gGiven = FALSE;
    llSetTimerEvent(HEARTBEAT);
    pingHolder();
}

acquire(key av){
    llLinksetDataWrite("state:lock", (string)av);
    llLinksetDataWrite("state:lockname", llKey2Name(av));
    if(llLinksetDataRead("state:session") == "")
        llLinksetDataWrite("state:session", (string)llGenerateKey());
    status();
    llRegionSayTo(av, 0, "[Nexus] Fire reserved for stoking.");
    startMonitor();
}

forceTo(key av){
    llLinksetDataWrite("state:lock", (string)av);
    llLinksetDataWrite("state:lockname", llKey2Name(av));
    status();
    llRegionSayTo(av, 0, "[Nexus] Fire taken over - reserved for stoking.");
    startMonitor();
}

// Free the lock. The FIRE state (reserve/comb/stoke_ts) is NOT touched — the fire keeps burning. Only
// unspent reserved picks are refunded.
freeLock(string why){
    key holder = (key)llLinksetDataRead("state:lock");
    string ticket = llLinksetDataRead("state:session");
    if(llLinksetDataRead("state:stock") != "")
        llMessageLinked(LINK_SET, STOCK_RELEASE_REQ, ticket, holder);   // never stoked -> refund
    llLinksetDataDelete("state:lock");
    llLinksetDataDelete("state:lockname");
    llLinksetDataDelete("state:session");
    gBound = FALSE; gMisses = 0; gGiven = FALSE;
    status();
    armTimer();
    llOwnerSay("[Nexus-fire] lock freed (" + why + ").");
}

// Player DISCARD before stoking: refund the reserved picks, keep the lock.
discardPicks(){
    string ticket = llLinksetDataRead("state:session");
    key holder = (key)llLinksetDataRead("state:lock");
    llMessageLinked(LINK_SET, STOCK_RELEASE_REQ, ticket, holder);
}

// Stoke: aggregate the fuel basket's energy + combustibility (taxonomy traits + NC props), consume it on
// the server (no OUT), credit the reserve, blend the combustibility, rotate the session to allow another
// stoke. snapshot = "<actionHeader>\n\n<group>..." , group = taxonomy|count|use|stage|props|life|eff|organ
stokeApply(string snapshot, key holder){
    string body = snapshot;
    integer sp = llSubStringIndex(snapshot, "\n\n");
    if(sp != -1) body = llGetSubString(snapshot, sp + 2, -1);
    list rows = llParseStringKeepNulls(body, ["\n"], []);
    integer eid = nameToId("org.energy");
    integer cid = nameToId("org.combustibility");
    integer totalE = 0;
    integer sumCW = 0;                  // Σ (groupComb * groupEnergyContribution) for the energy-weighted blend
    integer i;
    for(i = 0; i < llGetListLength(rows); ++i){
        string row = llList2String(rows, i);
        list g = llParseStringKeepNulls(row, ["|"], []);
        if(row != "" && llGetListLength(g) >= 8){
            integer count = (integer)llList2String(g, 1);
            if(count < 1) count = 1;
            integer gE = 0; integer gC = 0;
            integer taxId = nameToId(llList2String(g, 0));
            if(taxId != NOTOK){
                string tr = llLinksetDataRead("tax:" + (string)taxId + ":trait");
                if(tr != ""){
                    list tl = llParseString2List(tr, ["^"], []);
                    integer k;
                    for(k = 0; k < llGetListLength(tl); ++k){
                        list kv = llParseString2List(llList2String(tl, k), [":"], []);
                        integer aid = (integer)llList2String(kv, 0);
                        integer av = (integer)llList2String(kv, 1);
                        if(aid == eid) gE += av;
                        else if(aid == cid) gC += av;
                    }
                }
            }
            string pr = llList2String(g, 4);               // NC props "name=val^..."
            if(pr != ""){
                list pl = llParseString2List(pr, ["^"], []);
                integer m;
                for(m = 0; m < llGetListLength(pl); ++m){
                    list kv2 = llParseString2List(llList2String(pl, m), ["="], []);
                    integer aid2 = nameToId(llList2String(kv2, 0));
                    integer av2 = (integer)llList2String(kv2, 1);
                    if(aid2 == eid) gE += av2;
                    else if(aid2 == cid) gC += av2;
                }
            }
            integer contrib = gE * count;
            totalE += contrib;
            sumCW += gC * contrib;
        }
    }
    if(totalE <= 0){
        llRegionSayTo(holder, 0, "[Nexus] Nothing burnable in the basket.");
        return;
    }
    integer aggComb = sumCW / totalE;                      // energy-weighted combustibility of the added fuel
    integer rNow = reserveNow();
    integer oldComb = (integer)llLinksetDataRead("state:comb");
    integer newReserve = rNow + totalE;
    integer newComb = aggComb;
    if(newReserve > 0) newComb = (rNow * oldComb + totalE * aggComb) / newReserve;
    llLinksetDataWrite("state:reserve", (string)newReserve);
    llLinksetDataWrite("state:comb", (string)newComb);
    llLinksetDataWrite("state:stoke_ts", (string)llGetUnixTime());
    // consume the fuel on the server (no OUT), then rotate the session so the player can stoke again
    string ticket = llLinksetDataRead("state:session");
    llMessageLinked(LINK_SET, STOCK_COMMIT_REQ, ticket, holder);
    llLinksetDataWrite("state:session", (string)llGenerateKey());
    gBound = FALSE;
    offerHud(holder);
    llRegionSayTo(holder, 0, "[Nexus] Stoked: +" + (string)totalE + " fuel (reserve " + (string)newReserve + ").");
    status();
}

// ===== FSM (single transition point). Phases: FREE RESERVED. =====
transition(string ev, key who, string data){
    string ph = phase();
    if(ev == "touch_free"){ if(ph == "FREE"){ acquire(who); setPhase("RESERVED"); } }
    else if(ev == "stoke"){ if(ph == "RESERVED") stokeApply(data, who); }          // stays RESERVED
    else if(ev == "discard"){ if(ph == "RESERVED") discardPicks(); }               // stays RESERVED
    else if(ev == "leave"){ freeLock("leave"); setPhase(derivePhase()); }          // -> FREE
    else if(ev == "force"){ forceTo(who); }
    status();
}

default
{
    state_entry()
    {
        nexusBoot();
        gDlgChan = -1000000 - (integer)llFrand(1000000.0);
        llListen(NX_HUD, "", NULL_KEY, "");
        llListen(NX_LINK, "", NULL_KEY, "");
        llListen(gDlgChan, "", NULL_KEY, "");
        parseHud();
        gReady = (llLinksetDataRead("ws:worldver") != "");
        loadFireCfg();
        if(llLinksetDataRead("state:phase") == "") setPhase(derivePhase());
        gDlgAv = NULL_KEY; gBound = FALSE; gMisses = 0; gGiven = FALSE;
        if(llLinksetDataRead("state:lock") != "") startMonitor();
        else armTimer();                                   // keep redrawing while the fire cools
        status();
    }
    on_rez(integer p){ llResetScript(); }
    changed(integer c)
    {
        if(c & CHANGED_OWNER){ llResetScript(); return; }
        if(c & CHANGED_INVENTORY) parseHud();
    }

    link_message(integer s, integer num, string str, key id)
    {
        if(num == WS_OPR){ gReady = TRUE; loadFireCfg(); status(); armTimer(); return; }
        if(num == NEXUS_MEM_REPORT){ nexusMemReport(); return; }
        if(num == WS_SEAT){                                // sit/stand/genre from WS_Pose (AVsitter)
            if(!ready()) return;
            if(str == "sit"){ transition("touch_free", id, ""); gGiven = TRUE; }
            else if(str == "stand"){
                key h = (key)llLinksetDataRead("state:lock");
                if(h != NULL_KEY) transition("leave", h, "");
            }
            else if(str == "genre"){
                loadFireCfg();
                key gh = (key)llLinksetDataRead("state:lock");
                if(gh != NULL_KEY)
                    llRegionSayTo(gh, NX_HUD, "NX|SETGENRE|" + llLinksetDataRead("state:session") + "|" + llLinksetDataRead("ws:genre"));
            }
            return;
        }
    }

    touch_start(integer n)
    {
        key av = llDetectedKey(0);
        if(!ready()){ llRegionSayTo(av, 0, "[Nexus] Fire not ready (still booting)."); return; }
        string holder = llLinksetDataRead("state:lock");
        if(holder == ""){ transition("touch_free", av, ""); return; }
        if((key)holder == av){
            if(!gBound){ pingHolder(); llRegionSayTo(av, 0, "[Nexus] Linking your HUD..."); return; }
            gDlgAv = av; gDlgKind = "locker";
            llDialog(av, "You are stoking this fire.\nStop (release it)?", ["Release", "Close"], gDlgChan);
            return;
        }
        key hk = (key)holder;
        if(inRegion(hk)) llRegionSayTo(av, 0, "[Nexus] Fire being stoked by " + llLinksetDataRead("state:lockname") + ".");
        else { gDlgAv = av; gDlgKind = "force"; llDialog(av, llLinksetDataRead("state:lockname") + " seems away.\nTake over the fire?", ["Force", "Cancel"], gDlgChan); }
    }

    listen(integer chan, string nm, key id, string msg)
    {
        if(chan == NX_LINK){                               // cauldron asks for the current heat (pull, proximity)
            list q = llParseStringKeepNulls(msg, ["|"], []);
            if(llList2String(q, 0) != "NX" || llList2String(q, 1) != "HEAT?") return;
            integer band = 0;
            if(reserveNow() > 0) band = combToThermal(effComb());
            llRegionSayTo(id, NX_LINK, "NX|HEAT|" + llList2String(q, 2) + "|" + (string)band);
            return;
        }
        if(chan == NX_HUD){
            list f = llParseStringKeepNulls(msg, ["|"], []);
            if(llList2String(f, 0) != "NX") return;
            string verb = llList2String(f, 1);
            string holder = llLinksetDataRead("state:lock");
            if(holder == "" || id == NULL_KEY || llGetOwnerKey(id) != (key)holder) return;  // only the holder's HUD

            if(verb == "FIRE?"){                           // HUD poll: current fire state, to drive its animation
                integer lit = reserveNow() > 0;
                integer fband = 0;
                if(lit) fband = combToThermal(effComb());
                llRegionSayTo((key)holder, NX_HUD, "NX|FIRE|" + llList2String(f, 2) + "|" + (string)lit + "|" + (string)fband);
                return;
            }
            if(verb == "STOKE"){                           // HUD: burn this fuel basket into the reserve
                if(llList2String(f, 2) != llLinksetDataRead("state:session")) return;
                transition("stoke", (key)holder, llUnescapeURL(llList2String(f, 3)));
                return;
            }
            if(verb == "DISCARD"){                          // drop the basket before stoking, keep the lock
                if(llList2String(f, 2) != llLinksetDataRead("state:session")) return;
                transition("discard", (key)holder, "");
                return;
            }
            if(verb == "DAMP"){                             // owner regulates the draft: OFF|LOW|MED|OPEN
                if(llList2String(f, 2) != llLinksetDataRead("state:session")) return;
                setDamper(llList2String(f, 3));
                return;
            }
            if(verb == "KILL"){                             // HUD: extinguish the fire (reserve + comb -> 0)
                if(llList2String(f, 2) != llLinksetDataRead("state:session")) return;
                llLinksetDataWrite("state:reserve", "0");
                llLinksetDataWrite("state:comb", "0");
                llLinksetDataWrite("state:stoke_ts", (string)llGetUnixTime());
                status();
                armTimer();
                return;
            }
            if(verb == "HUDA"){                             // heartbeat answer
                if(llList2String(f, 2) == gModel && llList2String(f, 3) == gVersion){
                    gPingAck = TRUE; gMisses = 0;
                    if(!gBound) offerHud((key)holder);
                }
                return;
            }
            if(verb == "ACCEPT"){                           // bind handshake
                if(llList2String(f, 2) != llLinksetDataRead("state:session")) return;
                llRegionSayTo((key)holder, NX_HUD, "NX|BOUND|" + llLinksetDataRead("state:session"));
                gBound = TRUE;
                llOwnerSay("[Nexus-fire] HUD bound (" + llLinksetDataRead("state:lockname") + ").");
                return;
            }
            if(verb == "UNBIND"){
                if(llList2String(f, 2) != llLinksetDataRead("state:session")) return;
                transition("leave", (key)holder, "");
                return;
            }
            return;
        }
        if(chan == gDlgChan && id == gDlgAv){
            if(gDlgKind == "force" && msg == "Force") transition("force", gDlgAv, "");
            else if(gDlgKind == "locker" && msg == "Release") transition("leave", gDlgAv, "");
            gDlgAv = NULL_KEY; gDlgKind = "";
            return;
        }
    }

    timer()
    {
        string holder = llLinksetDataRead("state:lock");
        if(holder != ""){                                  // heartbeat while locked
            if(!gPingAck){
                ++gMisses;
                // NEUTRALIZED (auto-attach): do not auto-give the reference HUD (the HUD auto-attaches).
                // Ported from WS_Core v0.9.3.
                // if(!gBound && !gGiven){ giveHud((key)holder); gGiven = TRUE; }
            }
            if(gMisses >= MISS_MAX){ transition("leave", (key)holder, ""); return; }
            pingHolder();
            status();
            return;
        }
        status();                                          // free: cosmetic cooling redraw
        if(reserveNow() <= 0) llSetTimerEvent(0.0);
    }
}
// REVIEW: 2026-12-04 — reserve drain = comb*elapsed/BurnScale (ws:cfg:<genre>:BurnScale, default 60 = per-minute).
// REVIEW: 2026-12-04 — combToThermal reads ws:cfg:<genre>:ThermalMap (smolder,steady,fierce); verify vs compiled zones.
// REVIEW: 2026-12-04 — org.combustibility mixing = energy-weighted blend; revisit if it feels wrong.
// REVIEW: 2026-12-04 — @fire observe_* laws not wired here yet (status text is computed directly); wire via WS_Eval with the HUD step.
// REVIEW: 2026-12-04 — NX_LINK pairing is proximity only (nearest fire answers); no bind. Ambiguous with two adjacent fires.
// REVIEW: 2026-12-14 — v0.3.1 FIRE? responder: the bound HUD polls (option B), reply NX|FIRE|nonce|lit|band drives
//   its fire animation PLAY/REST. Holder-gated like the other NX_HUD verbs. No push: the HUD polls while its page is up.
// REVIEW: 2026-12-14 — v0.3.2 KILL verb: HUD kill/discard button extinguishes a lit fire (reserve+comb->0). Distinct
//   from DAMP OFF (which only banks). Session-gated like STOKE/DAMP.
// REVIEW: 2026-12-15 — v0.3.3 auto-attach: heartbeat auto-giveHud neutralized (ported from WS_Core v0.9.3). The
//   held/collect resume changes (WS_Core v0.9.4/v0.9.5) do NOT apply here: the firepit has no held/collect path.
// REVIEW: 2026-12-07 — v0.3.0 draft/damper: caps effComb (heat+rate linked), 4 settings OFF/LOW/MED/OPEN, opens at LOW.
//   setDamper rebases the reserve before changing the cap. Draft shut = banked (no heat, no drain). HUD control page TBD.
