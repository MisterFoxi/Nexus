#define SCRIPT_NAME    "WS_Pose"
#define SCRIPT_VERSION "v0.4.1"
#include "nexus_header"

// WS_Pose — the pose-driven coordinator for an AVsitter multi-tool bench served by ONE WB stack.
// On each AVsitter pose broadcast it does two things, but ONLY when the pose is a chosen CRAFT position
// (one listed in POSE_GENRE) — a bare sit on the idle/default pose rezzes nothing:
//   1. rez/attach the generic HUD prop (AVsitter [AV]prop path, trigger HUD_TRIGGER) + reserve the bench;
//   2. set ws:genre (the active craft genre) for the pose, so WS_Eval/WS_Take resolve this tool's laws
//      (law:<genre>:) and config (ws:cfg:<genre>:*).
// PREREQUISITE: the AVsitter default/idle sit pose must NOT be named in POSE_GENRE, else the HUD would
// attach on a bare sit again. The HUD stays attached once a craft pose is chosen, until the sitter stands
// (switching back to a non-craft pose does NOT detach it — change here if you want that).
//
// Why the HUD needs this: tool props (Messer, Pestle…) have PROP lines whose trigger IS the pose name, so
// AVsitter rezzes them on its own. The generic HUD's trigger (HUD_TRIGGER) matches no pose, so AVsitter never
// rezzes it alone — a 90220 command to the [AV]prop controller is required. That is what this script sends.
//
// Requirements in the furniture (same prim as the AVsitter sit script + the [AV]prop controller, i.e. root):
//   - an AVpos PROP line for the HUD with <trigger_name> = HUD_TRIGGER (e.g. PROP1 Hud|NexusHud v…|G1|…|HUD …);
//   - the [AV]prop controller that listens on link 90220 (rez "<trigger>", remove "remprop_<trigger>").
//
// Edit POSE_GENRE: "<pose name>", "<genre>" pairs; genres must match the Genre= lines WS_Boot loaded
// (see ws:genres). A pose not listed (e.g. the idle Stand) keeps the HUD and leaves the genre unchanged.

integer PROP_REZ    = 90220;            // -> [AV]prop controller: "<trigger>" rez / "remprop_<trigger>" remove
integer WS_SEAT     = 918253;           // -> WS_Core: "sit" (reserve) / "stand" (free), avatar key in id
string  HUD_TRIGGER = "Hud";            // the generic HUD's AVpos PROP trigger_name
integer SITTER      = 0;                // AVsitter seat this bench uses; -1 = any seat

list    POSE_GENRE = [
    "Cutting herbs", "cutting_board",
    "Using mortar",  "mortar"
];

integer gRezzed;                        // HUD prop currently rezzed for the seated avatar

default
{
    state_entry(){ nexusBoot(); gRezzed = FALSE; }
    on_rez(integer p){ llResetScript(); }
    changed(integer c){ if(c & CHANGED_OWNER) llResetScript(); }

    link_message(integer s, integer num, string msg, key id)
    {
        if(num == NEXUS_MEM_REPORT){ nexusMemReport(); return; }
        if(s != llGetLinkNumber()) return;              // AVsitter / [AV]prop are in this prim

        if(num == 90045){                               // pose broadcast: "<sitter>|<pose>|..."
            list d = llParseStringKeepNulls(msg, ["|"], []);
            if(SITTER != -1 && (integer)llList2String(d, 0) != SITTER) return;
            string pose = llList2String(d, 1);

            integer i = llListFindList(POSE_GENRE, [pose]);   // a chosen craft position? (even index = a pose key)
            if(i == -1 || (i & 1) != 0) return;               // idle / non-craft pose -> no HUD, no reserve

            if(!gRezzed){                               // attach the HUD + reserve ONLY on a chosen craft position
                llMessageLinked(LINK_THIS, PROP_REZ, HUD_TRIGGER, id);
                llMessageLinked(LINK_THIS, WS_SEAT, "sit", id);   // tell WS_Core to reserve for this sitter
                gRezzed = TRUE;
            }
            string ng = llList2String(POSE_GENRE, i + 1);
            if(ng != llLinksetDataRead("ws:genre")){      // set/switch the active genre -> push to the bound HUD
                llLinksetDataWrite("ws:genre", ng);
                llMessageLinked(LINK_THIS, WS_SEAT, "genre", NULL_KEY);   // WS_Core forwards NX|SETGENRE
            }
            return;
        }
        if((num == 90065 && (integer)msg == SITTER) || num == 90030){   // sitter stands / swaps
            if(gRezzed){
                llMessageLinked(LINK_THIS, PROP_REZ, "remprop_" + HUD_TRIGGER, id);
                llMessageLinked(LINK_THIS, WS_SEAT, "stand", NULL_KEY);   // tell WS_Core to free the bench
                gRezzed = FALSE;
            }
            return;
        }
    }
}
