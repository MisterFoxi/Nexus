#define SCRIPT_NAME    "WS_Boot"
#define SCRIPT_VERSION "v0.3.1"
#include "nexus_header"

// WS_Boot — the Workshop's world/OPR gate. Counterpart of Nexus_Server's world plane.
// Single responsibility: get the compiled world into this linkset's LinksetData (cached, versioned),
// then declare the bench OPR. It does NOT craft, scan or evaluate.
//
// Boot sequence:
//   1. HELLO the server with the cached world version.
//   2a. WORLD_OK  -> world already in LSD and current -> OPR, no transfer.
//   2b. WORLD_BEGIN/CHUNK/END -> wipe the world realm, write the physics lines, verify the line count,
//       cache the new version, OPR. Count mismatch -> re-HELLO (consumer-side redo; no reliable transport).
//   WORLD_WAIT  -> server still ingesting; the retry timer re-HELLOs.
//   WORLD_BUMP  -> world republished; re-HELLO to resync (even once OPR).
//
// Wire (region say on NX_STOCK, server side in Server/nexus_server.lsl):
//   ws -> srv : NX|HELLO|<wsKey>|<cachedVer>|<type>   (type = bench Genre, read from bench_config)
//   srv -> ws : NX|WORLD_OK|<ver> | NX|WORLD_BEGIN|<ver>|<n> | NX|WORLD_CHUNK|<ver>|<seq>|<payload>
//               NX|WORLD_END|<ver>|<nChunks> | NX|WORLD_WAIT | (broadcast) NX|WORLD_BUMP|<ver>
//   payload is OPAQUE: world lines joined by "\n". Re-split on "\n" only.

integer NX_STOCK = -918280;              // same channel as the server for now (stock-protocol §7)
integer WS_OPR   = 970110;               // link_message to the rest of the WS: "OPR|<ver>" once world is ready
float   RETRY    = 10.0;                  // re-HELLO cadence while not OPR (or awaiting the server)
string  WORLD_RE = "^(tok|tax|law|idx|dom):";   // world-knowledge realms (wiped before a fresh stream)
string  VER_KEY  = "ws:worldver";         // cached world version, persists across reset/re-rez
string  MASTER_NC = "bench_master";       // optional master NC: lists the config NCs to load, one per line
string  CFG_SUFFIX = ".cfg";              // fallback when no master: first notecard whose name ends in this
string  CFG_RE   = "^ws:cfg:";            // stored config realm (ws:cfg:<genre>:<Key>)
string  GENRE_KEY = "ws:genre";           // ACTIVE genre (default = first loaded; the pose selector overrides it)
string  GENRES_KEY = "ws:genres";         // CSV of all genres loaded from the configs

integer gOpr;                             // TRUE once the world is ready and OPR announced
key     gServer;                          // last server that answered (for the info menu)
// --- streaming state ---
string  gPendVer;                         // version of the stream in progress
integer gExpectN;                         // line count announced by WORLD_BEGIN
integer gWritten;                         // physics lines written so far
integer gChunks;                          // chunks received
// --- config read state ---
integer gCfgDone;                         // TRUE once all configs are read -> HELLO allowed
key     gCfgQ;                            // notecard read handle
integer gCfgLine;                         // current line in the notecard being read
string  gCfgName;                         // notecard currently being read
integer gInMaster;                        // TRUE while reading the master NC (building the queue)
list    gCfgQueue;                        // config NC names still to read
list    gCfgK;                            // keys buffered for the current config NC
list    gCfgV;                            // values buffered for the current config NC (parallel to gCfgK)
list    gGenres;                          // genres loaded so far
integer gCfgKeys;                         // total config keys written across all NCs

setStatus(string s){ llSetText("Nexus • " + s, <1.0,1.0,1.0>, 1.0); }

helloNow(){
    if(!gCfgDone) return;                 // hold HELLO until the bench type is known
    string cached = llLinksetDataRead(VER_KEY);
    // type = the genres this bench serves (CSV). Server-side it is admin-registry only (sv:bench:*), so a
    // multi-genre bench reports all of them; the world streamed back is whole regardless.
    llRegionSay(NX_STOCK, "NX|HELLO|" + (string)llGetKey() + "|" + cached + "|" + llLinksetDataRead(GENRES_KEY));
}

