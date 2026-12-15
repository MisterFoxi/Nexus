#define SCRIPT_NAME    "NX_Scan"
#define SCRIPT_VERSION "v0.3.0"
#include "nexus_header"

// NX_Scan v0.3 - reusable companion, now MULTI-CLIENT: concurrent scans no longer clobber each other.
// Previously a single request at a time: a new SCAN_REFRESH replaced any in-flight scan, so a NEARBY
// ingredient scan (NX_Scan_Refresh/NX_Nearby) could wipe out P3's container scan at a bad moment and P3
// would never get its result. Now several clients can scan at once on the same channel; each gets its own
// BEGIN/ITEM/BLANK/END keyed by its request UUID, at its own 2 s deadline, from a shared rolling buffer of
// current announcements.
//
// Put in the SAME prim as its clients (ROOT). Only this script owns its timer/listen.
// Request: link_message 918270, str = optional chat channel, id = request UUID (non-null).
// Reply to the requesting link only, echoing the request UUID in id:
//   918271 BEGIN, 918272 ITEM (original HERE), 918273 BLANK (original BLANK), 918274 END (itemCount|blankCount).
// One pending scan per client link (a client re-requesting replaces its own pending scan).
// Limitation: all concurrent scans must share one channel. A request on a DIFFERENT channel while scans are
// active on another replaces them all (only the test channel -918274 differs from production -918281).

integer CRAFT_CHANNEL = -918281;   // NX_SCAN (components announce HERE/BLANK here)
float   SCAN_SECONDS  = 2.0;
integer SCAN_REFRESH  = 918270;
integer SCAN_BEGIN    = 918271;
integer SCAN_ITEM     = 918272;
integer SCAN_BLANK    = 918273;
integer SCAN_END      = 918274;

integer gListen;
integer gChannel;
integer gListening;

// active scans, stride 3: clientLink (int), request (key), deadline (float, llGetTime seconds)
list gScans;
// rolling announcements, stride 2: source (key), original payload (string)
list gItems;
list gBlanks;

integer findSource(list rows, key source)
{
    integer i;
    for (i = 0; i < llGetListLength(rows); i += 2)
        if (llList2Key(rows, i) == source) return i;
    return -1;
}
list upsert(list rows, key source, string payload)
{
    integer i = findSource(rows, source);
    if (i == -1) return rows + [source, payload];
    return llListReplaceList(rows, [source, payload], i, i + 1);
}
list removeSource(list rows, key source)
{
    integer i = findSource(rows, source);
    if (i == -1) return rows;
    return llDeleteSubList(rows, i, i + 1);
}

integer scanIndexByClient(integer link)
{
    integer i;
    for (i = 0; i < llGetListLength(gScans); i += 3)
        if (llList2Integer(gScans, i) == link) return i;
    return -1;
}

// Set the timer to the nearest pending deadline; stop + clear the shared buffer when no scan is active.
armTimer()
{
    integer n = llGetListLength(gScans);
    if (n == 0)
    {
        if (gListening) { llListenRemove(gListen); gListening = FALSE; }
        gItems = []; gBlanks = [];
        llSetTimerEvent(0.0);
        return;
    }
    float now = llGetTime();
    float next = -1.0;
    integer i;
    for (i = 0; i < n; i += 3)
    {
        float d = llList2Float(gScans, i + 2);
        if (next < 0.0 || d < next) next = d;
    }
    float dt = next - now;
    if (dt < 0.0) dt = 0.0;
    llSetTimerEvent(dt + 0.01);
}

// Emit one client's result from the CURRENT shared buffer.
finishOne(integer link, key request)
{
    integer itemCount = llGetListLength(gItems) / 2;
    integer blankCount = llGetListLength(gBlanks) / 2;
    llMessageLinked(link, SCAN_BEGIN, "", request);
    integer i;
    for (i = 0; i < llGetListLength(gItems); i += 2)
        llMessageLinked(link, SCAN_ITEM, llList2String(gItems, i + 1), request);
    for (i = 0; i < llGetListLength(gBlanks); i += 2)
        llMessageLinked(link, SCAN_BLANK, llList2String(gBlanks, i + 1), request);
    llMessageLinked(link, SCAN_END, (string)itemCount + "|" + (string)blankCount, request);
}

startScan(integer clientLink, key request, integer channel)
{
    // Different channel while scans run on another -> replace all (test-channel case only).
    if (llGetListLength(gScans) > 0 && channel != gChannel)
    {
        gScans = [];
        if (gListening) { llListenRemove(gListen); gListening = FALSE; }
        gItems = []; gBlanks = [];
    }
    gChannel = channel;
    if (!gListening) { gListen = llListen(gChannel, "", NULL_KEY, ""); gListening = TRUE; }

    float deadline = llGetTime() + SCAN_SECONDS;
    integer ex = scanIndexByClient(clientLink);        // one pending scan per client
    if (ex == -1) gScans += [clientLink, request, deadline];
    else gScans = llListReplaceList(gScans, [clientLink, request, deadline], ex, ex + 2);

    llWhisper(gChannel, "PING");
    armTimer();
}

default
{
    state_entry()
    {
        nexusBoot();
        gScans = []; gItems = []; gBlanks = []; gListening = FALSE;
        llSetTimerEvent(0.0);
    }

    on_rez(integer parameter) { llResetScript(); }

    link_message(integer sender, integer number, string payload, key request)
    {
        if (number == NEXUS_MEM_REPORT) { nexusMemReport(); return; }
        if (number != SCAN_REFRESH || request == NULL_KEY) return;
        integer channel = CRAFT_CHANNEL;
        if (payload != "") channel = (integer)payload;
        if (channel == 0) return;
        startScan(sender, request, channel);
    }

    listen(integer channel, string name, key source, string payload)
    {
        if (!gListening || channel != gChannel) return;
        if (llGetListLength(gScans) == 0) return;       // nothing waiting -> ignore
        list fields = llParseStringKeepNulls(payload, ["|"], []);
        integer count = llGetListLength(fields);
        if (count < 2 || source == NULL_KEY) return;
        // The advertised source must match the actual speaker. Identity only, not ownership/eligibility.
        if (llList2Key(fields, 1) != source) return;
        string verb = llList2String(fields, 0);
        if (verb == "HERE")
        {
            if (count < 13) return;                     // HERE|objkey|sid|name|qty|...|icon
            if (llList2Integer(fields, 4) <= 0)         // qty is field 4
                gItems = removeSource(gItems, source);
            else
                gItems = upsert(gItems, source, payload);
            gBlanks = removeSource(gBlanks, source);
        }
        else if (verb == "BLANK")
        {
            gBlanks = upsert(gBlanks, source, payload);
            gItems = removeSource(gItems, source);
        }
        else if (verb == "GONE")
        {
            gItems = removeSource(gItems, source);
            gBlanks = removeSource(gBlanks, source);
        }
    }

    timer()
    {
        float now = llGetTime();
        integer i = 0;
        while (i < llGetListLength(gScans))
        {
            if (llList2Float(gScans, i + 2) <= now)
            {
                finishOne(llList2Integer(gScans, i), llList2Key(gScans, i + 1));
                gScans = llDeleteSubList(gScans, i, i + 2);
            }
            else i += 3;
        }
        armTimer();
    }
}
