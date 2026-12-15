#define SCRIPT_NAME    "NX_Fire_Controller"
#define SCRIPT_VERSION "v0.1.0"
#include "nexus_header"

// ROOT. Firepit HUD page controller (fused). SUPERSEDES NX_Fire_Driver — install this one, not the driver
// (both would poll; this one does the poll + animation + button labels + button actions + draft).
//
// Single poll (option B): while bound, poll the bench for the fire state and use the one reply to
//   (1) drive the animation player (PLAY while lit / REST when cold),
//   (2) set the button labels (LIT/RELOAD on action1, KILL/DISCARD on action2).
//
// Buttons (3 action prims + a +/- draft stepper):
//   P1_ACTION1 = lit/reload  -> NX|STOKE (assembled by NX_Nearby from the picked basket)
//   P1_ACTION2 = kill/discard -> NX|DISCARD (basket picked) or NX|KILL (fire lit)
//   P1_ACTION3 = observe      -> navigate to the fire-state page  (NAV NOT WIRED — see TODO)
//   p1_heat_plus / p1_heat_minus = draft +/- -> NX|DAMP (OFF/LOW/MED/OPEN, local index)
//
// Wire:
//   bind   : NX_HudFace -> linkset 918260 BIND_INFO "<bench>|<session>"
//   poll   : HUD -> bench  NX|FIRE?|<nonce>  ;  bench -> HUD  NX|FIRE|<nonce>|<lit>|<band>
//   basket : bench -> HUD  NX|BASKET|<session>|<n>|<rows>   (picked set; rows "" = empty)  [dependency, verify]
//   stoke  : HUD -> NX_Nearby  918374 FIRE_STOKE  (it assembles + sends NX|STOKE)
//   anim   : HUD -> NX_Fire_Atlas  918331 PLAY / 918332 REST ; 918330 LOAD "fire_atlas_P1" on its READY
//   label  : HUD -> NX_FireButtons 918341 SHOW [prim,face,label,active] ; 918340 LOAD "" on its READY

integer NX_HUD       = -918282;
integer BIND_INFO    = 918260;         // <- NX_HudFace
integer A_LOAD       = 918330;         // -> NX_Fire_Atlas
integer A_PLAY       = 918331;
integer A_REST       = 918332;
integer A_STATUS     = 918333;         // <- NX_Fire_Atlas
integer B_LOAD       = 918340;         // -> NX_FireButtons
integer B_SHOW       = 918341;
integer B_STATUS     = 918343;         // <- NX_FireButtons
integer FIRE_STOKE   = 918374;         // -> NX_Nearby_Controller (assemble picked basket -> NX|STOKE)
integer FIRE_NAV     = 918375;         // -> (nav, TODO) observe page

string  ATLAS      = "fire_atlas_P1";
string  FIRE_BTN   = "P1_ACTION1";     // lit/reload
string  CLEAR_BTN  = "P1_ACTION2";     // kill/discard
string  OBS_BTN    = "P1_ACTION3";     // observe
integer BTN_FACE   = 1;
float   POLL       = 3.0;

key     gBench   = NULL_KEY;
string  gSession = "";
integer gLit;                          // fire lit (reserve>0), last poll
integer gBand;                         // heat band, last poll (kept for later: cursor/status)
integer gPicked;                       // a basket is picked (not yet stoked)
integer gPlaying;                      // animation running (our view)
integer gAtlasLoaded;
integer gBtnLoaded;
key     gNonce   = NULL_KEY;
list    gDraftNames = ["OFF", "LOW", "MED", "OPEN"];
integer gDraft   = 1;                  // local draft index; LOW = the bench ignition default

showBtn(string prim, string label, integer active)
{
    llMessageLinked(LINK_THIS, B_SHOW, llList2Json(JSON_ARRAY, [prim, BTN_FACE, label, active]), llGenerateKey());
}

renderButtons()
{
    if(!gBtnLoaded) return;
    string l1 = "LIT"; if(gLit) l1 = "RELOAD";
    showBtn(FIRE_BTN, l1, TRUE);
    if(gPicked)      showBtn(CLEAR_BTN, "DISCARD", TRUE);
    else if(gLit)    showBtn(CLEAR_BTN, "KILL", TRUE);
    else             showBtn(CLEAR_BTN, "KILL", FALSE);   // cold + no basket: nothing to do
}

driveAnim()
{
    if(!gAtlasLoaded) return;
    if(gLit && !gPlaying){ llMessageLinked(LINK_THIS, A_PLAY, "", llGenerateKey()); gPlaying = TRUE; }
    else if(!gLit && gPlaying){ llMessageLinked(LINK_THIS, A_REST, "", llGenerateKey()); gPlaying = FALSE; }
}

startPoll(){ if(gBench != NULL_KEY) llSetTimerEvent(POLL); else llSetTimerEvent(0.0); }

poll()
{
    if(gBench == NULL_KEY) return;
    gNonce = llGenerateKey();
    llRegionSayTo(gBench, NX_HUD, "NX|FIRE?|" + (string)gNonce);
}