// --- bench config (local identity/params) -> ws:cfg:*, Genre -> type ---
wipeCfg(){
    list keys = llLinksetDataFindKeys(CFG_RE, 0, 256);
    integer guard = 0;
    while(llGetListLength(keys) > 0 && guard < 20000){
        integer L = llGetListLength(keys); integer i;
        for(i = 0; i < L; ++i) llLinksetDataDelete(llList2String(keys, i));
        guard += L;
        keys = llLinksetDataFindKeys(CFG_RE, 0, 256);
    }
}
// one "Key = Value   # comment" config line -> buffered (flushed under the NC's Genre at EOF)
cfgCollect(string line){
    line = llStringTrim(line, STRING_TRIM);
    if(line == "" || llGetSubString(line, 0, 0) == "#") return;
    integer sep = llSubStringIndex(line, "=");
    if(sep <= 0) return;
    string k = llStringTrim(llGetSubString(line, 0, sep - 1), STRING_TRIM);
    string v = llStringTrim(llGetSubString(line, sep + 1, -1), STRING_TRIM);
    integer h = llSubStringIndex(v, "#");                 // strip inline comment on the value
    if(h != -1) v = llStringTrim(llGetSubString(v, 0, h - 1), STRING_TRIM);
    gCfgK += k; gCfgV += v;
}
// one master line = a config NC name (blank / # ignored, inline # stripped)
masterLine(string line){
    line = llStringTrim(line, STRING_TRIM);
    if(line == "" || llGetSubString(line, 0, 0) == "#") return;
    integer h = llSubStringIndex(line, "#");
    if(h != -1) line = llStringTrim(llGetSubString(line, 0, h - 1), STRING_TRIM);
    if(line != "") gCfgQueue += line;
}
// the master NC: a card named MASTER_NC with or without an extension (bench_master, bench_master.cfg, …)
string findMaster(){
    integer n = llGetInventoryNumber(INVENTORY_NOTECARD);
    integer i;
    for(i = 0; i < n; ++i){
        string nm = llGetInventoryName(INVENTORY_NOTECARD, i);
        string lo = llToLower(nm);
        if(lo == MASTER_NC || llSubStringIndex(lo, MASTER_NC + ".") == 0) return nm;
    }
    return "";
}
// fallback: first notecard ending in CFG_SUFFIX that is NOT the master (case-insensitive)
string firstCfgNC(){
    integer n = llGetInventoryNumber(INVENTORY_NOTECARD);
    integer sl = llStringLength(CFG_SUFFIX);
    integer i;
    for(i = 0; i < n; ++i){
        string nm = llGetInventoryName(INVENTORY_NOTECARD, i);
        string lo = llToLower(nm);
        if(llSubStringIndex(lo, MASTER_NC) != 0
            && llStringLength(nm) >= sl && llGetSubString(lo, -sl, -1) == CFG_SUFFIX) return nm;
    }
    return "";
}
// write the buffered keys of the current NC under its Genre -> ws:cfg:<genre>:<Key>
flushCfg(){
    integer n = llGetListLength(gCfgK);
    string genre = "";
    integer i;
    for(i = 0; i < n; ++i)
        if(genre == "" && llToLower(llList2String(gCfgK, i)) == "genre") genre = llList2String(gCfgV, i);
    if(genre == ""){
        llOwnerSay("[Nexus] WS_Boot: config '" + gCfgName + "' has no Genre -> skipped.");
        gCfgK = []; gCfgV = []; return;
    }
    for(i = 0; i < n; ++i){
        if(llLinksetDataWrite("ws:cfg:" + genre + ":" + llList2String(gCfgK, i), llList2String(gCfgV, i)) == LINKSETDATA_OK)
            ++gCfgKeys;
    }
    if(llListFindList(gGenres, [genre]) == -1) gGenres += genre;
    gCfgK = []; gCfgV = [];
}
// read the next config NC in the queue (skipping names that are not notecards), else finish
beginNextCfg(){
    while(llGetListLength(gCfgQueue) > 0){
        gCfgName = llList2String(gCfgQueue, 0);
        gCfgQueue = llDeleteSubList(gCfgQueue, 0, 0);
        if(llGetInventoryType(gCfgName) == INVENTORY_NOTECARD){
            gCfgK = []; gCfgV = []; gCfgLine = 0;
            gCfgQ = llGetNotecardLine(gCfgName, 0);
            return;
        }
        llOwnerSay("[Nexus] WS_Boot: config '" + gCfgName + "' not found -> skipped.");
    }
    finishConfig();
}
// all configs read: set the default active genre, publish the registry, then HELLO
finishConfig(){
    gCfgDone = TRUE;
    if(llGetListLength(gGenres) > 0 && llLinksetDataRead(GENRE_KEY) == "")
        llLinksetDataWrite(GENRE_KEY, llList2String(gGenres, 0));   // default = first loaded; pose selector overrides
    llLinksetDataWrite(GENRES_KEY, llDumpList2String(gGenres, ","));
    llOwnerSay("[Nexus] WS_Boot config: " + (string)gCfgKeys + " keys, genres=["
        + llDumpList2String(gGenres, ",") + "], active='" + llLinksetDataRead(GENRE_KEY) + "'.");
    helloNow();
    llSetTimerEvent(RETRY);
}
// read first a master NC listing the config NCs; absent -> the first *.cfg; absent too -> boot with no config
startConfig(){
    gCfgDone = FALSE;
    wipeCfg();
    llLinksetDataDelete(GENRE_KEY);
    llLinksetDataDelete(GENRES_KEY);
    gCfgQueue = []; gGenres = []; gCfgK = []; gCfgV = [];
    gCfgKeys = 0; gCfgLine = 0; gInMaster = FALSE;
    string master = findMaster();                             // bench_master, with or without extension
    if(master != ""){                                         // master present: build the queue from it
        gInMaster = TRUE;
        gCfgName = master;
        gCfgQ = llGetNotecardLine(master, 0);
        return;
    }
    string one = firstCfgNC();                                // fallback: a single .cfg
    if(one != "") gCfgQueue = [one];
    else llOwnerSay("[Nexus] WS_Boot: no master NC and no *.cfg found -> no config.");
    beginNextCfg();
}

