#define SCRIPT_NAME    "WS_Pose"
#define SCRIPT_VERSION "v0.1.0"
#include "nexus_header"

// WS_Pose — maps the active AVsitter pose to the active craft genre, so ONE WB stack serves a multi-tool
// bench (no script duplicated per tool). On each pose broadcast it writes ws:genre to the shared LinksetData;
// WS_Eval / WS_Take read ws:genre per request to resolve this tool's laws (law:<genre>:) and its config
// (ws:cfg:<genre>:*, loaded by WS_Boot). WS_Boot sets a default ws:genre at boot; this overrides it live.
//
// Edit POSE_GENRE below: "<pose name>", "<genre>" pairs. The genres MUST match the Genre lines of the
// configs WS_Boot loaded (see the ws:genres registry it publishes). A pose not listed (e.g. the idle
// "Stand") leaves the last active genre in place — harmless, since crafting only starts from a tool pose.
//
// Lives in the same prim as the AVsitter sit script (the pose broadcast arrives as link_message 90045 with
// msg = "<sitter>|<poseName>|..."). If you already run a per-prop pose gate, you can fold this one line of
// logic into it instead of keeping a separate script.

list    POSE_GENRE = [
    "Cutting herbs", "cutting_board",
    "Using mortar",  "mortar"
];
integer SITTER = 0;                     // AVsitter seat this bench uses; -1 = any seat

default
{
    state_entry()
    {
        nexusBoot();
    }
    on_rez(integer p){ llResetScript(); }
    changed(integer c){ if(c & CHANGED_OWNER) llResetScript(); }

    link_message(integer s, integer num, string msg, key id)
    {
        if(num == NEXUS_MEM_REPORT){ nexusMemReport(); return; }
        if(s != llGetLinkNumber()) return;          // AVsitter posts from this prim
        if(num != 90045) return;                    // pose broadcast: "<sitter>|<pose>|..."
        list d = llParseStringKeepNulls(msg, ["|"], []);
        if(SITTER != -1 && (integer)llList2String(d, 0) != SITTER) return;
        string pose = llList2String(d, 1);
        integer i = llListFindList(POSE_GENRE, [pose]);
        if(i != -1 && (i & 1) == 0)                 // matched a pose key (pairs sit at even indices)
            llLinksetDataWrite("ws:genre", llList2String(POSE_GENRE, i + 1));
    }
}