sendDamp()
{
    if(gBench == NULL_KEY) return;
    llRegionSayTo(gBench, NX_HUD, "NX|DAMP|" + gSession + "|" + llList2String(gDraftNames, gDraft));
}

clearBind(){ gBench = NULL_KEY; gSession = ""; gNonce = NULL_KEY; llSetTimerEvent(0.0); }

default
{
    state_entry()
    {
        nexusBoot();
        llListen(NX_HUD, "", NULL_KEY, "");
        gBench = NULL_KEY; gSession = ""; gLit = FALSE; gBand = 0; gPicked = FALSE;
        gPlaying = FALSE; gAtlasLoaded = FALSE; gBtnLoaded = FALSE; gNonce = NULL_KEY; gDraft = 1;
    }

    attach(key id)
    {
        if(id != NULL_KEY) llResetScript();
        else clearBind();
    }
    on_rez(integer p){ llResetScript(); }
    changed(integer c){ if(c & CHANGED_OWNER) llResetScript(); }

    touch_start(integer n)
    {
        integer i;
        for(i = 0; i < n; ++i)
        {
            if(llDetectedKey(i) != llGetOwner()) jump next;
            string name = llToLower(llStringTrim(llGetLinkName(llDetectedLinkNumber(i)), STRING_TRIM));
            if(name == "p1_action1")               // lit / reload -> stoke the picked basket
            {
                // Always ask NX_Nearby to assemble+stoke: it is the basket authority (silently no-ops if empty).
                // gPicked (from NX|BASKET) is only a label hint, not a gate, so a missing BASKET broadcast can't block stoking.
                llMessageLinked(LINK_THIS, FIRE_STOKE, "", llGenerateKey());
            }
            else if(name == "p1_action2")          // kill / discard
            {
                if(gPicked) llRegionSayTo(gBench, NX_HUD, "NX|DISCARD|" + gSession);
                else if(gLit) llRegionSayTo(gBench, NX_HUD, "NX|KILL|" + gSession);
                // else: cold + no basket -> inactive, no-op
            }
            else if(name == "p1_action3")          // observe
            {
                llMessageLinked(LINK_THIS, FIRE_NAV, "OBSERVE", llGenerateKey());   // TODO: wire firepit navigation
            }
            else if(name == "p1_heat_plus")  { if(gDraft < 3){ ++gDraft; sendDamp(); } }
            else if(name == "p1_heat_minus") { if(gDraft > 0){ --gDraft; sendDamp(); } }
            @next;
        }
    }

    link_message(integer s, integer num, string str, key id)
    {
        if(num == NEXUS_MEM_REPORT){ nexusMemReport(); return; }
        if(s != llGetLinkNumber()) return;

        if(num == BIND_INFO)
        {
            list p = llParseStringKeepNulls(str, ["|"], []);
            gBench = (key)llList2String(p, 0);
            gSession = llList2String(p, 1);
            gLit = FALSE; gPicked = FALSE; gPlaying = FALSE;
            llMessageLinked(LINK_THIS, A_LOAD, ATLAS, llGenerateKey());   // (re)load in case READY fired before us
            llMessageLinked(LINK_THIS, B_LOAD, "", llGenerateKey());
            renderButtons();
            startPoll();
            poll();
            return;
        }

        if(num == A_STATUS)                        // NX_Fire_Atlas
        {
            if(str == "READY") llMessageLinked(LINK_THIS, A_LOAD, ATLAS, llGenerateKey());
            else if(str == "LOADED"){ gAtlasLoaded = TRUE; driveAnim(); }
            else if(str == "UNLOADED"){ gAtlasLoaded = FALSE; gPlaying = FALSE; }
            else if(str == "PLAYING") gPlaying = TRUE;
            else if(str == "REST") gPlaying = FALSE;
            return;
        }

        if(num == B_STATUS)                        // NX_FireButtons
        {
            if(str == "READY") llMessageLinked(LINK_THIS, B_LOAD, "", llGenerateKey());
            else if(str == "LOADED"){ gBtnLoaded = TRUE; renderButtons(); }
            else if(str == "UNLOADED") gBtnLoaded = FALSE;
            return;
        }
    }

    listen(integer chan, string nm, key id, string msg)
    {
        if(chan != NX_HUD) return;
        list f = llParseStringKeepNulls(msg, ["|"], []);
        if(llList2String(f, 0) != "NX") return;
        string verb = llList2String(f, 1);

        if(verb == "FIRE")                         // poll reply
        {
            if(id != gBench) return;
            if((key)llList2String(f, 2) != gNonce) return;
            gLit = (integer)llList2String(f, 3);
            gBand = (integer)llList2String(f, 4);
            driveAnim();
            renderButtons();
            return;
        }
        if(verb == "BASKET")                        // picked set changed (rows "" = empty)
        {
            if(llList2String(f, 2) != gSession) return;
            integer was = gPicked;
            gPicked = llStringTrim(llList2String(f, 4), STRING_TRIM) != "";
            if(gPicked != was) renderButtons();
            return;
        }
    }

    timer(){ poll(); }
}