// wipe the world realms (never touches live state: state:/rz_/ws:)
wipeWorld(){
    list keys = llLinksetDataFindKeys(WORLD_RE, 0, 256);
    integer guard = 0;
    while(llGetListLength(keys) > 0 && guard < 20000){
        integer L = llGetListLength(keys); integer i;
        for(i = 0; i < L; ++i) llLinksetDataDelete(llList2String(keys, i));
        guard += L;
        keys = llLinksetDataFindKeys(WORLD_RE, 0, 256);
    }
}

// one "key = value" physics line -> LinksetData (same parse as the legacy World_Loader)
writeLine(string line){
    line = llStringTrim(line, STRING_TRIM);
    if(line == "" || llGetSubString(line, 0, 0) == "#") return;
    integer sep = llSubStringIndex(line, "=");
    if(sep <= 0) return;
    string k = llStringTrim(llGetSubString(line, 0, sep - 1), STRING_TRIM);
    string v = "";
    if(sep + 1 < llStringLength(line)) v = llStringTrim(llGetSubString(line, sep + 1, -1), STRING_TRIM);
    if(v == "") v = "1";                                  // idx: presence sentinel
    if(llLinksetDataWrite(k, v) == LINKSETDATA_OK) ++gWritten;
}

goOpr(string ver){
    gOpr = TRUE;
    llLinksetDataWrite(VER_KEY, ver);
    llSetTimerEvent(0.0);
    setStatus("Ready (OPR) • World " + ver);
    llOwnerSay("[Nexus] WS_Boot OPR — monde " + ver + " (" + llLinksetDataRead("law:observations:count") + " observations)");
    llMessageLinked(LINK_SET, WS_OPR, "OPR|" + ver, NULL_KEY);
}

default
{
    state_entry()
    {
        nexusBoot();
        gOpr = FALSE; gPendVer = ""; gExpectN = 0; gWritten = 0; gChunks = 0;
        llListen(NX_STOCK, "", NULL_KEY, "");
        setStatus("boot — Looking for server…");
        startConfig();                 // read bench_config (type) -> then HELLO + retry timer
    }
    on_rez(integer p){ llResetScript(); }
    changed(integer c)
    {
        if(c & CHANGED_OWNER){ llResetScript(); return; }
        if(c & CHANGED_INVENTORY) startConfig();     // bench_config swapped -> re-read type, re-HELLO
    }

    dataserver(key id, string data)
    {
        if(id != gCfgQ) return;
        if(data == EOF){
            if(gInMaster){              // master read -> queue built, now read the listed configs
                gInMaster = FALSE;
                beginNextCfg();
                return;
            }
            flushCfg();                 // this config NC done -> write its keys under its genre
            beginNextCfg();             // next NC, or finishConfig()
            return;
        }
        if(gInMaster) masterLine(data);
        else cfgCollect(data);
        gCfgQ = llGetNotecardLine(gCfgName, ++gCfgLine);
    }

    timer(){ if(!gOpr) helloNow(); }      // keep knocking until the server answers / sync completes

    touch_start(integer n)
    {
        string info = "Nexus — WS_Boot " + SCRIPT_VERSION + "\n"
            + "State : " + (string)llList2String(["SYNC/attente","OPR"], gOpr) + "\n"
            + "World : " + llLinksetDataRead(VER_KEY) + "\n"
            + "Genre : " + llLinksetDataRead(GENRE_KEY) + "  [" + llLinksetDataRead(GENRES_KEY) + "]\n"
            + "Server : " + (string)gServer + "\n"
            + "Mem free : " + (string)llGetFreeMemory() + " o"
            + " | lsd " + (string)llLinksetDataAvailable() + " b free";
        llDialog(llDetectedKey(0), info, ["OK"], -1);
    }

    listen(integer chan, string nm, key who, string msg)
    {
        if(chan != NX_STOCK) return;
        list f = llParseStringKeepNulls(msg, ["|"], []);
        if(llList2String(f, 0) != "NX") return;
        string verb = llList2String(f, 1);

        if(verb == "SERVER"){ gServer = who; return; }     // presence announce / DISCOVER reply

        if(verb == "WORLD_OK"){                            // cache valid: world already in LSD
            gServer = who;
            goOpr(llList2String(f, 2));
            return;
        }
        if(verb == "WORLD_WAIT"){ gServer = who; setStatus("server getting ready…"); return; }

        if(verb == "WORLD_BEGIN"){                         // start of a fresh transfer
            gServer = who;
            gPendVer = llList2String(f, 2);
            gExpectN = (integer)llList2String(f, 3);
            gWritten = 0; gChunks = 0;
            wipeWorld();
            setStatus("sync " + gPendVer + " — 0/" + (string)gExpectN);
            return;
        }
        if(verb == "WORLD_CHUNK"){
            if(llList2String(f, 2) != gPendVer) return;    // stale/other stream
            string payload = llDumpList2String(llList2List(f, 4, -1), "|");   // rejoin: payload may hold '|'
            list lines = llParseStringKeepNulls(payload, ["\n"], []);
            integer i;
            for(i = 0; i < llGetListLength(lines); ++i) writeLine(llList2String(lines, i));
            ++gChunks;
            setStatus("sync  " + gPendVer + " — " + (string)gWritten + "/" + (string)gExpectN);
            return;
        }
        if(verb == "WORLD_END"){
            if(llList2String(f, 2) != gPendVer) return;
            if(gWritten == gExpectN) goOpr(gPendVer);      // complete
            else {                                          // dropped chunk: redo the whole pull
                setStatus("sync failed (" + (string)gWritten + "/" + (string)gExpectN + ") — retry");
                helloNow();
            }
            return;
        }
        if(verb == "WORLD_BUMP"){                          // world republished -> resync even if OPR
            gServer = who;
            setStatus("Wolrd updated — resync…");
            if(gOpr){ gOpr = FALSE; llSetTimerEvent(RETRY); }
            helloNow();
            return;
        }
    }

    link_message(integer s, integer num, string str, key id)
    {
        if(num == NEXUS_MEM_REPORT) nexusMemReport();
    }
}
// REVIEW: 2026-11-18 — world pull has no per-chunk ACK; a dropped CHUNK is caught only at WORLD_END by the
//   line-count check, which triggers a full re-pull. Fine for a cold path; revisit if the world grows large.
// REVIEW: 2026-11-18 — HELLO is broadcast and accepts the first answering server; multi-server sims need
//   owner/name targeting (DISCOVER) before trusting a reply.
// REVIEW: 2026-11-18 — writeLine ignores LinksetData write failures beyond the OK check (no LSD-full guard).
